<#
make-icons.ps1 - Draws the panel icons: a screen with a cube inside (a virtual machine that carries
containers) on a dark background, and a status dot (green = running, amber = stopping, gray = stopped).
Writes .ico files with several sizes (16 to 256 px) to this same folder. Uses System.Drawing
(Windows PowerShell 5.1):  powershell -ExecutionPolicy Bypass -File .\make-icons.ps1
To use your own icons without changing the program, put three files with these same names in
%LOCALAPPDATA%\docker-vm\icons\.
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

function New-Polygon([float[]]$xy) {
    $pts = New-Object 'System.Drawing.PointF[]' ($xy.Count / 2)
    for ($i = 0; $i -lt $pts.Count; $i++) { $pts[$i] = New-Object System.Drawing.PointF $xy[2 * $i], $xy[2 * $i + 1] }
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $p.AddPolygon($pts); return $p
}

function New-Frame([int]$size, [string]$statusColor) {
    $bmp = New-Object System.Drawing.Bitmap $size, $size, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.ScaleTransform($size / 256.0, $size / 256.0)

    # Background: dark rounded square with a gradient
    $background = New-RoundRect 6 6 244 244 54
    $grad = New-Object System.Drawing.Drawing2D.LinearGradientBrush((New-Object System.Drawing.PointF 0, 0), (New-Object System.Drawing.PointF 0, 256), (New-Color '#2a2f4a'), (New-Color '#16161e'))
    $g.FillPath($grad, $background)

    # Screen: blue bezel with a dark inside, stand and base
    $bezel = New-RoundRect 34 44 188 132 20
    $blue = New-Object System.Drawing.Drawing2D.LinearGradientBrush((New-Object System.Drawing.PointF 0, 44), (New-Object System.Drawing.PointF 0, 176), (New-Color '#7dcfff'), (New-Color '#7aa2f7'))
    $g.FillPath($blue, $bezel)
    $g.FillPath((New-Object System.Drawing.SolidBrush (New-Color '#1a1b26')), (New-RoundRect 48 58 160 104 10))
    $g.FillPath((New-Object System.Drawing.SolidBrush (New-Color '#7aa2f7')), (New-Polygon @(112, 176, 144, 176, 150, 204, 106, 204)))
    $g.FillPath((New-Object System.Drawing.SolidBrush (New-Color '#7aa2f7')), (New-RoundRect 82 202 92 16 8))

    # Cube inside the screen: three faces
    $g.FillPath((New-Object System.Drawing.SolidBrush (New-Color '#c0caf5')), (New-Polygon @(128, 72, 162, 90, 128, 108, 94, 90)))
    $g.FillPath((New-Object System.Drawing.SolidBrush (New-Color '#7dcfff')), (New-Polygon @(94, 90, 128, 108, 128, 148, 94, 130)))
    $g.FillPath((New-Object System.Drawing.SolidBrush (New-Color '#bb9af7')), (New-Polygon @(128, 108, 162, 90, 162, 130, 128, 148)))

    # Status dot with a dark ring
    $g.FillEllipse((New-Object System.Drawing.SolidBrush (New-Color '#16161e')), 164, 164, 84, 84)
    $g.FillEllipse((New-Object System.Drawing.SolidBrush (New-Color $statusColor)), 176, 176, 60, 60)
    $g.FillEllipse((New-Object System.Drawing.SolidBrush (New-Color '#ffffff' 70)), 188, 184, 24, 16)

    $g.Dispose()
    return $bmp
}

function Save-Ico([string]$path, [string]$statusColor) {
    $sizes = 16, 20, 24, 32, 40, 48, 64, 128, 256
    $pngs = foreach ($t in $sizes) {
        $bmp = New-Frame $t $statusColor
        $ms = New-Object System.IO.MemoryStream
        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
        , $ms.ToArray()
    }
    $out = New-Object System.IO.MemoryStream
    $w = New-Object System.IO.BinaryWriter $out
    $w.Write([uint16]0); $w.Write([uint16]1); $w.Write([uint16]$sizes.Count)
    $offset = 6 + 16 * $sizes.Count
    for ($i = 0; $i -lt $sizes.Count; $i++) {
        $t = $sizes[$i]; $data = $pngs[$i]
        $w.Write([byte]$(if ($t -ge 256) { 0 } else { $t })); $w.Write([byte]$(if ($t -ge 256) { 0 } else { $t }))
        $w.Write([byte]0); $w.Write([byte]0); $w.Write([uint16]1); $w.Write([uint16]32)
        $w.Write([uint32]$data.Length); $w.Write([uint32]$offset); $offset += $data.Length
    }
    foreach ($data in $pngs) { $w.Write($data) }
    [System.IO.File]::WriteAllBytes($path, $out.ToArray())
    $w.Dispose()
}

Save-Ico (Join-Path $dir 'docker-vm-running.ico') '#9ece6a'
Save-Ico (Join-Path $dir 'docker-vm-stopping.ico') '#e0af68'
Save-Ico (Join-Path $dir 'docker-vm-stopped.ico') '#565f89'
# Large and small previews to check the drawing
$preview = New-Frame 256 '#9ece6a'; $preview.Save((Join-Path $dir 'preview.png'), [System.Drawing.Imaging.ImageFormat]::Png); $preview.Dispose()
$strip = New-Object System.Drawing.Bitmap 240, 64
$gs = [System.Drawing.Graphics]::FromImage($strip); $gs.Clear((New-Color '#202020')); $x = 8
foreach ($t in 16, 24, 32, 48) { $b = New-Frame $t '#9ece6a'; $gs.DrawImage($b, $x, [int]((64 - $t) / 2)); $x += $t + 16; $b.Dispose() }
$gs.Dispose(); $strip.Save((Join-Path $dir 'preview-sizes.png'), [System.Drawing.Imaging.ImageFormat]::Png); $strip.Dispose()
'Icons created.'
