# Points host.docker.internal and gateway.docker.internal at the VM in the Windows hosts file,
# so that the ports published by containers are reached the same way from Windows and from another container.
# Requires administrator. Leaves a copy of the previous file in hosts.docker-vm.bak.
# Usage (PowerShell as administrator, from the repository folder):
#   .\scripts\hosts-docker.ps1                 takes the VM's IP from the saved configuration
#   .\scripts\hosts-docker.ps1 -Ip <ip>        uses that IP
param([string]$Ip)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
if (-not $Ip) {
    $cfg = Get-SavedConfig
    if (-not $cfg -or -not $cfg.ip) { throw (T '{0} is missing. Run install.ps1 or pass -Ip.' $script:ConfigFile) }
    $Ip = $cfg.ip
}
if (-not (Test-Ip $Ip)) { throw (T 'Invalid IP: {0}' $Ip) }
$h = "$env:SystemRoot\System32\drivers\etc\hosts"
# Latin-1: each byte is one character, so the rest of the file stays byte for byte as it was.
$enc = [Text.Encoding]::GetEncoding(28591)
$text = $enc.GetString([IO.File]::ReadAllBytes($h))
$new = Get-NewHosts $text $Ip
if ($new -ceq $text) { Write-Output (T 'No changes (it already pointed to {0}).' $Ip) }
else {
    Copy-Item -LiteralPath $h -Destination "$h.docker-vm.bak" -Force
    [IO.File]::WriteAllBytes($h, $enc.GetBytes($new))
    Write-Output (T 'hosts updated: host.docker.internal and gateway.docker.internal -> {0} (previous copy in hosts.docker-vm.bak)' $Ip)
}
ipconfig /flushdns | Out-Null
