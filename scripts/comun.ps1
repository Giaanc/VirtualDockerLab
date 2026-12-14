<#
comun.ps1 - Funciones que comparten instalar.ps1, crear-vm.ps1, configurar-windows.ps1 y desinstalar.ps1.
Se carga con:  . (Join-Path $PSScriptRoot 'comun.ps1')
Compatible con Windows PowerShell 5.1. Solo ASCII.
#>

$script:NombreVm      = 'docker-vm'
$script:AliasSsh      = 'docker-vm'
$script:AliasPanel    = 'docker-vm-panel'
$script:NombreTarea   = 'docker-vm - ventana indicadora'
$script:ClaveConsola  = 'HKCU:\Console\docker-vm'
$script:UsuarioVm     = 'dvm'
$script:Repositorio   = 'Giaanc/vmdock'   # dueno/nombre en GitHub: de ahi salen los avisos de version nueva
$script:CarpetaDatos  = Join-Path $env:LOCALAPPDATA 'docker-vm'
$script:ArchivoCfg    = Join-Path $script:CarpetaDatos 'config.json'
$script:ClaveSsh      = Join-Path $env:USERPROFILE '.ssh\docker-vm_ed25519'
$script:MarcaInicio   = '# >>> docker-vm (lo gestiona instalar.ps1; para quitarlo usa desinstalar.ps1) >>>'
$script:MarcaFin      = '# <<< docker-vm <<<'

function Write-Paso([string]$Texto)  { Write-Host ''; Write-Host "== $Texto" -ForegroundColor Cyan }
function Write-Hecho([string]$Texto) { Write-Host "   $Texto" -ForegroundColor Green }
function Write-Nota([string]$Texto)  { Write-Host "   $Texto" }
function Write-Aviso([string]$Texto) { Write-Host "   AVISO: $Texto" -ForegroundColor Yellow }

function Get-VMware {
    # Devuelve las rutas de las herramientas de VMware Workstation, o lanza un error si no esta instalado.
    $candidatas = @()
    foreach ($clave in 'HKLM:\SOFTWARE\WOW6432Node\VMware, Inc.\VMware Workstation', 'HKLM:\SOFTWARE\VMware, Inc.\VMware Workstation') {
        try {
            $p = (Get-ItemProperty -Path $clave -ErrorAction Stop).InstallPath
            if ($p) { $candidatas += $p }
        } catch { }
    }
    $candidatas += 'C:\Program Files\VMware\VMware Workstation', 'C:\Program Files (x86)\VMware\VMware Workstation'
    foreach ($dir in $candidatas) {
        $vmrun = Join-Path $dir 'vmrun.exe'
        if (Test-Path -LiteralPath $vmrun) {
            return [pscustomobject]@{
                Carpeta      = $dir.TrimEnd('\')
                Vmrun        = $vmrun
                OvfTool      = Join-Path $dir 'OVFTool\ovftool.exe'
                DiskManager  = Join-Path $dir 'vmware-vdiskmanager.exe'
                RedEditor    = Join-Path $dir 'vmnetcfg.exe'
            }
        }
    }
    throw 'No se encuentra VMware Workstation (vmrun.exe). Instalalo antes de continuar.'
}

function Get-RedNat {
    # La red NAT de VMware (VMnet8) usa una subred distinta en cada instalacion. Se deduce de la direccion que
    # tiene Windows en el adaptador "VMware Network Adapter VMnet8": Windows es .1 y la puerta de enlace .2.
    $adaptador = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceAlias -like '*VMnet8*' } | Select-Object -First 1
    if (-not $adaptador) {
        throw ('No existe el adaptador "VMware Network Adapter VMnet8", por el que Windows habla con la VM. Para crearlo, ' +
               'en PowerShell como administrador:' + "`r`n" +
               "  & 'C:\Program Files\VMware\VMware Workstation\vnetlib.exe' -- add adapter vmnet8" + "`r`n" +
               'o en el Editor de redes virtuales de VMware (vmnetcfg.exe): VMnet8 (NAT) > "Conectar un adaptador virtual del host a esta red".')
    }
    $partes = $adaptador.IPAddress.Split('.')
    $base = '{0}.{1}.{2}' -f $partes[0], $partes[1], $partes[2]
    return [pscustomobject]@{
        Anfitrion = $adaptador.IPAddress
        Puerta    = "$base.2"
        VmPorDefecto = "$base.10"
        Base      = $base
    }
}

function Get-RutaNormal([string]$Ruta) {
    # Para comparar rutas: sin mayusculas y con los tramos no ASCII reducidos a "?", porque vmrun escribe la ruta
    # en una codificacion que no tiene por que ser la de esta consola.
    return ("$Ruta".Trim().TrimEnd('\').ToLowerInvariant() -replace '[^\x00-\x7F]+', '?')
}

function Test-VmEncendida([string]$Vmrun, [string]$Vmx) {
    $buscada = Get-RutaNormal $Vmx
    return [bool](Invoke-NativoSalida $Vmrun @('-T', 'ws', 'list') | Where-Object { (Get-RutaNormal $_) -eq $buscada })
}

function Stop-PanelSinApagar {
    # Cierra el proceso del panel sin pasar por su cierre normal (que apagaria la VM) y, con el, los docker y ssh
    # que tenia abiertos, que si no se quedarian conectados.
    $habia = [bool](Get-Process -Name 'panel-docker-vm' -ErrorAction SilentlyContinue)
    Get-Process -Name 'panel-docker-vm' -ErrorAction SilentlyContinue | Stop-Process -Force
    try {
        Get-CimInstance Win32_Process -ErrorAction Stop |
            Where-Object { ($_.Name -eq 'docker.exe' -or $_.Name -eq 'ssh.exe') -and $_.CommandLine -like "*$($script:AliasPanel)*" } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    } catch { }
    if ($habia) { Start-Sleep -Milliseconds 800 }
    return $habia
}

function Get-ConfigGuardada {
    # La configuracion que dejo una instalacion anterior, o $null si no hay o no se puede leer.
    if (-not (Test-Path -LiteralPath $script:ArchivoCfg)) { return $null }
    try { return (Get-Content -LiteralPath $script:ArchivoCfg -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-IpDeVmx([string]$Vmx) {
    # La IP fija con la que se creo una VM: esta en los datos de cloud-init que lleva su .vmx. $null si no se encuentra.
    try {
        foreach ($l in [System.IO.File]::ReadAllLines($Vmx)) {
            if ($l -match '^\s*guestinfo\.metadata\s*=\s*"([A-Za-z0-9+/=]+)"') {
                $texto = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1]))
                if ($texto -match '(?m)^\s*-\s*(\d{1,3}(?:\.\d{1,3}){3})/\d+') { return $Matches[1] }
            }
        }
    } catch { }
    return $null
}

function Get-UbuntuLts([string]$Version) {
    # Devuelve la version LTS de Ubuntu que se va a instalar: la pedida (por ejemplo '24.04') o, si no se pide
    # ninguna, la mas reciente con soporte segun la lista que publica Canonical. Si la lista no se puede leer,
    # se recurre a una conocida.
    $conocidas = @{ '24.04' = 'noble'; '26.04' = 'resolute' }
    $lista = @()
    try {
        $texto = (Invoke-NativoSalida 'curl.exe' @('--fail', '--silent', '--location', '--max-time', '20', 'https://changelogs.ubuntu.com/meta-release-lts')) -join "`n"
        foreach ($bloque in ($texto -split "(`r?`n){2,}")) {
            if ($bloque -match '(?m)^Dist:\s*(\S+)' ) { $dist = $Matches[1] } else { continue }
            if ($bloque -notmatch '(?m)^Version:\s*(\d+\.\d+)') { continue }
            $v = $Matches[1]
            $soporte = ($bloque -match '(?m)^Supported:\s*1')
            $lista += [pscustomobject]@{ Version = $v; Codigo = $dist; ConSoporte = $soporte }
        }
    } catch { }
    if ($Version) {
        $e = $lista | Where-Object { $_.Version -eq $Version } | Select-Object -First 1
        if ($e) { return $e }
        if ($conocidas.ContainsKey($Version)) { return [pscustomobject]@{ Version = $Version; Codigo = $conocidas[$Version]; ConSoporte = $true } }
        throw "No se reconoce Ubuntu $Version como version LTS. Ejemplos validos: 24.04, 26.04."
    }
    $e = $lista | Where-Object { $_.ConSoporte } | Sort-Object { [version]$_.Version } | Select-Object -Last 1
    if ($e) { return $e }
    Write-Aviso 'No se pudo consultar la lista de versiones de Ubuntu; se usa la 24.04 LTS.'
    return [pscustomobject]@{ Version = '24.04'; Codigo = 'noble'; ConSoporte = $true }
}

function Test-Ip([string]$Ip) {
    $x = $null
    return ($Ip -match '^\d{1,3}(\.\d{1,3}){3}$') -and [System.Net.IPAddress]::TryParse($Ip, [ref]$x)
}

function Initialize-ClaveSsh {
    # Crea la clave SSH propia de la VM si no existe y devuelve la clave publica (una linea).
    $ssh = Split-Path -Parent $script:ClaveSsh
    if (-not (Test-Path -LiteralPath $ssh)) { New-Item -ItemType Directory -Path $ssh | Out-Null }
    if (-not (Get-Command ssh-keygen -ErrorAction SilentlyContinue)) {
        throw 'Falta el cliente OpenSSH (ssh-keygen). En Windows: Configuracion > Sistema > Caracteristicas opcionales > Cliente OpenSSH.'
    }
    if (-not (Test-Path -LiteralPath $script:ClaveSsh)) {
        # Una cadena vacia como argumento se pierde o se convierte en comillas literales segun la version de
        # PowerShell; pasando la linea completa a Start-Process la clave queda de verdad sin contrasena.
        $argumentos = '-q -t ed25519 -N "" -C docker-vm -f "{0}"' -f $script:ClaveSsh
        $p = Start-Process -FilePath 'ssh-keygen' -ArgumentList $argumentos -Wait -WindowStyle Hidden -PassThru
        if ($p.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $script:ClaveSsh)) { throw 'No se pudo crear la clave SSH.' }
    }
    # docker entra a la VM sin poder preguntar nada: la clave tiene que abrirse sin contrasena.
    $p = Start-Process -FilePath 'ssh-keygen' -ArgumentList ('-y -P "" -f "{0}"' -f $script:ClaveSsh) -Wait -WindowStyle Hidden -PassThru
    if ($p.ExitCode -ne 0) {
        throw "La clave $($script:ClaveSsh) existe pero tiene contrasena (o no se puede leer). Quitasela con:  ssh-keygen -p -f `"$($script:ClaveSsh)`""
    }
    $pub = "$($script:ClaveSsh).pub"
    if (-not (Test-Path -LiteralPath $pub)) { throw "Falta la clave publica $pub." }
    return (Get-Content -LiteralPath $pub -TotalCount 1).Trim()
}

function ConvertTo-OrdenCodificada([string]$Orden) {
    # powershell -EncodedCommand: una sola palabra sin comillas ni espacios, asi la misma linea de ~/.ssh/config
    # sirve para el ssh de Windows (que usa cmd.exe) y para el de Git (que usa sh), aunque la ruta tenga espacios.
    return [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Orden))
}

function Get-BloqueSsh([string]$Ip, [string]$RutaScript) {
    # Comillas simples de PowerShell: tambien cuentan las tipograficas, no solo el apostrofo.
    $ruta = [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($RutaScript)
    $orden = "`$ProgressPreference = 'SilentlyContinue'; & '$ruta' encender; exit `$LASTEXITCODE"
    $b64 = ConvertTo-OrdenCodificada $orden
    # Ruta completa de powershell.exe: con solo "powershell", cmd.exe ejecutaria antes un powershell.cmd que hubiera
    # en la carpeta desde la que se llama a docker (por ejemplo, un repositorio ajeno recien clonado).
    $powershell = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe').Replace('\', '/')
    $l = @()
    $l += $script:MarcaInicio
    $l += "Host $($script:AliasSsh) $($script:AliasPanel)"
    $l += "    HostName $Ip"
    $l += "    User $($script:UsuarioVm)"
    $l += '    IdentityFile ~/.ssh/docker-vm_ed25519'
    $l += '    IdentitiesOnly yes'
    $l += '    StrictHostKeyChecking accept-new'
    $l += '    UserKnownHostsFile ~/.ssh/known_hosts_docker-vm'
    # Una conexion que se queda muda (por ejemplo si la red de la VM se reinicia) se da por perdida en ~45 s.
    $l += '    ServerAliveInterval 15'
    $l += '    ServerAliveCountMax 3'
    $l += ''
    $l += '# Enciende la VM si esta apagada antes de conectar (lo usan docker y ssh). El alias docker-vm-panel no la'
    $l += '# enciende: lo usa el panel, que solo existe con la VM ya encendida. La orden va codificada (base64 de'
    $l += '# UTF-16) para no depender de comillas; ejecuta scripts\docker-vm.ps1 encender de la carpeta de instalacion.'
    $l += '# La condicion va negada (!exec): solo si la orden falla (no se pudo o no se debe encender) se aplica la linea'
    $l += '# ProxyCommand, que corta la conexion al momento en vez de esperar cerca de un minuto a una VM apagada.'
    $l += "Match originalhost $($script:AliasSsh) !exec `"$powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -EncodedCommand $b64`""
    $l += "    ProxyCommand $powershell -NoProfile -NonInteractive -Command exit 1"
    # "Match all" cierra la condicion anterior: sin el, lo que venga despues en el archivo (por ejemplo opciones
    # generales del usuario) quedaria aplicandose solo a docker-vm.
    $l += 'Match all'
    $l += $script:MarcaFin
    return $l
}

function Get-SinBloqueSsh([string[]]$Lineas) {
    # Separa el bloque gestionado (entre las dos marcas) del resto. Devuelve un objeto y no una lista suelta:
    # PowerShell desenrolla las listas al devolverlas y un descuido ahi ya vacio una vez el archivo entero.
    $resto = New-Object System.Collections.Generic.List[string]
    $dentro = $false
    $quitadas = 0
    foreach ($linea in $Lineas) {
        $limpia = "$linea".Trim()
        if (-not $dentro -and $limpia -eq $script:MarcaInicio) { $dentro = $true; $quitadas++; continue }
        if ($dentro) { $quitadas++; if ($limpia -eq $script:MarcaFin) { $dentro = $false }; continue }
        $resto.Add("$linea")
    }
    return [pscustomobject]@{ Lineas = $resto; Quitadas = $quitadas; Completo = (-not $dentro) }
}

function Update-ConfigSsh {
    # Reescribe ~/.ssh/config: quita el bloque gestionado y, si se pasa -Bloque, pone el nuevo al principio (en
    # ssh_config gana el primer valor que aparece para cada opcion). El resto del archivo no se toca.
    # Antes de escribir deja una copia en "<archivo>.docker-vm.bak" y comprueba que no se pierde ninguna linea
    # ajena; ante cualquier duda lanza un error y no escribe. Devuelve $true si cambio el archivo.
    param([string]$Ruta, [string[]]$Bloque)
    # Se lee y se escribe como Latin-1, que hace corresponder cada byte con un caracter: asi el resto del archivo
    # queda byte a byte como estaba, este en UTF-8 o en ANSI (el bloque propio es ASCII puro).
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $existe = Test-Path -LiteralPath $Ruta
    $texto = ''
    if ($existe) { $texto = $latin1.GetString([System.IO.File]::ReadAllBytes($Ruta)) }
    $original = $texto
    $bom = ''
    $marcaBom = $latin1.GetString([byte[]](0xEF, 0xBB, 0xBF))
    if ($texto.StartsWith($marcaBom, [System.StringComparison]::Ordinal)) { $bom = $marcaBom; $texto = $texto.Substring(3) }
    $nl = "`r`n"
    if ($texto.Length -gt 0 -and $texto.IndexOf("`r`n") -lt 0) { $nl = "`n" }
    $lineas = New-Object System.Collections.Generic.List[string]
    if ($texto.Length -gt 0) { foreach ($x in ($texto -split "`r?`n")) { $lineas.Add($x) } }

    $r = Get-SinBloqueSsh $lineas.ToArray()
    if (-not $r.Completo) {
        throw "En $Ruta esta la marca de inicio del bloque de docker-vm pero no la de fin. No se modifica: revisalo a mano."
    }
    $resto = New-Object System.Collections.Generic.List[string]
    foreach ($x in $r.Lineas) { $resto.Add($x) }
    while ($resto.Count -gt 0 -and $resto[0].Trim() -eq '') { $resto.RemoveAt(0) }
    while ($resto.Count -gt 0 -and $resto[$resto.Count - 1].Trim() -eq '') { $resto.RemoveAt($resto.Count - 1) }

    # Sin bloque que quitar ni que poner no hay nada que hacer: el archivo ni se toca.
    if ($r.Quitadas -eq 0 -and -not $Bloque) { return $false }
    if ($Bloque) {
        # Tambien las formas "Host=docker-vm" y Host "docker-vm", que ssh admite.
        $ajenas = @($resto | Where-Object { $_ -match '^\s*(Host|Match)(\s|=)' -and $_ -match '(^|[\s="])docker-vm(-panel)?("|\s|$)' })
        if ($ajenas.Count -gt 0) {
            throw ("En $Ruta ya hay entradas para docker-vm que no puso este instalador:`r`n  " + ($ajenas -join "`r`n  ") +
                   "`r`nQuitalas (o cambiales el nombre) y vuelve a ejecutar.")
        }
    }
    $nuevas = New-Object System.Collections.Generic.List[string]
    if ($Bloque) {
        foreach ($x in $Bloque) { $nuevas.Add($x) }
        if ($resto.Count -gt 0) { $nuevas.Add('') }
    }
    foreach ($x in $resto) { $nuevas.Add($x) }
    if ($Bloque -and (($Bloque -join '') -match '[^\x00-\x7F]')) { throw 'Comprobacion interna: el bloque de docker-vm debe ser ASCII.' }
    $nuevo = ''
    if ($nuevas.Count -gt 0) { $nuevo = $bom + ($nuevas.ToArray() -join $nl) + $nl }
    if ($nuevo -ceq $original) { return $false }

    # Salvaguarda: todas las lineas con contenido que no eran del bloque tienen que seguir ahi.
    $conContenido = { param($lista) @($lista | Where-Object { "$_".Trim() -ne '' }).Count }
    $antes = (& $conContenido $r.Lineas)
    $despues = (& $conContenido $nuevas) - (& $conContenido $Bloque)
    if ($antes -ne $despues) { throw "Comprobacion interna: se perderian lineas de $Ruta ($antes -> $despues). No se modifica." }

    if ($existe) {
        Copy-Item -LiteralPath $Ruta -Destination "$Ruta.docker-vm.bak" -Force
    } else {
        $carpeta = Split-Path -Parent $Ruta
        if (-not (Test-Path -LiteralPath $carpeta)) { New-Item -ItemType Directory -Path $carpeta | Out-Null }
    }
    [System.IO.File]::WriteAllBytes($Ruta, $latin1.GetBytes($nuevo))
    return $true
}

function Invoke-Nativo {
    # Ejecuta un programa externo descartando todo lo que escriba y devuelve su codigo de salida.
    # Hace falta porque en Windows PowerShell 5.1, con $ErrorActionPreference = 'Stop', redirigir la salida de
    # error de un programa (2>&1 o 2>$null) convierte cualquier linea que escriba ahi en un error que aborta.
    param([string]$Programa, [string[]]$Argumentos)
    $ErrorActionPreference = 'Continue'
    & $Programa @Argumentos 2>&1 | Out-Null
    return $LASTEXITCODE
}

function Invoke-NativoSalida {
    # Como Invoke-Nativo, pero devuelve lo que el programa escribe por la salida normal (la de error se descarta).
    # El codigo de salida queda en $LASTEXITCODE.
    param([string]$Programa, [string[]]$Argumentos)
    $ErrorActionPreference = 'Continue'
    $salida = & $Programa @Argumentos 2>$null
    return $salida
}

function Update-ConfigDocker {
    # Deja ~/.docker/config.json listo para usar el cliente de Docker sin Docker Desktop: sin "cliPluginsExtraDirs"
    # el cliente no encuentra buildx ni compose ("unknown command"). Conserva todo lo demas del archivo.
    # Devuelve $true si lo cambio.
    param([string]$Ruta, [string[]]$CarpetasPlugins, [bool]$UsarWincred)
    $cfg = $null
    $antes = ''
    if (Test-Path -LiteralPath $Ruta) {
        # UTF-8 estricto: si el archivo tuviera otra codificacion se estropearia al reescribirlo, asi que se rechaza.
        $estricto = New-Object System.Text.UTF8Encoding($false, $true)
        try { $antes = $estricto.GetString([System.IO.File]::ReadAllBytes($Ruta)) }
        catch { throw "$Ruta no esta en UTF-8. No se modifica: revisalo a mano." }
        if ($antes.Length -gt 0 -and $antes[0] -eq [char]0xFEFF) { $antes = $antes.Substring(1) }
        if ($antes.Trim().Length -gt 0) { $cfg = $antes | ConvertFrom-Json }
    }
    if ($null -eq $cfg) { $cfg = New-Object psobject }
    $actuales = @()
    if ($cfg.PSObject.Properties['cliPluginsExtraDirs']) { $actuales = @($cfg.cliPluginsExtraDirs) }
    $lista = New-Object System.Collections.Generic.List[string]
    foreach ($x in $actuales) { if ($x) { $lista.Add("$x") } }
    foreach ($x in $CarpetasPlugins) { if ($x -and -not ($lista | Where-Object { $_ -ieq $x })) { $lista.Add($x) } }
    if ($cfg.PSObject.Properties['cliPluginsExtraDirs']) { $cfg.cliPluginsExtraDirs = $lista.ToArray() }
    else { $cfg | Add-Member -NotePropertyName 'cliPluginsExtraDirs' -NotePropertyValue $lista.ToArray() }
    if ($UsarWincred) {
        if (-not $cfg.PSObject.Properties['credsStore']) {
            $cfg | Add-Member -NotePropertyName 'credsStore' -NotePropertyValue 'wincred'
        } elseif ($cfg.credsStore -eq 'desktop' -and -not (Get-Command docker-credential-desktop -ErrorAction SilentlyContinue)) {
            # Resto de un Docker Desktop desinstalado: sin su programa de credenciales, "docker pull" falla.
            $cfg.credsStore = 'wincred'
        }
    }
    $despues = ($cfg | ConvertTo-Json -Depth 20) + "`r`n"
    if ($antes -and ((($antes | ConvertFrom-Json) | ConvertTo-Json -Depth 20 -Compress) -eq ($cfg | ConvertTo-Json -Depth 20 -Compress))) { return $false }
    $carpeta = Split-Path -Parent $Ruta
    if (-not (Test-Path -LiteralPath $carpeta)) { New-Item -ItemType Directory -Path $carpeta | Out-Null }
    if (Test-Path -LiteralPath $Ruta) { Copy-Item -LiteralPath $Ruta -Destination "$Ruta.docker-vm.bak" -Force }
    Write-TextoUtf8 $Ruta $despues $false
    return $true
}

function Update-RutaDeProgramas {
    # winget cambia el PATH del usuario, pero esta sesion sigue con el antiguo: se relee del registro.
    # Solo se anade lo que falte, para no perder rutas que existan nada mas que en esta sesion.
    $actuales = $env:Path.Split(';')
    foreach ($ambito in 'Machine', 'User') {
        foreach ($p in ("" + [Environment]::GetEnvironmentVariable('Path', $ambito)).Split(';')) {
            if ($p -and ($actuales -notcontains $p)) { $env:Path += ";$p"; $actuales += $p }
        }
    }
}

function Get-HostsNuevo([string]$Texto, [string]$Ip) {
    # Devuelve el contenido del archivo hosts con host.docker.internal y gateway.docker.internal apuntando a $Ip.
    # Quita esos dos nombres de cualquier linea donde esten (solos, juntos, con otros nombres o con comentario),
    # porque Windows usa la primera linea que encuentra, y los deja en un bloque propio al final.
    $nl = "`r`n"
    if ($Texto.Length -gt 0 -and $Texto.IndexOf("`r`n") -lt 0) { $nl = "`n" }
    $nuestros = 'host.docker.internal', 'gateway.docker.internal'
    $marca = '# docker-vm: VM de Docker en VMware'
    $salida = New-Object System.Collections.Generic.List[string]
    foreach ($linea in ($Texto -split "`r?`n")) {
        if ($linea.Trim() -eq $marca) { continue }
        if ($linea -match '^(\s*)(\S+)(\s+)([^#]*?)(\s*)(#.*)?$' -and $Matches[2] -notlike '#*') {
            $nombres = @($Matches[4] -split '\s+' | Where-Object { $_ })
            if ($nombres | Where-Object { $nuestros -contains $_.ToLowerInvariant() }) {
                $otros = @($nombres | Where-Object { $nuestros -notcontains $_.ToLowerInvariant() })
                if ($otros.Count -eq 0) { continue }
                $salida.Add($Matches[1] + $Matches[2] + $Matches[3] + ($otros -join ' ') + $Matches[5] + $Matches[6])
                continue
            }
        }
        $salida.Add($linea)
    }
    while ($salida.Count -gt 0 -and $salida[$salida.Count - 1].Trim() -eq '') { $salida.RemoveAt($salida.Count - 1) }
    $bloque = @($marca, "$Ip host.docker.internal", "$Ip gateway.docker.internal")
    $cuerpo = ''
    if ($salida.Count -gt 0) { $cuerpo = ($salida.ToArray() -join $nl) + $nl + $nl }
    return $cuerpo + ($bloque -join $nl) + $nl
}

function Get-Sha256([string]$Ruta) {
    # Suma SHA-256 de un archivo, en minusculas. Con .NET y no con Get-FileHash, que en Windows PowerShell 5.1 es
    # una funcion del modulo de utilidades y deja de existir si la sesion hereda las rutas de modulos de PowerShell 7.
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $flujo = [System.IO.File]::OpenRead($Ruta)
    try { return ([System.BitConverter]::ToString($sha.ComputeHash($flujo)) -replace '-', '').ToLowerInvariant() }
    finally { $flujo.Dispose(); $sha.Dispose() }
}

function Write-TextoUtf8([string]$Ruta, [string]$Texto, [bool]$ConBom) {
    [System.IO.File]::WriteAllText($Ruta, $Texto, (New-Object System.Text.UTF8Encoding($ConBom)))
}
