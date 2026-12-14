# Deja host.docker.internal y gateway.docker.internal apuntando a la VM en el archivo hosts de Windows,
# para que los puertos publicados por los contenedores se alcancen igual desde Windows y desde otro contenedor.
# Requiere administrador. Deja una copia del archivo anterior en hosts.docker-vm.bak.
# Uso (PowerShell como administrador, desde la carpeta del repositorio):
#   .\scripts\hosts-docker.ps1                 toma la IP de la VM de la configuracion guardada
#   .\scripts\hosts-docker.ps1 -Ip <ip>        usa esa IP
param([string]$Ip)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'comun.ps1')
if (-not $Ip) {
    $cfg = Get-ConfigGuardada
    if (-not $cfg -or -not $cfg.ip) { throw "Falta $($script:ArchivoCfg). Ejecuta instalar.ps1 o indica -Ip." }
    $Ip = $cfg.ip
}
if (-not (Test-Ip $Ip)) { throw "IP no valida: $Ip" }
$h = "$env:SystemRoot\System32\drivers\etc\hosts"
# Latin-1: cada byte es un caracter, asi el resto del archivo queda byte a byte como estaba.
$enc = [Text.Encoding]::GetEncoding(28591)
$text = $enc.GetString([IO.File]::ReadAllBytes($h))
$new = Get-HostsNuevo $text $Ip
if ($new -ceq $text) { Write-Output "Sin cambios (ya apuntaba a $Ip)." }
else {
    Copy-Item -LiteralPath $h -Destination "$h.docker-vm.bak" -Force
    [IO.File]::WriteAllBytes($h, $enc.GetBytes($new))
    Write-Output "hosts actualizado: host.docker.internal y gateway.docker.internal -> $Ip (copia previa en hosts.docker-vm.bak)"
}
ipconfig /flushdns | Out-Null
