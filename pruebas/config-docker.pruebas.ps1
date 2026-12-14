<#
config-docker.pruebas.ps1 - Pruebas de la funcion que ajusta ~/.docker/config.json (Update-ConfigDocker, en scripts\comun.ps1).
Trabaja solo con archivos temporales. Sin dependencias. Sale con codigo 1 si alguna falla.
  powershell -ExecutionPolicy Bypass -File .\pruebas\config-docker.pruebas.ps1
#>
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\comun.ps1')
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('docker-vm-pruebas-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$script:fallos = 0; $script:n = 0
function Nuevo([string]$Texto) {
    $script:n++
    $ruta = Join-Path $tmp ("config-$($script:n).json")
    if ($null -ne $Texto) { [System.IO.File]::WriteAllText($ruta, $Texto, (New-Object System.Text.UTF8Encoding($false))) }
    return $ruta
}
function Json([string]$Ruta) { return ([System.IO.File]::ReadAllText($Ruta) | ConvertFrom-Json) }
function Comprobar([string]$Nombre, [bool]$Condicion) {
    if ($Condicion) { Write-Host "  bien   $Nombre" -ForegroundColor Green }
    else { Write-Host "  FALLA  $Nombre" -ForegroundColor Red; $script:fallos++ }
}
$dirs = 'C:\paquetes\Buildx', 'C:\paquetes\Compose'

$f = Nuevo $null
$cambio = Update-ConfigDocker -Ruta $f -CarpetasPlugins $dirs -UsarWincred $true
$j = Json $f
Comprobar 'sin archivo: lo crea con las dos carpetas y wincred' ($cambio -and @($j.cliPluginsExtraDirs).Count -eq 2 -and $j.credsStore -eq 'wincred')

$f = Nuevo '{ "auths": { "ghcr.io": {} }, "currentContext": "otro", "credsStore": "pass", "experimental": "enabled" }'
[void](Update-ConfigDocker -Ruta $f -CarpetasPlugins $dirs -UsarWincred $true)
$j = Json $f
Comprobar 'conserva lo que habia (auths, contexto, otras claves)' ($j.currentContext -eq 'otro' -and $j.experimental -eq 'enabled' -and $null -ne $j.auths.'ghcr.io')
Comprobar 'no pisa un credsStore existente' ($j.credsStore -eq 'pass')

Comprobar 'deja copia previa' (Test-Path -LiteralPath "$f.docker-vm.bak")

$antes = [System.IO.File]::ReadAllText($f)
$cambio = Update-ConfigDocker -Ruta $f -CarpetasPlugins $dirs -UsarWincred $true
Comprobar 'repetir no cambia nada' ((-not $cambio) -and [System.IO.File]::ReadAllText($f) -eq $antes)

$f = Nuevo '{ "cliPluginsExtraDirs": [ "C:\\mio" ] }'
[void](Update-ConfigDocker -Ruta $f -CarpetasPlugins $dirs -UsarWincred $false)
$j = Json $f
Comprobar 'mezcla con las carpetas que ya habia, sin perder el orden' (@($j.cliPluginsExtraDirs).Count -eq 3 -and @($j.cliPluginsExtraDirs)[0] -eq 'C:\mio')
Comprobar 'sin wincred instalado no anade credsStore' (-not $j.PSObject.Properties['credsStore'])

$f = Nuevo '{ "cliPluginsExtraDirs": [ "c:\\PAQUETES\\buildx" ] }'
[void](Update-ConfigDocker -Ruta $f -CarpetasPlugins $dirs -UsarWincred $false)
Comprobar 'no duplica una carpeta que difiere solo en mayusculas' (@((Json $f).cliPluginsExtraDirs).Count -eq 2)

$f = Nuevo ''
[void](Update-ConfigDocker -Ruta $f -CarpetasPlugins $dirs -UsarWincred $false)
Comprobar 'archivo vacio: queda un JSON valido' (@((Json $f).cliPluginsExtraDirs).Count -eq 2)

$f = Nuevo '{ "auths": {} }'
[void](Update-ConfigDocker -Ruta $f -CarpetasPlugins @('C:\una sola') -UsarWincred $false)
Comprobar 'una sola carpeta sigue siendo una lista en el JSON' ([System.IO.File]::ReadAllText($f) -match '"cliPluginsExtraDirs":\s*\[')

if (-not (Get-Command docker-credential-desktop -ErrorAction SilentlyContinue)) {
    $f = Nuevo '{ "credsStore": "desktop" }'
    [void](Update-ConfigDocker -Ruta $f -CarpetasPlugins $dirs -UsarWincred $true)
    Comprobar 'credsStore "desktop" sin Docker Desktop instalado: pasa a wincred' ((Json $f).credsStore -eq 'wincred')
    $f = Nuevo '{ "credsStore": "desktop" }'
    [void](Update-ConfigDocker -Ruta $f -CarpetasPlugins $dirs -UsarWincred $false)
    Comprobar '  pero no si wincred no esta disponible' ((Json $f).credsStore -eq 'desktop')
}

Remove-Item -LiteralPath $tmp -Recurse -Force
Write-Host ''
if ($script:fallos -gt 0) { Write-Host "$($script:fallos) prueba(s) fallaron." -ForegroundColor Red; exit 1 }
Write-Host 'Todas las pruebas pasaron.' -ForegroundColor Green
