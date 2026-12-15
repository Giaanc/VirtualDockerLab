<#
uninstall.ps1 (VirtualDockerLab) - Removes from Windows what install.ps1 put there. Does not need administrator rights.
  - Scheduled task, console appearance, block in ~/.ssh/config, Docker context,
    shortcuts and the %LOCALAPPDATA%\docker-vm folder.
  - Asks whether to delete the VM too (by default it keeps it). To avoid the question:
      -DeleteVm      deletes the VM without asking (and with it its SSH key, which is no longer good for anything).
                     Only a VM this installer created: one without the file it leaves in them (a VM made some
                     other way and connected with -ExistingVmx, say) still has to be confirmed by typing
      -KeepVm        keeps the VM without asking
      -DeleteKey     while keeping the VM, deletes its SSH key (the VM becomes unreachable; asks for confirmation)
The Windows hosts file, if it was changed with hosts-docker.ps1, has to be cleaned by hand (needs administrator rights).
Compatible with Windows PowerShell 5.1. ASCII only.
#>
param([switch]$DeleteVm, [switch]$KeepVm, [switch]$DeleteKey)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\common.ps1')

$cfg = Get-SavedConfig

if ($DeleteVm -and $KeepVm) { throw (T 'Pass -DeleteVm or -KeepVm, not both.') }

# 1. Decide what to do with the VM, without touching it yet.
$hasVm = [bool]($cfg -and $cfg.vmrun -and $cfg.vmx -and (Test-Path -LiteralPath $cfg.vmrun))
$delete = $false
if ($hasVm) {
    $vmxExists = Test-Path -LiteralPath $cfg.vmx
    # -DeleteVm skips the question only for a VM that has the file create-vm.ps1 leaves when it finishes. config.json
    # can point at any .vmx (-ExistingVmx takes whatever path it is given), so without that file the VM may be
    # somebody else's: deleting it takes the typed confirmation, with or without -DeleteVm. In a session that cannot
    # ask, the VM is kept. A .vmx that cannot be seen (its disk is not connected, say) is never deleted: nothing can be
    # checked about it, and it could come back into view while the rest of the uninstall runs.
    $marked = $vmxExists -and (Test-VmMarker $cfg.vmx)
    $delete = [bool]$DeleteVm -and $marked
    if (-not $delete -and -not $KeepVm -and $vmxExists) {
        Write-Host ''
        Write-Host ('   ' + (T 'The VM is in: {0}' (Split-Path -Parent $cfg.vmx)))
        if (-not $marked) {
            Write-Warn (T 'This VM does not have the file {0} that the installer leaves in the VMs it creates: it may have been created some other way.' $script:VmMarker)
            if ($DeleteVm) { Write-Note (T '-DeleteVm does not delete a VM without that file by itself: it has to be confirmed here.') }
        }
        Write-Host ('   ' + (T 'Deleting it removes its images, containers and volumes for good.'))
        $answer = ''
        try { $answer = Read-Host ('   ' + (T 'Delete the VM too? Type {0} to delete it, or press Enter to keep it' (T 'DELETE'))) } catch { }
        $delete = ($answer -ceq (T 'DELETE'))
    }
}
if ($DeleteKey -and -not $delete) {
    Write-Warn (T 'The VM is kept, but without its SSH key it will no longer be possible to log into it: it is the only one it accepts.')
    $answer = ''
    try { $answer = Read-Host ('   ' + (T 'Type {0} to delete the key anyway' (T 'YES'))) } catch { }
    if ($answer -cne (T 'YES')) { $DeleteKey = $false; Write-Note (T 'The key is kept.') }
}

# 2. Disconnect Windows first: while the alias and the context exist, any program that calls docker would start
#    the VM again in the middle of the uninstall.
Write-Step (T 'Panel')
[void](Stop-PanelOnly)
# The task under its current name and under the one 1.0.0 gave it.
foreach ($taskName in $script:TaskName, $script:LegacyTaskName) {
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($task) { $task | Unregister-ScheduledTask -Confirm:$false; Write-Done (T 'Scheduled task removed.') }
}
if (Test-Path -LiteralPath $script:ConsoleKey) { Remove-Item -LiteralPath $script:ConsoleKey -Recurse -Force; Write-Done (T 'Console appearance removed.') }

Write-Step (T 'SSH')
$sshFile = Join-Path $env:USERPROFILE '.ssh\config'
if (Test-Path -LiteralPath $sshFile) {
    if (Update-SshConfig -Path $sshFile) { Write-Done (T 'docker-vm block removed from ~/.ssh/config (previous copy in config.docker-vm.bak).') }
}

Write-Step (T 'Docker')
if (Get-Command docker -ErrorAction SilentlyContinue) {
    $contexts = @(& docker context ls --format '{{.Name}}')
    if ($contexts -contains 'docker-vm') {
        [void](Invoke-Native 'docker' @('context', 'use', 'default'))
        [void](Invoke-Native 'docker' @('context', 'rm', '-f', 'docker-vm'))
        Write-Done (T 'Context "docker-vm" removed; "default" is now the active one.')
    }
}

# 3. Now the VM.
Write-Step (T 'VM')
$vmDeleted = $false
if ($hasVm) {
    if (Test-VmRunning $cfg.vmrun $cfg.vmx) {
        Write-Note (T 'It is running: shutting it down cleanly.')
        [void](Invoke-Native $cfg.vmrun @('-T', 'ws', 'stop', $cfg.vmx, 'soft'))
    }
    if ($delete) {
        if ((Invoke-Native $cfg.vmrun @('-T', 'ws', 'deleteVM', $cfg.vmx)) -eq 0) { Write-Done (T 'VM deleted.'); $vmDeleted = $true }
        else {
            Write-Warn (T 'VMware could not delete it; delete its folder by hand: {0}' (Split-Path -Parent $cfg.vmx))
            # The VM is still there. -DeleteKey was not confirmed above (the key was going to go with the VM), so the
            # key stays: without it the VM that could not be deleted would also be unreachable.
            $DeleteKey = $false
        }
    }
    elseif (-not $vmxExists) { Write-Note (T '{0} does not exist' $cfg.vmx) }
    else { Write-Note (T 'Kept: {0}' $cfg.vmx) }
} else { Write-Note (T 'There is no configuration; no VM is touched.') }

if ($DeleteKey -or $vmDeleted) {
    foreach ($f in $script:SshKey, "$($script:SshKey).pub", (Join-Path $env:USERPROFILE '.ssh\known_hosts_docker-vm')) {
        if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
    }
    Write-Done (T 'SSH key deleted.')
} else { Write-Note (T 'The key is kept: {0}' $script:SshKey) }

Write-Step (T 'Shortcuts and data')
# A profile whose Desktop folder does not exist gets an empty path here: then there are no shortcuts to remove, and
# joining a name to it would be an error that stops the uninstall before the data folder is cleaned.
$desktop = [Environment]::GetFolderPath('Desktop')
if ($desktop) {
    # Current names, then the ones 1.0.0 used.
    foreach ($n in 'Start', 'Stop', 'Status', 'Encender', 'Apagar', 'Estado') {
        $lnk = Join-Path $desktop "Docker VM - $n.lnk"
        if (Test-Path -LiteralPath $lnk) { Remove-Item -LiteralPath $lnk -Force }
    }
}
# From the data folder only what is known to belong to docker-vm is deleted, never the whole folder blindly.
# Each file under its current name and under the one 1.0.0 used.
if (Test-Path -LiteralPath $script:DataFolder) {
    foreach ($f in 'config.json', 'config.json.new', 'panel.log', 'window.txt', 'panel-ventana.txt', 'panel-launched.txt', 'ventana-lanzada.txt',
                   'stopping.txt', 'apagando.txt', 'session-ending.txt', 'fin-de-sesion.txt', 'update-check.json', 'actualizacion.json',
                   'upgrade-failed.log', 'migracion-fallida.log', 'upgrading.txt', 'migrando.txt') {
        $path = Join-Path $script:DataFolder $f
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
    foreach ($iconFolderName in 'icons', 'iconos') {
        $icons = Join-Path $script:DataFolder $iconFolderName
        if (Test-Path -LiteralPath $icons) {
            Get-ChildItem -LiteralPath $icons -File -Filter 'docker-vm-*.ico' | Remove-Item -Force
            if (-not (Get-ChildItem -LiteralPath $icons -Force)) { Remove-Item -LiteralPath $icons -Force }
        }
    }
    $remaining = @(Get-ChildItem -LiteralPath $script:DataFolder -Force)
    if ($remaining.Count -eq 0) { Remove-Item -LiteralPath $script:DataFolder -Force; Write-Done (T '{0} deleted.' $script:DataFolder) }
    else { Write-Warn (T '{0} still holds files that do not belong to docker-vm and are left alone: {1}' $script:DataFolder (($remaining | ForEach-Object { $_.Name }) -join ', ')) }
}

Write-Host ''
Write-Host (T 'Uninstalled.') -ForegroundColor Green
Write-Note (T 'If you used hosts-docker.ps1, remove the host.docker.internal lines from the hosts file by hand (as administrator).')
