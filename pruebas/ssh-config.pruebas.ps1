<#
ssh-config.pruebas.ps1 - Pruebas de la funcion que modifica ~/.ssh/config (Update-ConfigSsh, en scripts\comun.ps1).
Trabaja solo con archivos temporales: no toca el ~/.ssh/config real. Sin dependencias.
  powershell -ExecutionPolicy Bypass -File .\pruebas\ssh-config.pruebas.ps1     (Windows PowerShell 5.1)
  pwsh -File .\pruebas\ssh-config.pruebas.ps1                                   (PowerShell 7)
Sale con codigo 1 si alguna falla.
#>
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\comun.ps1')

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('docker-vm-pruebas-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$script:fallos = 0
$script:n = 0

function Nuevo([string]$Texto) {
    # Crea un archivo de prueba con ese contenido exacto y devuelve su ruta. $null = no crear el archivo.
    $script:n++
    $ruta = Join-Path $tmp ("config-$($script:n)")
    if ($null -ne $Texto) { [System.IO.File]::WriteAllText($ruta, $Texto, (New-Object System.Text.UTF8Encoding($false))) }
    return $ruta
}
function Leer([string]$Ruta) { if (Test-Path -LiteralPath $Ruta) { return [System.IO.File]::ReadAllText($Ruta) } else { return $null } }
function Comprobar([string]$Nombre, [bool]$Condicion) {
    if ($Condicion) { Write-Host "  bien   $Nombre" -ForegroundColor Green }
    else { Write-Host "  FALLA  $Nombre" -ForegroundColor Red; $script:fallos++ }
}
function Lanza([scriptblock]$Codigo) { try { & $Codigo | Out-Null; return $false } catch { return $true } }

$bloque = Get-BloqueSsh '192.168.50.10' 'C:\ruta con espacios\scripts\docker-vm.ps1'
$bloque2 = Get-BloqueSsh '192.168.60.10' 'C:\otra\scripts\docker-vm.ps1'
$textoBloque = ($bloque -join "`r`n") + "`r`n"
$ajeno = "Host vps`r`n    HostName example.org`r`n    User yo`r`n`r`nHost *`r`n    ServerAliveInterval 30`r`n"

Write-Host 'Instalar'
$f = Nuevo $null
$cambio = Update-ConfigSsh -Ruta $f -Bloque $bloque
Comprobar 'sin archivo: lo crea solo con el bloque' ($cambio -and (Leer $f) -eq $textoBloque)

$f = Nuevo $ajeno
[void](Update-ConfigSsh -Ruta $f -Bloque $bloque)
Comprobar 'con contenido: bloque arriba, linea en blanco y lo ajeno intacto' ((Leer $f) -eq ($textoBloque + "`r`n" + $ajeno))
Comprobar 'deja copia previa (.docker-vm.bak) con el contenido original' ((Leer "$f.docker-vm.bak") -eq $ajeno)

$antes = Leer $f
$cambio = Update-ConfigSsh -Ruta $f -Bloque $bloque
Comprobar 'repetir no cambia nada' ((-not $cambio) -and (Leer $f) -eq $antes)

[void](Update-ConfigSsh -Ruta $f -Bloque $bloque2)
[void](Update-ConfigSsh -Ruta $f -Bloque $bloque)
Comprobar 'cambiar el bloque y volver: sin lineas en blanco de mas' ((Leer $f) -eq $antes)

Write-Host 'Desinstalar'
$cambio = Update-ConfigSsh -Ruta $f
Comprobar 'quita el bloque y deja lo ajeno exactamente como estaba' ($cambio -and (Leer $f) -eq $ajeno)

$f = Nuevo $textoBloque
[void](Update-ConfigSsh -Ruta $f)
Comprobar 'archivo que solo tenia el bloque: queda vacio' ((Leer $f) -eq '')

$f = Nuevo $ajeno
$cambio = Update-ConfigSsh -Ruta $f
Comprobar 'sin bloque: no toca el archivo ni crea copia' ((-not $cambio) -and (Leer $f) -eq $ajeno -and -not (Test-Path -LiteralPath "$f.docker-vm.bak"))

$raro = "`r`n`r`nHost vps`r`n    User yo"
$f = Nuevo $raro
$cambio = Update-ConfigSsh -Ruta $f
Comprobar 'sin bloque, con blancos al principio y sin salto final: tampoco lo toca' ((-not $cambio) -and (Leer $f) -eq $raro)

$f = Nuevo ($textoBloque + "`r`n" + "Host unico`r`n")
[void](Update-ConfigSsh -Ruta $f)
Comprobar 'una sola linea ajena: se conserva' ((Leer $f) -eq "Host unico`r`n")

Write-Host 'Casos delicados'
$roto = ($bloque[0..3] -join "`r`n") + "`r`n" + $ajeno
$f = Nuevo $roto
Comprobar 'marca de inicio sin marca de fin: error' (Lanza { Update-ConfigSsh -Ruta $f })
Comprobar '  y el archivo queda intacto' ((Leer $f) -eq $roto)
Comprobar '  tambien al instalar' ((Lanza { Update-ConfigSsh -Ruta $f -Bloque $bloque }) -and (Leer $f) -eq $roto)

$propio = "Host docker-vm`r`n    HostName 10.0.0.5`r`n"
$f = Nuevo $propio
Comprobar 'entrada docker-vm ajena al instalador: error al instalar' ((Lanza { Update-ConfigSsh -Ruta $f -Bloque $bloque }) -and (Leer $f) -eq $propio)

foreach ($forma in 'Host=docker-vm', 'Host "docker-vm"', 'Host otro docker-vm-panel') {
    $f = Nuevo ("$forma`r`n    HostName 10.0.0.5`r`n")
    Comprobar "entrada ajena escrita como [$forma]: error al instalar" (Lanza { Update-ConfigSsh -Ruta $f -Bloque $bloque })
}

$parecido = "Host mi-docker-vm-viejo`r`n    HostName 10.0.0.6`r`n"
$f = Nuevo $parecido
Comprobar 'un nombre parecido (mi-docker-vm-viejo) no estorba' (-not (Lanza { Update-ConfigSsh -Ruta $f -Bloque $bloque }))

$lf = "Host vps`n    HostName example.org`n"
$f = Nuevo $lf
[void](Update-ConfigSsh -Ruta $f -Bloque $bloque)
Comprobar 'archivo con saltos LF: sigue en LF' (-not ((Leer $f).Contains("`r")))
[void](Update-ConfigSsh -Ruta $f)
Comprobar '  y al quitar el bloque vuelve a ser identico' ((Leer $f) -eq $lf)

$sinFinal = "Host vps`r`n    HostName example.org"
$f = Nuevo $sinFinal
[void](Update-ConfigSsh -Ruta $f -Bloque $bloque)
[void](Update-ConfigSsh -Ruta $f)
Comprobar 'archivo sin salto final: no pierde la ultima linea' ((Leer $f) -eq ($sinFinal + "`r`n"))

$huecos = "`r`n`r`nHost a`r`n    User x`r`n`r`n`r`nHost b`r`n    User y`r`n`r`n"
$f = Nuevo $huecos
[void](Update-ConfigSsh -Ruta $f -Bloque $bloque)
[void](Update-ConfigSsh -Ruta $f)
Comprobar 'lineas en blanco interiores se conservan' ((Leer $f) -eq "Host a`r`n    User x`r`n`r`n`r`nHost b`r`n    User y`r`n")

$f = Nuevo ''
[void](Update-ConfigSsh -Ruta $f -Bloque $bloque)
Comprobar 'archivo vacio: queda solo el bloque' ((Leer $f) -eq $textoBloque)

Write-Host 'Orden codificada'
$linea = $bloque | Where-Object { $_ -like 'Match originalhost*' }
$b64 = ($linea -split ' ')[-1].TrimEnd('"')
$orden = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($b64))
Comprobar 'la linea Match lleva la ruta entre comillas simples' ($orden -eq "`$ProgressPreference = 'SilentlyContinue'; & 'C:\ruta con espacios\scripts\docker-vm.ps1' encender; exit `$LASTEXITCODE")
$conApostrofo = Get-BloqueSsh '192.168.50.10' "C:\O'Brien\scripts\docker-vm.ps1"
$b64 = ((($conApostrofo | Where-Object { $_ -like 'Match originalhost*' }) -split ' ')[-1]).TrimEnd('"')
$orden = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($b64))
Comprobar 'un apostrofo en la ruta queda duplicado' ($orden.Contains("'C:\O''Brien\scripts\docker-vm.ps1'"))
Comprobar 'la linea Match no contiene comillas dobles interiores' ((($linea.ToCharArray() | Where-Object { $_ -eq '"' }).Count) -eq 2)

function Bytes([string]$Ruta) { return [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Ruta)) }
function NuevoBytes([byte[]]$Datos) {
    $script:n++
    $ruta = Join-Path $tmp ("config-$($script:n)")
    [System.IO.File]::WriteAllBytes($ruta, $Datos)
    return $ruta
}
$ascii = [System.Text.Encoding]::ASCII

Write-Host 'Codificacion del archivo'
# "# Se" + n con tilde en ANSI (0xF1) + "or" ...: un archivo que no es UTF-8 valido
$ansi = [byte[]]($ascii.GetBytes('# Se') + [byte]0xF1 + $ascii.GetBytes("or`r`nHost a`r`n    User x`r`n"))
$f = NuevoBytes $ansi
[void](Update-ConfigSsh -Ruta $f -Bloque $bloque)
$tras = [System.IO.File]::ReadAllBytes($f)
Comprobar 'archivo en ANSI: el byte de la letra con tilde sigue ahi tras instalar' (($tras | Where-Object { $_ -eq 0xF1 }).Count -eq 1 -and ($tras | Where-Object { $_ -eq 0xEF -or $_ -eq 0xBF }).Count -eq 0)
[void](Update-ConfigSsh -Ruta $f)
Comprobar '  y al quitar el bloque queda byte a byte como estaba' ((Bytes $f) -eq [Convert]::ToBase64String($ansi))

# lo mismo en UTF-8 (0xC3 0xB1)
$utf8 = [byte[]]($ascii.GetBytes('# Se') + [byte]0xC3 + [byte]0xB1 + $ascii.GetBytes("or`r`nHost a`r`n    User x`r`n"))
$f = NuevoBytes $utf8
[void](Update-ConfigSsh -Ruta $f -Bloque $bloque)
[void](Update-ConfigSsh -Ruta $f)
Comprobar 'archivo en UTF-8 con letras con tilde: byte a byte igual' ((Bytes $f) -eq [Convert]::ToBase64String($utf8))

$conBom = [byte[]]([byte[]](0xEF, 0xBB, 0xBF) + $ascii.GetBytes("Host a`r`n    User x`r`n"))
$f = NuevoBytes $conBom
[void](Update-ConfigSsh -Ruta $f -Bloque $bloque)
$tras = [System.IO.File]::ReadAllBytes($f)
Comprobar 'archivo con BOM: el BOM sigue al principio y no en medio' ($tras[0] -eq 0xEF -and $tras[1] -eq 0xBB -and $tras[2] -eq 0xBF -and ($tras | Where-Object { $_ -eq 0xBB }).Count -eq 1)
[void](Update-ConfigSsh -Ruta $f)
Comprobar '  y al quitar el bloque queda byte a byte como estaba' ((Bytes $f) -eq [Convert]::ToBase64String($conBom))

Write-Host 'Lo que entiende ssh'
Comprobar 'la orden usa la ruta completa de powershell.exe' ($linea -match ' !exec "[A-Za-z]:/[^" ]*/System32/WindowsPowerShell/v1\.0/powershell\.exe -NoProfile ')
Comprobar 'el bloque termina cerrando la condicion (Match all)' ($bloque[$bloque.Count - 2] -eq 'Match all')
$tras = $bloque[[array]::IndexOf($bloque, $linea) + 1]
Comprobar 'si no se enciende, la conexion se corta con ProxyCommand y ruta completa' ($tras -match '^    ProxyCommand [A-Za-z]:/[^" ]*/System32/WindowsPowerShell/v1\.0/powershell\.exe -NoProfile -NonInteractive -Command exit 1$')
if (Get-Command ssh -ErrorAction SilentlyContinue) {
    # Opciones generales del usuario al principio de su archivo: tienen que seguir valiendo para cualquier servidor.
    $f = Nuevo "ServerAliveInterval 37`r`nHost vps`r`n    HostName example.org`r`n"
    [void](Update-ConfigSsh -Ruta $f -Bloque $bloque)
    $ErrorActionPreference = 'Continue'
    $resuelto = & ssh -F $f -G otro-servidor 2>$null
    $ErrorActionPreference = 'Stop'
    Comprobar 'las opciones generales del usuario siguen aplicandose a otros servidores' ([bool]($resuelto | Where-Object { $_ -eq 'serveraliveinterval 37' }))
    Comprobar 'otros servidores no heredan nada de docker-vm' (-not ($resuelto | Where-Object { $_ -like 'user dvm' -or $_ -like '*docker-vm_ed25519*' }))
} else {
    Write-Host '  (sin ssh en el PATH: se omiten dos comprobaciones)' -ForegroundColor Yellow
}

Write-Host 'Rutas con comillas'
foreach ($caso in @(@('apostrofo recto', "C:\O'Brien\scripts\docker-vm.ps1"), @('apostrofo tipografico', ("C:\Ana" + [char]0x2019 + "s repos\scripts\docker-vm.ps1")))) {
    $bl = Get-BloqueSsh '192.168.50.10' $caso[1]
    $codificada = ((($bl | Where-Object { $_ -like 'Match originalhost*' }) -split ' ')[-1]).TrimEnd('"')
    $texto = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($codificada))
    $errores = $null; $tokens = $null
    $arbol = [System.Management.Automation.Language.Parser]::ParseInput($texto, [ref]$tokens, [ref]$errores)
    $literal = $arbol.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.StringConstantType -eq 'SingleQuoted' }, $true) | Where-Object { $_.Value -like '*docker-vm.ps1' } | Select-Object -First 1
    Comprobar "ruta con $($caso[0]): la orden es PowerShell valido y la ruta llega intacta" ($errores.Count -eq 0 -and $literal -and $literal.Value -ceq $caso[1])
}

Remove-Item -LiteralPath $tmp -Recurse -Force
Write-Host ''
if ($script:fallos -gt 0) { Write-Host "$($script:fallos) prueba(s) fallaron." -ForegroundColor Red; exit 1 }
Write-Host 'Todas las pruebas pasaron.' -ForegroundColor Green
