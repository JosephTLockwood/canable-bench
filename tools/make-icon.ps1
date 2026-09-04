<#
.SYNOPSIS
  Draws canable.ico - the icon on both executables and on the desktop shortcut.

.DESCRIPTION
  Generated at build time rather than committed, so the repository stays text
  and the icon can never drift from the code that draws it. It is a dark rounded
  square carrying two bus lines in the CANable's own wire colours - CAN_H yellow
  above CAN_L green - each ending in a terminator block, which is the one wiring
  fact every student on this bench learns.

  Uses System.Drawing from the .NET Framework in Windows; nothing to install. The
  .ico holds PNG-compressed frames at 16, 24, 32, 48, 64, 128 and 256 px, which
  every Windows since Vista reads.

    .\tools\make-icon.ps1 -Out dist\canable.ico
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)] [string]$Out
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

function Draw-Frame([int]$size) {
  $bmp = New-Object System.Drawing.Bitmap $size, $size, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  try {
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)

    # Rounded dark square, the same ink as the app's title band.
    $s = [float]$size
    $r = [Math]::Max(1.0, $s * 0.22)
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $r * 2
    $path.AddArc(0, 0, $d, $d, 180, 90)
    $path.AddArc($s - $d, 0, $d, $d, 270, 90)
    $path.AddArc($s - $d, $s - $d, $d, $d, 0, 90)
    $path.AddArc(0, $s - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    $ink = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(17, 24, 39))
    $g.FillPath($ink, $path)

    # Two bus lines. Yellow CAN_H over green CAN_L, with a terminator at each end.
    $lw = [Math]::Max(1.0, $s * 0.10)
    $x0 = $s * 0.18; $x1 = $s * 0.82
    $yH = $s * 0.40; $yL = $s * 0.62
    $yellow = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(250, 204, 21)), $lw
    $green  = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(34, 197, 94)), $lw
    $yellow.StartCap = 'Round'; $yellow.EndCap = 'Round'
    $green.StartCap  = 'Round'; $green.EndCap  = 'Round'
    $g.DrawLine($yellow, $x0, $yH, $x1, $yH)
    $g.DrawLine($green,  $x0, $yL, $x1, $yL)

    # Terminators: a pale block bridging the two lines at each end.
    $tw = [Math]::Max(1.0, $s * 0.09)
    $th = ($yL - $yH) + $lw
    $pale = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(226, 232, 240))
    $g.FillRectangle($pale, $x0 - $tw / 2, $yH - $lw / 2, $tw, $th)
    $g.FillRectangle($pale, $x1 - $tw / 2, $yH - $lw / 2, $tw, $th)
  } finally {
    $g.Dispose()
  }
  $ms = New-Object System.IO.MemoryStream
  if ($size -ge 256) {
    # The 256 px frame is PNG-compressed, as Windows itself ships them.
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
  } else {
    # Smaller frames as plain 32-bit DIBs. Windows reads PNG at every size, but
    # .NET's own System.Drawing.Icon cannot decode a PNG frame below 256 px, and
    # the app uses that class to put its icon in its title bar.
    $w = New-Object System.IO.BinaryWriter $ms
    $w.Write([uint32]40)                        # BITMAPINFOHEADER
    $w.Write([int32]$size); $w.Write([int32]($size * 2))   # height counts the AND mask
    $w.Write([uint16]1); $w.Write([uint16]32)   # planes, bpp
    $w.Write([uint32]0)                         # BI_RGB
    $w.Write([uint32]($size * $size * 4))       # image size (XOR part)
    $w.Write([int32]0); $w.Write([int32]0); $w.Write([uint32]0); $w.Write([uint32]0)
    for ($y = $size - 1; $y -ge 0; $y--) {      # bottom-up rows, BGRA
      for ($x = 0; $x -lt $size; $x++) {
        $c = $bmp.GetPixel($x, $y)
        $w.Write([byte]$c.B); $w.Write([byte]$c.G); $w.Write([byte]$c.R); $w.Write([byte]$c.A)
      }
    }
    $maskRow = [int](([Math]::Ceiling($size / 8.0) + 3) / 4) * 4
    $w.Write((New-Object byte[] ($maskRow * $size)))   # AND mask: all opaque, alpha rules
    $w.Flush()
  }
  $bmp.Dispose()
  return ,$ms.ToArray()
}

$sizes = @(16, 24, 32, 48, 64, 128, 256)
$frames = @()
foreach ($sz in $sizes) { $frames += ,(Draw-Frame $sz) }

# ICO container: a 6-byte header, one 16-byte directory entry per frame, then the
# frames back to back. 256 is written as 0 in the one-byte width/height fields.
$stream = New-Object System.IO.MemoryStream
$w = New-Object System.IO.BinaryWriter $stream
$w.Write([uint16]0); $w.Write([uint16]1); $w.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
  $sz = $sizes[$i]; $bytes = $frames[$i]
  $dim = if ($sz -ge 256) { 0 } else { $sz }
  $w.Write([byte]$dim); $w.Write([byte]$dim)
  $w.Write([byte]0); $w.Write([byte]0)          # colours, reserved
  $w.Write([uint16]1); $w.Write([uint16]32)     # planes, bpp
  $w.Write([uint32]$bytes.Length); $w.Write([uint32]$offset)
  $offset += $bytes.Length
}
foreach ($bytes in $frames) { $w.Write($bytes) }
$w.Flush()

$dir = Split-Path -Parent $Out
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
[System.IO.File]::WriteAllBytes($Out, $stream.ToArray())
Write-Host "   [ok]   $Out ($([math]::Round($stream.Length / 1KB)) KB, $($sizes.Count) frames)"
