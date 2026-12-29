<#
check-running.tests.ps1 - Tests of launcher\check-running.cs, the check SSH runs before every docker command.
Compiles it into a temporary folder next to a fake docker-vm.ps1 and gives it a data folder of its own: it touches neither
the real configuration nor the VM nor the panel. No dependencies.
  powershell -ExecutionPolicy Bypass -File .\tests\check-running.tests.ps1     (Windows PowerShell 5.1)
  pwsh -File .\tests\check-running.tests.ps1                                   (PowerShell 7)
Exits with code 1 if any check fails.
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$script:failures = 0
function Check([string]$Name, [bool]$Condition) {
    if ($Condition) { Write-Host "  ok     $Name" -ForegroundColor Green }
    else { Write-Host "  FAIL   $Name" -ForegroundColor Red; $script:failures++ }
}

# A folder with a space, an accented letter and an apostrophe: any user name has to work.
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('docker vm ' + [char]0xE9 + "'s tests-" + [Guid]::NewGuid().ToString('N'))
$data = Join-Path $tmp 'local\docker-vm'
$vmFolder = Join-Path $tmp 'vm'
foreach ($d in 'bin', 'scripts', 'local\docker-vm', 'vm', 'elsewhere') { New-Item -ItemType Directory -Path (Join-Path $tmp $d) | Out-Null }
$exe = Join-Path $tmp 'bin\check-running.exe'
$ran = Join-Path $tmp 'script-ran.txt'
# The fake script notes what it was called with, writes to both outputs and ends with a code of its own.
[System.IO.File]::WriteAllText((Join-Path $tmp 'scripts\docker-vm.ps1'), @'
param([string]$Action)
Set-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'script-ran.txt') -Value $Action
[Console]::Error.WriteLine('docker-vm: message of the script')
exit 7
'@)

$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
& $csc /nologo /target:exe /optimize+ /warnaserror+ "/out:$exe" (Join-Path $root 'launcher\check-running.cs')
Check 'it compiles without warnings with the csc.exe of Windows' ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $exe))

$mutexName = 'Local\docker-vm-tests-' + [Guid]::NewGuid().ToString('N')
# Any 127.x.x.x address is this computer: a listener there plays the VM's SSH server. A random one, so that two runs at
# the same time do not get in each other's way.
$ip = '127.{0}.{1}.{2}' -f (Get-Random -Minimum 1 -Maximum 255), (Get-Random -Minimum 1 -Maximum 255), (Get-Random -Minimum 2 -Maximum 255)
$vmx = Join-Path $vmFolder 'docker-vm.vmx'

function Set-Config([string]$Text) {
    # Written by the installer with BOM; by the panel without it.
    [System.IO.File]::WriteAllText((Join-Path $data 'config.json'), $Text, (New-Object System.Text.UTF8Encoding($true)))
}
function Invoke-Checker([string]$WorkingFolder = $tmp) {
    # Returns the exit code, whether the script ran, and the error output.
    Remove-Item -LiteralPath $ran -Force -ErrorAction SilentlyContinue
    $psi = New-Object System.Diagnostics.ProcessStartInfo($exe, "/panel-mutex:$mutexName")
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardError = $true; $psi.WorkingDirectory = $WorkingFolder
    $psi.EnvironmentVariables['LOCALAPPDATA'] = Join-Path $tmp 'local'
    $p = [System.Diagnostics.Process]::Start($psi)
    $errorText = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return New-Object PSObject -Property @{ Code = $p.ExitCode; Script = (Test-Path -LiteralPath $ran); Error = $errorText }
}
function Test-Fast { $r = Invoke-Checker; return ($r.Code -eq 0 -and -not $r.Script -and $r.Error -eq '') }
function Test-Delegates { $r = Invoke-Checker; return ($r.Code -eq 7 -and $r.Script) }

$goodConfig = (New-Object PSObject -Property @{ vmrun = 'C:\none\vmrun.exe'; vmx = $vmx; ip = $ip; language = 'es' }) | ConvertTo-Json
$lock = Join-Path $vmFolder 'docker-vm.vmx.lck'
$stopping = Join-Path $data 'stopping.txt'
$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Parse($ip), 22)
$mutex = $null
try {
    Set-Config $goodConfig
    New-Item -ItemType Directory -Path $lock | Out-Null
    $listener.Start()
    $mutex = New-Object System.Threading.Mutex($false, $mutexName)

    Write-Host 'The VM is running'
    Check 'running, answering and with its panel open: code 0 without calling the script' (Test-Fast)
    Set-Config (($goodConfig -replace '\s*\r?\n\s*', '').Replace("'", '\u0027'))
    Check 'the same with config.json in one line and with \u escapes' (Test-Fast)
    Set-Config $goodConfig

    Write-Host 'Everything else goes to docker-vm.ps1'
    Remove-Item -LiteralPath $lock -Recurse -Force
    $r = Invoke-Checker
    Check 'VM off (no .lck): runs the script with the action start and returns its exit code' ($r.Code -eq 7 -and $r.Script -and (Get-Content -LiteralPath $ran) -eq 'start')
    Check '  and what the script writes to the error output arrives, with nothing else' ($r.Error.Trim() -ceq 'docker-vm: message of the script')
    New-Item -ItemType Directory -Path $lock | Out-Null

    $mutex.Dispose(); $mutex = $null
    Check 'the panel is not open' (Test-Delegates)
    $mutex = New-Object System.Threading.Mutex($false, $mutexName)

    $listener.Stop()
    Check 'the VM does not answer' (Test-Delegates)
    $listener.Start()

    foreach ($marker in 'upgrading.txt', 'session-ending.txt') {
        $path = Join-Path $data $marker
        Set-Content -LiteralPath $path -Value 1
        Check "there is a marker ${marker}" (Test-Delegates)
        Remove-Item -LiteralPath $path
    }

    Set-Content -LiteralPath $stopping -Value ([DateTime]::UtcNow.Ticks)
    Check 'a shutdown was just requested' (Test-Delegates)
    Set-Content -LiteralPath $stopping -Value ([DateTime]::UtcNow.AddSeconds(-140).Ticks)
    Check 'a shutdown was requested 140 s ago' (Test-Delegates)
    Set-Content -LiteralPath $stopping -Value ([DateTime]::UtcNow.AddSeconds(-160).Ticks)
    Check 'a shutdown requested 160 s ago no longer counts' (Test-Fast)
    Remove-Item -LiteralPath $stopping

    foreach ($bad in @(@('empty', ''), @('cut in half', $goodConfig.Substring(0, [int]($goodConfig.Length / 2))), @('without ip', '{ "vmx": "C:\\x\\y.vmx" }'), @('with an ip that is not one', '{ "vmx": "C:\\x\\y.vmx", "ip": "none" }'))) {
        Set-Config $bad[1]
        Check "config.json $($bad[0])" (Test-Delegates)
    }
    Remove-Item -LiteralPath (Join-Path $data 'config.json')
    Check 'no config.json' (Test-Delegates)
    Set-Config $goodConfig

    Write-Host 'Security'
    # Someone else's repository with a program called powershell.exe in the folder docker is called from.
    $elsewhere = Join-Path $tmp 'elsewhere'
    Copy-Item -LiteralPath (Join-Path $env:WINDIR 'System32\whoami.exe') -Destination (Join-Path $elsewhere 'powershell.exe')
    Remove-Item -LiteralPath $lock -Recurse -Force
    $r = Invoke-Checker $elsewhere
    Check 'a powershell.exe in the current folder is not the one that runs' ($r.Code -eq 7 -and $r.Script)
} finally {
    $listener.Stop()
    if ($mutex) { $mutex.Dispose() }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($script:failures -gt 0) { Write-Host "$($script:failures) check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
