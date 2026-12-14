<#
desinstalar.ps1 (vmdock) - Quita de Windows lo que puso instalar.ps1. No requiere administrador.
  - Tarea programada, aspecto de la consola, bloque de ~/.ssh/config, contexto de Docker,
    accesos directos y la carpeta %LOCALAPPDATA%\docker-vm.
  - Pregunta si quieres borrar tambien la VM (por defecto la conserva). Para no tener que contestar:
      -BorrarVm      borra la VM sin preguntar (y con ella su clave SSH, que ya no sirve para nada)
      -ConservarVm   conserva la VM sin preguntar
      -BorrarClave   conservando la VM, borra su clave SSH (la VM queda inaccesible; pide confirmacion)
El archivo hosts de Windows, si se modifico con hosts-docker.ps1, hay que limpiarlo a mano (requiere administrador).
Compatible con Windows PowerShell 5.1. Solo ASCII.
#>
param([switch]$BorrarVm, [switch]$ConservarVm, [switch]$BorrarClave)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\comun.ps1')

$cfg = $null
if (Test-Path -LiteralPath $script:ArchivoCfg) {
    try { $cfg = Get-Content -LiteralPath $script:ArchivoCfg -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
}

if ($BorrarVm -and $ConservarVm) { throw 'Indica -BorrarVm o -ConservarVm, no los dos.' }

# 1. Decidir que se hace con la VM, sin tocarla todavia.
$hayVm = [bool]($cfg -and $cfg.vmrun -and $cfg.vmx -and (Test-Path -LiteralPath $cfg.vmrun))
$borrar = $false
if ($hayVm) {
    $borrar = [bool]$BorrarVm
    if (-not $BorrarVm -and -not $ConservarVm -and (Test-Path -LiteralPath $cfg.vmx)) {
        Write-Host ''
        Write-Host "   La VM esta en: $(Split-Path -Parent $cfg.vmx)"
        Write-Host '   Borrarla elimina para siempre sus imagenes, contenedores y volumenes.'
        $respuesta = ''
        try { $respuesta = Read-Host '   Quieres borrar tambien la VM? Escribe BORRAR para borrarla, o pulsa Enter para conservarla' } catch { }
        $borrar = ($respuesta -ceq 'BORRAR')
    }
}
if ($BorrarClave -and -not $borrar) {
    Write-Aviso 'La VM se conserva, pero sin su clave SSH ya no se podra entrar en ella: es la unica que acepta.'
    $respuesta = ''
    try { $respuesta = Read-Host '   Escribe SI para borrar la clave de todos modos' } catch { }
    if ($respuesta -cne 'SI') { $BorrarClave = $false; Write-Nota 'La clave se conserva.' }
}

# 2. Desconectar Windows primero: mientras existan el alias y el contexto, cualquier programa que llame a docker
#    volveria a encender la VM en mitad de la desinstalacion.
Write-Paso 'Panel'
[void](Stop-PanelSinApagar)
$tarea = Get-ScheduledTask -TaskName $script:NombreTarea -ErrorAction SilentlyContinue
if ($tarea) { $tarea | Unregister-ScheduledTask -Confirm:$false; Write-Hecho 'Tarea programada quitada.' }
if (Test-Path -LiteralPath $script:ClaveConsola) { Remove-Item -LiteralPath $script:ClaveConsola -Recurse -Force; Write-Hecho 'Aspecto de la consola quitado.' }

Write-Paso 'SSH'
$archivoSsh = Join-Path $env:USERPROFILE '.ssh\config'
if (Test-Path -LiteralPath $archivoSsh) {
    if (Update-ConfigSsh -Ruta $archivoSsh) { Write-Hecho 'Bloque docker-vm quitado de ~/.ssh/config (copia previa en config.docker-vm.bak).' }
}

Write-Paso 'Docker'
if (Get-Command docker -ErrorAction SilentlyContinue) {
    $contextos = @(& docker context ls --format '{{.Name}}')
    if ($contextos -contains 'docker-vm') {
        [void](Invoke-Nativo 'docker' @('context', 'use', 'default'))
        [void](Invoke-Nativo 'docker' @('context', 'rm', '-f', 'docker-vm'))
        Write-Hecho 'Contexto "docker-vm" quitado; queda activo "default".'
    }
}

# 3. Ahora si, la VM.
Write-Paso 'VM'
$vmBorrada = $false
if ($hayVm) {
    if (Test-VmEncendida $cfg.vmrun $cfg.vmx) {
        Write-Nota 'Esta encendida: se apaga de forma ordenada.'
        [void](Invoke-Nativo $cfg.vmrun @('-T', 'ws', 'stop', $cfg.vmx, 'soft'))
    }
    if ($borrar) {
        if ((Invoke-Nativo $cfg.vmrun @('-T', 'ws', 'deleteVM', $cfg.vmx)) -eq 0) { Write-Hecho 'VM borrada.'; $vmBorrada = $true }
        else { Write-Aviso "VMware no pudo borrarla; borra a mano su carpeta: $(Split-Path -Parent $cfg.vmx)" }
    } else { Write-Nota "Se conserva: $($cfg.vmx)" }
} else { Write-Nota 'No hay configuracion; no se toca ninguna VM.' }

if ($BorrarClave -or $vmBorrada) {
    foreach ($f in $script:ClaveSsh, "$($script:ClaveSsh).pub", (Join-Path $env:USERPROFILE '.ssh\known_hosts_docker-vm')) {
        if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
    }
    Write-Hecho 'Clave SSH borrada.'
} else { Write-Nota "Se conserva la clave: $($script:ClaveSsh)" }

Write-Paso 'Accesos directos y datos'
$escritorio = [Environment]::GetFolderPath('Desktop')
foreach ($n in 'Encender', 'Apagar', 'Estado') {
    $lnk = Join-Path $escritorio "Docker VM - $n.lnk"
    if (Test-Path -LiteralPath $lnk) { Remove-Item -LiteralPath $lnk -Force }
}
# De la carpeta de datos solo se borra lo que se sabe que es de docker-vm, nunca la carpeta entera a ciegas.
if (Test-Path -LiteralPath $script:CarpetaDatos) {
    foreach ($f in 'config.json', 'panel.log', 'panel-ventana.txt', 'ventana-lanzada.txt', 'apagando.txt', 'fin-de-sesion.txt', 'actualizacion.json', 'migracion-fallida.log', 'migrando.txt') {
        $ruta = Join-Path $script:CarpetaDatos $f
        if (Test-Path -LiteralPath $ruta) { Remove-Item -LiteralPath $ruta -Force }
    }
    $iconos = Join-Path $script:CarpetaDatos 'iconos'
    if (Test-Path -LiteralPath $iconos) {
        Get-ChildItem -LiteralPath $iconos -File -Filter 'docker-vm-*.ico' | Remove-Item -Force
        if (-not (Get-ChildItem -LiteralPath $iconos -Force)) { Remove-Item -LiteralPath $iconos -Force }
    }
    $quedan = @(Get-ChildItem -LiteralPath $script:CarpetaDatos -Force)
    if ($quedan.Count -eq 0) { Remove-Item -LiteralPath $script:CarpetaDatos -Force; Write-Hecho "$($script:CarpetaDatos) borrada." }
    else { Write-Aviso "En $($script:CarpetaDatos) quedan archivos que no son de docker-vm y no se tocan: $(($quedan | ForEach-Object { $_.Name }) -join ', ')" }
}

Write-Host ''
Write-Host 'Desinstalado.' -ForegroundColor Green
Write-Nota 'Si usaste hosts-docker.ps1, quita a mano las lineas de host.docker.internal del archivo hosts (como administrador).'
