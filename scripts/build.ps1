<#
build.ps1 - Compiles the two small programs of launcher\ (bin\start-minimized.exe, which opens the panel, and
bin\check-running.exe, which SSH runs before every docker command) and publishes the panel (panel\app\).
  - Those two are compiled with the .NET Framework csc.exe, which comes with Windows.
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
# Either program may be running right now, and Windows does not let a running program be overwritten: the launcher stays
# alive about 3 seconds after it opens the panel (an update started right after that failed at this point), and
# check-running.exe runs for a moment with every docker command. So each one is compiled next to its final place and
# copied over once it is free, waiting for it up to 10 seconds.
foreach ($program in @(@('start-minimized', 'winexe'), @('check-running', 'exe'))) {
    $finalExe = Join-Path $bin "$($program[0]).exe"
    $newExe = Join-Path $bin "$($program[0]).new.exe"
    & $csc /nologo "/target:$($program[1])" /optimize+ "/out:$newExe" (Join-Path $root "launcher\$($program[0]).cs")
    if ($LASTEXITCODE -ne 0) { throw (T 'Could not compile the launcher.') }
    $placed = $false
    for ($i = 0; $i -lt 40 -and -not $placed; $i++) {
        try { [System.IO.File]::Copy($newExe, $finalExe, $true); $placed = $true } catch { Start-Sleep -Milliseconds 250 }
    }
    Remove-Item -LiteralPath $newExe -Force -ErrorAction SilentlyContinue
    if (-not $placed) { throw (T 'Could not replace the launcher: it is in use ({0}).' $finalExe) }
    Write-Done $finalExe
}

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
