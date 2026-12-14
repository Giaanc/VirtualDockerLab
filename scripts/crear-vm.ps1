<#
crear-vm.ps1 - Crea la VM de Docker en VMware Workstation a partir de la imagen "cloud" oficial de Ubuntu LTS
(la mas reciente con soporte, o la que se indique con -Ubuntu).
  1. Descarga la imagen (.ova) y comprueba su suma SHA-256
  2. La importa con ovftool y agranda el disco
  3. Ajusta el .vmx (red NAT, procesadores, memoria) y le entrega la configuracion de cloud-init
  4. La enciende por primera vez y espera a que cloud-init instale Docker
  5. La deja apagada: a partir de ahi se enciende sola al usar "docker"
Lo normal es no llamarlo a mano: lo hace instalar.ps1. No requiere administrador.
Compatible con Windows PowerShell 5.1. Solo ASCII.
#>
param(
    [Parameter(Mandatory = $true)][string]$Carpeta,         # carpeta donde se creara la subcarpeta de la VM
    [Parameter(Mandatory = $true)][string]$ClavePublica,    # clave publica SSH (una linea)
    [string]$Nombre = 'docker-vm',
    [string]$Ip,
    [int]$Cpus = 4,
    [int]$MemoriaMb = 8192,
    [int]$DiscoGb = 60,
    [string]$Ubuntu,                                        # version LTS, por ejemplo 24.04 (por defecto, la mas reciente)
    [string]$Ova,                                           # imagen ya descargada (omite la descarga)
    [string]$Descargas,
    [int]$EsperaMinutos = 20
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'comun.ps1')
$raiz = Split-Path -Parent $PSScriptRoot


$vmware = Get-VMware
foreach ($h in $vmware.OvfTool, $vmware.DiskManager) {
    if (-not (Test-Path -LiteralPath $h)) { throw "Falta $h (viene con VMware Workstation)." }
}
$red = Get-RedNat
if (-not $Ip) { $Ip = $red.VmPorDefecto }
if (-not (Test-Ip $Ip)) { throw "IP no valida: $Ip" }
if (-not $Ip.StartsWith("$($red.Base).")) { throw "La IP $Ip no pertenece a la red NAT de VMware ($($red.Base).0/24)." }
$ultimo = [int]$Ip.Split('.')[3]
if ($ultimo -lt 3 -or $ultimo -gt 127) {
    Write-Aviso "La IP $Ip queda fuera de 3-127. VMware reparte por DHCP desde .128 y usa .1, .2 y .254: mejor una entre .3 y .127."
}
if ($ClavePublica -notmatch '^(ssh-|ecdsa-)\S+ \S+') { throw 'La clave publica no tiene el formato esperado.' }

if (-not (Test-Path -LiteralPath $Carpeta)) { New-Item -ItemType Directory -Path $Carpeta | Out-Null }
$Carpeta = (Resolve-Path -LiteralPath $Carpeta).ProviderPath
$carpetaVm = Join-Path $Carpeta $Nombre
$vmx = Join-Path $carpetaVm "$Nombre.vmx"
$marcaLista = Join-Path $carpetaVm 'creada-por-docker-vm.txt'
# La carpeta de datos se borra al desinstalar: la VM no puede vivir ahi.
$datos = $script:CarpetaDatos.TrimEnd('\')
if ($carpetaVm.TrimEnd('\') -ieq $datos -or $carpetaVm.StartsWith($datos + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "La VM no puede crearse dentro de $datos (esa carpeta se borra al desinstalar). Elige otra con -CarpetaVm."
}
if (Test-Path -LiteralPath $carpetaVm) {
    if (Test-Path -LiteralPath $marcaLista) {
        throw "Ya existe una VM terminada en $carpetaVm. Para usarla: instalar.ps1 -VmxExistente `"$vmx`"."
    }
    throw ("Ya existe $carpetaVm, pero es un intento anterior que no termino. Para empezar de nuevo, apagala y borrala:`r`n" +
           "  & `"$($vmware.Vmrun)`" -T ws stop `"$vmx`" hard`r`n" +
           "  Remove-Item -LiteralPath `"$carpetaVm`" -Recurse -Force")
}

# ---------------------------------------------------------------- 1. imagen
$lts = Get-UbuntuLts $Ubuntu
$urlBase = "https://cloud-images.ubuntu.com/releases/$($lts.Codigo)/release"
$archivoOva = "ubuntu-$($lts.Version)-server-cloudimg-amd64.ova"
Write-Paso "Imagen de Ubuntu $($lts.Version) LTS ($($lts.Codigo))"
if (-not $Ova) {
    if (-not $Descargas) { $Descargas = Join-Path $raiz 'descargas' }
    if (-not (Test-Path -LiteralPath $Descargas)) { New-Item -ItemType Directory -Path $Descargas | Out-Null }
    $Ova = Join-Path $Descargas $archivoOva
    $sumas = Join-Path $Descargas 'SHA256SUMS'
    & curl.exe --fail --silent --show-error --location --output $sumas "$urlBase/SHA256SUMS"
    if ($LASTEXITCODE -ne 0) { throw 'No se pudo descargar SHA256SUMS de cloud-images.ubuntu.com.' }
    $linea = Get-Content -LiteralPath $sumas | Where-Object { $_ -match ('\s\*?' + [regex]::Escape($archivoOva) + '$') } | Select-Object -First 1
    if (-not $linea) { throw "SHA256SUMS no menciona $archivoOva." }
    $esperada = ($linea -split '\s+')[0].ToLowerInvariant()
    $vale = (Test-Path -LiteralPath $Ova) -and ((Get-Sha256 $Ova) -eq $esperada)
    if (-not $vale) {
        Write-Nota "Descargando $archivoOva (entre 550 y 800 MB)..."
        & curl.exe --fail --location --progress-bar --output $Ova "$urlBase/$archivoOva"
        if ($LASTEXITCODE -ne 0) { throw 'No se pudo descargar la imagen.' }
        if ((Get-Sha256 $Ova) -ne $esperada) {
            throw 'La suma SHA-256 de la imagen descargada no coincide con la publicada. No se continua.'
        }
    }
    Write-Hecho "$Ova (suma SHA-256 comprobada)"
} else {
    if (-not (Test-Path -LiteralPath $Ova)) { throw "No existe $Ova" }
    Write-Aviso "Se usa $Ova sin comprobar su suma."
}

# ---------------------------------------------------------------- 2. importar
Write-Paso 'Importar la imagen en VMware'
& $vmware.OvfTool --acceptAllEulas --allowExtraConfig "--name=$Nombre" $Ova $Carpeta | Out-Host
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $vmx)) { throw 'ovftool no pudo importar la imagen.' }
$lineas = [System.IO.File]::ReadAllLines($vmx)
$disco = $null
foreach ($l in $lineas) { if ($l -match '^\s*scsi0:0\.fileName\s*=\s*"(.+)"') { $disco = Join-Path $carpetaVm $Matches[1] } }
if (-not $disco -or -not (Test-Path -LiteralPath $disco)) { throw 'No se encuentra el disco de la VM importada.' }
& $vmware.DiskManager -x "$($DiscoGb)GB" $disco | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'No se pudo agrandar el disco.' }
Write-Hecho "$vmx (disco de $DiscoGb GB que crece segun el uso)"

# ---------------------------------------------------------------- 3. vmx y cloud-init
Write-Paso 'Configurar la VM'
function Get-Plantilla([string]$Archivo) {
    $t = [System.IO.File]::ReadAllText((Join-Path $raiz "cloud-init\$Archivo"))
    $t = $t.Replace('{{CLAVE_PUBLICA}}', $ClavePublica).Replace('{{IP_VM}}', $Ip).Replace('{{IP_PUERTA}}', $red.Puerta)
    $t = $t.Replace('{{IP_ANFITRION}}', $red.Anfitrion).Replace('{{ID_INSTANCIA}}', ("{0}-{1}" -f $Nombre, (Get-Date -Format 'yyyyMMddHHmmss')))
    if ($t -match '\{\{[A-Z_]+\}\}') { throw "Queda un marcador sin sustituir en ${Archivo}: $($Matches[0])" }
    return [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($t.Replace("`r`n", "`n")))
}
$valores = [ordered]@{
    'ethernet0.connectionType'      = 'nat'
    'numvcpus'                      = "$Cpus"
    'cpuid.coresPerSocket'          = "$Cpus"
    'memsize'                       = "$MemoriaMb"
    'floppy0.present'               = 'FALSE'
    # La imagen escribe el arranque por el puerto serie: se manda a un archivo en vez de a un puerto fisico.
    'serial0.present'               = 'TRUE'
    'serial0.fileType'              = 'file'
    'serial0.fileName'              = 'serial.log'
    'serial0.startConnected'        = 'TRUE'
    'serial0.yieldOnMsrRead'        = 'TRUE'
    # Apagar desde VMware o con vmrun pide el apagado al sistema invitado en vez de cortar la corriente.
    'powerType.powerOff'            = 'soft'
    'powerType.reset'               = 'soft'
    'powerType.suspend'             = 'soft'
    'tools.syncTime'                = 'TRUE'
    # Sin ventana no hay quien conteste un aviso de VMware: que elija la respuesta por defecto.
    'msg.autoAnswer'                = 'TRUE'
    # Identificador propio para esta VM (la imagen es la misma para todo el mundo).
    'uuid.action'                   = 'create'
    # La memoria de la VM en RAM, sin archivo de respaldo ni recortes: menos disco y menos pausas.
    'mainMem.useNamedFile'          = 'FALSE'
    'MemTrimRate'                   = '0'
    'sched.mem.pshare.enable'       = 'FALSE'
    'guestinfo.metadata'            = (Get-Plantilla 'meta-data.yaml')
    'guestinfo.metadata.encoding'   = 'base64'
    'guestinfo.userdata'            = (Get-Plantilla 'user-data.yaml')
    'guestinfo.userdata.encoding'   = 'base64'
}
$quitar = '^\s*(floppy0\.|serial0\.|mem\.hotadd\b)'
$nuevas = New-Object System.Collections.Generic.List[string]
foreach ($l in $lineas) {
    if ($l -match $quitar) { continue }
    $clave = ($l -split '=', 2)[0].Trim()
    if ($clave -and ($valores.Keys | Where-Object { $_ -ieq $clave })) { continue }
    $nuevas.Add($l)
}
foreach ($k in $valores.Keys) { $nuevas.Add(('{0} = "{1}"' -f $k, $valores[$k])) }
Write-TextoUtf8 $vmx (($nuevas -join "`r`n") + "`r`n") $false
# Version de hardware virtual mas reciente que admita esta instalacion de VMware (la imagen viene con la 10).
# vmrun a veces no devuelve el control aunque la actualizacion termine en un par de segundos (visto en
# Workstation 26): se espera a que cambie la version en el .vmx y, si vmrun sigue ahi, se le cierra.
$antes = ''
function Get-VersionHw {
    # vmrun puede estar reescribiendo el .vmx en ese instante: si no se puede leer, se da la version anterior.
    try { foreach ($x in [System.IO.File]::ReadAllLines($vmx)) { if ($x -match '^\s*virtualhw\.version\s*=\s*"(\d+)"') { return $Matches[1] } } } catch { return $antes }
    return ''
}
$antes = Get-VersionHw
$proc = Start-Process -FilePath $vmware.Vmrun -ArgumentList ('-T ws upgradevm "{0}"' -f $vmx) -WindowStyle Hidden -PassThru
$espera = [System.Diagnostics.Stopwatch]::StartNew()
while (-not $proc.HasExited -and $espera.Elapsed.TotalSeconds -lt 60) {
    Start-Sleep -Milliseconds 500
    if ((Get-VersionHw) -ne $antes) { Start-Sleep -Seconds 3; break }
}
if (-not $proc.HasExited) { try { $proc.Kill() } catch { } }
$hw = Get-VersionHw
Write-Hecho "$Cpus procesadores, $MemoriaMb MB de memoria, red NAT, IP $Ip, hardware virtual version $hw"

# ---------------------------------------------------------------- 4. primer arranque
Write-Paso 'Primer arranque (cloud-init instala Docker; tarda unos minutos)'
$conocidos = Join-Path $env:USERPROFILE '.ssh\known_hosts_docker-vm'
if (Test-Path -LiteralPath $conocidos) { [void](Invoke-Nativo 'ssh-keygen' @('-R', $Ip, '-f', $conocidos)) }
if ((Invoke-Nativo $vmware.Vmrun @('-T', 'ws', 'start', $vmx, 'nogui')) -ne 0) { throw 'VMware no pudo encender la VM.' }
# -F none: sin el ~/.ssh/config del usuario, para que nada suyo (un proxy, otra clave) interfiera.
# El archivo de servidores conocidos va con ~ porque ssh parte esa opcion por los espacios de la ruta.
$opciones = @('-F', 'none', '-i', $script:ClaveSsh, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5',
              '-o', 'StrictHostKeyChecking=accept-new', '-o', 'UserKnownHostsFile=~/.ssh/known_hosts_docker-vm', '-o', 'LogLevel=ERROR')
$reloj = [System.Diagnostics.Stopwatch]::StartNew()
$version = $null
while ($reloj.Elapsed.TotalMinutes -lt $EsperaMinutos) {
    Start-Sleep -Seconds 5
    $remoto = "test -f /var/lib/cloud/instance/docker-vm-listo && docker version --format '{{.Server.Version}}'"
    $salida = Invoke-NativoSalida 'ssh' ($opciones + @("$($script:UsuarioVm)@$Ip", $remoto))
    if ($LASTEXITCODE -eq 0 -and $salida) { $version = "$salida".Trim(); break }
    Write-Host '.' -NoNewline
}
Write-Host ''
if (-not $version) {
    throw ("La VM no termino de configurarse en $EsperaMinutos minutos. Sigue encendida para poder revisarla:`r`n" +
           "  ssh -i `"$($script:ClaveSsh)`" $($script:UsuarioVm)@$Ip `"cloud-init status --long; sudo tail -40 /var/log/cloud-init-output.log`"")
}
Write-Hecho ("Docker Engine $version instalado en {0:N0} s" -f $reloj.Elapsed.TotalSeconds)

# ---------------------------------------------------------------- 5. apagar
[void](Invoke-Nativo $vmware.Vmrun @('-T', 'ws', 'stop', $vmx, 'soft'))
# Marca de que la creacion termino bien (sin ella, la carpeta se trata como un intento fallido).
$origen = "Ubuntu $($lts.Version) LTS"
if ($PSBoundParameters.ContainsKey('Ova')) { $origen = "imagen $Ova" }
Write-TextoUtf8 $marcaLista ("VM creada por docker-vm el {0}. {1}. Docker Engine {2}. IP {3}.`r`n" -f (Get-Date -Format 'yyyy-MM-dd HH:mm'), $origen, $version, $Ip) $false
Write-Hecho 'VM creada y apagada. Se encendera sola con el primer comando docker.'
# Lo unico que se devuelve por la salida: la ruta del .vmx.
Write-Output $vmx
