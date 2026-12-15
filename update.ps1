<#
update.ps1 (VirtualDockerLab) - Fetches the most recent version of docker-vm from the repository and leaves it installed.
  1. Checks whether the repository has a newer version (VERSION file) and shows the changes.
  2. Asks; if accepted, runs "git pull" (fast-forward only: it never overwrites changes of yours).
  3. Closes the panel without shutting the VM down, builds and installs again, and opens the panel again.
It does not create or change the VM. Needs git and this folder to be a clone of the repository.

  powershell -ExecutionPolicy Bypass -File .\update.ps1              asks before updating
  powershell -ExecutionPolicy Bypass -File .\update.ps1 -Yes         updates without asking
  powershell -ExecutionPolicy Bypass -File .\update.ps1 -CheckOnly   only says whether there is a new version

Compatible with Windows PowerShell 5.1. ASCII only.
#>
param([switch]$Yes, [switch]$CheckOnly, [switch]$DownloadOnly, [switch]$Pause)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\common.ps1')
$root = $PSScriptRoot

function Exit-Script([int]$Code) {
    if ($Pause) { Write-Host ''; [void](Read-Host (T 'Press Enter to close')) }
    exit $Code
}
function Get-Version([string]$Text) {
    $v = $null
    if ("$Text".Trim() -match '^\d+(\.\d+){1,3}$' -and [version]::TryParse("$Text".Trim(), [ref]$v)) { return $v }
    return $null
}

try {
    Write-Step (T 'Look for a new version')
    $codeVersion = $null
    if (Test-Path -LiteralPath (Join-Path $root 'VERSION')) { $codeVersion = Get-Version (Get-Content -LiteralPath (Join-Path $root 'VERSION') -TotalCount 1) }
    if (-not $codeVersion) { throw (T 'Cannot read the version of the code (VERSION file).') }
    # What is really installed is in config.json; the code can be ahead if an update was left half done.
    $cfg = Get-SavedConfig
    $installed = $null
    if ($cfg -and $cfg.version) { $installed = Get-Version $cfg.version }
    if (-not $installed) { $installed = $codeVersion }
    if (-not (Get-Command git -ErrorAction SilentlyContinue) -or -not (Test-Path -LiteralPath (Join-Path $root '.git'))) {
        Write-Warn (T 'This folder is not a git clone (or git is missing): it cannot update itself.')
        Write-Note (T 'Download the repository again (https://github.com/{0}) over this folder and run install.ps1.' $script:Repository)
        Exit-Script 1
    }
    if ((Invoke-Native 'git' @('-C', $root, 'fetch', '--quiet', 'origin')) -ne 0) { throw (T 'git could not reach the repository (no network?).') }
    $branch = "$(Invoke-NativeOutput 'git' @('-C', $root, 'rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{u}'))".Trim()
    if (-not $branch) { $branch = 'origin/main' }
    $remoteFile = "$($branch):VERSION"
    $first = Invoke-NativeOutput 'git' @('-C', $root, 'show', $remoteFile) | Select-Object -First 1
    $remote = Get-Version "$first"
    if (-not $remote) { throw (T 'Could not read the published version ({0}).' $branch) }
    $mustDownload = ($remote -gt $codeVersion)
    $mustInstall = $mustDownload -or ($codeVersion -gt $installed)
    if (-not $mustInstall) {
        Write-Done (T 'You already have the latest version ({0}).' $installed)
        Exit-Script 0
    }
    if ($mustDownload) {
        Write-Done (T 'Installed: {0}    Published: {1}' $installed $remote)
        $changes = @(Invoke-NativeOutput 'git' @('-C', $root, 'log', '--no-merges', '--format=  - %s', "HEAD..$branch") | Select-Object -First 25)
        if ($changes.Count -gt 0) { Write-Host ''; Write-Host ('   ' + (T 'Changes:')); $changes | ForEach-Object { Write-Host "   $_" } }
    } else {
        Write-Done (T 'The code is already at version {0}, but the installed one is {1}: the install has to be finished.' $codeVersion $installed)
    }
    if ($CheckOnly) { Exit-Script 0 }

    if ($mustDownload) {
        $ownChanges = @(Invoke-NativeOutput 'git' @('-C', $root, 'status', '--porcelain', '--untracked-files=no'))
        if ($ownChanges.Count -gt 0) {
            Write-Warn (T 'You have changed files of the repository; not updating so as not to overwrite them:')
            $ownChanges | Select-Object -First 10 | ForEach-Object { Write-Note "  $_" }
            Write-Note (T 'Save or discard those changes (git stash, git checkout) and try again.')
            Exit-Script 1
        }
    }
    if (-not $Yes) {
        Write-Host ''
        $r = ''
        try { $r = Read-Host ('   ' + (T 'Update now? (y/N)')) } catch { }
        # The "yes" letter of the user's language, and "y" in any language.
        $yesLetter = [regex]::Escape((T 'y'))
        # As a string: with a redirected input that has run out Read-Host returns nothing, and "nothing" is not a "no"
        # for -notmatch (it would update without anybody having answered).
        if ("$r" -notmatch "^(y|$yesLetter)") { Write-Note (T 'Not updating.'); Exit-Script 0 }
    }

    if ($mustDownload) {
        Write-Step (T 'Download')
        if ((Invoke-Native 'git' @('-C', $root, 'merge', '--ff-only', '--quiet', $branch)) -ne 0) {
            throw (T 'git could not move forward to the published version (the local history has diverged from the repository''s).')
        }
        Write-Done (T 'Code at version {0}' $remote)
    }
    if ($DownloadOnly) { Exit-Script 0 }

    # The panel has open the files that must be rebuilt. Its process is closed without going through its normal
    # exit, which would shut the VM down: the VM stays running and the panel opens again at the end.
    $failure = $null
    try { & (Join-Path $root 'install.ps1') -SkipTest -ClosePanel } catch { $failure = $_.Exception.Message }

    # Whatever happens, if the VM is running it must be left with its panel.
    $cfg = Get-SavedConfig
    if ($cfg -and $cfg.vmrun -and (Test-VmRunning $cfg.vmrun $cfg.vmx)) {
        Write-Step (T 'Open the panel')
        & (Join-Path $root 'scripts\docker-vm.ps1') status
    }
    if ($failure) { throw (T 'the code was downloaded, but it could not be installed: {0} Run update.ps1 again to finish.' $failure) }
    Write-Host ''
    Write-Host (T 'Updated to version {0}.' $remote) -ForegroundColor Green
    Exit-Script 0
} catch {
    Write-Host ''
    Write-Host (T 'Could not update: {0}' $_.Exception.Message) -ForegroundColor Red
    Exit-Script 1
}
