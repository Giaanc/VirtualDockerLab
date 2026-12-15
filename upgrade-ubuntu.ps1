<#
upgrade-ubuntu.ps1 (VirtualDockerLab) - Moves the VM to the next Ubuntu LTS release, with a VMware snapshot as a safety net.

  1. Checks that there is an LTS newer than the VM's and enough free space.
  2. Shuts the VM down and takes a snapshot.
  3. Starts it and upgrades Ubuntu without questions (do-release-upgrade). Puts the Docker repository back.
  4. Restarts and checks: Ubuntu version, Docker running and the same images, containers and volumes.
  5. If everything is fine, the VM stays upgraded and the snapshot is kept for a few days just in case.
     If something fails, it goes back to the snapshot: the VM is left exactly as it was.

Takes between 15 and 45 minutes and downloads between 1 and 2 GB. Containers are stopped while it runs.
Each run moves up one LTS release (from 24.04 to 26.04, for example).

  powershell -ExecutionPolicy Bypass -File .\upgrade-ubuntu.ps1                  asks before starting
  powershell -ExecutionPolicy Bypass -File .\upgrade-ubuntu.ps1 -CheckOnly       only says whether there is a newer LTS
  powershell -ExecutionPolicy Bypass -File .\upgrade-ubuntu.ps1 -DeleteSnapshot  deletes the snapshot of a previous upgrade
                                                                                 (if the VM is running, asks before shutting it down)
  -Yes   does not ask        -Vmx, -Ip   a VM other than the installed one

Does not need administrator rights. Compatible with Windows PowerShell 5.1. ASCII only.
#>
param([switch]$Yes, [switch]$CheckOnly, [switch]$DeleteSnapshot, [string]$Vmx, [string]$Ip, [int]$WaitMinutes = 90)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\common.ps1')
# An unexpected error is reported in one line, without the PowerShell dump.
trap { Write-Host ''; Write-Host "upgrade-ubuntu: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }

$prefix = 'docker-vm before upgrade'
# Prefix of the snapshots taken by 1.0.0: they are still found (previous-upgrade check, -DeleteSnapshot); new ones use $prefix.
$legacyPrefix = 'docker-vm antes de migrar'
$cfg = Get-SavedConfig
if (-not $Vmx) { if ($cfg) { $Vmx = $cfg.vmx } }
if (-not $Ip)  { if ($cfg) { $Ip = $cfg.ip } }
if (-not $Vmx -or -not (Test-Path -LiteralPath $Vmx)) { throw (T 'Cannot tell which VM to upgrade: install first (install.ps1) or pass -Vmx and -Ip.') }
if (-not $Ip) { $Ip = Get-VmxIp $Vmx }
if (-not (Test-Ip "$Ip")) { throw (T 'The IP of the VM is unknown: pass -Ip.') }
$vmware = Get-VMware
$vmrun = $vmware.Vmrun

function Invoke-Vmrun([string[]]$Arguments) { return (Invoke-Native $vmrun (@('-T', 'ws') + $Arguments)) }
function Test-Running { return (Test-VmRunning $vmrun $Vmx) }
function Get-Snapshots { return @(Invoke-NativeOutput $vmrun @('-T', 'ws', 'listSnapshots', $Vmx) | Where-Object { $_ -like "$prefix*" -or $_ -like "$legacyPrefix*" }) }
$sshOptions = @('-F', 'none', '-i', $script:SshKey, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8',
                '-o', 'StrictHostKeyChecking=accept-new', '-o', 'UserKnownHostsFile=~/.ssh/known_hosts_docker-vm', '-o', 'LogLevel=ERROR',
                '-o', 'ServerAliveInterval=5', '-o', 'ServerAliveCountMax=3')   # a silent connection must not hang the script
function Invoke-InVm([string]$Command) {
    # Runs a (sh) command inside the VM. Returns its output, line by line; the exit code is left in $LASTEXITCODE.
    # It goes base64-encoded: Windows PowerShell 5.1 loses the double quotes of the arguments it passes to ssh.
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Command.Replace("`r`n", "`n")))
    return (Invoke-NativeOutput 'ssh' ($sshOptions + @("$($script:VmUser)@$Ip", "echo $b64 | base64 -d | sh")))
}
function Wait-Ssh([int]$Seconds) {
    $r = [System.Diagnostics.Stopwatch]::StartNew()
    while ($r.Elapsed.TotalSeconds -lt $Seconds) {
        [void](Invoke-InVm 'true'); if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Seconds 3
    }
    return $false
}
function Stop-Vm([string]$Mode) {
    [void](Invoke-Vmrun @('stop', $Vmx, $Mode))
    $r = [System.Diagnostics.Stopwatch]::StartNew()
    while ($r.Elapsed.TotalSeconds -lt 240 -and (Test-Running)) { Start-Sleep -Seconds 2 }
    if (Test-Running) { [void](Invoke-Vmrun @('stop', $Vmx, 'hard')); Start-Sleep -Seconds 3 }
}
function Start-Vm {
    if ((Invoke-Vmrun @('start', $Vmx, 'nogui')) -ne 0 -and -not (Test-Running)) { throw (T 'VMware could not start the VM.') }
    if (-not (Wait-Ssh 180)) { throw (T 'The VM did not answer over SSH after starting it.') }
}
function Wait-Docker([int]$Seconds) {
    # After a boot (and even more after a release upgrade) Docker can take a while to be ready.
    $r = [System.Diagnostics.Stopwatch]::StartNew()
    while ($r.Elapsed.TotalSeconds -lt $Seconds) {
        if ("$(Invoke-InVm 'systemctl is-active docker' | Select-Object -First 1)".Trim() -eq 'active') { return $true }
        Start-Sleep -Seconds 4
    }
    return $false
}
function Get-VmState {
    # Ubuntu version and how much there is in Docker: what has to stay the same after the upgrade.
    $t = "$(Invoke-InVm 'echo "$(lsb_release -rs) $(docker images -q 2>/dev/null | sort -u | wc -l) $(docker ps -aq 2>/dev/null | wc -l) $(docker volume ls -q 2>/dev/null | wc -l) $(systemctl is-active docker)"')".Trim() -split '\s+'
    if ($t.Count -lt 5) { throw (T 'Could not query the state of the VM.') }
    return [pscustomobject]@{ Ubuntu = $t[0]; Images = [int]$t[1]; Containers = [int]$t[2]; Volumes = [int]$t[3]; Docker = $t[4] }
}

# ---------------------------------------------------------------- delete a previous snapshot
if ($DeleteSnapshot) {
    $found = Get-Snapshots
    if ($found.Count -eq 0) { Write-Note (T 'There are no upgrade snapshots.'); exit 0 }
    if (Test-Running) {
        # Shutting the VM down cuts off whatever its containers are doing: that is asked first, unless -Yes was given.
        if (-not $Yes) {
            Write-Note (T 'The VM is running: to delete the snapshot it has to be shut down, and that stops its containers.')
            $r = $null
            try { $r = Read-Host ('   ' + (T 'Shut it down and delete the snapshot? (y/N)')) } catch { }
            # Nobody to ask: in a -NonInteractive session Read-Host fails, and with a redirected input that has run out
            # it returns nothing (and "nothing" would pass the -notmatch below as if it were a "yes"). A running VM is
            # not shut down without an answer, and the caller has to see that nothing was deleted: it ends as an error.
            if ($null -eq $r) {
                throw (T 'The VM is running and this session cannot ask whether to shut it down. Nothing has been deleted. Run it again with -Yes, or with the VM shut down.')
            }
            # The "yes" letter of the user's language, and "y" in any language.
            $yesLetter = [regex]::Escape((T 'y'))
            if ($r -notmatch "^(y|$yesLetter)") { Write-Note (T 'Nothing has been deleted: the VM is still running.'); exit 0 }
        }
        Write-Note (T 'Shutting the VM down to delete the snapshot.')
        Stop-Vm 'soft'
    }
    $failed = $false
    foreach ($s in $found) {
        if ((Invoke-Vmrun @('deleteSnapshot', $Vmx, $s)) -eq 0) { Write-Done (T 'Snapshot deleted: {0}' $s) } else { Write-Warn (T 'Could not delete: {0}' $s); $failed = $true }
    }
    # A snapshot that is still there is not a success for whoever looks at the exit code.
    if ($failed) { exit 1 }
    exit 0
}

# ---------------------------------------------------------------- 1. check
Write-Step (T 'Check')
$wasRunning = Test-Running
if (-not $wasRunning) { Write-Note (T 'Starting the VM to query it.'); Start-Vm }
elseif (-not (Wait-Ssh 30)) { throw (T 'The VM is running but does not answer over SSH.') }
$before = Get-VmState
$target = Get-UbuntuLts ''
Write-Done (T 'The VM has Ubuntu {0}. The most recent LTS is {1}.' $before.Ubuntu $target.Version)
if ([version]$before.Ubuntu -ge [version]$target.Version) {
    Write-Done (T 'There is nothing to upgrade.')
    if (-not $wasRunning) { Stop-Vm 'soft' }
    exit 0
}
$offer = "$(Invoke-InVm 'do-release-upgrade -c 2>&1 | tail -3')"
if ($offer -notmatch 'New release') {
    Write-Warn (T 'Ubuntu does not offer the upgrade from {0} yet: {1}' $before.Ubuntu $offer)
    if (-not $wasRunning) { Stop-Vm 'soft' }
    exit 0
}
if ($CheckOnly) { Write-Note (T 'To upgrade, run this script without -CheckOnly.'); if (-not $wasRunning) { Stop-Vm 'soft' }; exit 0 }

function Exit-WithoutStarting([string]$Message, [bool]$LeaveRunning = $false) {
    # Nothing has been changed: it explains why it does not start and the VM is left as it was.
    Write-Host ''
    Write-Host (T 'Not upgrading: {0}' $Message) -ForegroundColor Red
    if (-not $wasRunning -and -not $LeaveRunning) { Stop-Vm 'soft' }
    exit 1
}
$inProgress = "$(Invoke-InVm 'systemctl is-active docker-vm-upgrade-prepare docker-vm-upgrade-upgrade 2>/dev/null | grep -c "^activ"' | Select-Object -Last 1)".Trim()
if ($inProgress -match '^[1-9]') {
    Exit-WithoutStarting (T 'an upgrade is already running inside the VM. Wait for it to finish, or go back to the snapshot from VMware (VM > Snapshot > Revert to Snapshot).') $true
}
$leftovers = @(Get-Snapshots)
if ($leftovers.Count -gt 0) {
    Exit-WithoutStarting (T 'there is a snapshot of a previous upgrade: "{0}". If that upgrade finished well, delete it first with upgrade-ubuntu.ps1 -DeleteSnapshot. If it was left half done, go back to it from VMware (VM > Snapshot > Revert to Snapshot) and delete it afterwards.' $leftovers[0])
}

$freeVm = [int]("$(Invoke-InVm 'df --output=avail -BG / | tail -1')" -replace '[^0-9]', '')
$drive = (Split-Path -Qualifier $Vmx)
$freeHost = [math]::Floor((Get-PSDrive -Name $drive.TrimEnd(':')).Free / 1GB)
Write-Note (T 'Free space: {0} GB inside the VM, {1} GB on {2}' $freeVm $freeHost $drive)
if ($freeVm -lt 8) { Exit-WithoutStarting (T 'at least 8 GB must be free inside the VM.') }
if ($freeHost -lt 15) { Exit-WithoutStarting (T 'at least 15 GB must be free on {0} for the snapshot.' $drive) }
Write-Note (T 'Docker now: {0} images, {1} containers, {2} volumes.' $before.Images $before.Containers $before.Volumes)
if (-not $Yes) {
    Write-Host ''
    Write-Host ('   ' + (T 'The VM is about to be moved from Ubuntu {0} to the next LTS. It takes between 15 and 45 minutes, downloads 1-2 GB and' $before.Ubuntu))
    Write-Host ('   ' + (T 'stops the containers while it runs. A snapshot is taken first so that it can go back.'))
    $r = ''
    try { $r = Read-Host ('   ' + (T 'Start? (y/N)')) } catch { }
    # The "yes" letter of the user's language, and "y" in any language.
    $yesLetter = [regex]::Escape((T 'y'))
    # As a string: with a redirected input that has run out Read-Host returns nothing, and "nothing" is not a "no" for
    # -notmatch (the upgrade would start without anybody having answered).
    if ("$r" -notmatch "^(y|$yesLetter)") { Write-Note (T 'Not upgrading.'); if (-not $wasRunning) { Stop-Vm 'soft' }; exit 0 }
}

# ---------------------------------------------------------------- 2. snapshot
Write-Step (T 'Snapshot')
# Marker for docker-vm.ps1: while this lasts, no docker command may start this VM or open its panel.
$upgradingMarker = $null
if ($cfg -and $cfg.vmx -and (Get-NormalPath $cfg.vmx) -eq (Get-NormalPath $Vmx)) {
    $upgradingMarker = Join-Path $script:DataFolder 'upgrading.txt'
    # It holds the id of this process: if the script dies without cleaning up (its window is closed), the marker stops counting.
    Write-Utf8Text $upgradingMarker "$PID`r`n" $false
}
Stop-Vm 'soft'
# The panel closes by itself when it sees the VM shut down. During the upgrade the VM runs without it: this window is the notice.
$snapshot = "$prefix ($(Get-Date -Format 'yyyy-MM-dd HH.mm'))"
if ((Invoke-Vmrun @('snapshot', $Vmx, $snapshot)) -ne 0) {
    if ($upgradingMarker) { Remove-Item -LiteralPath $upgradingMarker -Force -ErrorAction SilentlyContinue }
    throw (T 'VMware could not take the snapshot. Nothing has been changed.')
}
Write-Done $snapshot

function Undo-Upgrade([string]$Reason) {
    # Goes back to the snapshot: the VM is left exactly as it was before starting.
    Write-Host ''
    Write-Host (T 'The upgrade did not finish: {0}' $Reason) -ForegroundColor Red
    try {
        $logFile = Join-Path $script:DataFolder 'upgrade-failed.log'
        $output = Invoke-InVm 'sudo tail -200 /var/log/docker-vm-upgrade.log 2>/dev/null'
        if ($output) {
            if (-not (Test-Path -LiteralPath $script:DataFolder)) { New-Item -ItemType Directory -Path $script:DataFolder | Out-Null }
            Write-Utf8Text $logFile (($output -join "`r`n") + "`r`n") $false
            Write-Note (T 'Log saved to {0}' $logFile)
        }
    } catch { }
    Write-Step (T 'Go back to the snapshot')
    if (Test-Running) { [void](Invoke-Vmrun @('stop', $Vmx, 'hard')); Start-Sleep -Seconds 3 }
    if ((Invoke-Vmrun @('revertToSnapshot', $Vmx, $snapshot)) -ne 0) {
        Write-Warn (T 'VMware could not go back to the snapshot. Do it by hand in VMware: VM > Snapshot > Revert to "{0}".' $snapshot)
        return
    }
    [void](Invoke-Vmrun @('deleteSnapshot', $Vmx, $snapshot))
    Write-Done (T 'The VM is back as it was (Ubuntu {0}), shut down.' $before.Ubuntu)
}

$success = $false
$reason = (T 'it was interrupted (Ctrl+C or window closed)')
try {
    # ------------------------------------------------------------ 3. upgrade
    Start-Vm
    $guestScript = @'
#!/bin/sh
# Left by upgrade-ubuntu.ps1. Usage: docker-vm-upgrade prepare | upgrade
#   prepare   installs every pending update of the current release
#   upgrade   moves to the next LTS without questions and puts the Docker repository back
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
OPTS="-o DPkg::Lock::Timeout=900 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold"
PHASE="$1"
mkdir -p /var/lib/docker-vm
rm -f "/var/lib/docker-vm/upgrade.$PHASE"
{
  echo "=== $(date -Is) start of $PHASE"
  # The periodic updater, under its current name and under the one a VM created by 1.0.0 has.
  systemctl stop docker-vm-update.timer docker-vm-update.service 2>/dev/null
  systemctl stop docker-vm-actualizar.timer docker-vm-actualizar.service 2>/dev/null
  dpkg --configure -a
  case "$PHASE" in
    prepare)
      apt-get $OPTS update && apt-get $OPTS -y dist-upgrade
      RC=$?
      ;;
    upgrade)
      do-release-upgrade -f DistUpgradeViewNonInteractive
      RC=$?
      if [ $RC -eq 0 ]; then
        # In case a periodic update left the Docker packages on hold (markers under both names, as above).
        apt-mark unhold docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null 2>&1
        rm -f /var/lib/docker-vm/docker-held /var/lib/docker-vm/docker-pending /var/lib/docker-vm/docker-retenido /var/lib/docker-vm/docker-pendiente
        # The upgrade disables third-party repositories: the Docker one is put back for the new release.
        echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" > /etc/apt/sources.list.d/docker.list
        rm -f /etc/apt/sources.list.d/docker.list.distUpgrade /etc/apt/sources.list.d/docker.list.save
        apt-get $OPTS update && apt-get $OPTS -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
        RC=$?
      fi
      ;;
    *) RC=64 ;;
  esac
  echo "=== $(date -Is) end of $PHASE (exit code $RC)"
  echo $RC > "/var/lib/docker-vm/upgrade.$PHASE"
} >> /var/log/docker-vm-upgrade.log 2>&1
'@
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($guestScript.Replace("`r`n", "`n")))
    [void](Invoke-InVm "echo $b64 | base64 -d | sudo tee /usr/local/sbin/docker-vm-upgrade >/dev/null && sudo chmod 755 /usr/local/sbin/docker-vm-upgrade")
    if ($LASTEXITCODE -ne 0) { throw (T 'Could not prepare the upgrade inside the VM.') }

    function Invoke-Phase([string]$Phase, [int]$Minutes) {
        # Launches a phase inside the VM as a systemd unit (it does not depend on the SSH connection, which can drop
        # during the process) and waits for it to leave its exit code.
        [void](Invoke-InVm "sudo rm -f /var/lib/docker-vm/upgrade.$Phase; sudo systemctl reset-failed docker-vm-upgrade-$Phase 2>/dev/null; sudo systemd-run --unit=docker-vm-upgrade-$Phase --collect --quiet /usr/local/sbin/docker-vm-upgrade $Phase")
        if ($LASTEXITCODE -ne 0) { throw (T 'Could not launch the ''{0}'' phase inside the VM.' $Phase) }
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $last = ''
        while ($clock.Elapsed.TotalMinutes -lt $Minutes) {
            Start-Sleep -Seconds 15
            if (-not (Test-Running)) { throw (T 'The VM shut down during the ''{0}'' phase.' $Phase) }
            # During the upgrade SSH may not answer at times: that is not a failure.
            $lines = @(Invoke-InVm "cat /var/lib/docker-vm/upgrade.$Phase 2>/dev/null || echo pending; tail -1 /var/log/docker-vm-upgrade.log 2>/dev/null | cut -c1-100" | ForEach-Object { "$_".Trim() })
            if ($lines.Count -gt 0 -and $lines[0] -match '^\d+$') {
                if ([int]$lines[0] -ne 0) { throw (T 'The ''{0}'' phase ended with an error (exit code {1}).' $Phase $lines[0]) }
                return $clock.Elapsed.TotalMinutes
            }
            if ($lines.Count -gt 1 -and $lines[1] -and $lines[1] -ne $last) { Write-Note ("{0,3:N0} min  {1}" -f $clock.Elapsed.TotalMinutes, $lines[1]); $last = $lines[1] }
        }
        throw (T 'The ''{0}'' phase did not finish in {1} minutes.' $Phase $Minutes)
    }

    Write-Step (T 'Install the pending updates of the current release')
    $m = Invoke-Phase 'prepare' 30
    Write-Done (T 'Done in {0:N0} min. Restarting the VM: Ubuntu does not move to a new release with a restart pending.' $m)
    Stop-Vm 'soft'
    Start-Vm
    # What has to still be there at the end is counted now, after a restart: temporary containers (--rm) and their
    # volumes disappear on restart, and must not count as lost.
    [void](Wait-Docker 120)
    $before = Get-VmState

    Write-Step (T 'Move to the next LTS (details inside the VM: /var/log/docker-vm-upgrade.log)')
    $m = Invoke-Phase 'upgrade' $WaitMinutes
    Write-Done (T 'Ubuntu upgraded in {0:N0} minutes.' $m)

    # ------------------------------------------------------------ 4. restart and check
    Write-Step (T 'Restart and check')
    Stop-Vm 'soft'
    Start-Vm
    if (-not (Wait-Docker 180)) { throw (T 'Docker did not start after the upgrade.') }
    $after = Get-VmState
    Write-Note (T 'Ubuntu {0}; Docker {1}; {2} images, {3} containers, {4} volumes.' $after.Ubuntu $after.Docker $after.Images $after.Containers $after.Volumes)
    if ([version]$after.Ubuntu -le [version]$before.Ubuntu) { throw (T 'The VM is still on Ubuntu {0}.' $after.Ubuntu) }
    if ($after.Docker -ne 'active') { throw (T 'Docker is not running after the upgrade.') }
    if ($after.Images -lt $before.Images -or $after.Containers -lt $before.Containers -or $after.Volumes -lt $before.Volumes) {
        throw (T 'Images, containers or volumes are missing compared with before the upgrade.')
    }
    $test = "$(Invoke-InVm 'docker run --rm hello-world 2>&1 | grep -c "Hello from Docker"' | Select-Object -Last 1)".Trim()
    if ($test -ne '1') { Write-Warn (T 'Could not run the hello-world test container (it has to be downloaded from Docker Hub). Docker is running, though.') }
    # The announce service of a VM created by 1.0.0 has its Spanish name (docker-vm-anunciar.service): either name counts.
    $services = "$(Invoke-InVm 'systemctl is-active dnsmasq; S=$(systemctl is-enabled docker-vm-announce.service 2>/dev/null); if [ "$S" != enabled ] && systemctl cat docker-vm-anunciar.service >/dev/null 2>&1; then S=$(systemctl is-enabled docker-vm-anunciar.service 2>/dev/null); fi; [ -n "$S" ] && echo "$S"')" -replace '\s+', ' '
    Write-Note (T 'dnsmasq and announce service: {0}' $services)
    $success = $true
} catch {
    $reason = $_.Exception.Message
} finally {
    # This is also run on Ctrl+C: the VM must not be left half upgraded.
    if ($upgradingMarker) { Remove-Item -LiteralPath $upgradingMarker -Force -ErrorAction SilentlyContinue }
    # The exit is in here because on Ctrl+C PowerShell runs this block and nothing after it: with the exit after the
    # block, an interrupted upgrade ended with exit code 0, as if it had gone well.
    if (-not $success) { Undo-Upgrade $reason; exit 1 }
}

Stop-Vm 'soft'
Write-Host ''
Write-Host (T 'Upgrade finished: the VM now has Ubuntu {0}.' $after.Ubuntu) -ForegroundColor Green
Write-Note (T 'The snapshot "{0}" is kept in case a problem shows up in the next few days.' $snapshot)
Write-Note (T 'When you have checked that everything works, delete it (it takes disk space):  upgrade-ubuntu.ps1 -DeleteSnapshot')
exit 0
