<#
docker-vm.ps1 - Starts, stops or shows the state of the Docker VM (VMware).
Usage:
  docker-vm.ps1 start    -> starts it without a window if it is off and waits for it to answer
  docker-vm.ps1 stop     -> orderly shutdown (like closing Docker Desktop)
  docker-vm.ps1 status   -> says whether it is running and which containers are running
~/.ssh/config also calls it (Match ... exec) to start the VM by itself when "docker" is used: through
bin\check-running.exe, which only gets here if the VM is not running and ready, or directly.
The action names of 1.0.0 (encender, apagar, estado) are still accepted as synonyms.
Compatible with Windows PowerShell 5.1. ASCII only.
#>
param(
    [ValidateSet('start', 'stop', 'status', 'encender', 'apagar', 'estado')]
    [string]$Action = 'status',
    [switch]$Pause
)

# Even if it is called by a script that aborts on the first error, a warning from ssh or vmrun must not stop it here.
$ErrorActionPreference = 'Continue'

# Installs made with 1.0.0 call "docker-vm.ps1 encender" from their ~/.ssh/config until they are reinstalled.
switch ($Action) { 'encender' { $Action = 'start' } 'apagar' { $Action = 'stop' } 'estado' { $Action = 'status' } }

# Translation table of T: $null until the first message is printed.
$script:Translations = $null

function T([string]$Text) {
    # Returns $Text in the user's language (the English text itself when there is no translation for it) and, if
    # more arguments are given, formatted with them (-f). Same contract as the T of the shared library the other
    # scripts load; this script does not load that library because it runs before every docker command and has to
    # stay cheap: the language file is read only when a message is actually going to be printed, never on the
    # normal path (VM already running). The first argument must be ONE single-quoted literal: the translation
    # tables are built by finding those literals in the code.
    # Never throws: a missing or unreadable table means English, and a format error returns the text unformatted.
    if ($null -eq $script:Translations) {
        $table = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)
        try {
            $ErrorActionPreference = 'Stop'
            # Language: $env:VDL_LANG, else "language" in config.json, else English (the default).
            $code = $env:VDL_LANG
            if (-not $code -and $cfg -and $cfg.language) { $code = $cfg.language }
            if (-not $code) { $code = 'en' }
            # lang\<code>.json in the repository root, the parent of this script's folder.
            $file = [System.IO.Path]::Combine((Split-Path -Parent $PSScriptRoot), 'lang', "$code".Trim().ToLowerInvariant() + '.json')
            if ([System.IO.File]::Exists($file)) {
                $json = [System.IO.File]::ReadAllText($file, [System.Text.Encoding]::UTF8)
                # Not ConvertFrom-Json into an object: in Windows PowerShell 5.1 it fails on two keys that differ
                # only in letter case. Both parsers below give a case-sensitive dictionary.
                if ($PSVersionTable.PSVersion.Major -ge 6) {
                    $parsed = $json | ConvertFrom-Json -AsHashtable
                } else {
                    Add-Type -AssemblyName System.Web.Extensions
                    $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
                    $serializer.MaxJsonLength = [int]::MaxValue
                    $parsed = $serializer.DeserializeObject($json)
                }
                foreach ($key in $parsed.Keys) {
                    if ($parsed[$key] -is [string]) { $table[$key] = $parsed[$key] }
                }
            }
        } catch { $table.Clear() }
        $script:Translations = $table
    }
    $result = $Text
    if ($script:Translations.ContainsKey($Text)) { $result = $script:Translations[$Text] }
    if ($args.Count -gt 0) {
        try { $result = $result -f $args } catch { }
    }
    return $result
}

# What is specific to each computer is read from %LOCALAPPDATA%\docker-vm\config.json (written by install.ps1).
# vmrun, vmx and ip have the same key names as in 1.0.0, so a config.json written by 1.0.0 is read the same way.
$dataFolder = Join-Path $env:LOCALAPPDATA 'docker-vm'
$configFile = Join-Path $dataFolder 'config.json'
if (-not (Test-Path -LiteralPath $configFile)) {
    [Console]::Error.WriteLine('docker-vm: ' + (T '{0} is missing. Run install.ps1.' $configFile))
    exit 1
}
$cfg = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
$vmrun = $cfg.vmrun
$vmx   = $cfg.vmx
$ip    = $cfg.ip
if (-not $vmrun -or -not $vmx -or -not $ip) {
    [Console]::Error.WriteLine('docker-vm: ' + (T 'vmrun, vmx or ip is missing in {0}.' $configFile))
    exit 1
}

function Test-Ssh {
    # True if the VM already accepts connections (port 22). This is the quick check.
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $a = $c.BeginConnect($ip, 22, $null, $null)
        $ok = $a.AsyncWaitHandle.WaitOne(300) -and $c.Connected
        $c.Close()
        return $ok
    } catch { return $false }
}

function Get-NormalPath([string]$Path) {
    # For comparing paths: lower case and with non-ASCII runs reduced to "?", because vmrun writes the path in an
    # encoding that is not necessarily the one of this console.
    return ("$Path".Trim().TrimEnd('\').ToLowerInvariant() -replace '[^\x00-\x7F]+', '?')
}

function Test-Running {
    $l = & $vmrun -T ws list 2>$null
    $wanted = Get-NormalPath $vmx
    return [bool]($l | Where-Object { (Get-NormalPath $_) -eq $wanted })
}

function Test-Stopping {
    # The panel (or "stop") leaves this marker when it requests the shutdown. It is valid for 150 s; after that it is ignored.
    $marker = Join-Path $dataFolder 'stopping.txt'
    if (-not (Test-Path -LiteralPath $marker)) { return $false }
    $t = 0L
    [void][long]::TryParse(((Get-Content -LiteralPath $marker -Raw) -replace '\s', ''), [ref]$t)
    return (([DateTime]::UtcNow.Ticks - $t) -lt [TimeSpan]::FromSeconds(150).Ticks)
}

function Exit-Script([int]$Code) {
    if ($Pause) { Start-Sleep -Seconds 4 }
    exit $Code
}

function Open-Panel {
    # Opens the VM's panel (panel-docker-vm.exe) if it is not open. It is launched through the scheduled task
    # "docker-vm - panel" so that it lives in the user's session and does not depend on the process that
    # started the VM (docker, ssh, an IDE). The window is recognized by its mutex.
    try {
        $m = $null
        if ([System.Threading.Mutex]::TryOpenExisting('Local\docker-vm-monitor', [ref]$m)) { $m.Dispose(); return }
    } catch { }
    # docker sometimes opens two connections almost at the same time and both go through here: opening it is
    # requested at most once every 5 s (the panel takes less than 1 s to start and create its mutex). No more: after
    # closing the panel and using docker again right away, the VM starts again and its panel has to show up.
    $marker = Join-Path $dataFolder 'panel-launched.txt'
    $lock = New-Object System.Threading.Mutex($false, 'Local\docker-vm-abrir-ventana')
    $acquired = $false
    try {
        try { $acquired = $lock.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $acquired = $true }
        $now = [DateTime]::UtcNow.Ticks
        $last = 0L
        if (Test-Path $marker) { [void][long]::TryParse(((Get-Content $marker -Raw) -replace '\s', ''), [ref]$last) }
        if (($now - $last) -lt [TimeSpan]::FromSeconds(5).Ticks) { return }
        Set-Content -Path $marker -Value $now
        & schtasks.exe /run /tn 'docker-vm - panel' 2>&1 | Out-Null
    } finally {
        if ($acquired) { try { $lock.ReleaseMutex() } catch { } }
        $lock.Dispose()
    }
}

switch ($Action) {
    'start' {
        # Fast path: the VM is already running (VMware leaves a .lck lock in its folder) and answers.
        # launcher\check-running.cs repeats these conditions to avoid starting PowerShell: change both together.
        # With the VM off nothing is probed before starting it.
        $lockFiles = Join-Path (Split-Path -Parent $vmx) '*.lck'
        # Windows is ending the session (the panel notes it): no program that keeps calling docker should
        # start the VM again in the middle of the sign-out.
        # The VM is being moved to another Ubuntu release (upgrade-ubuntu.ps1): starting it or opening its panel now
        # would spoil the snapshot or the upgrade.
        $upgradingMarker = Join-Path $dataFolder 'upgrading.txt'
        if (Test-Path -LiteralPath $upgradingMarker) {
            # The marker holds the id of the process doing the upgrade: it only counts while that process is alive.
            $upgraderId = 0
            [void][int]::TryParse(("$(Get-Content -LiteralPath $upgradingMarker -Raw)" -replace '\s', ''), [ref]$upgraderId)
            $upgrader = $null
            if ($upgraderId -gt 0) { $upgrader = Get-Process -Id $upgraderId -ErrorAction SilentlyContinue }
            $recent = ((Get-Date) - (Get-Item -LiteralPath $upgradingMarker).LastWriteTime).TotalHours -lt 6
            if ($upgrader -and $upgrader.ProcessName -match '^(powershell|pwsh)$' -and $recent) {
                [Console]::Error.WriteLine('docker-vm: ' + (T 'Ubuntu is being upgraded (upgrade-ubuntu.ps1). Docker comes back when it finishes.'))
                Exit-Script 1
            }
            Remove-Item -LiteralPath $upgradingMarker -Force -ErrorAction SilentlyContinue
        }
        $sessionEnding = Join-Path $dataFolder 'session-ending.txt'
        if (Test-Path -LiteralPath $sessionEnding) {
            $t = 0L
            [void][long]::TryParse(((Get-Content -LiteralPath $sessionEnding -Raw) -replace '\s', ''), [ref]$t)
            $age = [DateTime]::UtcNow.Ticks - $t
            if ($age -ge 0 -and $age -lt [TimeSpan]::FromSeconds(120).Ticks) {
                [Console]::Error.WriteLine('docker-vm: ' + (T 'Windows is ending the session; the VM is not started.'))
                Exit-Script 1
            }
            Remove-Item -LiteralPath $sessionEnding -Force -ErrorAction SilentlyContinue
        }
        if (Test-Stopping) {
            # The shutdown was just requested: while it finishes, the VM still answers but is going away. It waits
            # until VMware considers it off (normally 1 or 2 s; up to 2 min if it was updating its system)
            # and then starts it again as usual.
            $wait = [System.Diagnostics.Stopwatch]::StartNew()
            $warned = $false
            while ($wait.Elapsed.TotalSeconds -lt 135 -and (Test-Running)) {
                if (-not $warned -and $wait.Elapsed.TotalSeconds -gt 8) { [Console]::Error.WriteLine('docker-vm: ' + (T 'waiting for it to finish shutting down...')); $warned = $true }
                Start-Sleep -Milliseconds 400
            }
            Remove-Item -LiteralPath (Join-Path $dataFolder 'stopping.txt') -Force -ErrorAction SilentlyContinue
        } elseif ((Test-Path $lockFiles) -and (Test-Ssh)) { Open-Panel; Exit-Script 0 }
        # Without this, every docker command would wait a minute and a half for a VM that cannot start.
        if (-not (Test-Path -LiteralPath $vmrun)) { [Console]::Error.WriteLine('docker-vm: ' + (T 'vmrun.exe was not found ({0}). Check {1}.' $vmrun $configFile)); Exit-Script 1 }
        if (-not (Test-Path -LiteralPath $vmx))   { [Console]::Error.WriteLine('docker-vm: ' + (T 'the VM does not exist ({0}). Check {1}.' $vmx $configFile)); Exit-Script 1 }
        # Note: if Windows fails to resolve the VM's address (ARP) while it boots, it does not retry on its own
        # until ~60 s later, and neither SendARP nor more attempts bring it forward (measured: boots of 57 to 71 s).
        # The VM itself solves it: its docker-vm-announce.service asks for the Windows address as soon as it has a
        # network, and that way Windows learns the VM's at once (measured: 13.8 s).
        $launched = $false
        $attempts = 0
        $nextCheck = 0
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        while ($clock.Elapsed.TotalSeconds -lt 90) {
            # Every 2 s it checks whether VMware has it running. If not (it was off, or was finishing shutting down
            # when it was requested), it is started; only once per call.
            if (-not $launched -and $clock.Elapsed.TotalSeconds -ge $nextCheck) {
                $nextCheck = $clock.Elapsed.TotalSeconds + 2
                if (-not (Test-Running)) {
                    [Console]::Error.WriteLine('docker-vm: ' + (T 'it was off, starting it (about 15 s)...'))
                    $output = & $vmrun -T ws start $vmx nogui 2>&1
                    $attempts++
                    # Another simultaneous call may have started it: it is only a failure if it is still not running.
                    # An isolated failure may be that it was still finishing shutting down: it is retried a few times.
                    if ($LASTEXITCODE -ne 0 -and -not (Test-Running)) {
                        if ($attempts -ge 5) { [Console]::Error.WriteLine('docker-vm: ' + (T 'VMware could not start it. {0}' "$output")); Exit-Script 1 }
                    } else { $launched = $true }
                }
            }
            if (Test-Ssh) {
                if ($launched) { Start-Sleep -Milliseconds 1500 }
                Open-Panel
                Exit-Script 0
            }
            Start-Sleep -Milliseconds 500
        }
        # Running but without network: at least the panel should be visible, so it can be shut down.
        if (Test-Running) { Open-Panel }
        [Console]::Error.WriteLine('docker-vm: ' + (T 'it did not answer in 90 s. Check VMware.'))
        Exit-Script 1
    }
    'stop' {
        # If VMware does not list it but its lock is still there, it is tried anyway: the path may not have been recognized.
        if (-not (Test-Running) -and -not (Test-Path (Join-Path (Split-Path -Parent $vmx) '*.lck'))) { Write-Host (T 'docker-vm was already off.'); Exit-Script 0 }
        Write-Host (T 'Shutting docker-vm down cleanly...')
        Set-Content -LiteralPath (Join-Path $dataFolder 'stopping.txt') -Value ([DateTime]::UtcNow.Ticks)
        & $vmrun -T ws stop $vmx soft 2>&1 | Out-Null
        for ($i = 0; $i -lt 90; $i++) {
            if (-not (Test-Running)) { Write-Host (T 'docker-vm is off.'); Exit-Script 0 }
            Start-Sleep -Milliseconds 500
        }
        Write-Host (T 'It did not shut down in 45 s. It is still running.') -ForegroundColor Yellow
        Exit-Script 1
    }
    'status' {
        if (Test-Running) {
            Open-Panel
            Write-Host (T 'docker-vm: RUNNING (IP {0})' $ip) -ForegroundColor Green
            if (Test-Ssh) {
                $n = & ssh -o BatchMode=yes -o ConnectTimeout=5 docker-vm "docker ps --format '{{.Names}}' | wc -l; uptime -p" 2>$null
                if ($n) { Write-Host ('  ' + (T 'running containers: {0} | {1}' $n[0] $n[1])) }
            } else { Write-Host ('  ' + (T 'still starting (SSH does not answer).')) }
        } else {
            Write-Host (T 'docker-vm: off (IP {0} when it is running)' $ip) -ForegroundColor Yellow
        }
        Exit-Script 0
    }
}
