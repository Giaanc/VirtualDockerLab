<#
instalar-cliente-docker.ps1 - Instala el cliente de Docker sin Docker Desktop y lo deja configurado.
  - Con winget y solo para tu usuario: docker (CLI), buildx, compose y el almacen de credenciales de Windows.
  - Anota en ~/.docker/config.json donde estan buildx y compose (sin eso, "docker compose" da "unknown command").
Si ya tienes un docker.exe que funciona (por ejemplo, el de Docker Desktop), no hace falta ejecutarlo.
No requiere administrador. Compatible con Windows PowerShell 5.1. Solo ASCII.
#>
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'comun.ps1')

Write-Paso 'Cliente de Docker (winget)'
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    throw 'Falta winget ("Instalador de aplicacion", en Microsoft Store). Instalalo o instala el cliente de Docker a mano.'
}
$paquetes = 'Docker.DockerCLI', 'Docker.Buildx', 'Docker.DockerCompose', 'Docker.docker-credential-wincred'
foreach ($id in $paquetes) {
    $codigo = Invoke-Nativo 'winget' @('list', '--id', $id, '-e', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity')
    if ($codigo -eq 0) { Write-Nota "$id ya estaba instalado."; continue }
    Write-Nota "Instalando $id..."
    $codigo = Invoke-Nativo 'winget' @('install', '--id', $id, '-e', '--source', 'winget', '--scope', 'user',
                                       '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    if ($codigo -ne 0) { throw "winget no pudo instalar $id (codigo $codigo)." }
    Write-Hecho $id
}
Update-RutaDeProgramas

Write-Paso 'Configuracion del cliente'
# winget deja los paquetes en el perfil del usuario o, si se instalaron para todo el equipo, en Archivos de programa.
$bases = @((Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'), (Join-Path $env:ProgramFiles 'WinGet\Packages'))
$plugins = @()
foreach ($id in 'Docker.Buildx', 'Docker.DockerCompose') {
    $carpeta = $null
    foreach ($base in $bases) {
        if (-not $carpeta -and (Test-Path -LiteralPath $base)) {
            $carpeta = Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$id`_*" } | Select-Object -First 1
        }
    }
    if ($carpeta) { $plugins += $carpeta.FullName } else { Write-Aviso "No se encuentra la carpeta de $id; docker no vera ese complemento." }
}
$wincred = [bool](Get-Command docker-credential-wincred -ErrorAction SilentlyContinue)
$archivo = Join-Path $env:USERPROFILE '.docker\config.json'
if (Update-ConfigDocker -Ruta $archivo -CarpetasPlugins $plugins -UsarWincred $wincred) {
    Write-Hecho "$archivo actualizado (copia previa en config.json.docker-vm.bak si existia)"
} else {
    Write-Hecho "$archivo ya estaba bien"
}
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Aviso 'docker.exe aun no aparece en esta sesion. Abre una terminal nueva.'
}
