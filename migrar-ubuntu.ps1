<#
migrar-ubuntu.ps1 (vmdock) - Sube la VM a la siguiente version LTS de Ubuntu, con una instantanea de VMware como red de seguridad.

  1. Comprueba que hay una LTS mas nueva que la de la VM y espacio suficiente.
  2. Apaga la VM y toma una instantanea.
  3. La enciende y actualiza Ubuntu sin preguntas (do-release-upgrade). Vuelve a poner el repositorio de Docker.
  4. Reinicia y comprueba: version de Ubuntu, Docker funcionando y las mismas imagenes, contenedores y volumenes.
  5. Si todo esta bien, la VM queda migrada y la instantanea se conserva unos dias por si acaso.
     Si algo falla, se vuelve a la instantanea: la VM queda exactamente como estaba.

Tarda entre 15 y 45 minutos y descarga entre 1 y 2 GB. Los contenedores se detienen mientras dura.
Cada ejecucion sube una version LTS (de 24.04 a 26.04, por ejemplo).

  powershell -ExecutionPolicy Bypass -File .\migrar-ubuntu.ps1                     pregunta antes de empezar
  powershell -ExecutionPolicy Bypass -File .\migrar-ubuntu.ps1 -SoloComprobar      solo dice si hay una LTS mas nueva
  powershell -ExecutionPolicy Bypass -File .\migrar-ubuntu.ps1 -BorrarInstantanea  borra la instantanea de una migracion anterior
  -Si   no pregunta        -Vmx, -Ip   otra VM distinta de la instalada

No requiere administrador. Compatible con Windows PowerShell 5.1. Solo ASCII.
#>
param([switch]$Si, [switch]$SoloComprobar, [switch]$BorrarInstantanea, [string]$Vmx, [string]$Ip, [int]$EsperaMinutos = 90)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\comun.ps1')
# Un error no previsto se dice en una linea, sin el volcado de PowerShell.
trap { Write-Host ''; Write-Host "migrar-ubuntu: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }

$prefijo = 'docker-vm antes de migrar'
$cfg = Get-ConfigGuardada
if (-not $Vmx) { if ($cfg) { $Vmx = $cfg.vmx } }
if (-not $Ip)  { if ($cfg) { $Ip = $cfg.ip } }
if (-not $Vmx -or -not (Test-Path -LiteralPath $Vmx)) { throw 'No se sabe que VM migrar: instala primero (instalar.ps1) o indica -Vmx y -Ip.' }
if (-not $Ip) { $Ip = Get-IpDeVmx $Vmx }
if (-not (Test-Ip "$Ip")) { throw 'No se sabe la IP de la VM: indica -Ip.' }
$vmware = Get-VMware
$vmrun = $vmware.Vmrun

function Invoke-Vmrun([string[]]$Argumentos) { return (Invoke-Nativo $vmrun (@('-T', 'ws') + $Argumentos)) }
function Test-Encendida { return (Test-VmEncendida $vmrun $Vmx) }
function Get-Instantaneas { return @(Invoke-NativoSalida $vmrun @('-T', 'ws', 'listSnapshots', $Vmx) | Where-Object { $_ -like "$prefijo*" }) }
$sshOpc = @('-F', 'none', '-i', $script:ClaveSsh, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8',
            '-o', 'StrictHostKeyChecking=accept-new', '-o', 'UserKnownHostsFile=~/.ssh/known_hosts_docker-vm', '-o', 'LogLevel=ERROR',
            '-o', 'ServerAliveInterval=5', '-o', 'ServerAliveCountMax=3')   # una conexion muda no debe colgar el script
function Invoke-EnVm([string]$Orden) {
    # Ejecuta una orden (sh) dentro de la VM. Devuelve su salida, linea a linea; el codigo queda en $LASTEXITCODE.
    # Va codificada en base64: Windows PowerShell 5.1 pierde las comillas dobles de los argumentos que pasa a ssh.
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Orden.Replace("`r`n", "`n")))
    return (Invoke-NativoSalida 'ssh' ($sshOpc + @("$($script:UsuarioVm)@$Ip", "echo $b64 | base64 -d | sh")))
}
function Wait-Ssh([int]$Segundos) {
    $r = [System.Diagnostics.Stopwatch]::StartNew()
    while ($r.Elapsed.TotalSeconds -lt $Segundos) {
        [void](Invoke-EnVm 'true'); if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Seconds 3
    }
    return $false
}
function Stop-Vm([string]$Modo) {
    [void](Invoke-Vmrun @('stop', $Vmx, $Modo))
    $r = [System.Diagnostics.Stopwatch]::StartNew()
    while ($r.Elapsed.TotalSeconds -lt 240 -and (Test-Encendida)) { Start-Sleep -Seconds 2 }
    if (Test-Encendida) { [void](Invoke-Vmrun @('stop', $Vmx, 'hard')); Start-Sleep -Seconds 3 }
}
function Start-Vm {
    if ((Invoke-Vmrun @('start', $Vmx, 'nogui')) -ne 0 -and -not (Test-Encendida)) { throw 'VMware no pudo encender la VM.' }
    if (-not (Wait-Ssh 180)) { throw 'La VM no respondio por SSH tras encenderla.' }
}
function Wait-Docker([int]$Segundos) {
    # Tras un arranque (y mas tras subir de version) Docker puede tardar en estar listo.
    $r = [System.Diagnostics.Stopwatch]::StartNew()
    while ($r.Elapsed.TotalSeconds -lt $Segundos) {
        if ("$(Invoke-EnVm 'systemctl is-active docker' | Select-Object -First 1)".Trim() -eq 'active') { return $true }
        Start-Sleep -Seconds 4
    }
    return $false
}
function Get-Estado {
    # Version de Ubuntu y cuanto hay en Docker: lo que tiene que seguir igual tras migrar.
    $t = "$(Invoke-EnVm 'echo "$(lsb_release -rs) $(docker images -q 2>/dev/null | sort -u | wc -l) $(docker ps -aq 2>/dev/null | wc -l) $(docker volume ls -q 2>/dev/null | wc -l) $(systemctl is-active docker)"')".Trim() -split '\s+'
    if ($t.Count -lt 5) { throw 'No se pudo consultar el estado de la VM.' }
    return [pscustomobject]@{ Ubuntu = $t[0]; Imagenes = [int]$t[1]; Contenedores = [int]$t[2]; Volumenes = [int]$t[3]; Docker = $t[4] }
}

# ---------------------------------------------------------------- borrar una instantanea anterior
if ($BorrarInstantanea) {
    $hay = Get-Instantaneas
    if ($hay.Count -eq 0) { Write-Nota 'No hay instantaneas de migracion.'; exit 0 }
    if (Test-Encendida) { Write-Nota 'Se apaga la VM para borrar la instantanea.'; Stop-Vm 'soft' }
    foreach ($s in $hay) {
        if ((Invoke-Vmrun @('deleteSnapshot', $Vmx, $s)) -eq 0) { Write-Hecho "Instantanea borrada: $s" } else { Write-Aviso "No se pudo borrar: $s" }
    }
    exit 0
}

# ---------------------------------------------------------------- 1. comprobar
Write-Paso 'Comprobar'
$estabaEncendida = Test-Encendida
if (-not $estabaEncendida) { Write-Nota 'Se enciende la VM para consultarla.'; Start-Vm }
elseif (-not (Wait-Ssh 30)) { throw 'La VM esta encendida pero no responde por SSH.' }
$antes = Get-Estado
$objetivo = Get-UbuntuLts ''
Write-Hecho "La VM tiene Ubuntu $($antes.Ubuntu). La LTS mas reciente es la $($objetivo.Version)."
if ([version]$antes.Ubuntu -ge [version]$objetivo.Version) {
    Write-Hecho 'No hay nada que migrar.'
    if (-not $estabaEncendida) { Stop-Vm 'soft' }
    exit 0
}
$oferta = "$(Invoke-EnVm 'do-release-upgrade -c 2>&1 | tail -3')"
if ($oferta -notmatch 'New release') {
    Write-Aviso "Ubuntu todavia no ofrece la actualizacion desde la $($antes.Ubuntu): $oferta"
    if (-not $estabaEncendida) { Stop-Vm 'soft' }
    exit 0
}
if ($SoloComprobar) { Write-Nota 'Para migrar, ejecuta este script sin -SoloComprobar.'; if (-not $estabaEncendida) { Stop-Vm 'soft' }; exit 0 }

function Exit-SinEmpezar([string]$Mensaje, [bool]$DejarEncendida = $false) {
    # No se ha cambiado nada: se explica por que no se empieza y la VM queda como estaba.
    Write-Host ''
    Write-Host "No se migra: $Mensaje" -ForegroundColor Red
    if (-not $estabaEncendida -and -not $DejarEncendida) { Stop-Vm 'soft' }
    exit 1
}
$enCurso = "$(Invoke-EnVm 'systemctl is-active docker-vm-migrar-preparar docker-vm-migrar-subir 2>/dev/null | grep -c "^activ"' | Select-Object -Last 1)".Trim()
if ($enCurso -match '^[1-9]') {
    Exit-SinEmpezar 'dentro de la VM ya hay una migracion en marcha. Espera a que termine, o vuelve a la instantanea desde VMware (VM > Instantanea > Revertir).' $true
}
$restos = @(Get-Instantaneas)
if ($restos.Count -gt 0) {
    Exit-SinEmpezar ("hay una instantanea de una migracion anterior: `"$($restos[0])`". Si aquella termino bien, borrala antes con " +
                     "migrar-ubuntu.ps1 -BorrarInstantanea. Si quedo a medias, vuelve a ella desde VMware (VM > Instantanea > Revertir) y borrala despues.")
}

$libreVm = [int]("$(Invoke-EnVm 'df --output=avail -BG / | tail -1')" -replace '[^0-9]', '')
$unidad = (Split-Path -Qualifier $Vmx)
$libreHost = [math]::Floor((Get-PSDrive -Name $unidad.TrimEnd(':')).Free / 1GB)
Write-Nota "Espacio libre: $libreVm GB dentro de la VM, $libreHost GB en $unidad"
if ($libreVm -lt 8) { Exit-SinEmpezar 'hacen falta al menos 8 GB libres dentro de la VM.' }
if ($libreHost -lt 15) { Exit-SinEmpezar "hacen falta al menos 15 GB libres en $unidad para la instantanea." }
Write-Nota "Docker ahora: $($antes.Imagenes) imagenes, $($antes.Contenedores) contenedores, $($antes.Volumenes) volumenes."
if (-not $Si) {
    Write-Host ''
    Write-Host "   Se va a subir la VM de Ubuntu $($antes.Ubuntu) a la siguiente LTS. Tarda entre 15 y 45 minutos, descarga 1-2 GB y"
    Write-Host '   detiene los contenedores mientras dura. Antes se toma una instantanea para poder volver atras.'
    $r = ''
    try { $r = Read-Host '   Empezar? (s/N)' } catch { }
    if ($r -notmatch '^[sSyY]') { Write-Nota 'No se migra.'; if (-not $estabaEncendida) { Stop-Vm 'soft' }; exit 0 }
}

# ---------------------------------------------------------------- 2. instantanea
Write-Paso 'Instantanea'
# Marca para docker-vm.ps1: mientras dure, ningun comando docker debe encender esta VM ni abrir su panel.
$marcaMigrando = $null
if ($cfg -and $cfg.vmx -and (Get-RutaNormal $cfg.vmx) -eq (Get-RutaNormal $Vmx)) {
    $marcaMigrando = Join-Path $script:CarpetaDatos 'migrando.txt'
    # Lleva el identificador de este proceso: si el script muere sin limpiar (se cierra su ventana), la marca deja de valer.
    Write-TextoUtf8 $marcaMigrando "$PID`r`n" $false
}
Stop-Vm 'soft'
# El panel se cierra solo al ver la VM apagada. Durante la migracion la VM se enciende sin el: esta ventana es el aviso.
$instantanea = "$prefijo ($(Get-Date -Format 'yyyy-MM-dd HH.mm'))"
if ((Invoke-Vmrun @('snapshot', $Vmx, $instantanea)) -ne 0) {
    if ($marcaMigrando) { Remove-Item -LiteralPath $marcaMigrando -Force -ErrorAction SilentlyContinue }
    throw 'VMware no pudo tomar la instantanea. No se ha cambiado nada.'
}
Write-Hecho $instantanea

function Undo-Migracion([string]$Motivo) {
    # Vuelve a la instantanea: la VM queda exactamente como estaba antes de empezar.
    Write-Host ''
    Write-Host "La migracion no termino: $Motivo" -ForegroundColor Red
    try {
        $registro = Join-Path $script:CarpetaDatos 'migracion-fallida.log'
        $salida = Invoke-EnVm 'sudo tail -200 /var/log/docker-vm-migrar.log 2>/dev/null'
        if ($salida) {
            if (-not (Test-Path -LiteralPath $script:CarpetaDatos)) { New-Item -ItemType Directory -Path $script:CarpetaDatos | Out-Null }
            Write-TextoUtf8 $registro (($salida -join "`r`n") + "`r`n") $false
            Write-Nota "Registro guardado en $registro"
        }
    } catch { }
    Write-Paso 'Volver a la instantanea'
    if (Test-Encendida) { [void](Invoke-Vmrun @('stop', $Vmx, 'hard')); Start-Sleep -Seconds 3 }
    if ((Invoke-Vmrun @('revertToSnapshot', $Vmx, $instantanea)) -ne 0) {
        Write-Aviso "VMware no pudo volver a la instantanea. Hazlo a mano en VMware: VM > Instantanea > Revertir a `"$instantanea`"."
        return
    }
    [void](Invoke-Vmrun @('deleteSnapshot', $Vmx, $instantanea))
    Write-Hecho "La VM vuelve a estar como antes (Ubuntu $($antes.Ubuntu)), apagada."
}

$exito = $false
$motivo = 'se interrumpio (Ctrl+C o cierre)'
try {
    # ------------------------------------------------------------ 3. actualizar
    Start-Vm
    $guion = @'
#!/bin/sh
# Lo deja migrar-ubuntu.ps1. Uso: docker-vm-migrar preparar | subir
#   preparar  instala todas las actualizaciones pendientes de la version actual
#   subir     sube a la siguiente LTS sin preguntas y repone el repositorio de Docker
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
OPC="-o DPkg::Lock::Timeout=900 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold"
FASE="$1"
mkdir -p /var/lib/docker-vm
rm -f "/var/lib/docker-vm/migracion.$FASE"
{
  echo "=== $(date -Is) inicio de $FASE"
  systemctl stop docker-vm-actualizar.timer docker-vm-actualizar.service 2>/dev/null
  dpkg --configure -a
  case "$FASE" in
    preparar)
      apt-get $OPC update && apt-get $OPC -y dist-upgrade
      RC=$?
      ;;
    subir)
      do-release-upgrade -f DistUpgradeViewNonInteractive
      RC=$?
      if [ $RC -eq 0 ]; then
        # Por si una actualizacion periodica dejo retenidos los paquetes de Docker.
        apt-mark unhold docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null 2>&1
        rm -f /var/lib/docker-vm/docker-retenido /var/lib/docker-vm/docker-pendiente
        # La actualizacion desactiva los repositorios de terceros: se repone el de Docker para la version nueva.
        echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" > /etc/apt/sources.list.d/docker.list
        rm -f /etc/apt/sources.list.d/docker.list.distUpgrade /etc/apt/sources.list.d/docker.list.save
        apt-get $OPC update && apt-get $OPC -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
        RC=$?
      fi
      ;;
    *) RC=64 ;;
  esac
  echo "=== $(date -Is) fin de $FASE (codigo $RC)"
  echo $RC > "/var/lib/docker-vm/migracion.$FASE"
} >> /var/log/docker-vm-migrar.log 2>&1
'@
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($guion.Replace("`r`n", "`n")))
    [void](Invoke-EnVm "echo $b64 | base64 -d | sudo tee /usr/local/sbin/docker-vm-migrar >/dev/null && sudo chmod 755 /usr/local/sbin/docker-vm-migrar")
    if ($LASTEXITCODE -ne 0) { throw 'No se pudo preparar la actualizacion dentro de la VM.' }

    function Invoke-Fase([string]$Fase, [int]$Minutos) {
        # Lanza una fase dentro de la VM como unidad de systemd (no depende de la conexion SSH, que puede caerse
        # durante el proceso) y espera a que deje su codigo de salida.
        [void](Invoke-EnVm "sudo rm -f /var/lib/docker-vm/migracion.$Fase; sudo systemctl reset-failed docker-vm-migrar-$Fase 2>/dev/null; sudo systemd-run --unit=docker-vm-migrar-$Fase --collect --quiet /usr/local/sbin/docker-vm-migrar $Fase")
        if ($LASTEXITCODE -ne 0) { throw "No se pudo lanzar la fase '$Fase' dentro de la VM." }
        $reloj = [System.Diagnostics.Stopwatch]::StartNew()
        $ultima = ''
        while ($reloj.Elapsed.TotalMinutes -lt $Minutos) {
            Start-Sleep -Seconds 15
            if (-not (Test-Encendida)) { throw "La VM se apago durante la fase '$Fase'." }
            # Durante la actualizacion SSH puede no contestar a ratos: no es un fallo.
            $lineas = @(Invoke-EnVm "cat /var/lib/docker-vm/migracion.$Fase 2>/dev/null || echo pendiente; tail -1 /var/log/docker-vm-migrar.log 2>/dev/null | cut -c1-100" | ForEach-Object { "$_".Trim() })
            if ($lineas.Count -gt 0 -and $lineas[0] -match '^\d+$') {
                if ([int]$lineas[0] -ne 0) { throw "La fase '$Fase' termino con error (codigo $($lineas[0]))." }
                return $reloj.Elapsed.TotalMinutes
            }
            if ($lineas.Count -gt 1 -and $lineas[1] -and $lineas[1] -ne $ultima) { Write-Nota ("{0,3:N0} min  {1}" -f $reloj.Elapsed.TotalMinutes, $lineas[1]); $ultima = $lineas[1] }
        }
        throw "La fase '$Fase' no termino en $Minutos minutos."
    }

    Write-Paso 'Instalar las actualizaciones pendientes de la version actual'
    $m = Invoke-Fase 'preparar' 30
    Write-Hecho ("Hecho en {0:N0} min. Se reinicia la VM: Ubuntu no sube de version con un reinicio pendiente." -f $m)
    Stop-Vm 'soft'
    Start-Vm
    # Lo que tiene que seguir ahi al final se cuenta ahora, tras un reinicio: los contenedores temporales (--rm)
    # y sus volumenes desaparecen al reiniciar, y no deben contar como perdidos.
    [void](Wait-Docker 120)
    $antes = Get-Estado

    Write-Paso 'Subir a la siguiente LTS (detalle dentro de la VM: /var/log/docker-vm-migrar.log)'
    $m = Invoke-Fase 'subir' $EsperaMinutos
    Write-Hecho ("Ubuntu actualizado en {0:N0} minutos." -f $m)

    # ------------------------------------------------------------ 4. reiniciar y comprobar
    Write-Paso 'Reiniciar y comprobar'
    Stop-Vm 'soft'
    Start-Vm
    if (-not (Wait-Docker 180)) { throw 'Docker no arranco tras la migracion.' }
    $despues = Get-Estado
    Write-Nota "Ubuntu $($despues.Ubuntu); Docker $($despues.Docker); $($despues.Imagenes) imagenes, $($despues.Contenedores) contenedores, $($despues.Volumenes) volumenes."
    if ([version]$despues.Ubuntu -le [version]$antes.Ubuntu) { throw "La VM sigue en Ubuntu $($despues.Ubuntu)." }
    if ($despues.Docker -ne 'active') { throw 'Docker no esta en marcha tras la migracion.' }
    if ($despues.Imagenes -lt $antes.Imagenes -or $despues.Contenedores -lt $antes.Contenedores -or $despues.Volumenes -lt $antes.Volumenes) {
        throw 'Faltan imagenes, contenedores o volumenes respecto a antes de migrar.'
    }
    $prueba = "$(Invoke-EnVm 'docker run --rm hello-world 2>&1 | grep -c "Hello from Docker"' | Select-Object -Last 1)".Trim()
    if ($prueba -ne '1') { Write-Aviso 'No se pudo ejecutar el contenedor de prueba hello-world (hay que descargarlo de Docker Hub). Docker si esta en marcha.' }
    $servicios = "$(Invoke-EnVm 'systemctl is-active dnsmasq; systemctl is-enabled docker-vm-anunciar.service 2>/dev/null')" -replace '\s+', ' '
    Write-Nota "dnsmasq y servicio de anuncio: $servicios"
    $exito = $true
} catch {
    $motivo = $_.Exception.Message
} finally {
    # Tambien se pasa por aqui si se interrumpe con Ctrl+C: la VM no debe quedar a medio migrar.
    if ($marcaMigrando) { Remove-Item -LiteralPath $marcaMigrando -Force -ErrorAction SilentlyContinue }
    if (-not $exito) { Undo-Migracion $motivo }
}
if (-not $exito) { exit 1 }

Stop-Vm 'soft'
Write-Host ''
Write-Host "Migracion terminada: la VM tiene ahora Ubuntu $($despues.Ubuntu)." -ForegroundColor Green
Write-Nota "La instantanea `"$instantanea`" se conserva por si aparece algun problema en los proximos dias."
Write-Nota 'Cuando compruebes que todo va bien, borrala (ocupa disco):  migrar-ubuntu.ps1 -BorrarInstantanea'
exit 0
