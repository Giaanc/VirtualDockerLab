<#
crear-iconos.ps1 - Dibuja los iconos del panel: una pantalla con un cubo dentro (una maquina virtual que lleva
contenedores) sobre fondo oscuro, y un punto de estado (verde = encendida, ambar = apagando, gris = apagada).
Genera archivos .ico con varios tamanos (16 a 256 px) en esta misma carpeta. Usa System.Drawing
(Windows PowerShell 5.1):  powershell -ExecutionPolicy Bypass -File .\crear-iconos.ps1
Para usar iconos propios sin tocar el programa, deja tres archivos con estos mismos nombres en
%LOCALAPPDATA%\docker-vm\iconos\.
#>
Add-Type -AssemblyName System.Drawing
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path

function New-Color([string]$hex, [int]$a = 255) { $h = $hex.TrimStart('#'); [System.Drawing.Color]::FromArgb($a, [Convert]::ToInt32($h.Substring(0, 2), 16), [Convert]::ToInt32($h.Substring(2, 2), 16), [Convert]::ToInt32($h.Substring(4, 2), 16)) }

function New-RoundRect([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $r * 2
    $p.AddArc($x, $y, $d, $d, 180, 90); $p.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
    $p.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90); $p.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
    $p.CloseFigure(); return $p
}

function New-Poligono([float[]]$xy) {
    $pts = New-Object 'System.Drawing.PointF[]' ($xy.Count / 2)
    for ($i = 0; $i -lt $pts.Count; $i++) { $pts[$i] = New-Object System.Drawing.PointF $xy[2 * $i], $xy[2 * $i + 1] }
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $p.AddPolygon($pts); return $p
}

function New-Frame([int]$tam, [string]$colorEstado) {
    $bmp = New-Object System.Drawing.Bitmap $tam, $tam, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.ScaleTransform($tam / 256.0, $tam / 256.0)

    # Fondo: cuadrado redondeado oscuro con degradado
    $fondo = New-RoundRect 6 6 244 244 54
    $grad = New-Object System.Drawing.Drawing2D.LinearGradientBrush((New-Object System.Drawing.PointF 0, 0), (New-Object System.Drawing.PointF 0, 256), (New-Color '#2a2f4a'), (New-Color '#16161e'))
    $g.FillPath($grad, $fondo)

    # Pantalla: marco azul con el interior oscuro, pie y base
    $marco = New-RoundRect 34 44 188 132 20
    $azul = New-Object System.Drawing.Drawing2D.LinearGradientBrush((New-Object System.Drawing.PointF 0, 44), (New-Object System.Drawing.PointF 0, 176), (New-Color '#7dcfff'), (New-Color '#7aa2f7'))
    $g.FillPath($azul, $marco)
    $g.FillPath((New-Object System.Drawing.SolidBrush (New-Color '#1a1b26')), (New-RoundRect 48 58 160 104 10))
    $g.FillPath((New-Object System.Drawing.SolidBrush (New-Color '#7aa2f7')), (New-Poligono @(112, 176, 144, 176, 150, 204, 106, 204)))
    $g.FillPath((New-Object System.Drawing.SolidBrush (New-Color '#7aa2f7')), (New-RoundRect 82 202 92 16 8))

    # Cubo dentro de la pantalla: tres caras
    $g.FillPath((New-Object System.Drawing.SolidBrush (New-Color '#c0caf5')), (New-Poligono @(128, 72, 162, 90, 128, 108, 94, 90)))
    $g.FillPath((New-Object System.Drawing.SolidBrush (New-Color '#7dcfff')), (New-Poligono @(94, 90, 128, 108, 128, 148, 94, 130)))
    $g.FillPath((New-Object System.Drawing.SolidBrush (New-Color '#bb9af7')), (New-Poligono @(128, 108, 162, 90, 162, 130, 128, 148)))

    # Punto de estado con anillo oscuro
    $g.FillEllipse((New-Object System.Drawing.SolidBrush (New-Color '#16161e')), 164, 164, 84, 84)
    $g.FillEllipse((New-Object System.Drawing.SolidBrush (New-Color $colorEstado)), 176, 176, 60, 60)
    $g.FillEllipse((New-Object System.Drawing.SolidBrush (New-Color '#ffffff' 70)), 188, 184, 24, 16)

    $g.Dispose()
    return $bmp
}

function Save-Ico([string]$ruta, [string]$colorEstado) {
    $tams = 16, 20, 24, 32, 40, 48, 64, 128, 256
    $pngs = foreach ($t in $tams) {
        $bmp = New-Frame $t $colorEstado
        $ms = New-Object System.IO.MemoryStream
        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
        , $ms.ToArray()
    }
    $out = New-Object System.IO.MemoryStream
    $w = New-Object System.IO.BinaryWriter $out
    $w.Write([uint16]0); $w.Write([uint16]1); $w.Write([uint16]$tams.Count)
    $offset = 6 + 16 * $tams.Count
    for ($i = 0; $i -lt $tams.Count; $i++) {
        $t = $tams[$i]; $dato = $pngs[$i]
        $w.Write([byte]$(if ($t -ge 256) { 0 } else { $t })); $w.Write([byte]$(if ($t -ge 256) { 0 } else { $t }))
        $w.Write([byte]0); $w.Write([byte]0); $w.Write([uint16]1); $w.Write([uint16]32)
        $w.Write([uint32]$dato.Length); $w.Write([uint32]$offset); $offset += $dato.Length
    }
    foreach ($dato in $pngs) { $w.Write($dato) }
    [System.IO.File]::WriteAllBytes($ruta, $out.ToArray())
    $w.Dispose()
}

Save-Ico (Join-Path $dir 'docker-vm-encendida.ico') '#9ece6a'
Save-Ico (Join-Path $dir 'docker-vm-apagando.ico') '#e0af68'
Save-Ico (Join-Path $dir 'docker-vm-apagada.ico') '#565f89'
# Vista previa grande y pequena para revisar el dibujo
$prev = New-Frame 256 '#9ece6a'; $prev.Save((Join-Path $dir 'vista-previa.png'), [System.Drawing.Imaging.ImageFormat]::Png); $prev.Dispose()
$tira = New-Object System.Drawing.Bitmap 240, 64
$gt = [System.Drawing.Graphics]::FromImage($tira); $gt.Clear((New-Color '#202020')); $x = 8
foreach ($t in 16, 24, 32, 48) { $b = New-Frame $t '#9ece6a'; $gt.DrawImage($b, $x, [int]((64 - $t) / 2)); $x += $t + 16; $b.Dispose() }
$gt.Dispose(); $tira.Save((Join-Path $dir 'vista-previa-tamanos.png'), [System.Drawing.Imaging.ImageFormat]::Png); $tira.Dispose()
'Iconos creados.'
