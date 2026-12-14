<#
todas.ps1 - Ejecuta todas las pruebas de esta carpeta. Ninguna toca archivos reales del usuario ni enciende la VM.
  powershell -ExecutionPolicy Bypass -File .\pruebas\todas.ps1
Sale con codigo 1 si alguna falla.
#>
$fallo = $false
foreach ($p in Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.pruebas.ps1' | Sort-Object Name) {
    Write-Host "== $($p.Name)" -ForegroundColor Cyan
    $global:LASTEXITCODE = 0
    & $p.FullName
    if ($LASTEXITCODE -ne 0) { $fallo = $true }
}
if ($fallo) { exit 1 }
