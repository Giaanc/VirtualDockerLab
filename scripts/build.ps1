<#
build.ps1 - Compiles the launcher (bin\start-minimized.exe) and publishes the panel (panel\app\).
  - The launcher is compiled with the .NET Framework csc.exe, which comes with Windows.
  - The panel needs the .NET 10 SDK:  winget install Microsoft.DotNet.SDK.10
Compatible with Windows PowerShell 5.1. ASCII only.
#>
param([switch]$ClosePanel)   # closes the panel without stopping the VM (used by update.ps1)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$root = Split-Path -Parent $PSScriptRoot

Write-Step (T 'Compile the launcher')
$bin = Join-Path $root 'bin'
if (-not (Test-Path -LiteralPath $bin)) { New-Item -ItemType Directory -Path $bin | Out-Null }
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { throw (T 'The .NET Framework compiler was not found ({0}).' $csc) }
$launcherExe = Join-Path $bin 'start-minimized.exe'
# The launcher stays alive about 3 seconds after it opens the panel, and Windows does not let a running program be
# overwritten: an update started right after the panel had opened failed at this point. So it is compiled next
# to its final place and copied over once the running launcher is gone, waiting for it up to 10 seconds.
$newExe = Join-Path $bin 'start-minimized.new.exe'
& $csc /nologo /target:winexe /optimize+ "/out:$newExe" (Join-Path $root 'launcher\start-minimized.cs')
if ($LASTEXITCODE -ne 0) { throw (T 'Could not compile the launcher.') }
$placed = $false
for ($i = 0; $i -lt 40 -and -not $placed; $i++) {
    try { [System.IO.File]::Copy($newExe, $launcherExe, $true); $placed = $true } catch { Start-Sleep -Milliseconds 250 }
}
Remove-Item -LiteralPath $newExe -Force -ErrorAction SilentlyContinue
if (-not $placed) { throw (T 'Could not replace the launcher: it is in use ({0}).' $launcherExe) }
Write-Done $launcherExe

Write-Step (T 'Publish the panel')
if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) { throw (T 'The .NET 10 SDK is missing (winget install Microsoft.DotNet.SDK.10).') }
$app = Join-Path $root 'panel\app'
$done = $false
for ($attempt = 1; $attempt -le 3 -and -not $done; $attempt++) {
    if (Get-Process -Name 'panel-docker-vm' -ErrorAction SilentlyContinue) {
        if (-not $ClosePanel) { throw (T 'The panel is open and locks its files: close it (that stops the VM) and run this again.') }
        # Any docker command can reopen it between one attempt and the next: it is closed right before publishing.
        [void](Stop-PanelOnly)
    }
    & dotnet publish (Join-Path $root 'panel\panel.csproj') -c Release -o $app -v q -nologo
    $done = ($LASTEXITCODE -eq 0)
    if (-not $done -and -not $ClosePanel) { break }
}
if (-not $done) { throw (T 'Could not publish the panel.') }
Write-Done (Join-Path $app 'panel-docker-vm.exe')
