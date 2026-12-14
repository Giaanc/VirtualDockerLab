<#
hosts.pruebas.ps1 - Pruebas de la funcion que calcula el nuevo archivo hosts (Get-HostsNuevo, en scripts\comun.ps1).
Solo trabaja con textos en memoria: no lee ni escribe el archivo hosts. Sale con codigo 1 si alguna falla.
  powershell -ExecutionPolicy Bypass -File .\pruebas\hosts.pruebas.ps1
#>
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\comun.ps1')
$script:fallos = 0
function Comprobar([string]$Nombre, [bool]$Condicion) {
    if ($Condicion) { Write-Host "  bien   $Nombre" -ForegroundColor Green }
    else { Write-Host "  FALLA  $Nombre" -ForegroundColor Red; $script:fallos++ }
}
$ip = '192.168.50.10'
$bloque = "# docker-vm: VM de Docker en VMware`r`n$ip host.docker.internal`r`n$ip gateway.docker.internal`r`n"
$base = "# Copyright`r`n127.0.0.1 localhost`r`n::1 localhost`r`n"

Comprobar 'archivo vacio: queda solo el bloque' ((Get-HostsNuevo '' $ip) -ceq $bloque)
Comprobar 'sin entradas previas: las anade al final y conserva lo demas' ((Get-HostsNuevo $base $ip) -ceq ($base + "`r`n" + $bloque))

$r = Get-HostsNuevo ($base + "10.0.0.5 host.docker.internal`r`n10.0.0.5 gateway.docker.internal`r`n") $ip
Comprobar 'entradas viejas en lineas separadas: se sustituyen' ($r -ceq ($base + "`r`n" + $bloque))

$r = Get-HostsNuevo ($base + "10.0.0.5 host.docker.internal gateway.docker.internal`r`n") $ip
Comprobar 'los dos nombres en una misma linea: se sustituyen' ($r -ceq ($base + "`r`n" + $bloque))

$r = Get-HostsNuevo ($base + "10.0.0.5 host.docker.internal   # puesto a mano`r`n") $ip
Comprobar 'linea con comentario al final: se sustituye' ($r -ceq ($base + "`r`n" + $bloque))

$r = Get-HostsNuevo ($base + "10.0.0.5 host.docker.internal otro.local`r`n") $ip
Comprobar 'linea con mas nombres: solo se quita el nuestro' ($r -ceq ($base + "10.0.0.5 otro.local`r`n`r`n" + $bloque))

$r = Get-HostsNuevo ($base + "127.0.0.1 kubernetes.docker.internal`r`n# 10.0.0.5 host.docker.internal`r`n") $ip
Comprobar 'otros nombres de docker y lineas comentadas no se tocan' ($r -ceq ($base + "127.0.0.1 kubernetes.docker.internal`r`n# 10.0.0.5 host.docker.internal`r`n`r`n" + $bloque))

$r = Get-HostsNuevo ($base + "10.0.0.5 HOST.DOCKER.INTERNAL`r`n") $ip
Comprobar 'no distingue mayusculas en el nombre' ($r -ceq ($base + "`r`n" + $bloque))

$una = Get-HostsNuevo ($base + "10.0.0.5 host.docker.internal`r`n") $ip
Comprobar 'repetir no cambia nada' ((Get-HostsNuevo $una $ip) -ceq $una)
Comprobar 'cambiar de IP no deja la anterior' (-not ((Get-HostsNuevo $una '192.168.60.10').Contains($ip)))

$lf = "127.0.0.1 localhost`n10.0.0.5 host.docker.internal`n"
Comprobar 'archivo con saltos LF: sigue en LF' (-not (Get-HostsNuevo $lf $ip).Contains("`r"))

Write-Host ''
if ($script:fallos -gt 0) { Write-Host "$($script:fallos) prueba(s) fallaron." -ForegroundColor Red; exit 1 }
Write-Host 'Todas las pruebas pasaron.' -ForegroundColor Green
