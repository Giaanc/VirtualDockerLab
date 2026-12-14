<#
hosts.tests.ps1 - Tests of the function that computes the new hosts file (Get-NewHosts, in scripts\common.ps1).
Works only on text in memory: it neither reads nor writes the hosts file. Exits with code 1 if any check fails.
  powershell -ExecutionPolicy Bypass -File .\tests\hosts.tests.ps1
#>
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\common.ps1')
$script:failures = 0
function Check([string]$Name, [bool]$Condition) {
    if ($Condition) { Write-Host "  ok     $Name" -ForegroundColor Green }
    else { Write-Host "  FAIL   $Name" -ForegroundColor Red; $script:failures++ }
}
$ip = '192.168.50.10'
$block = "# docker-vm: Docker VM on VMware`r`n$ip host.docker.internal`r`n$ip gateway.docker.internal`r`n"
$base = "# Copyright`r`n127.0.0.1 localhost`r`n::1 localhost`r`n"

Check 'empty file: ends up with just the block' ((Get-NewHosts '' $ip) -ceq $block)
Check 'no previous entries: adds them at the end and keeps the rest' ((Get-NewHosts $base $ip) -ceq ($base + "`r`n" + $block))

$r = Get-NewHosts ($base + "10.0.0.5 host.docker.internal`r`n10.0.0.5 gateway.docker.internal`r`n") $ip
Check 'old entries on separate lines: replaced' ($r -ceq ($base + "`r`n" + $block))

$r = Get-NewHosts ($base + "10.0.0.5 host.docker.internal gateway.docker.internal`r`n") $ip
Check 'both names on the same line: replaced' ($r -ceq ($base + "`r`n" + $block))

$r = Get-NewHosts ($base + "10.0.0.5 host.docker.internal   # added by hand`r`n") $ip
Check 'line with a comment at the end: replaced' ($r -ceq ($base + "`r`n" + $block))

$r = Get-NewHosts ($base + "10.0.0.5 host.docker.internal other.local`r`n") $ip
Check 'line with more names: only ours is removed' ($r -ceq ($base + "10.0.0.5 other.local`r`n`r`n" + $block))

$r = Get-NewHosts ($base + "127.0.0.1 kubernetes.docker.internal`r`n# 10.0.0.5 host.docker.internal`r`n") $ip
Check 'other docker names and commented-out lines are not touched' ($r -ceq ($base + "127.0.0.1 kubernetes.docker.internal`r`n# 10.0.0.5 host.docker.internal`r`n`r`n" + $block))

$r = Get-NewHosts ($base + "10.0.0.5 HOST.DOCKER.INTERNAL`r`n") $ip
Check 'the name is matched regardless of letter case' ($r -ceq ($base + "`r`n" + $block))

$once = Get-NewHosts ($base + "10.0.0.5 host.docker.internal`r`n") $ip
Check 'running it again changes nothing' ((Get-NewHosts $once $ip) -ceq $once)
Check 'changing the IP does not leave the old one' (-not ((Get-NewHosts $once '192.168.60.10').Contains($ip)))

$lf = "127.0.0.1 localhost`n10.0.0.5 host.docker.internal`n"
Check 'file with LF line endings: stays LF' (-not (Get-NewHosts $lf $ip).Contains("`r"))

# 1.0.0 wrote the block under a Spanish marker line.
$legacy = $base + "`r`n# docker-vm: VM de Docker en VMware`r`n10.0.0.5 host.docker.internal`r`n10.0.0.5 gateway.docker.internal`r`n"
Check 'block written by 1.0.0 (Spanish marker): replaced, without leaving the old marker' ((Get-NewHosts $legacy $ip) -ceq ($base + "`r`n" + $block))

Write-Host ''
if ($script:failures -gt 0) { Write-Host "$($script:failures) check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
