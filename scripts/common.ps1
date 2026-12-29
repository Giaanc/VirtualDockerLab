<#
common.ps1 - Functions shared by install.ps1, create-vm.ps1, configure-windows.ps1 and uninstall.ps1.
Load it with:  . (Join-Path $PSScriptRoot 'common.ps1')
Compatible with Windows PowerShell 5.1. ASCII only.
#>

$script:VmName         = 'docker-vm'
$script:SshAlias       = 'docker-vm'
$script:PanelAlias     = 'docker-vm-panel'
$script:TaskName       = 'docker-vm - panel'
$script:LegacyTaskName = 'docker-vm - ventana indicadora'   # name of the scheduled task in 1.0.0; install and uninstall remove it
$script:ConsoleKey     = 'HKCU:\Console\docker-vm'
$script:VmUser         = 'dvm'
$script:Repository     = 'Giaanc/VirtualDockerLab'   # owner/name on GitHub: the new-version notices come from there
$script:DataFolder     = Join-Path $env:LOCALAPPDATA 'docker-vm'
$script:ConfigFile     = Join-Path $script:DataFolder 'config.json'
$script:SshKey         = Join-Path $env:USERPROFILE '.ssh\docker-vm_ed25519'
$script:BeginMarker    = '# >>> docker-vm (managed by install.ps1; remove it with uninstall.ps1) >>>'
$script:EndMarker      = '# <<< docker-vm <<<'
# File create-vm.ps1 leaves in the folder of a VM once it has finished creating it, and the name 1.0.0 gave it.
$script:VmMarker       = 'created-by-docker-vm.txt'
$script:LegacyVmMarker = 'creada-por-docker-vm.txt'
# Translations used by T: lang\<code>.json in the repository root, and the table loaded from it on first use
# ($null = not loaded yet; setting it back to $null makes the next T load it again).
$script:LangFolder     = if ($PSScriptRoot) { Join-Path (Split-Path -Parent $PSScriptRoot) 'lang' } else { $null }
$script:Translations   = $null

function Get-Language {
    # Code of the language for messages: $env:VDL_LANG, else "language" in config.json (chosen in the panel with F2
    # or with install.ps1 -Language), else English. It does not follow the display language of Windows: English is
    # the default. Always lower case.
    $code = $env:VDL_LANG
    if (-not $code) {
        $saved = Get-SavedConfig
        if ($saved -and $saved.language) { $code = $saved.language }
    }
    if (-not $code) { $code = 'en' }
    return "$code".Trim().ToLowerInvariant()
}

function Get-AvailableLanguages {
    # English plus every language that has a table in the lang folder.
    $codes = @('en')
    if ($script:LangFolder -and (Test-Path -LiteralPath $script:LangFolder)) {
        $codes += @(Get-ChildItem -LiteralPath $script:LangFolder -Filter '*.json' | ForEach-Object { $_.BaseName.ToLowerInvariant() } |
            Where-Object { $_ -ne 'en' -and $_ -match '^[a-z]{2,3}$' } | Sort-Object)
    }
    return $codes
}

function T([string]$Text) {
    # Returns $Text in the user's language (the English text itself when there is no translation for it) and, if
    # more arguments are given, formatted with them (-f). The first argument must be ONE single-quoted literal: the
    # translation tables are built by finding those literals in the code.
    # Never throws: a missing or unreadable table means English, and a format error returns the text unformatted.
    if ($null -eq $script:Translations) {
        $table = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)
        try {
            $ErrorActionPreference = 'Stop'
            $file = [System.IO.Path]::Combine($script:LangFolder, (Get-Language) + '.json')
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

function Write-Step([string]$Text) { Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }
function Write-Done([string]$Text) { Write-Host "   $Text" -ForegroundColor Green }
function Write-Note([string]$Text) { Write-Host "   $Text" }
function Write-Warn([string]$Text) { Write-Host ('   ' + (T 'WARNING') + ": $Text") -ForegroundColor Yellow }

function Get-VMware {
    # Returns the paths of the VMware Workstation tools, or throws if it is not installed.
    $candidates = @()
    foreach ($key in 'HKLM:\SOFTWARE\WOW6432Node\VMware, Inc.\VMware Workstation', 'HKLM:\SOFTWARE\VMware, Inc.\VMware Workstation') {
        try {
            $p = (Get-ItemProperty -Path $key -ErrorAction Stop).InstallPath
            if ($p) { $candidates += $p }
        } catch { }
    }
    $candidates += 'C:\Program Files\VMware\VMware Workstation', 'C:\Program Files (x86)\VMware\VMware Workstation'
    foreach ($dir in $candidates) {
        $vmrun = Join-Path $dir 'vmrun.exe'
        if (Test-Path -LiteralPath $vmrun) {
            return [pscustomobject]@{
                Folder       = $dir.TrimEnd('\')
                Vmrun        = $vmrun
                OvfTool      = Join-Path $dir 'OVFTool\ovftool.exe'
                DiskManager  = Join-Path $dir 'vmware-vdiskmanager.exe'
                NetEditor    = Join-Path $dir 'vmnetcfg.exe'
            }
        }
    }
    throw (T 'VMware Workstation (vmrun.exe) was not found. Install it before continuing.')
}

function Get-NatNetwork {
    # The VMware NAT network (VMnet8) uses a different subnet on each install. It is worked out from the address
    # Windows has on the "VMware Network Adapter VMnet8" adapter: Windows is .1 and the gateway is .2.
    $adapter = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceAlias -like '*VMnet8*' } | Select-Object -First 1
    if (-not $adapter) {
        throw ((T 'The "VMware Network Adapter VMnet8" adapter, which Windows uses to talk to the VM, does not exist. To create it, run in PowerShell as administrator:') + "`r`n" +
               "  & 'C:\Program Files\VMware\VMware Workstation\vnetlib.exe' -- add adapter vmnet8" + "`r`n" +
               (T 'or use the VMware Virtual Network Editor (vmnetcfg.exe): VMnet8 (NAT) > "Connect a host virtual adapter to this network".'))
    }
    $parts = $adapter.IPAddress.Split('.')
    $base = '{0}.{1}.{2}' -f $parts[0], $parts[1], $parts[2]
    return [pscustomobject]@{
        HostIp      = $adapter.IPAddress
        Gateway     = "$base.2"
        DefaultVmIp = "$base.10"
        Base        = $base
    }
}

function Get-NormalPath([string]$Path) {
    # For comparing paths: lower case and with non-ASCII runs reduced to "?", because vmrun writes the path in an
    # encoding that is not necessarily the one of this console.
    return ("$Path".Trim().TrimEnd('\').ToLowerInvariant() -replace '[^\x00-\x7F]+', '?')
}

function Test-VmRunning([string]$Vmrun, [string]$Vmx) {
    $wanted = Get-NormalPath $Vmx
    return [bool](Invoke-NativeOutput $Vmrun @('-T', 'ws', 'list') | Where-Object { (Get-NormalPath $_) -eq $wanted })
}

function Test-VmMarker([string]$Vmx) {
    # True when the folder of that .vmx holds the file create-vm.ps1 leaves there: the VM was created by this project.
    # config.json can point at any .vmx (install.ps1 -ExistingVmx takes whatever path it is given), so this is what
    # tells a VM of ours from somebody else's before deleting it.
    # A path that cannot even be looked at (a drive that does not exist, characters Windows does not allow) is a "no",
    # not an error: the answer decides whether something gets deleted.
    if (-not $Vmx) { return $false }
    try {
        $folder = Split-Path -Parent $Vmx
        if (-not $folder) { return $false }
        foreach ($name in $script:VmMarker, $script:LegacyVmMarker) {
            if (Test-Path -LiteralPath (Join-Path $folder $name) -PathType Leaf) { return $true }
        }
    } catch { }
    return $false
}

function Stop-PanelOnly {
    # Kills the panel process without going through its normal exit (which would stop the VM) and, with it, the
    # docker and ssh processes it had open, which would otherwise stay connected.
    $wasRunning = [bool](Get-Process -Name 'panel-docker-vm' -ErrorAction SilentlyContinue)
    Get-Process -Name 'panel-docker-vm' -ErrorAction SilentlyContinue | Stop-Process -Force
    try {
        Get-CimInstance Win32_Process -ErrorAction Stop |
            Where-Object { ($_.Name -eq 'docker.exe' -or $_.Name -eq 'ssh.exe') -and $_.CommandLine -like "*$($script:PanelAlias)*" } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    } catch { }
    if ($wasRunning) { Start-Sleep -Milliseconds 800 }
    return $wasRunning
}

function Get-SavedConfig {
    # The configuration left by a previous install, or $null if there is none or it cannot be read.
    # The object always has every key under its current name: a key that is missing takes the value of the name
    # 1.0.0 wrote (in Spanish), or $null if neither is there.
    if (-not (Test-Path -LiteralPath $script:ConfigFile)) { return $null }
    try { $saved = (Get-Content -LiteralPath $script:ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
    if ($null -eq $saved) { return $null }
    # Current name -> name in 1.0.0.
    $oldNames = [ordered]@{
        vmrun = 'vmrun'; vmx = 'vmx'; ip = 'ip'; hostIp = 'ipAnfitrion'; installDir = 'instalacion'
        repository = 'repositorio'; checkForUpdates = 'buscarActualizaciones'; activateContext = 'activarContexto'
        version = 'version'; versionUrl = 'urlVersion'; language = $null
    }
    $config = [ordered]@{}
    foreach ($name in $oldNames.Keys) {
        $value = $null
        $oldName = $oldNames[$name]
        if ($saved.PSObject.Properties[$name]) { $value = $saved.$name }
        elseif ($oldName -and $saved.PSObject.Properties[$oldName]) { $value = $saved.$oldName }
        $config[$name] = $value
    }
    return [pscustomobject]$config
}

function Get-VmxIp([string]$Vmx) {
    # The fixed IP a VM was created with: it is in the cloud-init data its .vmx carries. $null if it is not found.
    try {
        foreach ($line in [System.IO.File]::ReadAllLines($Vmx)) {
            if ($line -match '^\s*guestinfo\.metadata\s*=\s*"([A-Za-z0-9+/=]+)"') {
                $text = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1]))
                if ($text -match '(?m)^\s*-\s*(\d{1,3}(?:\.\d{1,3}){3})/\d+') { return $Matches[1] }
            }
        }
    } catch { }
    return $null
}

function Get-UbuntuLts([string]$Version) {
    # Returns the Ubuntu LTS version to install: the one requested (for example '24.04') or, if none is requested,
    # the most recent supported one according to the list Canonical publishes. If the list cannot be read, a known
    # one is used.
    $known = @{ '24.04' = 'noble'; '26.04' = 'resolute' }
    $list = @()
    try {
        $text = (Invoke-NativeOutput 'curl.exe' @('--fail', '--silent', '--location', '--max-time', '20', 'https://changelogs.ubuntu.com/meta-release-lts')) -join "`n"
        foreach ($block in ($text -split "(`r?`n){2,}")) {
            if ($block -match '(?m)^Dist:\s*(\S+)' ) { $dist = $Matches[1] } else { continue }
            if ($block -notmatch '(?m)^Version:\s*(\d+\.\d+)') { continue }
            $v = $Matches[1]
            $supported = ($block -match '(?m)^Supported:\s*1')
            $list += [pscustomobject]@{ Version = $v; Codename = $dist; Supported = $supported }
        }
    } catch { }
    if ($Version) {
        $entry = $list | Where-Object { $_.Version -eq $Version } | Select-Object -First 1
        if ($entry) { return $entry }
        if ($known.ContainsKey($Version)) { return [pscustomobject]@{ Version = $Version; Codename = $known[$Version]; Supported = $true } }
        throw (T 'Ubuntu {0} is not recognized as an LTS version. Valid examples: 24.04, 26.04.' $Version)
    }
    $entry = $list | Where-Object { $_.Supported } | Sort-Object { [version]$_.Version } | Select-Object -Last 1
    if ($entry) { return $entry }
    Write-Warn (T 'Could not get the list of Ubuntu versions; using 24.04 LTS.')
    return [pscustomobject]@{ Version = '24.04'; Codename = 'noble'; Supported = $true }
}

function Test-Ip([string]$Ip) {
    $x = $null
    return ($Ip -match '^\d{1,3}(\.\d{1,3}){3}$') -and [System.Net.IPAddress]::TryParse($Ip, [ref]$x)
}

function Initialize-SshKey {
    # Creates the VM's own SSH key if it does not exist and returns the public key (one line).
    $sshFolder = Split-Path -Parent $script:SshKey
    if (-not (Test-Path -LiteralPath $sshFolder)) { New-Item -ItemType Directory -Path $sshFolder | Out-Null }
    if (-not (Get-Command ssh-keygen -ErrorAction SilentlyContinue)) {
        throw (T 'The OpenSSH client (ssh-keygen) is missing. On Windows: Settings > System > Optional features > OpenSSH Client.')
    }
    if (-not (Test-Path -LiteralPath $script:SshKey)) {
        # An empty string as an argument gets lost or turns into literal quotes depending on the PowerShell
        # version; passing the whole line to Start-Process really leaves the key without a passphrase.
        $arguments = '-q -t ed25519 -N "" -C docker-vm -f "{0}"' -f $script:SshKey
        $p = Start-Process -FilePath 'ssh-keygen' -ArgumentList $arguments -Wait -WindowStyle Hidden -PassThru
        if ($p.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $script:SshKey)) { throw (T 'Could not create the SSH key.') }
    }
    # docker logs into the VM with no way to ask anything: the key has to open without a passphrase.
    $p = Start-Process -FilePath 'ssh-keygen' -ArgumentList ('-y -P "" -f "{0}"' -f $script:SshKey) -Wait -WindowStyle Hidden -PassThru
    if ($p.ExitCode -ne 0) {
        throw (T 'The key {0} exists but has a passphrase (or cannot be read). Remove the passphrase with:  {1}' $script:SshKey ('ssh-keygen -p -f "{0}"' -f $script:SshKey))
    }
    $pub = "$($script:SshKey).pub"
    if (-not (Test-Path -LiteralPath $pub)) { throw (T 'The public key {0} is missing.' $pub) }
    return (Get-Content -LiteralPath $pub -TotalCount 1).Trim()
}

function ConvertTo-EncodedCommand([string]$Command) {
    # powershell -EncodedCommand: a single word with no quotes or spaces, so the same ~/.ssh/config line works for
    # the Windows ssh (which uses cmd.exe) and for Git's (which uses sh), even if the path has spaces.
    return [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Command))
}

function Get-SshBlock([string]$Ip, [string]$ScriptPath, [string]$CheckerPath) {
    # $CheckerPath is bin\check-running.exe. It is used only if its path can be written without quotes: SSH runs the
    # command through cmd.exe (the client of Windows) or sh (the one of Git), and no quoting of a path with spaces works
    # in both. With any other path, the line calls PowerShell with an encoded command: it does the same, more slowly.
    # PowerShell single quotes: the typographic ones count too, not only the apostrophe.
    $escapedPath = [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($ScriptPath)
    $command = "`$ProgressPreference = 'SilentlyContinue'; & '$escapedPath' start; exit `$LASTEXITCODE"
    $b64 = ConvertTo-EncodedCommand $command
    # Full path of powershell.exe: with just "powershell", cmd.exe would first run a powershell.cmd found in the
    # folder docker is called from (for example, someone else's freshly cloned repository).
    $powershell = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe').Replace('\', '/')
    $check = "$powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -EncodedCommand $b64"
    if ($CheckerPath -cmatch '^[A-Za-z]:[\\/][A-Za-z0-9_.\\/-]+$') { $check = $CheckerPath.Replace('\', '/') }
    $l = @()
    $l += $script:BeginMarker
    $l += "Host $($script:SshAlias) $($script:PanelAlias)"
    $l += "    HostName $Ip"
    $l += "    User $($script:VmUser)"
    $l += '    IdentityFile ~/.ssh/docker-vm_ed25519'
    $l += '    IdentitiesOnly yes'
    $l += '    StrictHostKeyChecking accept-new'
    $l += '    UserKnownHostsFile ~/.ssh/known_hosts_docker-vm'
    # A connection that goes silent (for example if the VM's network restarts) is given up as lost after ~45 s.
    $l += '    ServerAliveInterval 15'
    $l += '    ServerAliveCountMax 3'
    $l += ''
    $l += '# Starts the VM before connecting if it is stopped (used by docker and ssh). The docker-vm-panel alias does'
    $l += '# not start it: the panel uses it, and the panel only exists while the VM is running. The command runs'
    $l += '# scripts\docker-vm.ps1 start from the install folder: directly, encoded (base64 of UTF-16) so it does not depend on'
    $l += '# quoting, or through bin\check-running.exe, which skips PowerShell when the VM is already running.'
    $l += '# The condition is negated (!exec): only if the command fails (the VM could not or must not be started) does'
    $l += '# the ProxyCommand line apply, which drops the connection at once instead of waiting about a minute for a stopped VM.'
    $l += "Match originalhost $($script:SshAlias) !exec `"$check`""
    $l += "    ProxyCommand $powershell -NoProfile -NonInteractive -Command exit 1"
    # "Match all" closes the condition above: without it, whatever comes next in the file (for example the user's
    # general options) would end up applying only to docker-vm.
    $l += 'Match all'
    $l += $script:EndMarker
    return $l
}

function Get-SshConfigWithoutBlock([string[]]$Lines) {
    # Separates the managed block (between the two markers) from the rest. Any line that starts with
    # "# >>> docker-vm" opens the block, so the one written by 1.0.0 (whose marker text was Spanish) is found too.
    # Returns an object and not a bare list: PowerShell unrolls lists when returning them, and a slip there once
    # emptied the whole file.
    $rest = New-Object System.Collections.Generic.List[string]
    $inside = $false
    $removed = 0
    foreach ($line in $Lines) {
        $clean = "$line".Trim()
        if (-not $inside -and $clean.StartsWith('# >>> docker-vm', [System.StringComparison]::OrdinalIgnoreCase)) { $inside = $true; $removed++; continue }
        if ($inside) { $removed++; if ($clean -eq $script:EndMarker) { $inside = $false }; continue }
        $rest.Add("$line")
    }
    return [pscustomobject]@{ Lines = $rest; Removed = $removed; Complete = (-not $inside) }
}

function Update-SshConfig {
    # Rewrites ~/.ssh/config: removes the managed block and, if -Block is given, puts the new one at the top (in
    # ssh_config the first value that appears for each option wins). The rest of the file is not touched.
    # Before writing it leaves a copy in "<file>.docker-vm.bak" and checks that none of the other lines is lost;
    # when in any doubt it throws and does not write. Returns $true if it changed the file.
    param([string]$Path, [string[]]$Block)
    # Read and written as Latin-1, which maps each byte to one character: that way the rest of the file stays byte
    # for byte as it was, whether it is UTF-8 or ANSI (our own block is pure ASCII).
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $exists = Test-Path -LiteralPath $Path
    $text = ''
    if ($exists) { $text = $latin1.GetString([System.IO.File]::ReadAllBytes($Path)) }
    $original = $text
    $bom = ''
    $bomText = $latin1.GetString([byte[]](0xEF, 0xBB, 0xBF))
    if ($text.StartsWith($bomText, [System.StringComparison]::Ordinal)) { $bom = $bomText; $text = $text.Substring(3) }
    $nl = "`r`n"
    if ($text.Length -gt 0 -and $text.IndexOf("`r`n") -lt 0) { $nl = "`n" }
    $lines = New-Object System.Collections.Generic.List[string]
    if ($text.Length -gt 0) { foreach ($x in ($text -split "`r?`n")) { $lines.Add($x) } }

    $r = Get-SshConfigWithoutBlock $lines.ToArray()
    if (-not $r.Complete) {
        throw (T '{0} contains the begin marker of the docker-vm block but not the end marker. Left unchanged: check it by hand.' $Path)
    }
    $rest = New-Object System.Collections.Generic.List[string]
    foreach ($x in $r.Lines) { $rest.Add($x) }
    while ($rest.Count -gt 0 -and $rest[0].Trim() -eq '') { $rest.RemoveAt(0) }
    while ($rest.Count -gt 0 -and $rest[$rest.Count - 1].Trim() -eq '') { $rest.RemoveAt($rest.Count - 1) }

    # With no block to remove and none to add there is nothing to do: the file is not even touched.
    if ($r.Removed -eq 0 -and -not $Block) { return $false }
    if ($Block) {
        # Also the forms "Host=docker-vm" and Host "docker-vm", which ssh accepts.
        $foreign = @($rest | Where-Object { $_ -match '^\s*(Host|Match)(\s|=)' -and $_ -match '(^|[\s="])docker-vm(-panel)?("|\s|$)' })
        if ($foreign.Count -gt 0) {
            throw ((T '{0} already contains docker-vm entries that this installer did not add:' $Path) + "`r`n  " + ($foreign -join "`r`n  ") +
                   "`r`n" + (T 'Remove (or rename) them and run it again.'))
        }
    }
    $newLines = New-Object System.Collections.Generic.List[string]
    if ($Block) {
        foreach ($x in $Block) { $newLines.Add($x) }
        if ($rest.Count -gt 0) { $newLines.Add('') }
    }
    foreach ($x in $rest) { $newLines.Add($x) }
    if ($Block -and (($Block -join '') -match '[^\x00-\x7F]')) { throw (T 'Internal check: the docker-vm block must be ASCII.') }
    $newText = ''
    if ($newLines.Count -gt 0) { $newText = $bom + ($newLines.ToArray() -join $nl) + $nl }
    if ($newText -ceq $original) { return $false }

    # Safeguard: every non-blank line that was not part of the block has to still be there.
    $countNonBlank = { param($list) @($list | Where-Object { "$_".Trim() -ne '' }).Count }
    $before = (& $countNonBlank $r.Lines)
    $after = (& $countNonBlank $newLines) - (& $countNonBlank $Block)
    if ($before -ne $after) { throw (T 'Internal check: lines of {0} would be lost ({1} -> {2}). Left unchanged.' $Path $before $after) }

    if ($exists) {
        Copy-Item -LiteralPath $Path -Destination "$Path.docker-vm.bak" -Force
    } else {
        $folder = Split-Path -Parent $Path
        if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder | Out-Null }
    }
    [System.IO.File]::WriteAllBytes($Path, $latin1.GetBytes($newText))
    return $true
}

function Invoke-Native {
    # Runs an external program, discarding everything it writes, and returns its exit code.
    # Needed because in Windows PowerShell 5.1, with $ErrorActionPreference = 'Stop', redirecting a program's error
    # output (2>&1 or 2>$null) turns any line it writes there into an error that aborts.
    param([string]$Program, [string[]]$Arguments)
    $ErrorActionPreference = 'Continue'
    & $Program @Arguments 2>&1 | Out-Null
    return $LASTEXITCODE
}

function Invoke-NativeOutput {
    # Like Invoke-Native, but returns what the program writes to standard output (error output is discarded).
    # The exit code is left in $LASTEXITCODE.
    param([string]$Program, [string[]]$Arguments)
    $ErrorActionPreference = 'Continue'
    $output = & $Program @Arguments 2>$null
    return $output
}

function Update-DockerConfig {
    # Makes ~/.docker/config.json ready to use the Docker client without Docker Desktop: without
    # "cliPluginsExtraDirs" the client does not find buildx or compose ("unknown command"). Keeps everything else in
    # the file. Returns $true if it changed it.
    param([string]$Path, [string[]]$PluginFolders, [bool]$UseWincred)
    $cfg = $null
    $before = ''
    if (Test-Path -LiteralPath $Path) {
        # Strict UTF-8: a file in another encoding would be damaged when rewritten, so it is rejected.
        $strict = New-Object System.Text.UTF8Encoding($false, $true)
        try { $before = $strict.GetString([System.IO.File]::ReadAllBytes($Path)) }
        catch { throw (T '{0} is not UTF-8. Left unchanged: check it by hand.' $Path) }
        if ($before.Length -gt 0 -and $before[0] -eq [char]0xFEFF) { $before = $before.Substring(1) }
        if ($before.Trim().Length -gt 0) { $cfg = $before | ConvertFrom-Json }
    }
    if ($null -eq $cfg) { $cfg = New-Object psobject }
    $current = @()
    if ($cfg.PSObject.Properties['cliPluginsExtraDirs']) { $current = @($cfg.cliPluginsExtraDirs) }
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($x in $current) { if ($x) { $list.Add("$x") } }
    foreach ($x in $PluginFolders) { if ($x -and -not ($list | Where-Object { $_ -ieq $x })) { $list.Add($x) } }
    if ($cfg.PSObject.Properties['cliPluginsExtraDirs']) { $cfg.cliPluginsExtraDirs = $list.ToArray() }
    else { $cfg | Add-Member -NotePropertyName 'cliPluginsExtraDirs' -NotePropertyValue $list.ToArray() }
    if ($UseWincred) {
        if (-not $cfg.PSObject.Properties['credsStore']) {
            $cfg | Add-Member -NotePropertyName 'credsStore' -NotePropertyValue 'wincred'
        } elseif ($cfg.credsStore -eq 'desktop' -and -not (Get-Command docker-credential-desktop -ErrorAction SilentlyContinue)) {
            # Leftover of an uninstalled Docker Desktop: without its credential helper, "docker pull" fails.
            $cfg.credsStore = 'wincred'
        }
    }
    $after = ($cfg | ConvertTo-Json -Depth 20) + "`r`n"
    if ($before -and ((($before | ConvertFrom-Json) | ConvertTo-Json -Depth 20 -Compress) -eq ($cfg | ConvertTo-Json -Depth 20 -Compress))) { return $false }
    $folder = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder | Out-Null }
    if (Test-Path -LiteralPath $Path) { Copy-Item -LiteralPath $Path -Destination "$Path.docker-vm.bak" -Force }
    Write-Utf8Text $Path $after $false
    return $true
}

function Update-UserPath {
    # winget changes the user's PATH, but this session keeps the old one: it is read again from the registry.
    # Only what is missing is added, so as not to lose paths that exist only in this session.
    $current = $env:Path.Split(';')
    foreach ($scope in 'Machine', 'User') {
        foreach ($p in ("" + [Environment]::GetEnvironmentVariable('Path', $scope)).Split(';')) {
            if ($p -and ($current -notcontains $p)) { $env:Path += ";$p"; $current += $p }
        }
    }
}

function Get-NewHosts([string]$Text, [string]$Ip) {
    # Returns the content of the hosts file with host.docker.internal and gateway.docker.internal pointing to $Ip.
    # Removes those two names from any line they are on (alone, together, with other names or with a comment),
    # because Windows uses the first line it finds, and puts them in a block of their own at the end.
    $nl = "`r`n"
    if ($Text.Length -gt 0 -and $Text.IndexOf("`r`n") -lt 0) { $nl = "`n" }
    $ours = 'host.docker.internal', 'gateway.docker.internal'
    $marker = '# docker-vm: Docker VM on VMware'
    # The marker line written by 1.0.0 (in Spanish) is removed too, so it does not stay behind.
    $legacyMarker = '# docker-vm: VM de Docker en VMware'
    $output = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line.Trim() -eq $marker -or $line.Trim() -eq $legacyMarker) { continue }
        if ($line -match '^(\s*)(\S+)(\s+)([^#]*?)(\s*)(#.*)?$' -and $Matches[2] -notlike '#*') {
            $names = @($Matches[4] -split '\s+' | Where-Object { $_ })
            if ($names | Where-Object { $ours -contains $_.ToLowerInvariant() }) {
                $others = @($names | Where-Object { $ours -notcontains $_.ToLowerInvariant() })
                if ($others.Count -eq 0) { continue }
                $output.Add($Matches[1] + $Matches[2] + $Matches[3] + ($others -join ' ') + $Matches[5] + $Matches[6])
                continue
            }
        }
        $output.Add($line)
    }
    while ($output.Count -gt 0 -and $output[$output.Count - 1].Trim() -eq '') { $output.RemoveAt($output.Count - 1) }
    $block = @($marker, "$Ip host.docker.internal", "$Ip gateway.docker.internal")
    $body = ''
    if ($output.Count -gt 0) { $body = ($output.ToArray() -join $nl) + $nl + $nl }
    return $body + ($block -join $nl) + $nl
}

function Get-CloudInitText([string]$File, [hashtable]$Values) {
    # The template cloud-init\$File with every {{PLACEHOLDER}} replaced by its value in $Values, with LF line
    # endings. create-vm.ps1 uses it to configure a new VM and sync-vm.ps1 to bring an existing one up to date, so
    # both get exactly the same files. Throws if a placeholder is left: a VM configured with "{{HOST_IP}}" is useless.
    $root = Split-Path -Parent $PSScriptRoot
    $text = [System.IO.File]::ReadAllText((Join-Path $root "cloud-init\$File")).Replace("`r`n", "`n")
    foreach ($key in $Values.Keys) { $text = $text.Replace('{{' + $key + '}}', [string]$Values[$key]) }
    if ($text -match '\{\{[A-Z_]+\}\}') { throw (T 'A placeholder was left unreplaced in {0}: {1}' $File $Matches[0]) }
    return $text
}

function Get-Sha256([string]$Path) {
    # SHA-256 of a file, in lower case. With .NET and not Get-FileHash, which in Windows PowerShell 5.1 is a function
    # of the Utility module and stops existing if the session inherits the module paths of PowerShell 7.
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::OpenRead($Path)
    try { return ([System.BitConverter]::ToString($sha.ComputeHash($stream)) -replace '-', '').ToLowerInvariant() }
    finally { $stream.Dispose(); $sha.Dispose() }
}

function Write-Utf8Text([string]$Path, [string]$Text, [bool]$WithBom) {
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($WithBom)))
}
