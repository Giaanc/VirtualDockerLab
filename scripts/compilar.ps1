<#
compilar.ps1 - Compila el lanzador (bin\iniciar-minimizado.exe) y publica el panel (panel\app\).
  - El lanzador se compila con el csc.exe de .NET Framework, que viene con Windows.
  - El panel necesita el SDK de .NET 10:  winget install Microsoft.DotNet.SDK.10
Compatible con Windows PowerShell 5.1. Solo ASCII.
#>
param([switch]$CerrarPanel)   # cierra el panel sin apagar la VM (lo usa actualizar.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'comun.ps1')
$raiz = Split-Path -Parent $PSScriptRoot

Write-Paso 'Compilar el lanzador'
$bin = Join-Path $raiz 'bin'
if (-not (Test-Path -LiteralPath $bin)) { New-Item -ItemType Directory -Path $bin | Out-Null }
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { throw "No se encuentra el compilador de .NET Framework ($csc)." }
$salida = Join-Path $bin 'iniciar-minimizado.exe'
& $csc /nologo /target:winexe /optimize+ "/out:$salida" (Join-Path $raiz 'lanzador\iniciar-minimizado.cs')
if ($LASTEXITCODE -ne 0) { throw 'No se pudo compilar el lanzador.' }
Write-Hecho $salida

Write-Paso 'Publicar el panel'
if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) { throw 'Falta el SDK de .NET 10 (winget install Microsoft.DotNet.SDK.10).' }
$app = Join-Path $raiz 'panel\app'
$hecho = $false
for ($intento = 1; $intento -le 3 -and -not $hecho; $intento++) {
    if (Get-Process -Name 'panel-docker-vm' -ErrorAction SilentlyContinue) {
        if (-not $CerrarPanel) { throw 'El panel esta abierto y bloquea sus archivos: cierralo (eso apaga la VM) y vuelve a ejecutar.' }
        # Cualquier comando docker puede reabrirlo entre un intento y otro: se cierra justo antes de publicar.
        [void](Stop-PanelSinApagar)
    }
    & dotnet publish (Join-Path $raiz 'panel\panel.csproj') -c Release -o $app -v q -nologo
    $hecho = ($LASTEXITCODE -eq 0)
    if (-not $hecho -and -not $CerrarPanel) { break }
}
if (-not $hecho) { throw 'No se pudo publicar el panel.' }
Write-Hecho (Join-Path $app 'panel-docker-vm.exe')
