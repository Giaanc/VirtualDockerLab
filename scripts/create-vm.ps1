<#
create-vm.ps1 - Creates the Docker VM in VMware Workstation from the official Ubuntu LTS "cloud" image
(the newest supported one, or the one given with -Ubuntu).
  1. Downloads the image (.ova) and checks its SHA-256 sum
  2. Imports it with ovftool and enlarges the disk
  3. Adjusts the .vmx (NAT network, processors, memory) and hands it the cloud-init configuration
  4. Starts it for the first time and waits for cloud-init to install Docker
  5. Leaves it stopped: from then on it starts by itself when "docker" is used
Normally it is not called by hand: install.ps1 does it. Does not require administrator.
Compatible with Windows PowerShell 5.1. ASCII only.
#>
param(
    [Parameter(Mandatory = $true)][string]$Folder,          # folder in which the VM's subfolder will be created
    [Parameter(Mandatory = $true)][string]$PublicKey,       # SSH public key (one line)
    [string]$Name = 'docker-vm',
    [string]$Ip,
    [int]$Cpus = 4,
    [int]$MemoryMb = 8192,
    [int]$DiskGb = 60,
    [string]$Ubuntu,                                        # LTS version, for example 24.04 (by default, the newest)
    [string]$Ova,                                           # image already downloaded (skips the download)
    [string]$Downloads,
    [int]$WaitMinutes = 20
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$root = Split-Path -Parent $PSScriptRoot


$vmware = Get-VMware
foreach ($tool in $vmware.OvfTool, $vmware.DiskManager) {
    if (-not (Test-Path -LiteralPath $tool)) { throw (T '{0} is missing (it comes with VMware Workstation).' $tool) }
}
$net = Get-NatNetwork
if (-not $Ip) { $Ip = $net.DefaultVmIp }
if (-not (Test-Ip $Ip)) { throw (T 'Invalid IP: {0}' $Ip) }
if (-not $Ip.StartsWith("$($net.Base).")) { throw (T 'The IP {0} does not belong to the VMware NAT network ({1}.0/24).' $Ip $net.Base) }
$lastOctet = [int]$Ip.Split('.')[3]
if ($lastOctet -lt 3 -or $lastOctet -gt 127) {
    Write-Warn (T 'The IP {0} is outside 3-127. VMware hands out addresses by DHCP from .128 and uses .1, .2 and .254: better pick one between .3 and .127.' $Ip)
}
if ($PublicKey -notmatch '^(ssh-|ecdsa-)\S+ \S+') { throw (T 'The public key does not have the expected format.') }

if (-not (Test-Path -LiteralPath $Folder)) { New-Item -ItemType Directory -Path $Folder | Out-Null }
$Folder = (Resolve-Path -LiteralPath $Folder).ProviderPath
$vmFolder = Join-Path $Folder $Name
$vmx = Join-Path $vmFolder "$Name.vmx"
$doneMarker = Join-Path $vmFolder 'created-by-docker-vm.txt'
$legacyDoneMarker = Join-Path $vmFolder 'creada-por-docker-vm.txt'   # the name 1.0.0 gave it
# The data folder is deleted on uninstall: the VM cannot live there.
$dataFolder = $script:DataFolder.TrimEnd('\')
if ($vmFolder.TrimEnd('\') -ieq $dataFolder -or $vmFolder.StartsWith($dataFolder + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
    throw (T 'The VM cannot be created inside {0} (that folder is deleted on uninstall). Choose another one with -VmFolder.' $dataFolder)
}
if (Test-Path -LiteralPath $vmFolder) {
    if ((Test-Path -LiteralPath $doneMarker) -or (Test-Path -LiteralPath $legacyDoneMarker)) {
        throw (T 'A finished VM already exists in {0}. To use it: install.ps1 -ExistingVmx "{1}".' $vmFolder $vmx)
    }
    throw ((T '{0} already exists, but it is an earlier attempt that did not finish. To start over, stop it and delete it:' $vmFolder) + "`r`n" +
           "  & `"$($vmware.Vmrun)`" -T ws stop `"$vmx`" hard`r`n" +
           "  Remove-Item -LiteralPath `"$vmFolder`" -Recurse -Force")
}

# ---------------------------------------------------------------- 1. image
$lts = Get-UbuntuLts $Ubuntu
$baseUrl = "https://cloud-images.ubuntu.com/releases/$($lts.Codename)/release"
$ovaFile = "ubuntu-$($lts.Version)-server-cloudimg-amd64.ova"
Write-Step (T 'Ubuntu {0} LTS image ({1})' $lts.Version $lts.Codename)
if (-not $Ova) {
    if (-not $Downloads) { $Downloads = Join-Path $root 'downloads' }
    if (-not (Test-Path -LiteralPath $Downloads)) { New-Item -ItemType Directory -Path $Downloads | Out-Null }
    $Ova = Join-Path $Downloads $ovaFile
    $sums = Join-Path $Downloads 'SHA256SUMS'
    & curl.exe --fail --silent --show-error --location --output $sums "$baseUrl/SHA256SUMS"
    if ($LASTEXITCODE -ne 0) { throw (T 'Could not download SHA256SUMS from cloud-images.ubuntu.com.') }
    $line = Get-Content -LiteralPath $sums | Where-Object { $_ -match ('\s\*?' + [regex]::Escape($ovaFile) + '$') } | Select-Object -First 1
    if (-not $line) { throw (T 'SHA256SUMS does not mention {0}.' $ovaFile) }
    $expected = ($line -split '\s+')[0].ToLowerInvariant()
    $valid = (Test-Path -LiteralPath $Ova) -and ((Get-Sha256 $Ova) -eq $expected)
    if (-not $valid) {
        Write-Note (T 'Downloading {0} (between 550 and 800 MB)...' $ovaFile)
        & curl.exe --fail --location --progress-bar --output $Ova "$baseUrl/$ovaFile"
        if ($LASTEXITCODE -ne 0) { throw (T 'Could not download the image.') }
        if ((Get-Sha256 $Ova) -ne $expected) {
            throw (T 'The SHA-256 sum of the downloaded image does not match the published one. Stopping here.')
        }
    }
    Write-Done (T '{0} (SHA-256 sum checked)' $Ova)
} else {
    if (-not (Test-Path -LiteralPath $Ova)) { throw (T '{0} does not exist' $Ova) }
    Write-Warn (T 'Using {0} without checking its sum.' $Ova)
}

# ---------------------------------------------------------------- 2. import
Write-Step (T 'Import the image into VMware')
& $vmware.OvfTool --acceptAllEulas --allowExtraConfig "--name=$Name" $Ova $Folder | Out-Host
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $vmx)) { throw (T 'ovftool could not import the image.') }
$lines = [System.IO.File]::ReadAllLines($vmx)
$disk = $null
foreach ($l in $lines) { if ($l -match '^\s*scsi0:0\.fileName\s*=\s*"(.+)"') { $disk = Join-Path $vmFolder $Matches[1] } }
if (-not $disk -or -not (Test-Path -LiteralPath $disk)) { throw (T 'The disk of the imported VM was not found.') }
& $vmware.DiskManager -x "$($DiskGb)GB" $disk | Out-Null
if ($LASTEXITCODE -ne 0) { throw (T 'Could not enlarge the disk.') }
Write-Done (T '{0} ({1} GB disk that grows with use)' $vmx $DiskGb)

# ---------------------------------------------------------------- 3. vmx and cloud-init
Write-Step (T 'Configure the VM')
function Get-Template([string]$File) {
    $t = [System.IO.File]::ReadAllText((Join-Path $root "cloud-init\$File"))
    $t = $t.Replace('{{PUBLIC_KEY}}', $PublicKey).Replace('{{VM_IP}}', $Ip).Replace('{{GATEWAY_IP}}', $net.Gateway)
    $t = $t.Replace('{{HOST_IP}}', $net.HostIp).Replace('{{INSTANCE_ID}}', ("{0}-{1}" -f $Name, (Get-Date -Format 'yyyyMMddHHmmss')))
    if ($t -match '\{\{[A-Z_]+\}\}') { throw (T 'A placeholder was left unreplaced in {0}: {1}' $File $Matches[0]) }
    return [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($t.Replace("`r`n", "`n")))
}
$values = [ordered]@{
    'ethernet0.connectionType'      = 'nat'
    'numvcpus'                      = "$Cpus"
    'cpuid.coresPerSocket'          = "$Cpus"
    'memsize'                       = "$MemoryMb"
    'floppy0.present'               = 'FALSE'
    # The image writes its boot output to the serial port: it is sent to a file instead of a physical port.
    'serial0.present'               = 'TRUE'
    'serial0.fileType'              = 'file'
    'serial0.fileName'              = 'serial.log'
    'serial0.startConnected'        = 'TRUE'
    'serial0.yieldOnMsrRead'        = 'TRUE'
    # Stopping from VMware or with vmrun asks the guest system to shut down instead of cutting the power.
    'powerType.powerOff'            = 'soft'
    'powerType.reset'               = 'soft'
    'powerType.suspend'             = 'soft'
    'tools.syncTime'                = 'TRUE'
    # With no window there is nobody to answer a VMware prompt: let it choose the default answer.
    'msg.autoAnswer'                = 'TRUE'
    # An identifier of its own for this VM (the image is the same for everybody).
    'uuid.action'                   = 'create'
    # The VM's memory in RAM, with no backing file and no trimming: less disk and fewer pauses.
    'mainMem.useNamedFile'          = 'FALSE'
    'MemTrimRate'                   = '0'
    'sched.mem.pshare.enable'       = 'FALSE'
    'guestinfo.metadata'            = (Get-Template 'meta-data.yaml')
    'guestinfo.metadata.encoding'   = 'base64'
    'guestinfo.userdata'            = (Get-Template 'user-data.yaml')
    'guestinfo.userdata.encoding'   = 'base64'
}
$remove = '^\s*(floppy0\.|serial0\.|mem\.hotadd\b)'
$newLines = New-Object System.Collections.Generic.List[string]
foreach ($l in $lines) {
    if ($l -match $remove) { continue }
    $key = ($l -split '=', 2)[0].Trim()
    if ($key -and ($values.Keys | Where-Object { $_ -ieq $key })) { continue }
    $newLines.Add($l)
}
foreach ($k in $values.Keys) { $newLines.Add(('{0} = "{1}"' -f $k, $values[$k])) }
Write-Utf8Text $vmx (($newLines -join "`r`n") + "`r`n") $false
# Newest virtual hardware version that this VMware install supports (the image comes with version 10).
# vmrun sometimes does not give control back even though the upgrade finishes in a couple of seconds (seen in
# Workstation 26): wait for the version in the .vmx to change and, if vmrun is still there, kill it.
$before = ''
function Get-HwVersion {
    # vmrun may be rewriting the .vmx at that very moment: if it cannot be read, the previous version is returned.
    try { foreach ($x in [System.IO.File]::ReadAllLines($vmx)) { if ($x -match '^\s*virtualhw\.version\s*=\s*"(\d+)"') { return $Matches[1] } } } catch { return $before }
    return ''
}
$before = Get-HwVersion
$proc = Start-Process -FilePath $vmware.Vmrun -ArgumentList ('-T ws upgradevm "{0}"' -f $vmx) -WindowStyle Hidden -PassThru
$wait = [System.Diagnostics.Stopwatch]::StartNew()
while (-not $proc.HasExited -and $wait.Elapsed.TotalSeconds -lt 60) {
    Start-Sleep -Milliseconds 500
    if ((Get-HwVersion) -ne $before) { Start-Sleep -Seconds 3; break }
}
if (-not $proc.HasExited) { try { $proc.Kill() } catch { } }
$hw = Get-HwVersion
Write-Done (T '{0} processors, {1} MB of memory, NAT network, IP {2}, virtual hardware version {3}' $Cpus $MemoryMb $Ip $hw)

# ---------------------------------------------------------------- 4. first boot
Write-Step (T 'First boot (cloud-init installs Docker; it takes a few minutes)')
$knownHosts = Join-Path $env:USERPROFILE '.ssh\known_hosts_docker-vm'
if (Test-Path -LiteralPath $knownHosts) { [void](Invoke-Native 'ssh-keygen' @('-R', $Ip, '-f', $knownHosts)) }
if ((Invoke-Native $vmware.Vmrun @('-T', 'ws', 'start', $vmx, 'nogui')) -ne 0) { throw (T 'VMware could not start the VM.') }
# -F none: without the user's ~/.ssh/config, so that nothing of theirs (a proxy, another key) gets in the way.
# The known hosts file is given with ~ because ssh splits that option at the spaces in the path.
$sshOptions = @('-F', 'none', '-i', $script:SshKey, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5',
                '-o', 'StrictHostKeyChecking=accept-new', '-o', 'UserKnownHostsFile=~/.ssh/known_hosts_docker-vm', '-o', 'LogLevel=ERROR')
$clock = [System.Diagnostics.Stopwatch]::StartNew()
$version = $null
while ($clock.Elapsed.TotalMinutes -lt $WaitMinutes) {
    Start-Sleep -Seconds 5
    $remote = "test -f /var/lib/cloud/instance/docker-vm-ready && docker version --format '{{.Server.Version}}'"
    $output = Invoke-NativeOutput 'ssh' ($sshOptions + @("$($script:VmUser)@$Ip", $remote))
    if ($LASTEXITCODE -eq 0 -and $output) { $version = "$output".Trim(); break }
    Write-Host '.' -NoNewline
}
Write-Host ''
if (-not $version) {
    throw ((T 'The VM did not finish its setup in {0} minutes. It is left running so that you can look into it:' $WaitMinutes) + "`r`n" +
           "  ssh -i `"$($script:SshKey)`" $($script:VmUser)@$Ip `"cloud-init status --long; sudo tail -40 /var/log/cloud-init-output.log`"")
}
Write-Done (T 'Docker Engine {0} installed in {1:N0} s' $version $clock.Elapsed.TotalSeconds)

# ---------------------------------------------------------------- 5. stop
[void](Invoke-Native $vmware.Vmrun @('-T', 'ws', 'stop', $vmx, 'soft'))
# Marker that the creation finished well (without it, the folder is treated as a failed attempt).
$source = "Ubuntu $($lts.Version) LTS"
if ($PSBoundParameters.ContainsKey('Ova')) { $source = "image $Ova" }
Write-Utf8Text $doneMarker ("VM created by docker-vm on {0}. {1}. Docker Engine {2}. IP {3}.`r`n" -f (Get-Date -Format 'yyyy-MM-dd HH:mm'), $source, $version, $Ip) $false
Write-Done (T 'VM created and stopped. It will start by itself with the first docker command.')
# The only thing returned on the output: the path of the .vmx.
Write-Output $vmx
