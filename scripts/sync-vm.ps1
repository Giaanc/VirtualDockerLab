<#
sync-vm.ps1 (VirtualDockerLab) - Brings what this project keeps inside the VM up to date with the installed
version: its files (the services, the updater, the dnsmasq configuration) and, through one of those files, the
setup script docker-vm-setup, the packages and commands it needs. cloud-init does all that only once, when the VM
is created; this script is what makes a later version of the project reach a VM that already exists.

The panel runs it by itself every time it opens (-IfNeeded -Quiet), so there is normally no need to run it:
  powershell -ExecutionPolicy Bypass -File .\scripts\sync-vm.ps1
  -IfNeeded   does nothing if the VM already has the files of this version
  -Quiet      prints one line meant for programs instead of the messages
  -Vmx, -Ip   a VM other than the installed one

It needs the VM running. Docker is not restarted, and /etc/docker/daemon.json and /etc/docker-vm-update.conf are
written only if they are missing, because the user may have edited them. If the setup script fails (a package
that cannot be downloaded, for example) the VM is not marked as up to date and it is tried again next time.
Exit code: 0 the VM already had the files of this version; 3 they have just been brought up to date; 2 the VM is
not running; 1 error.
Compatible with Windows PowerShell 5.1. ASCII only.
#>
param([switch]$IfNeeded, [switch]$Quiet, [string]$Vmx, [string]$Ip)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$root = Split-Path -Parent $PSScriptRoot

try {
    $cfg = Get-SavedConfig
    if ($Vmx -and -not $Ip) { $Ip = Get-VmxIp $Vmx }
    if (-not $Vmx -and $cfg) { $Vmx = $cfg.vmx; if (-not $Ip) { $Ip = $cfg.ip } }
    if (-not $Vmx -or -not (Test-Ip "$Ip")) { throw (T 'There is no installation to bring up to date. Run install.ps1.') }
    $vmrun = $null
    if ($cfg) { $vmrun = $cfg.vmrun }
    if (-not $vmrun) { $vmrun = (Get-VMware).Vmrun }
    if (-not $Quiet) { Write-Step (T 'Files inside the VM') }
    if (-not (Test-VmRunning $vmrun $Vmx)) {
        if ($Quiet) { Write-Output 'result=stopped' }
        else { Write-Note (T 'The VM is not running: the panel will bring its files up to date the next time it starts.') }
        exit 2
    }

    # The same values create-vm.ps1 gave the template: Windows is the host of the NAT network and .2 its gateway.
    $parts = "$Ip".Split('.')
    $base = '{0}.{1}.{2}' -f $parts[0], $parts[1], $parts[2]
    $hostIp = "$base.1"
    if ($cfg -and $cfg.hostIp -and "$($cfg.hostIp)".StartsWith("$base.")) { $hostIp = $cfg.hostIp }
    $publicKey = ''
    $publicKeyFile = "$($script:SshKey).pub"
    if (Test-Path -LiteralPath $publicKeyFile) { $publicKey = "$(Get-Content -LiteralPath $publicKeyFile -TotalCount 1)".Trim() }
    $userData = Get-CloudInitText 'user-data.yaml' @{ PUBLIC_KEY = $publicKey; GATEWAY_IP = "$base.2"; HOST_IP = $hostIp }
    $guest = [System.IO.File]::ReadAllText((Join-Path $root 'cloud-init\guest-sync.py')).Replace("`r`n", "`n")

    # What the VM must have: the version, and a hash of exactly what would be written and of how it is written.
    # It is kept inside the VM, not on Windows, so that a VM restored from an old snapshot is noticed too.
    $version = "$(Get-Content -LiteralPath (Join-Path $root 'VERSION') -TotalCount 1)".Trim()
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($userData + "`n" + $guest)) } finally { $sha.Dispose() }
    $signature = '{0} {1}' -f $version, (-join ($bytes | Select-Object -First 8 | ForEach-Object { $_.ToString('x2') }))

    # Straight to the VM, without the user's SSH configuration: nothing here must start the VM or depend on it.
    $ssh = @('-F', 'none', '-i', $script:SshKey, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10',
             '-o', 'StrictHostKeyChecking=accept-new', '-o', 'UserKnownHostsFile=~/.ssh/known_hosts_docker-vm', '-o', 'LogLevel=ERROR',
             '-o', 'ServerAliveInterval=5', '-o', 'ServerAliveCountMax=3', "$($script:VmUser)@$Ip")
    if ($IfNeeded) {
        $current = "$(Invoke-NativeOutput 'ssh' ($ssh + @('cat /var/lib/docker-vm/files-signature 2>/dev/null; true')) | Select-Object -First 1)".Trim()
        if ($LASTEXITCODE -ne 0) { throw (T 'Could not connect to the VM over SSH.') }
        if ($current -ceq $signature) {
            if ($Quiet) { Write-Output 'result=current' } else { Write-Done (T 'They already match version {0}.' $version) }
            exit 0
        }
    }

    # The script goes through standard input: it is too long for a command line. Windows PowerShell adds carriage
    # returns when it pipes text, hence the tr. The standard error of ssh is not captured: it goes to the console.
    $payload = $guest.Replace('@@USER_DATA@@', [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($userData))).Replace('@@SIGNATURE@@', $signature)
    $ErrorActionPreference = 'Continue'
    $output = @($payload | & ssh @ssh "tr -d '\r' | sudo python3 -")
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    $result = "$($output | Where-Object { $_ -like 'vdl-sync:*' } | Select-Object -First 1)"
    if ($code -ne 0 -or $result -notmatch '^vdl-sync: ok written=(\d+) removed=(\d+)') {
        if ($result -like '*docker-vm-setup failed*') {
            throw (T 'The setup inside the VM failed (a package could not be installed, or a service could not be enabled). It will be tried again; its log is {0} inside the VM.' '/var/log/docker-vm-setup.log')
        }
        $detail = $result
        if (-not $detail) { $detail = "ssh: $code" }
        throw (T 'The files inside the VM could not be brought up to date: {0}' $detail)
    }
    $written = [int]$Matches[1]
    $removed = [int]$Matches[2]
    if ($written + $removed -eq 0) {
        # Nothing differed: only the signature was missing (a VM just created, for example).
        if ($Quiet) { Write-Output 'result=current' } else { Write-Done (T 'They already match version {0}.' $version) }
        exit 0
    }
    if ($Quiet) { Write-Output ('result=updated written={0} removed={1}' -f $written, $removed) }
    else {
        Write-Done (T 'Brought up to date to version {0}: {1} written, {2} old ones removed.' $version $written $removed)
        $output | Where-Object { $_ -match '^  [+-] ' } | ForEach-Object { Write-Note $_.Trim() }
    }
    exit 3
} catch {
    if ($Quiet) { Write-Output ('result=error ' + $_.Exception.Message) }
    else { Write-Host ''; Write-Host $_.Exception.Message -ForegroundColor Red }
    exit 1
}
