<#
instalar.ps1 (vmdock) - Instala docker-vm: Docker Engine dentro de una VM de VMware Workstation que se enciende sola
al usar "docker" y se apaga desde un panel en la barra de tareas. Sin Docker Desktop, sin WSL2 y sin Hyper-V.

Uso (PowerShell normal, sin administrador):
  powershell -ExecutionPolicy Bypass -File .\instalar.ps1
  powershell -ExecutionPolicy Bypass -File .\instalar.ps1 -CarpetaVm D:\VMs -Cpus 8 -MemoriaMb 16384 -DiscoGb 120
  powershell -ExecutionPolicy Bypass -File .\instalar.ps1 -VmxExistente D:\VMs\docker-vm\docker-vm.vmx

Parametros:
  -CarpetaVm          donde crear la VM (por defecto, "Virtual Machines" en tu carpeta de usuario)
  -Cpus -MemoriaMb -DiscoGb   tamano de la VM (por defecto 4, 8192 y 60)
  -Ip                 IP fija de la VM dentro de la red NAT de VMware (por defecto, la .10 de esa red)
  -Ubuntu             version LTS de Ubuntu para la VM, por ejemplo 24.04 (por defecto, la mas reciente con soporte)
  -VmxExistente       no crea la VM: conecta Windows con una creada antes por este mismo instalador
  -InstalarCliente    instala con winget el cliente de Docker (CLI, buildx y compose), sin Docker Desktop
  -AccesosDirectos    crea "Docker VM - Encender / Apagar / Estado" en el escritorio
  -NoActivarContexto  crea el contexto de Docker "docker-vm" pero no lo deja como activo (se recuerda)
  -ActivarContexto    deshace un -NoActivarContexto anterior
  -SinAvisoDeVersiones  el panel no mirara en internet si hay una version nueva de este proyecto
  -SinPrueba          no ejecuta la prueba final (que enciende la VM)

Se puede repetir (por ejemplo tras un git pull): si ya hay una VM instalada se reutiliza y solo se rehace lo de Windows.
Compatible con Windows PowerShell 5.1. Solo ASCII.
#>
param(
    [string]$CarpetaVm,
    [int]$Cpus = 4,
    [int]$MemoriaMb = 8192,
    [int]$DiscoGb = 60,
    [string]$Ip,
    [string]$Ubuntu,
    [string]$VmxExistente,
    [switch]$InstalarCliente,
    [switch]$AccesosDirectos,
    [switch]$NoActivarContexto,
    [switch]$ActivarContexto,   # deshace un -NoActivarContexto anterior, que se recuerda
    [switch]$SinAvisoDeVersiones,
    [switch]$SinPrueba,
    [switch]$CerrarPanel   # uso interno de actualizar.ps1: cierra el panel sin apagar la VM para poder recompilar
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\comun.ps1')
$scripts = Join-Path $PSScriptRoot 'scripts'

# ---------------------------------------------------------------- requisitos
Write-Paso 'Requisitos'
$vmware = Get-VMware
Write-Hecho "VMware Workstation: $($vmware.Carpeta)"
$red = Get-RedNat
# Repetir la instalacion: si no se indica otra cosa, se sigue con la VM que ya estaba instalada.
$previa = Get-ConfigGuardada
if (-not $VmxExistente -and $previa -and $previa.vmx -and (Test-Path -LiteralPath $previa.vmx)) {
    $VmxExistente = $previa.vmx
    Write-Nota "Ya hay una VM instalada y se reutiliza: $VmxExistente"
}
if ($VmxExistente -and -not $Ip) {
    if (-not (Test-Path -LiteralPath $VmxExistente)) { throw "No existe $VmxExistente" }
    $Ip = Get-IpDeVmx $VmxExistente
    if (-not $Ip -and $previa -and $previa.vmx -eq $VmxExistente) { $Ip = $previa.ip }
    if (-not $Ip) { throw "No se pudo saber la IP de esa VM. Indicala con -Ip." }
}
if (-not $Ip) { $Ip = $red.VmPorDefecto }
foreach ($c in 'ssh', 'ssh-keygen', 'curl.exe') {
    if (-not (Get-Command $c -ErrorAction SilentlyContinue)) { throw "Falta $c. En Windows 10 y 11 viene con el sistema (Caracteristicas opcionales > Cliente OpenSSH)." }
}
if (-not (Get-Command dotnet -ErrorAction SilentlyContinue) -or -not (@(& dotnet --list-sdks) -match '^10\.')) {
    throw 'Falta el SDK de .NET 10, necesario para compilar el panel:  winget install Microsoft.DotNet.SDK.10'
}
Write-Hecho 'OpenSSH, curl y SDK de .NET 10'
if ($InstalarCliente) { & (Join-Path $scripts 'instalar-cliente-docker.ps1') }
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Aviso 'No esta el cliente de Docker (docker.exe). La instalacion sigue, pero sin el no hay contexto ni prueba final.'
    Write-Nota  '  Para instalarlo sin Docker Desktop, repite con -InstalarCliente (o ejecuta scripts\instalar-cliente-docker.ps1).'
}

# ---------------------------------------------------------------- compilar
& (Join-Path $scripts 'compilar.ps1') -CerrarPanel:$CerrarPanel

# ---------------------------------------------------------------- VM
if ($VmxExistente) {
    if (-not (Test-Path -LiteralPath $VmxExistente)) { throw "No existe $VmxExistente" }
    $vmx = (Resolve-Path -LiteralPath $VmxExistente).ProviderPath
    Write-Paso 'VM'
    Write-Hecho "Se usa la VM existente: $vmx"
    # Una VM ya creada solo acepta la clave con la que se creo: fabricar otra no serviria de nada.
    if (-not (Test-Path -LiteralPath $script:ClaveSsh)) {
        throw ("Falta la clave SSH $($script:ClaveSsh), que es la unica que acepta esa VM. Recuperala de una copia, " +
               "o borra la VM y crea otra con instalar.ps1.")
    }
    [void](Initialize-ClaveSsh)
} else {
    Write-Paso 'Clave SSH'
    $clavePublica = Initialize-ClaveSsh
    Write-Hecho $script:ClaveSsh
    # No en Documentos: suele estar sincronizada con OneDrive y un disco virtual no debe estarlo.
    if (-not $CarpetaVm) { $CarpetaVm = Join-Path $env:USERPROFILE 'Virtual Machines' }
    $crear = @{ Carpeta = $CarpetaVm; ClavePublica = $clavePublica; Ip = $Ip; Cpus = $Cpus; MemoriaMb = $MemoriaMb; DiscoGb = $DiscoGb }
    if ($Ubuntu) { $crear.Ubuntu = $Ubuntu }
    $vmx = & (Join-Path $scripts 'crear-vm.ps1') @crear | Select-Object -Last 1
    if (-not $vmx -or -not (Test-Path -LiteralPath $vmx)) { throw 'No se pudo crear la VM.' }
}

# ---------------------------------------------------------------- Windows
$parametros = @{ Vmx = $vmx; Ip = $Ip }
if ($AccesosDirectos) { $parametros.AccesosDirectos = $true }
if ($NoActivarContexto -and $ActivarContexto) { throw 'Indica -NoActivarContexto o -ActivarContexto, no los dos.' }
if ($NoActivarContexto) { $parametros.NoActivarContexto = $true }
if ($ActivarContexto) { $parametros.ActivarContexto = $true }
if ($PSBoundParameters.ContainsKey('SinAvisoDeVersiones')) { $parametros.SinAvisoDeVersiones = [bool]$SinAvisoDeVersiones }
& (Join-Path $scripts 'configurar-windows.ps1') @parametros

# ---------------------------------------------------------------- prueba
$instalada = Get-ConfigGuardada
if (-not $SinPrueba -and $instalada -and $instalada.activarContexto -and (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Paso 'Prueba: docker version (enciende la VM; la primera vez tarda unos 15 s)'
    $reloj = [System.Diagnostics.Stopwatch]::StartNew()
    $version = & docker version --format '{{.Server.Version}}'
    if ($LASTEXITCODE -eq 0 -and $version) {
        Write-Hecho ("Docker Engine $version respondio en {0:N0} s." -f $reloj.Elapsed.TotalSeconds)
        Write-Nota  'El panel "docker-vm" quedo minimizado en la barra de tareas. Cerrarlo (o Ctrl+C en el) apaga la VM.'
    } else {
        Write-Aviso 'docker no pudo hablar con la VM. Mira "Solucion de problemas" en el README.'
    }
}

Write-Host ''
Write-Host 'Instalacion terminada.' -ForegroundColor Green
