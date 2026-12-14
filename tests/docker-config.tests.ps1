<#
docker-config.tests.ps1 - Tests of the function that adjusts ~/.docker/config.json (Update-DockerConfig, in scripts\common.ps1).
Works only on temporary files. No dependencies. Exits with code 1 if any check fails.
  powershell -ExecutionPolicy Bypass -File .\tests\docker-config.tests.ps1
#>
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\common.ps1')
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('docker-vm-tests-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$script:failures = 0; $script:n = 0
function New-Sample([string]$Text) {
    $script:n++
    $path = Join-Path $tmp ("config-$($script:n).json")
    if ($null -ne $Text) { [System.IO.File]::WriteAllText($path, $Text, (New-Object System.Text.UTF8Encoding($false))) }
    return $path
}
function Read-Json([string]$Path) { return ([System.IO.File]::ReadAllText($Path) | ConvertFrom-Json) }
function Check([string]$Name, [bool]$Condition) {
    if ($Condition) { Write-Host "  ok     $Name" -ForegroundColor Green }
    else { Write-Host "  FAIL   $Name" -ForegroundColor Red; $script:failures++ }
}
$dirs = 'C:\packages\Buildx', 'C:\packages\Compose'

$f = New-Sample $null
$changed = Update-DockerConfig -Path $f -PluginFolders $dirs -UseWincred $true
$j = Read-Json $f
Check 'no file: creates it with both folders and wincred' ($changed -and @($j.cliPluginsExtraDirs).Count -eq 2 -and $j.credsStore -eq 'wincred')

$f = New-Sample '{ "auths": { "ghcr.io": {} }, "currentContext": "other", "credsStore": "pass", "experimental": "enabled" }'
[void](Update-DockerConfig -Path $f -PluginFolders $dirs -UseWincred $true)
$j = Read-Json $f
Check 'keeps what was there (auths, context, other keys)' ($j.currentContext -eq 'other' -and $j.experimental -eq 'enabled' -and $null -ne $j.auths.'ghcr.io')
Check 'does not overwrite an existing credsStore' ($j.credsStore -eq 'pass')

Check 'leaves a backup' (Test-Path -LiteralPath "$f.docker-vm.bak")

$before = [System.IO.File]::ReadAllText($f)
$changed = Update-DockerConfig -Path $f -PluginFolders $dirs -UseWincred $true
Check 'running it again changes nothing' ((-not $changed) -and [System.IO.File]::ReadAllText($f) -eq $before)

$f = New-Sample '{ "cliPluginsExtraDirs": [ "C:\\mine" ] }'
[void](Update-DockerConfig -Path $f -PluginFolders $dirs -UseWincred $false)
$j = Read-Json $f
Check 'merges with the folders already there, keeping the order' (@($j.cliPluginsExtraDirs).Count -eq 3 -and @($j.cliPluginsExtraDirs)[0] -eq 'C:\mine')
Check 'without wincred installed it does not add credsStore' (-not $j.PSObject.Properties['credsStore'])

$f = New-Sample '{ "cliPluginsExtraDirs": [ "c:\\PACKAGES\\buildx" ] }'
[void](Update-DockerConfig -Path $f -PluginFolders $dirs -UseWincred $false)
Check 'does not duplicate a folder that differs only in letter case' (@((Read-Json $f).cliPluginsExtraDirs).Count -eq 2)

$f = New-Sample ''
[void](Update-DockerConfig -Path $f -PluginFolders $dirs -UseWincred $false)
Check 'empty file: ends up as valid JSON' (@((Read-Json $f).cliPluginsExtraDirs).Count -eq 2)

$f = New-Sample '{ "auths": {} }'
[void](Update-DockerConfig -Path $f -PluginFolders @('C:\just one') -UseWincred $false)
Check 'a single folder is still a list in the JSON' ([System.IO.File]::ReadAllText($f) -match '"cliPluginsExtraDirs":\s*\[')

if (-not (Get-Command docker-credential-desktop -ErrorAction SilentlyContinue)) {
    $f = New-Sample '{ "credsStore": "desktop" }'
    [void](Update-DockerConfig -Path $f -PluginFolders $dirs -UseWincred $true)
    Check 'credsStore "desktop" without Docker Desktop installed: becomes wincred' ((Read-Json $f).credsStore -eq 'wincred')
    $f = New-Sample '{ "credsStore": "desktop" }'
    [void](Update-DockerConfig -Path $f -PluginFolders $dirs -UseWincred $false)
    Check '  but not if wincred is not available' ((Read-Json $f).credsStore -eq 'desktop')
}

$f = Join-Path $tmp 'not-created\config.json'
$changed = Update-DockerConfig -Path $f -PluginFolders $dirs -UseWincred $false
Check 'file and folder that do not exist: creates both' ($changed -and @((Read-Json $f).cliPluginsExtraDirs).Count -eq 2)

$f = Join-Path $tmp 'latin1.json'
$latin1Bytes = [byte[]]([System.Text.Encoding]::ASCII.GetBytes('{ "note": "Se') + [byte]0xF1 + [System.Text.Encoding]::ASCII.GetBytes('or" }'))
[System.IO.File]::WriteAllBytes($f, $latin1Bytes)
$threw = $false
try { [void](Update-DockerConfig -Path $f -PluginFolders $dirs -UseWincred $false) } catch { $threw = $true }
Check 'file that is not UTF-8: error and the file is left as it was' ($threw -and [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($f)) -eq [Convert]::ToBase64String($latin1Bytes) -and -not (Test-Path -LiteralPath "$f.docker-vm.bak"))

Remove-Item -LiteralPath $tmp -Recurse -Force
Write-Host ''
if ($script:failures -gt 0) { Write-Host "$($script:failures) check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
