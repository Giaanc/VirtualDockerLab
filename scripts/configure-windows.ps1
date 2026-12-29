<#
configure-windows.ps1 - Connects Windows with the VM already created. Does not require administrator and can be repeated.
  1. Saves the configuration in %LOCALAPPDATA%\docker-vm\config.json
  2. SSH aliases (docker-vm and docker-vm-panel) and automatic start in ~/.ssh/config
  3. Docker context "docker-vm" (ssh://docker-vm), which is left active
  4. Scheduled task that opens the panel, and the look of its console
  5. Desktop shortcuts (optional)
scripts\build.ps1 must have been run first. Normally it is not called by hand: install.ps1 does it.
Compatible with Windows PowerShell 5.1. ASCII only.
#>
param(
    [Parameter(Mandatory = $true)][string]$Vmx,
    [string]$Ip,
    [switch]$NoActivateContext,
    [switch]$ActivateContext,
    [switch]$Shortcuts,
    [switch]$NoUpdateCheck,
    [string]$Language
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$root = Split-Path -Parent $PSScriptRoot

$vmware = Get-VMware
$net = Get-NatNetwork
if (-not $Ip) { $Ip = $net.DefaultVmIp }
if (-not (Test-Ip $Ip)) { throw (T 'Invalid IP: {0}' $Ip) }
if (-not (Test-Path -LiteralPath $Vmx)) { throw (T '{0} does not exist' $Vmx) }
$Vmx = (Resolve-Path -LiteralPath $Vmx).ProviderPath
$launcher = Join-Path $root 'bin\start-minimized.exe'
$checker = Join-Path $root 'bin\check-running.exe'
$panel = Join-Path $root 'panel\app\panel-docker-vm.exe'
$vmScript = Join-Path $root 'scripts\docker-vm.ps1'
if (-not (Test-Path -LiteralPath $launcher) -or -not (Test-Path -LiteralPath $checker) -or -not (Test-Path -LiteralPath $panel)) {
    throw (T 'The compiled files are missing. Run scripts\build.ps1 first.')
}

# ---------------------------------------------------------------- 1. configuration
Write-Step (T 'Configuration')
if (-not (Test-Path -LiteralPath $script:DataFolder)) { New-Item -ItemType Directory -Path $script:DataFolder | Out-Null }
$cfg = [ordered]@{
    vmrun       = $vmware.Vmrun
    vmx         = $Vmx
    ip          = $Ip
    hostIp      = $net.HostIp
    installDir  = $root
    # Where to read whether there is a new version (the VERSION file of the main branch), and whether to look at all.
    repository  = $script:Repository
    checkForUpdates = (-not $NoUpdateCheck)
    # Whether the Docker context "docker-vm" is left active when installing or updating.
    activateContext = (-not $NoActivateContext)
    # The version left installed (the code's may be ahead of it if an update stopped halfway).
    version = ''
}
$versionFile = Join-Path $root 'VERSION'
if (Test-Path -LiteralPath $versionFile) { $cfg.version = "$(Get-Content -LiteralPath $versionFile -TotalCount 1)".Trim() }
# Whatever the user decided before is kept when reinstalling.
$previous = Get-SavedConfig
if ($previous) {
    if (-not $PSBoundParameters.ContainsKey('NoUpdateCheck') -and $null -ne $previous.checkForUpdates) { $cfg.checkForUpdates = [bool]$previous.checkForUpdates }
    if ($previous.versionUrl) { $cfg.versionUrl = $previous.versionUrl }
    if ($previous.language) { $cfg.language = $previous.language }
    if (-not $NoActivateContext -and -not $ActivateContext -and $null -ne $previous.activateContext) { $cfg.activateContext = [bool]$previous.activateContext }
}
# The language of the panel and of the scripts: English unless one is chosen here or, later, in the panel (F2).
if ($Language) {
    $Language = $Language.Trim().ToLowerInvariant()
    $available = @(Get-AvailableLanguages)
    if ($available -notcontains $Language) { throw (T 'There is no translation for "{0}". Languages available: {1}' $Language ($available -join ', ')) }
    $cfg.language = $Language
}
# The configuration is written at the end, once everything else has gone well: that way "version" tells the truth.
$activate = [bool]$cfg.activateContext

# ---------------------------------------------------------------- 2. SSH
Write-Step (T 'SSH aliases and automatic start')
[void](Initialize-SshKey)
$sshFile = Join-Path $env:USERPROFILE '.ssh\config'
[void](Update-SshConfig -Path $sshFile -Block (Get-SshBlock $Ip $vmScript $checker))
Write-Done (T '{0} (aliases {1} and {2}; previous copy in config.docker-vm.bak)' $sshFile $script:SshAlias $script:PanelAlias)

# ---------------------------------------------------------------- 3. Docker
Write-Step (T 'Docker context')
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Warn (T 'The Docker client (docker.exe) was not found: the context is not created.')
    Write-Note ('  ' + (T 'Install it (scripts\install-docker-client.ps1) and run install.ps1 -ExistingVmx <path of the .vmx> again.'))
} else {
    $contexts = @(& docker context ls --format '{{.Name}}')
    if ($contexts -notcontains 'docker-vm') {
        & docker context create docker-vm --description 'Docker Engine in the VMware VM' --docker 'host=ssh://docker-vm' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw (T 'Could not create the Docker context.') }
    }
    if (-not $activate) {
        Write-Done (T 'Context "docker-vm" created. To use it:  docker context use docker-vm')
    } else {
        & docker context use docker-vm | Out-Null
        Write-Done (T 'Context "docker-vm" active: this user''s docker commands go to the VM.')
    }
}

# ---------------------------------------------------------------- 4. panel
Write-Step (T 'Panel (scheduled task and console look)')
# The panel is opened by a scheduled task so that it does not depend on the process that started the VM.
# /return-focus keeps the launcher alive for a few seconds: if it ended at once, the new console would keep the
# keyboard focus even though it starts minimized.
$conhost = Join-Path $env:WINDIR 'System32\conhost.exe'
$arguments = '/title:docker-vm /return-focus:3000 "{0}" "{1}"' -f $conhost, $panel
$action = New-ScheduledTaskAction -Execute $launcher -Argument $arguments
$user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
Register-ScheduledTask -TaskName $script:TaskName -Action $action -Principal $principal -Settings $settings `
    -Description 'Opens the Docker VM panel minimized. docker-vm.ps1 runs it when it starts the VM.' -Force | Out-Null
# Version 1.0.0 registered the same task under another name: remove it so that only one is left.
$legacyTask = Get-ScheduledTask -TaskName $script:LegacyTaskName -ErrorAction SilentlyContinue
if ($legacyTask) { $legacyTask | Unregister-ScheduledTask -Confirm:$false }
Write-Done (T 'Scheduled task "{0}"' $script:TaskName)

# The classic console takes its look from HKCU\Console\<initial title>. Consolas, because its box-drawing lines
# join up (with Cascadia they come out dotted in the classic console). Tokyo Night palette. Colors in 0x00BBGGRR.
if (-not (Test-Path -LiteralPath $script:ConsoleKey)) { New-Item -Path $script:ConsoleKey -Force | Out-Null }
$palette = 0x261b1a, 0xf7a27a, 0x6ace9e, 0xffcf7d, 0x8e76f7, 0xf79abb, 0x68afe0, 0xd6b1a9,
           0x684841, 0xf7a27a, 0x6ace9e, 0xffcf7d, 0x8e76f7, 0xf79abb, 0x68afe0, 0xf5cac0
for ($i = 0; $i -lt 16; $i++) {
    Set-ItemProperty -LiteralPath $script:ConsoleKey -Name ('ColorTable{0:00}' -f $i) -Value $palette[$i] -Type DWord
}
$values = [ordered]@{
    FontFamily = 0x36; FontWeight = 400; FontSize = 0x00120000          # TrueType, normal, 18 px
    WindowSize = 0x00240084; ScreenBufferSize = 0x00240084              # 132 columns x 36 rows
    ScreenColors = 0x07; PopupColors = 0xF5; CursorSize = 25
    QuickEdit = 0; InsertMode = 1; VirtualTerminalLevel = 1
}
foreach ($n in $values.Keys) { Set-ItemProperty -LiteralPath $script:ConsoleKey -Name $n -Value $values[$n] -Type DWord }
Set-ItemProperty -LiteralPath $script:ConsoleKey -Name 'FaceName' -Value 'Consolas' -Type String
Write-Done (T 'Look of the panel console')

# ---------------------------------------------------------------- 5. shortcuts
if ($Shortcuts) {
    Write-Step (T 'Shortcuts')
    $desktop = [Environment]::GetFolderPath('Desktop')
    $shell = New-Object -ComObject WScript.Shell
    foreach ($a in @(@('Start', 'start'), @('Stop', 'stop'), @('Status', 'status'))) {
        $lnk = $shell.CreateShortcut((Join-Path $desktop "Docker VM - $($a[0]).lnk"))
        $lnk.TargetPath = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $lnk.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" {1} -Pause' -f $vmScript, $a[1]
        $lnk.IconLocation = (Join-Path $root 'panel\icons\docker-vm-running.ico')
        $lnk.Save()
    }
    # The shortcuts of version 1.0.0 had Spanish names: remove them so that they are not left there twice.
    foreach ($oldName in 'Docker VM - Encender.lnk', 'Docker VM - Apagar.lnk', 'Docker VM - Estado.lnk') {
        $oldLnk = Join-Path $desktop $oldName
        if (Test-Path -LiteralPath $oldLnk) { Remove-Item -LiteralPath $oldLnk -Force }
    }
    Write-Done (T 'Docker VM - Start / Stop / Status, on the desktop')
}

# With BOM so that Windows PowerShell 5.1 reads paths with accents correctly.
Write-Utf8Text $script:ConfigFile (($cfg | ConvertTo-Json) + "`r`n") $true
Write-Done $script:ConfigFile

Write-Host ''
Write-Host (T 'Windows is now connected to the VM.') -ForegroundColor Green
Write-Note (T 'The ports that containers publish are on the IP of the VM, not on localhost.')
Write-Note (T 'To use the name host.docker.internal from Windows, run in an administrator console:  {0}' (Join-Path $root 'scripts\hosts-docker.ps1'))
