<#
configurar-windows.ps1 - Conecta Windows con la VM ya creada. No requiere administrador y se puede repetir.
  1. Guarda la configuracion en %LOCALAPPDATA%\docker-vm\config.json
  2. Alias SSH (docker-vm y docker-vm-panel) y encendido automatico en ~/.ssh/config
  3. Contexto de Docker "docker-vm" (ssh://docker-vm), que queda activo
  4. Tarea programada que abre el panel, y aspecto de su consola
  5. Accesos directos en el escritorio (opcional)
Antes hay que haber compilado (scripts\compilar.ps1). Lo normal es no llamarlo a mano: lo hace instalar.ps1.
Compatible con Windows PowerShell 5.1. Solo ASCII.
#>
param(
    [Parameter(Mandatory = $true)][string]$Vmx,
    [string]$Ip,
    [switch]$NoActivarContexto,
    [switch]$ActivarContexto,
    [switch]$AccesosDirectos,
    [switch]$SinAvisoDeVersiones
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'comun.ps1')
$raiz = Split-Path -Parent $PSScriptRoot

$vmware = Get-VMware
$red = Get-RedNat
if (-not $Ip) { $Ip = $red.VmPorDefecto }
if (-not (Test-Ip $Ip)) { throw "IP no valida: $Ip" }
if (-not (Test-Path -LiteralPath $Vmx)) { throw "No existe $Vmx" }
$Vmx = (Resolve-Path -LiteralPath $Vmx).ProviderPath
$lanzador = Join-Path $raiz 'bin\iniciar-minimizado.exe'
$panel = Join-Path $raiz 'panel\app\panel-docker-vm.exe'
$encender = Join-Path $raiz 'scripts\docker-vm.ps1'
if (-not (Test-Path -LiteralPath $lanzador) -or -not (Test-Path -LiteralPath $panel)) {
    throw 'Faltan los compilados. Ejecuta antes scripts\compilar.ps1.'
}

# ---------------------------------------------------------------- 1. configuracion
Write-Paso 'Configuracion'
if (-not (Test-Path -LiteralPath $script:CarpetaDatos)) { New-Item -ItemType Directory -Path $script:CarpetaDatos | Out-Null }
$cfg = [ordered]@{
    vmrun       = $vmware.Vmrun
    vmx         = $Vmx
    ip          = $Ip
    ipAnfitrion = $red.Anfitrion
    instalacion = $raiz
    # De donde se lee si hay una version nueva (archivo VERSION de la rama main), y si se mira o no.
    repositorio = $script:Repositorio
    buscarActualizaciones = (-not $SinAvisoDeVersiones)
    # Si el contexto de Docker "docker-vm" se deja como activo al instalar o actualizar.
    activarContexto = (-not $NoActivarContexto)
    # La version que queda instalada (la del codigo puede ir por delante si una actualizacion se quedo a medias).
    version = ''
}
$archivoVersion = Join-Path $raiz 'VERSION'
if (Test-Path -LiteralPath $archivoVersion) { $cfg.version = "$(Get-Content -LiteralPath $archivoVersion -TotalCount 1)".Trim() }
# Lo que el usuario hubiera decidido antes se respeta al reinstalar.
$previa = Get-ConfigGuardada
if ($previa) {
    if (-not $PSBoundParameters.ContainsKey('SinAvisoDeVersiones') -and $previa.PSObject.Properties['buscarActualizaciones']) { $cfg.buscarActualizaciones = [bool]$previa.buscarActualizaciones }
    if ($previa.PSObject.Properties['urlVersion'] -and $previa.urlVersion) { $cfg.urlVersion = $previa.urlVersion }
    if (-not $NoActivarContexto -and -not $ActivarContexto -and $previa.PSObject.Properties['activarContexto']) { $cfg.activarContexto = [bool]$previa.activarContexto }
}
# La configuracion se escribe al final, cuando todo lo demas ha salido bien: asi "version" dice la verdad.
$activar = [bool]$cfg.activarContexto

# ---------------------------------------------------------------- 2. SSH
Write-Paso 'Alias SSH y encendido automatico'
[void](Initialize-ClaveSsh)
$archivoSsh = Join-Path $env:USERPROFILE '.ssh\config'
[void](Update-ConfigSsh -Ruta $archivoSsh -Bloque (Get-BloqueSsh $Ip $encender))
Write-Hecho "$archivoSsh (alias $($script:AliasSsh) y $($script:AliasPanel); copia previa en config.docker-vm.bak)"

# ---------------------------------------------------------------- 3. Docker
Write-Paso 'Contexto de Docker'
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Aviso 'No se encontro el cliente de Docker (docker.exe): no se crea el contexto.'
    Write-Nota  '  Instalalo (scripts\instalar-cliente-docker.ps1) y vuelve a ejecutar instalar.ps1 -VmxExistente <ruta del .vmx>.'
} else {
    $contextos = @(& docker context ls --format '{{.Name}}')
    if ($contextos -notcontains 'docker-vm') {
        & docker context create docker-vm --description 'Docker Engine en la VM de VMware' --docker 'host=ssh://docker-vm' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'No se pudo crear el contexto de Docker.' }
    }
    if (-not $activar) {
        Write-Hecho 'Contexto "docker-vm" creado. Para usarlo:  docker context use docker-vm'
    } else {
        & docker context use docker-vm | Out-Null
        Write-Hecho 'Contexto "docker-vm" activo: los comandos docker de este usuario van a la VM.'
    }
}

# ---------------------------------------------------------------- 4. panel
Write-Paso 'Panel (tarea programada y aspecto de la consola)'
# El panel se abre con una tarea programada para que no dependa del proceso que encendio la VM.
# /devolver-foco mantiene vivo el lanzador unos segundos: si termina al instante, la consola nueva se queda con
# el foco del teclado aunque nazca minimizada.
$conhost = Join-Path $env:WINDIR 'System32\conhost.exe'
$argumentos = '/titulo:docker-vm /devolver-foco:3000 "{0}" "{1}"' -f $conhost, $panel
$accion = New-ScheduledTaskAction -Execute $lanzador -Argument $argumentos
$usuario = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$principal = New-ScheduledTaskPrincipal -UserId $usuario -LogonType Interactive -RunLevel Limited
$ajustes = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
Register-ScheduledTask -TaskName $script:NombreTarea -Action $accion -Principal $principal -Settings $ajustes `
    -Description 'Abre minimizado el panel de la VM de Docker. La ejecuta docker-vm.ps1 al encender la VM.' -Force | Out-Null
Write-Hecho "Tarea programada `"$($script:NombreTarea)`""

# La consola clasica toma su aspecto de HKCU\Console\<titulo inicial>. Consolas, porque sus lineas de recuadro
# se unen (con Cascadia quedan punteadas en la consola clasica). Paleta Tokyo Night. Colores en 0x00BBGGRR.
if (-not (Test-Path -LiteralPath $script:ClaveConsola)) { New-Item -Path $script:ClaveConsola -Force | Out-Null }
$paleta = 0x261b1a, 0xf7a27a, 0x6ace9e, 0xffcf7d, 0x8e76f7, 0xf79abb, 0x68afe0, 0xd6b1a9,
          0x684841, 0xf7a27a, 0x6ace9e, 0xffcf7d, 0x8e76f7, 0xf79abb, 0x68afe0, 0xf5cac0
for ($i = 0; $i -lt 16; $i++) {
    Set-ItemProperty -LiteralPath $script:ClaveConsola -Name ('ColorTable{0:00}' -f $i) -Value $paleta[$i] -Type DWord
}
$valores = [ordered]@{
    FontFamily = 0x36; FontWeight = 400; FontSize = 0x00120000          # TrueType, normal, 18 px
    WindowSize = 0x00240084; ScreenBufferSize = 0x00240084              # 132 columnas x 36 filas
    ScreenColors = 0x07; PopupColors = 0xF5; CursorSize = 25
    QuickEdit = 0; InsertMode = 1; VirtualTerminalLevel = 1
}
foreach ($n in $valores.Keys) { Set-ItemProperty -LiteralPath $script:ClaveConsola -Name $n -Value $valores[$n] -Type DWord }
Set-ItemProperty -LiteralPath $script:ClaveConsola -Name 'FaceName' -Value 'Consolas' -Type String
Write-Hecho 'Aspecto de la consola del panel'

# ---------------------------------------------------------------- 5. accesos directos
if ($AccesosDirectos) {
    Write-Paso 'Accesos directos'
    $escritorio = [Environment]::GetFolderPath('Desktop')
    $shell = New-Object -ComObject WScript.Shell
    foreach ($a in @(@('Encender', 'encender'), @('Apagar', 'apagar'), @('Estado', 'estado'))) {
        $lnk = $shell.CreateShortcut((Join-Path $escritorio "Docker VM - $($a[0]).lnk"))
        $lnk.TargetPath = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $lnk.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" {1} -Pausa' -f $encender, $a[1]
        $lnk.IconLocation = (Join-Path $raiz 'panel\iconos\docker-vm-encendida.ico')
        $lnk.Save()
    }
    Write-Hecho 'Docker VM - Encender / Apagar / Estado, en el escritorio'
}

# Con BOM para que Windows PowerShell 5.1 lea bien las rutas con acentos.
Write-TextoUtf8 $script:ArchivoCfg (($cfg | ConvertTo-Json) + "`r`n") $true
Write-Hecho $script:ArchivoCfg

Write-Host ''
Write-Host 'Windows quedo conectado con la VM.' -ForegroundColor Green
Write-Nota  'Los puertos que publiquen los contenedores estan en la IP de la VM, no en localhost.'
Write-Nota  ("Para usar el nombre host.docker.internal desde Windows, en una consola de administrador:  " + (Join-Path $raiz 'scripts\hosts-docker.ps1'))
