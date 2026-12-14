<#
docker-vm.ps1 - Enciende, apaga o muestra el estado de la VM de Docker (VMware).
Uso:
  docker-vm.ps1 encender   -> la enciende sin ventana si esta apagada y espera a que responda
  docker-vm.ps1 apagar     -> apagado ordenado (como cerrar Docker Desktop)
  docker-vm.ps1 estado     -> dice si esta encendida y que contenedores corren
Lo llama tambien ~/.ssh/config (Match ... exec) para encenderla sola al usar "docker".
Compatible con Windows PowerShell 5.1. Solo ASCII.
#>
param(
    [ValidateSet('encender', 'apagar', 'estado')]
    [string]$Accion = 'estado',
    [switch]$Pausa
)

# Aunque lo llame un script que aborta al primer error, aqui un aviso de ssh o de vmrun no debe detenerlo.
$ErrorActionPreference = 'Continue'

# Lo propio de cada equipo se lee de %LOCALAPPDATA%\docker-vm\config.json (lo escribe instalar.ps1).
$datos = Join-Path $env:LOCALAPPDATA 'docker-vm'
$archivoCfg = Join-Path $datos 'config.json'
if (-not (Test-Path -LiteralPath $archivoCfg)) {
    [Console]::Error.WriteLine("docker-vm: falta $archivoCfg. Ejecuta instalar.ps1.")
    exit 1
}
$cfg = Get-Content -LiteralPath $archivoCfg -Raw -Encoding UTF8 | ConvertFrom-Json
$vmrun = $cfg.vmrun
$vmx   = $cfg.vmx
$ip    = $cfg.ip
if (-not $vmrun -or -not $vmx -or -not $ip) {
    [Console]::Error.WriteLine("docker-vm: en $archivoCfg faltan vmrun, vmx o ip.")
    exit 1
}

function Test-Ssh {
    # True si la VM ya acepta conexiones (puerto 22). Es la comprobacion rapida.
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $a = $c.BeginConnect($ip, 22, $null, $null)
        $ok = $a.AsyncWaitHandle.WaitOne(300) -and $c.Connected
        $c.Close()
        return $ok
    } catch { return $false }
}

function Get-RutaNormal([string]$Ruta) {
    # Para comparar rutas: sin mayusculas y con los tramos no ASCII reducidos a "?", porque vmrun escribe la ruta
    # en una codificacion que no tiene por que ser la de esta consola.
    return ("$Ruta".Trim().TrimEnd('\').ToLowerInvariant() -replace '[^\x00-\x7F]+', '?')
}

function Test-Encendida {
    $l = & $vmrun -T ws list 2>$null
    $buscada = Get-RutaNormal $vmx
    return [bool]($l | Where-Object { (Get-RutaNormal $_) -eq $buscada })
}

function Test-Apagandose {
    # El panel (o "apagar") deja esta marca al pedir el apagado. Vale 150 s; despues se ignora.
    $marca = Join-Path $datos 'apagando.txt'
    if (-not (Test-Path -LiteralPath $marca)) { return $false }
    $t = 0L
    [void][long]::TryParse(((Get-Content -LiteralPath $marca -Raw) -replace '\s', ''), [ref]$t)
    return (([DateTime]::UtcNow.Ticks - $t) -lt [TimeSpan]::FromSeconds(150).Ticks)
}

function Fin([int]$codigo) {
    if ($Pausa) { Start-Sleep -Seconds 4 }
    exit $codigo
}

function Open-Ventana {
    # Abre el panel de la VM (panel-docker-vm.exe) si no esta abierto. Se lanza con la tarea programada
    # "docker-vm - ventana indicadora" para que viva en la sesion del usuario y no dependa del proceso
    # que encendio la VM (docker, ssh, un IDE). La ventana se reconoce por su mutex.
    try {
        $m = $null
        if ([System.Threading.Mutex]::TryOpenExisting('Local\docker-vm-monitor', [ref]$m)) { $m.Dispose(); return }
    } catch { }
    # docker abre a veces dos conexiones casi a la vez y las dos pasan por aqui: se pide abrirla
    # como mucho una vez cada 5 s (el panel tarda menos de 1 s en arrancar y crear su mutex). No mas: tras cerrar
    # el panel y volver a usar docker enseguida, la VM se enciende de nuevo y tiene que salir su panel.
    $marca = Join-Path $datos 'ventana-lanzada.txt'
    $lock = New-Object System.Threading.Mutex($false, 'Local\docker-vm-abrir-ventana')
    $tengo = $false
    try {
        try { $tengo = $lock.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $tengo = $true }
        $ahora = [DateTime]::UtcNow.Ticks
        $antes = 0L
        if (Test-Path $marca) { [void][long]::TryParse(((Get-Content $marca -Raw) -replace '\s', ''), [ref]$antes) }
        if (($ahora - $antes) -lt [TimeSpan]::FromSeconds(5).Ticks) { return }
        Set-Content -Path $marca -Value $ahora
        & schtasks.exe /run /tn 'docker-vm - ventana indicadora' 2>&1 | Out-Null
    } finally {
        if ($tengo) { try { $lock.ReleaseMutex() } catch { } }
        $lock.Dispose()
    }
}

switch ($Accion) {
    'encender' {
        # Camino rapido: la VM ya esta encendida (VMware deja un candado .lck en su carpeta) y responde.
        # Con la VM apagada no se sondea antes de encenderla.
        $candado = Join-Path (Split-Path -Parent $vmx) '*.lck'
        # Windows esta cerrando la sesion (lo anota el panel): que ningun programa que siga llamando a docker
        # vuelva a encender la VM en plena salida.
        # Se esta subiendo la VM a otra version de Ubuntu (migrar-ubuntu.ps1): encenderla o abrir su panel ahora
        # estropearia la instantanea o la actualizacion.
        $migrando = Join-Path $datos 'migrando.txt'
        if (Test-Path -LiteralPath $migrando) {
            # La marca lleva el identificador del proceso que migra: solo vale mientras ese proceso siga vivo.
            $idMigra = 0
            [void][int]::TryParse(("$(Get-Content -LiteralPath $migrando -Raw)" -replace '\s', ''), [ref]$idMigra)
            $migra = $null
            if ($idMigra -gt 0) { $migra = Get-Process -Id $idMigra -ErrorAction SilentlyContinue }
            $reciente = ((Get-Date) - (Get-Item -LiteralPath $migrando).LastWriteTime).TotalHours -lt 6
            if ($migra -and $migra.ProcessName -match '^(powershell|pwsh)$' -and $reciente) {
                [Console]::Error.WriteLine('docker-vm: se esta migrando Ubuntu (migrar-ubuntu.ps1). Docker vuelve cuando termine.')
                Fin 1
            }
            Remove-Item -LiteralPath $migrando -Force -ErrorAction SilentlyContinue
        }
        $finSesion = Join-Path $datos 'fin-de-sesion.txt'
        if (Test-Path -LiteralPath $finSesion) {
            $t = 0L
            [void][long]::TryParse(((Get-Content -LiteralPath $finSesion -Raw) -replace '\s', ''), [ref]$t)
            $edad = [DateTime]::UtcNow.Ticks - $t
            if ($edad -ge 0 -and $edad -lt [TimeSpan]::FromSeconds(120).Ticks) {
                [Console]::Error.WriteLine('docker-vm: Windows esta cerrando la sesion; no se enciende la VM.')
                Fin 1
            }
            Remove-Item -LiteralPath $finSesion -Force -ErrorAction SilentlyContinue
        }
        if (Test-Apagandose) {
            # Se acaba de pedir el apagado: mientras termina, la VM aun contesta pero se esta yendo. Se espera a
            # que VMware la de por apagada (lo normal son 1 o 2 s; hasta 2 min si estaba actualizando su sistema)
            # y luego se enciende de nuevo como siempre.
            $espera = [System.Diagnostics.Stopwatch]::StartNew()
            $avisado = $false
            while ($espera.Elapsed.TotalSeconds -lt 135 -and (Test-Encendida)) {
                if (-not $avisado -and $espera.Elapsed.TotalSeconds -gt 8) { [Console]::Error.WriteLine('docker-vm: esperando a que termine de apagarse...'); $avisado = $true }
                Start-Sleep -Milliseconds 400
            }
            Remove-Item -LiteralPath (Join-Path $datos 'apagando.txt') -Force -ErrorAction SilentlyContinue
        } elseif ((Test-Path $candado) -and (Test-Ssh)) { Open-Ventana; Fin 0 }
        # Sin esto, cada comando docker esperaria minuto y medio a una VM que no puede arrancar.
        if (-not (Test-Path -LiteralPath $vmrun)) { [Console]::Error.WriteLine("docker-vm: no se encuentra vmrun.exe ($vmrun). Revisa $archivoCfg."); Fin 1 }
        if (-not (Test-Path -LiteralPath $vmx))   { [Console]::Error.WriteLine("docker-vm: no existe la VM ($vmx). Revisa $archivoCfg."); Fin 1 }
        # Nota: si Windows no logra resolver la direccion de la VM (ARP) mientras arranca, no lo
        # reintenta por su cuenta hasta ~60 s despues, y ni SendARP ni mas intentos lo adelantan (medido: arranques
        # de 57 a 71 s). Lo resuelve la propia VM: su servicio docker-vm-anunciar.service pregunta por la
        # direccion de Windows al tener red y asi Windows aprende la suya al instante (medido: 13,8 s).
        $lanzada = $false
        $intentos = 0
        $proximaRevision = 0
        $reloj = [System.Diagnostics.Stopwatch]::StartNew()
        while ($reloj.Elapsed.TotalSeconds -lt 90) {
            # Cada 2 s se mira si VMware la tiene encendida. Si no (estaba apagada, o terminaba de apagarse cuando
            # se pidio), se enciende; una sola vez por llamada.
            if (-not $lanzada -and $reloj.Elapsed.TotalSeconds -ge $proximaRevision) {
                $proximaRevision = $reloj.Elapsed.TotalSeconds + 2
                if (-not (Test-Encendida)) {
                    [Console]::Error.WriteLine('docker-vm: estaba apagada, encendiendo (unos 15 s)...')
                    $salida = & $vmrun -T ws start $vmx nogui 2>&1
                    $intentos++
                    # Otra llamada simultanea puede haberla encendido: solo es un fallo si sigue sin estar encendida.
                    # Un fallo aislado puede ser que aun estuviera terminando de apagarse: se reintenta unas veces.
                    if ($LASTEXITCODE -ne 0 -and -not (Test-Encendida)) {
                        if ($intentos -ge 5) { [Console]::Error.WriteLine("docker-vm: VMware no pudo encenderla. $salida"); Fin 1 }
                    } else { $lanzada = $true }
                }
            }
            if (Test-Ssh) {
                if ($lanzada) { Start-Sleep -Milliseconds 1500 }
                Open-Ventana
                Fin 0
            }
            Start-Sleep -Milliseconds 500
        }
        # Encendida pero sin red: que al menos quede a la vista el panel, para poder apagarla.
        if (Test-Encendida) { Open-Ventana }
        [Console]::Error.WriteLine('docker-vm: no respondio en 90 s. Revisar VMware.')
        Fin 1
    }
    'apagar' {
        # Si VMware no la lista pero su candado sigue ahi, se intenta igual: la ruta puede no haberse reconocido.
        if (-not (Test-Encendida) -and -not (Test-Path (Join-Path (Split-Path -Parent $vmx) '*.lck'))) { Write-Host 'docker-vm ya estaba apagada.'; Fin 0 }
        Write-Host 'Apagando docker-vm de forma ordenada...'
        Set-Content -LiteralPath (Join-Path $datos 'apagando.txt') -Value ([DateTime]::UtcNow.Ticks)
        & $vmrun -T ws stop $vmx soft 2>&1 | Out-Null
        for ($i = 0; $i -lt 90; $i++) {
            if (-not (Test-Encendida)) { Write-Host 'docker-vm apagada.'; Fin 0 }
            Start-Sleep -Milliseconds 500
        }
        Write-Host 'No se apago en 45 s. Sigue encendida.' -ForegroundColor Yellow
        Fin 1
    }
    'estado' {
        if (Test-Encendida) {
            Open-Ventana
            Write-Host "docker-vm: ENCENDIDA (IP $ip)" -ForegroundColor Green
            if (Test-Ssh) {
                $n = & ssh -o BatchMode=yes -o ConnectTimeout=5 docker-vm "docker ps --format '{{.Names}}' | wc -l; uptime -p" 2>$null
                if ($n) { Write-Host ("  contenedores corriendo: {0} | {1}" -f $n[0], $n[1]) }
            } else { Write-Host '  todavia arrancando (SSH no responde).' }
        } else {
            Write-Host "docker-vm: apagada (IP $ip cuando esta encendida)" -ForegroundColor Yellow
        }
        Fin 0
    }
}
