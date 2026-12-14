<#
all.ps1 - Runs every test in this folder. None of them touches the user's real files or starts the VM.
  powershell -ExecutionPolicy Bypass -File .\tests\all.ps1
Exits with code 1 if any of them fails.
#>
$failed = $false
foreach ($p in Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.tests.ps1' | Sort-Object Name) {
    Write-Host "== $($p.Name)" -ForegroundColor Cyan
    $global:LASTEXITCODE = 0
    # A test file that stops with an error counts as failed, and the remaining files still run.
    try { & $p.FullName } catch { Write-Host "  ERROR  $($_.Exception.Message)" -ForegroundColor Red; $global:LASTEXITCODE = 1 }
    if ($LASTEXITCODE -ne 0) { $failed = $true }
}
if ($failed) { exit 1 }
exit 0
