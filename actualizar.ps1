<#
actualizar.ps1 (vmdock) - Trae la version mas reciente de docker-vm desde el repositorio y la deja instalada.
  1. Mira si el repositorio tiene una version mas nueva (archivo VERSION) y ensena los cambios.
  2. Pregunta; si se acepta, hace "git pull" (solo avance rapido: nunca pisa cambios tuyos).
  3. Cierra el panel sin apagar la VM, vuelve a compilar e instalar, y abre el panel de nuevo.
No crea ni modifica la VM. Necesita git y que esta carpeta sea un clon del repositorio.

  powershell -ExecutionPolicy Bypass -File .\actualizar.ps1                 pregunta antes de actualizar
  powershell -ExecutionPolicy Bypass -File .\actualizar.ps1 -Si             actualiza sin preguntar
  powershell -ExecutionPolicy Bypass -File .\actualizar.ps1 -SoloComprobar  solo dice si hay version nueva

Compatible con Windows PowerShell 5.1. Solo ASCII.
#>
param([switch]$Si, [switch]$SoloComprobar, [switch]$SoloDescargar, [switch]$Pausa)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\comun.ps1')
$raiz = $PSScriptRoot

function Salir([int]$Codigo) {
    if ($Pausa) { Write-Host ''; [void](Read-Host 'Pulsa Enter para cerrar') }
    exit $Codigo
}
function Get-Version([string]$Texto) {
    $v = $null
    if ("$Texto".Trim() -match '^\d+(\.\d+){1,3}$' -and [version]::TryParse("$Texto".Trim(), [ref]$v)) { return $v }
    return $null
}

try {
    Write-Paso 'Buscar una version nueva'
    $codigo = $null
    if (Test-Path -LiteralPath (Join-Path $raiz 'VERSION')) { $codigo = Get-Version (Get-Content -LiteralPath (Join-Path $raiz 'VERSION') -TotalCount 1) }
    if (-not $codigo) { throw 'No se puede leer la version del codigo (archivo VERSION).' }
    # Lo instalado de verdad lo dice config.json; el codigo puede ir por delante si una actualizacion se quedo a medias.
    $cfg = Get-ConfigGuardada
    $instalada = $null
    if ($cfg -and $cfg.PSObject.Properties['version']) { $instalada = Get-Version $cfg.version }
    if (-not $instalada) { $instalada = $codigo }
    if (-not (Get-Command git -ErrorAction SilentlyContinue) -or -not (Test-Path -LiteralPath (Join-Path $raiz '.git'))) {
        Write-Aviso 'Esta carpeta no es un clon de git (o falta git): no se puede actualizar sola.'
        Write-Nota  "Descarga de nuevo el repositorio (https://github.com/$($script:Repositorio)) sobre esta carpeta y ejecuta instalar.ps1."
        Salir 1
    }
    if ((Invoke-Nativo 'git' @('-C', $raiz, 'fetch', '--quiet', 'origin')) -ne 0) { throw 'git no pudo consultar el repositorio (sin red?).' }
    $rama = "$(Invoke-NativoSalida 'git' @('-C', $raiz, 'rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{u}'))".Trim()
    if (-not $rama) { $rama = 'origin/main' }
    $archivoRemoto = "$($rama):VERSION"
    $primera = Invoke-NativoSalida 'git' @('-C', $raiz, 'show', $archivoRemoto) | Select-Object -First 1
    $remota = Get-Version "$primera"
    if (-not $remota) { throw "No se pudo leer la version publicada ($rama)." }
    $hayQueDescargar = ($remota -gt $codigo)
    $hayQueInstalar = $hayQueDescargar -or ($codigo -gt $instalada)
    if (-not $hayQueInstalar) {
        Write-Hecho "Ya tienes la ultima version ($instalada)."
        Salir 0
    }
    if ($hayQueDescargar) {
        Write-Hecho "Instalada: $instalada    Publicada: $remota"
        $cambios = @(Invoke-NativoSalida 'git' @('-C', $raiz, 'log', '--no-merges', '--format=  - %s', "HEAD..$rama") | Select-Object -First 25)
        if ($cambios.Count -gt 0) { Write-Host ''; Write-Host '   Cambios:'; $cambios | ForEach-Object { Write-Host "   $_" } }
    } else {
        Write-Hecho "El codigo ya esta en la version $codigo, pero lo instalado es la $($instalada): falta terminar de instalar."
    }
    if ($SoloComprobar) { Salir 0 }

    if ($hayQueDescargar) {
        $propios = @(Invoke-NativoSalida 'git' @('-C', $raiz, 'status', '--porcelain', '--untracked-files=no'))
        if ($propios.Count -gt 0) {
            Write-Aviso 'Has modificado archivos del repositorio; no se actualiza para no pisarlos:'
            $propios | Select-Object -First 10 | ForEach-Object { Write-Nota "  $_" }
            Write-Nota 'Guarda o descarta esos cambios (git stash, git checkout) y repite.'
            Salir 1
        }
    }
    if (-not $Si) {
        Write-Host ''
        $r = ''
        try { $r = Read-Host '   Actualizar ahora? (s/N)' } catch { }
        if ($r -notmatch '^[sSyY]') { Write-Nota 'No se actualiza.'; Salir 0 }
    }

    if ($hayQueDescargar) {
        Write-Paso 'Descargar'
        if ((Invoke-Nativo 'git' @('-C', $raiz, 'merge', '--ff-only', '--quiet', $rama)) -ne 0) {
            throw 'git no pudo avanzar a la version publicada (la historia local se ha separado de la del repositorio).'
        }
        Write-Hecho "Codigo en la version $remota"
    }
    if ($SoloDescargar) { Salir 0 }

    # El panel tiene abiertos los archivos que hay que recompilar. Se cierra su proceso sin pasar por su cierre
    # normal, que apagaria la VM: la VM sigue encendida y el panel vuelve a abrirse al final.
    $fallo = $null
    try { & (Join-Path $raiz 'instalar.ps1') -SinPrueba -CerrarPanel } catch { $fallo = $_.Exception.Message }

    # Pase lo que pase, si la VM esta encendida tiene que quedar con su panel.
    $cfg = Get-ConfigGuardada
    if ($cfg -and $cfg.vmrun -and (Test-VmEncendida $cfg.vmrun $cfg.vmx)) {
        Write-Paso 'Abrir el panel'
        & (Join-Path $raiz 'scripts\docker-vm.ps1') estado
    }
    if ($fallo) { throw "el codigo se descargo, pero no se pudo instalar: $fallo Vuelve a ejecutar actualizar.ps1 para terminar." }
    Write-Host ''
    Write-Host "Actualizado a la version $remota." -ForegroundColor Green
    Salir 0
} catch {
    Write-Host ''
    Write-Host "No se pudo actualizar: $($_.Exception.Message)" -ForegroundColor Red
    Salir 1
}
