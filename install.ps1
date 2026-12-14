<#
install.ps1 (VirtualDockerLab) - Installs docker-vm: Docker Engine inside a VMware Workstation VM that starts by
itself when "docker" is used and is stopped from a panel on the taskbar. No Docker Desktop, no WSL2 and no Hyper-V.

Usage (normal PowerShell, no administrator needed):
  powershell -ExecutionPolicy Bypass -File .\install.ps1
  powershell -ExecutionPolicy Bypass -File .\install.ps1 -VmFolder D:\VMs -Cpus 8 -MemoryMb 16384 -DiskGb 120
  powershell -ExecutionPolicy Bypass -File .\install.ps1 -ExistingVmx D:\VMs\docker-vm\docker-vm.vmx

Parameters:
  -VmFolder           where to create the VM (by default, "Virtual Machines" in your user folder)
  -Cpus -MemoryMb -DiskGb   size of the VM (by default 4, 8192 and 60)
  -Ip                 fixed IP of the VM inside the VMware NAT network (by default, the .10 of that network)
  -Ubuntu             Ubuntu LTS version for the VM, for example 24.04 (by default, the newest supported one)
  -ExistingVmx        does not create the VM: connects Windows with one created earlier by this same installer
  -InstallClient      installs the Docker client (CLI, buildx and compose) with winget, without Docker Desktop
  -Shortcuts          creates "Docker VM - Start / Stop / Status" on the desktop
  -NoActivateContext  creates the Docker context "docker-vm" but does not make it the active one (remembered)
  -ActivateContext    undoes an earlier -NoActivateContext
  -NoUpdateCheck      the panel will not look online for a new version of this project
  -Language           language of the panel and of the scripts, for example es (by default, English; it can
                      also be changed later in the panel with F2)
  -SkipTest           does not run the final test (which starts the VM)

It can be run again (for example after a git pull): if a VM is already installed it is reused and only the Windows side is redone.
Compatible with Windows PowerShell 5.1. ASCII only.
#>
param(
    [string]$VmFolder,
    [int]$Cpus = 4,
    [int]$MemoryMb = 8192,
    [int]$DiskGb = 60,
    [string]$Ip,
    [string]$Ubuntu,
    [string]$ExistingVmx,
    [switch]$InstallClient,
    [switch]$Shortcuts,
    [switch]$NoActivateContext,
    [switch]$ActivateContext,   # undoes an earlier -NoActivateContext, which is remembered
    [switch]$NoUpdateCheck,
    [string]$Language,
    [switch]$SkipTest,
    [switch]$ClosePanel   # internal use by update.ps1: closes the panel without stopping the VM so that it can be rebuilt
)
$ErrorActionPreference = 'Stop'
# The language asked for applies from the first message of this installation on (and to the scripts it calls).
if ($Language) { $env:VDL_LANG = $Language.Trim().ToLowerInvariant() }
. (Join-Path $PSScriptRoot 'scripts\common.ps1')
# A language without a translation is refused before anything is done.
if ($Language -and (@(Get-AvailableLanguages) -notcontains $Language.Trim().ToLowerInvariant())) {
    throw (T 'There is no translation for "{0}". Languages available: {1}' $Language ((Get-AvailableLanguages) -join ', '))
}
$scripts = Join-Path $PSScriptRoot 'scripts'

# ---------------------------------------------------------------- requirements
Write-Step (T 'Requirements')
$vmware = Get-VMware
Write-Done (T 'VMware Workstation: {0}' $vmware.Folder)
$net = Get-NatNetwork
# Repeating the install: unless told otherwise, it goes on with the VM that was already installed.
$previous = Get-SavedConfig
if (-not $ExistingVmx -and $previous -and $previous.vmx -and (Test-Path -LiteralPath $previous.vmx)) {
    $ExistingVmx = $previous.vmx
    Write-Note (T 'A VM is already installed and is reused: {0}' $ExistingVmx)
}
if ($ExistingVmx -and -not $Ip) {
    if (-not (Test-Path -LiteralPath $ExistingVmx)) { throw (T '{0} does not exist' $ExistingVmx) }
    $Ip = Get-VmxIp $ExistingVmx
    if (-not $Ip -and $previous -and $previous.vmx -eq $ExistingVmx) { $Ip = $previous.ip }
    if (-not $Ip) { throw (T 'Could not find out the IP of that VM. Pass it with -Ip.') }
}
if (-not $Ip) { $Ip = $net.DefaultVmIp }
foreach ($c in 'ssh', 'ssh-keygen', 'curl.exe') {
    if (-not (Get-Command $c -ErrorAction SilentlyContinue)) { throw (T '{0} is missing. On Windows 10 and 11 it comes with the system (Optional features > OpenSSH Client).' $c) }
}
if (-not (Get-Command dotnet -ErrorAction SilentlyContinue) -or -not (@(& dotnet --list-sdks) -match '^10\.')) {
    throw (T 'The .NET 10 SDK, needed to build the panel, is missing:  winget install Microsoft.DotNet.SDK.10')
}
Write-Done (T 'OpenSSH, curl and the .NET 10 SDK')
if ($InstallClient) { & (Join-Path $scripts 'install-docker-client.ps1') }
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Warn (T 'The Docker client (docker.exe) is not installed. The installation goes on, but without it there is no context and no final test.')
    Write-Note ('  ' + (T 'To install it without Docker Desktop, run this again with -InstallClient (or run scripts\install-docker-client.ps1).'))
}

# ---------------------------------------------------------------- build
& (Join-Path $scripts 'build.ps1') -ClosePanel:$ClosePanel

# ---------------------------------------------------------------- VM
if ($ExistingVmx) {
    if (-not (Test-Path -LiteralPath $ExistingVmx)) { throw (T '{0} does not exist' $ExistingVmx) }
    $vmx = (Resolve-Path -LiteralPath $ExistingVmx).ProviderPath
    Write-Step (T 'VM')
    Write-Done (T 'Using the existing VM: {0}' $vmx)
    # A VM already created only accepts the key it was created with: making another one would be of no use.
    if (-not (Test-Path -LiteralPath $script:SshKey)) {
        throw (T 'The SSH key {0} is missing, and it is the only one that VM accepts. Restore it from a backup, or delete the VM and create another one with install.ps1.' $script:SshKey)
    }
    [void](Initialize-SshKey)
} else {
    Write-Step (T 'SSH key')
    $publicKey = Initialize-SshKey
    Write-Done $script:SshKey
    # Not in Documents: it is often synced with OneDrive, and a virtual disk must not be.
    if (-not $VmFolder) { $VmFolder = Join-Path $env:USERPROFILE 'Virtual Machines' }
    $create = @{ Folder = $VmFolder; PublicKey = $publicKey; Ip = $Ip; Cpus = $Cpus; MemoryMb = $MemoryMb; DiskGb = $DiskGb }
    if ($Ubuntu) { $create.Ubuntu = $Ubuntu }
    $vmx = & (Join-Path $scripts 'create-vm.ps1') @create | Select-Object -Last 1
    if (-not $vmx -or -not (Test-Path -LiteralPath $vmx)) { throw (T 'Could not create the VM.') }
}

# ---------------------------------------------------------------- Windows
$configure = @{ Vmx = $vmx; Ip = $Ip }
if ($Shortcuts) { $configure.Shortcuts = $true }
if ($NoActivateContext -and $ActivateContext) { throw (T 'Pass -NoActivateContext or -ActivateContext, not both.') }
if ($NoActivateContext) { $configure.NoActivateContext = $true }
if ($ActivateContext) { $configure.ActivateContext = $true }
if ($PSBoundParameters.ContainsKey('NoUpdateCheck')) { $configure.NoUpdateCheck = [bool]$NoUpdateCheck }
if ($Language) { $configure.Language = $Language }
& (Join-Path $scripts 'configure-windows.ps1') @configure

# ---------------------------------------------------------------- test
$installed = Get-SavedConfig
if (-not $SkipTest -and $installed -and $installed.activateContext -and (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Step (T 'Test: docker version (starts the VM; the first time it takes about 15 s)')
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $version = & docker version --format '{{.Server.Version}}'
    if ($LASTEXITCODE -eq 0 -and $version) {
        Write-Done (T 'Docker Engine {0} answered in {1:N0} s.' "$version" $clock.Elapsed.TotalSeconds)
        Write-Note (T 'The "docker-vm" panel was left minimized on the taskbar. Closing it (or Ctrl+C in it) stops the VM.')
    } else {
        Write-Warn (T 'docker could not talk to the VM. See "Troubleshooting" in the README.')
    }
}

Write-Host ''
Write-Host (T 'Installation finished.') -ForegroundColor Green
