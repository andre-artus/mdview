# Draws mdview's icon (a page with a folded corner and a Markdown "M↓" mark) at each icon size
# and packs them into res\mdview.ico: 32-bit bitmaps up to 64 px, PNG for 256 px.
# Usage: scripts\make-icon.ps1   (writes res\mdview.ico and res\icon-preview.png)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$root = Split-Path $PSScriptRoot -Parent
$sizes = 16, 20, 24, 32, 40, 48, 64, 256

function Draw-Icon([int]$size) {
  $bmp = New-Object System.Drawing.Bitmap $size, $size, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = 'AntiAlias'
  $g.PixelOffsetMode = 'HighQuality'
  $g.Clear([System.Drawing.Color]::Transparent)
  $u = $size / 32.0                       # designed on a 32-unit grid
  function P([double]$x, [double]$y) { New-Object System.Drawing.PointF ([float]($x * $u)), ([float]($y * $u)) }

  # Page with the top-right corner folded; edges on pixel centres, so a 1 px outline is crisp.
  function Snap([double]$v) { ([Math]::Floor($v * $u) + 0.5) / $u }
  $l = Snap 5; $t = Snap 2; $r = Snap 27; $b = Snap 30; $f = (Snap 27) - (Snap 20)
  $page = New-Object System.Drawing.Drawing2D.GraphicsPath
  $page.AddPolygon([System.Drawing.PointF[]]@((P $l $t), (P ($r - $f) $t), (P $r ($t + $f)), (P $r $b), (P $l $b)))
  $g.FillPath((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 250, 251, 253))), $page)
  $edge = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 120, 130, 148)), ([float][Math]::Max(1.0, 0.45 * $u))
  $edge.LineJoin = 'Round'
  $g.DrawPath($edge, $page)
  $fold = [System.Drawing.PointF[]]@((P ($r - $f) $t), (P ($r - $f) ($t + $f)), (P $r ($t + $f)))
  $g.FillPolygon((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 214, 222, 233))), $fold)
  $g.DrawPolygon($edge, $fold)

  # The mark: "M" and a down arrow, in blue.
  $blue = [System.Drawing.Color]::FromArgb(255, 31, 111, 235)
  $pen = New-Object System.Drawing.Pen $blue, ([float](2.7 * $u))
  $pen.LineJoin = 'Miter'
  $pen.StartCap = 'Flat'; $pen.EndCap = 'Flat'
  $g.DrawLines($pen, [System.Drawing.PointF[]]@((P 9.2 25), (P 9.2 14.6), (P 12.9 19.4), (P 16.6 14.6), (P 16.6 25)))
  $g.DrawLine($pen, (P 22.4 13.5), (P 22.4 20.5))
  $g.FillPolygon((New-Object System.Drawing.SolidBrush $blue), [System.Drawing.PointF[]]@((P 18.8 19.3), (P 26.0 19.3), (P 22.4 25.2)))
  $g.Dispose()
  return $bmp
}

# ICO entry for a bitmap: a BITMAPINFOHEADER, bottom-up BGRA pixels, and an all-zero AND mask.
function Dib-Bytes([System.Drawing.Bitmap]$bmp) {
  $n = $bmp.Width
  $ms = New-Object System.IO.MemoryStream
  $w = New-Object System.IO.BinaryWriter $ms
  $w.Write([int]40); $w.Write([int]$n); $w.Write([int]($n * 2)); $w.Write([int16]1); $w.Write([int16]32)
  $w.Write([int]0); $w.Write([int]0); $w.Write([int]0); $w.Write([int]0); $w.Write([int]0); $w.Write([int]0)
  for ($y = $n - 1; $y -ge 0; $y--) {
    for ($x = 0; $x -lt $n; $x++) {
      $c = $bmp.GetPixel($x, $y)
      $w.Write([byte]$c.B); $w.Write([byte]$c.G); $w.Write([byte]$c.R); $w.Write([byte]$c.A)
    }
  }
  $maskRow = [int]([Math]::Ceiling($n / 32.0) * 4)
  $w.Write((New-Object byte[] ($maskRow * $n)))
  $w.Flush()
  return , $ms.ToArray()   # the comma keeps PowerShell from unrolling the array
}

$images = foreach ($s in $sizes) {
  $bmp = Draw-Icon $s
  if ($s -ge 256) {
    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    , $ms.ToArray()
  } else {
    , (Dib-Bytes $bmp)
  }
  $bmp.Dispose()
}

$out = New-Object System.IO.MemoryStream
$w = New-Object System.IO.BinaryWriter $out
$w.Write([int16]0); $w.Write([int16]1); $w.Write([int16]$sizes.Count)   # ICONDIR
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {                                 # ICONDIRENTRY
  $s = $sizes[$i]
  $dim = if ($s -ge 256) { 0 } else { $s }
  $w.Write([byte]$dim); $w.Write([byte]$dim); $w.Write([byte]0); $w.Write([byte]0)
  $w.Write([int16]1); $w.Write([int16]32); $w.Write([int]([byte[]]$images[$i]).Length); $w.Write([int]$offset)
  $offset += ([byte[]]$images[$i]).Length
}
foreach ($img in $images) { $w.Write([byte[]]$img) }
$w.Flush()
New-Item -ItemType Directory -Force (Join-Path $root 'res') | Out-Null
[IO.File]::WriteAllBytes((Join-Path $root 'res\mdview.ico'), $out.ToArray())

# Preview: every size side by side on light and dark backgrounds.
$pw = [int](($sizes | Measure-Object -Sum).Sum + 10 * ($sizes.Count + 1))
$prev = New-Object System.Drawing.Bitmap ($pw + 420), 560
$g = [System.Drawing.Graphics]::FromImage($prev)
$g.Clear([System.Drawing.Color]::FromArgb(255, 243, 243, 243))
$g.FillRectangle((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 32, 32, 32))), 0, 280, ($pw + 420), 280)
$x = 10
foreach ($s in $sizes) {
  $bmp = Draw-Icon $s
  $g.DrawImage($bmp, $x, 10, $s, $s)
  $g.DrawImage($bmp, $x, 290, $s, $s)
  $bmp.Dispose()
  $x += $s + 10
}
# The small sizes magnified 4x, to judge them pixel by pixel.
$g.InterpolationMode = 'NearestNeighbor'
$g.PixelOffsetMode = 'Half'
$x = $pw + 10
foreach ($s in 16, 20, 24, 32) {
  $bmp = Draw-Icon $s
  $g.DrawImage($bmp, $x, 10, $s * 4, $s * 4)
  $g.DrawImage($bmp, $x, 290, $s * 4, $s * 4)
  $bmp.Dispose()
  $x += $s * 4 + 10
}
$g.Dispose()
$prev.Save((Join-Path $root 'res\icon-preview.png'), [System.Drawing.Imaging.ImageFormat]::Png)
"wrote res\mdview.ico ($($out.Length) bytes)"
