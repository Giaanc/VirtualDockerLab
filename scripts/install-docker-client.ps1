<#
install-docker-client.ps1 - Installs the Docker client without Docker Desktop and leaves it configured.
  - With winget and for your user only: docker (CLI), buildx, compose and the Windows credential store.
  - Records in ~/.docker/config.json where buildx and compose are (without that, "docker compose" gives "unknown command").
If you already have a docker.exe that works (for example, Docker Desktop's), there is no need to run it.
Does not require administrator. Compatible with Windows PowerShell 5.1. ASCII only.
#>
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

Write-Step (T 'Docker client (winget)')
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    throw (T 'winget is missing ("App Installer", in the Microsoft Store). Install it, or install the Docker client by hand.')
}
$packages = 'Docker.DockerCLI', 'Docker.Buildx', 'Docker.DockerCompose', 'Docker.docker-credential-wincred'
foreach ($id in $packages) {
    $code = Invoke-Native 'winget' @('list', '--id', $id, '-e', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity')
    if ($code -eq 0) { Write-Note (T '{0} was already installed.' $id); continue }
    Write-Note (T 'Installing {0}...' $id)
    $code = Invoke-Native 'winget' @('install', '--id', $id, '-e', '--source', 'winget', '--scope', 'user',
                                     '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    if ($code -ne 0) { throw (T 'winget could not install {0} (code {1}).' $id $code) }
    Write-Done $id
}
Update-UserPath

Write-Step (T 'Client configuration')
# winget leaves the packages in the user profile or, if they were installed for the whole machine, in Program Files.
$bases = @((Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'), (Join-Path $env:ProgramFiles 'WinGet\Packages'))
$plugins = @()
foreach ($id in 'Docker.Buildx', 'Docker.DockerCompose') {
    $folder = $null
    foreach ($base in $bases) {
        if (-not $folder -and (Test-Path -LiteralPath $base)) {
            $folder = Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$id`_*" } | Select-Object -First 1
        }
    }
    if ($folder) { $plugins += $folder.FullName } else { Write-Warn (T 'The folder of {0} was not found; docker will not see that plugin.' $id) }
}
$wincred = [bool](Get-Command docker-credential-wincred -ErrorAction SilentlyContinue)
$file = Join-Path $env:USERPROFILE '.docker\config.json'
if (Update-DockerConfig -Path $file -PluginFolders $plugins -UseWincred $wincred) {
    Write-Done (T '{0} updated (previous copy in config.json.docker-vm.bak, if there was one)' $file)
} else {
    Write-Done (T '{0} was already fine' $file)
}
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Warn (T 'docker.exe does not show up in this session yet. Open a new terminal.')
}
