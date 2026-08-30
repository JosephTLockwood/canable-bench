<#
.SYNOPSIS
  Streams an Xbox controller from Windows into the bench's virtual pad in WSL.

.DESCRIPTION
  The pad stays on Windows. Only its STATE crosses into Linux, over TCP, where
  padd.py replays it into a uinput device the Simulation GUI reads as a real
  controller.

  Normally you do not run this yourself - run-bench.ps1 -Controller starts it and
  stops it with the session. Run it by hand only to debug the link:

    C:\path\to\canable-bench\pad-bridge.ps1 -Verbose

  What this replaces: handing the physical pad to WSL with usbipd. That cost two
  UAC prompts, an unplug/replug dance the first time, the xpad kernel module, and
  the pad being unusable on Windows for as long as the bench was up. None of it
  is needed - Windows can read the pad perfectly well.

  XInput only. That covers Xbox pads and the many third-party controllers that
  present as one. A DualSense, DualShock or 8BitDo running in DirectInput mode is
  invisible to XInput and will not be found here - most such pads have a physical
  switch or a key combination that puts them into XInput mode, and that is the
  supported answer. There is no USB-passthrough fallback any more; it was removed
  along with controller.ps1 when this replaced it.
#>
[CmdletBinding()]
param(
  # Where padd.py is listening. Matches the default in wsl/padd.py.
  [int]$Port = 9877,
  # Which XInput slot. 'auto' takes the lowest-numbered connected pad.
  [string]$Index = 'auto',
  # Poll rate. 100 Hz is comfortably above the robot's 50 Hz loop, so the robot
  # never reads a value older than one of its own periods.
  [int]$Hz = 100
)
$ErrorActionPreference = 'Stop'

function Say  ($m) { Write-Host "   $m" }
function Ok   ($m) { Write-Host "   [ok]   $m" -ForegroundColor Green }
function Warn ($m) { Write-Host "   [warn] $m" -ForegroundColor Yellow }
function Fail ($m) { Write-Host "   [FAIL] $m" -ForegroundColor Red; exit 1 }

# ------------------------------------------------------------------ XInput ---
# P/Invoke rather than a package: PowerShell 5.1 ships a C# compiler in-box, so
# Add-Type needs nothing installed, and XInput is four fields and one call.
#
# xinput1_4.dll ships with Windows 8 and later, so it is present on every machine
# this bench supports. It is loaded by name at first call; if it were ever
# missing the failure surfaces as a DllNotFoundException on the first poll, which
# is caught below and reported as a sentence.
if (-not ('Bench.XInput' -as [type])) {
  Add-Type -Namespace Bench -Name XInput -MemberDefinition @'
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
public struct GAMEPAD {
  public ushort wButtons;
  public byte bLeftTrigger;
  public byte bRightTrigger;
  public short sThumbLX;
  public short sThumbLY;
  public short sThumbRX;
  public short sThumbRY;
}
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
public struct STATE {
  public uint dwPacketNumber;
  public GAMEPAD Gamepad;
}
[System.Runtime.InteropServices.DllImport("xinput1_4.dll")]
public static extern uint XInputGetState(uint dwUserIndex, out STATE pState);
'@
}

# XInput button bits. Guide (0x0400) is deliberately absent: it is only readable
# through the undocumented ordinal-100 XInputGetStateEx, and nothing on this
# bench binds it. padd.py still declares BTN_MODE so the device layout matches a
# real pad - see the comment there about joydev numbering.
$XI = @{
  DPadUp = 0x0001; DPadDown = 0x0002; DPadLeft = 0x0004; DPadRight = 0x0008
  Start  = 0x0010; Back     = 0x0020; LThumb   = 0x0040; RThumb    = 0x0080
  LB     = 0x0100; RB       = 0x0200
  A      = 0x1000; B        = 0x2000; X        = 0x4000; Y         = 0x8000
}
$ERROR_SUCCESS = 0

function Get-ConnectedPadIndex {
  # XInputGetState returns ERROR_DEVICE_NOT_CONNECTED (1167) for an empty slot.
  $state = New-Object Bench.XInput+STATE
  for ($i = 0; $i -lt 4; $i++) {
    if ([Bench.XInput]::XInputGetState($i, [ref]$state) -eq $ERROR_SUCCESS) { return $i }
  }
  return -1
}

# ------------------------------------------------------------- wire format ---
# Fixed 18 bytes, little-endian, one per poll - so a short read on the far side
# can never be mistaken for a complete packet:
#   'CBP1' | u16 buttons | s16 lx ly rx ry | u8 lt rt | u8 hatx haty
# The hat bytes are biased by 1 (0,1,2 meaning -1,0,+1) to keep them unsigned.
# Bit order matches padd.py's BUTTONS list index for index, so neither side
# carries a translation table:
#   0 A, 1 B, 2 X, 3 Y, 4 LB, 5 RB, 6 Back, 7 Start, 8 Guide, 9 LS, 10 RS
$MAGIC = [byte[]](0x43, 0x42, 0x50, 0x31)   # 'CBP1'

function ConvertTo-Packet($gp) {
  $b = 0
  if ($gp.wButtons -band $XI.A)      { $b = $b -bor (1 -shl 0) }
  if ($gp.wButtons -band $XI.B)      { $b = $b -bor (1 -shl 1) }
  if ($gp.wButtons -band $XI.X)      { $b = $b -bor (1 -shl 2) }
  if ($gp.wButtons -band $XI.Y)      { $b = $b -bor (1 -shl 3) }
  if ($gp.wButtons -band $XI.LB)     { $b = $b -bor (1 -shl 4) }
  if ($gp.wButtons -band $XI.RB)     { $b = $b -bor (1 -shl 5) }
  if ($gp.wButtons -band $XI.Back)   { $b = $b -bor (1 -shl 6) }
  if ($gp.wButtons -band $XI.Start)  { $b = $b -bor (1 -shl 7) }
  # bit 8 is Guide, never set - see the note on XInputGetStateEx above.
  if ($gp.wButtons -band $XI.LThumb) { $b = $b -bor (1 -shl 9) }
  if ($gp.wButtons -band $XI.RThumb) { $b = $b -bor (1 -shl 10) }

  # Y is INVERTED on the way across. XInput reports stick-up as positive; Linux
  # input devices report stick-up as negative, and xpad does this same negation
  # for a real pad. Get it wrong and every Y binding in the student's code is
  # backwards in a way that looks exactly like a sign error in their own maths.
  #
  # -32768 has no positive counterpart in a signed 16-bit value, so negating it
  # overflows back to itself. Clamp first; one count at the extreme of a stick is
  # not measurable, and an exception here would kill the bridge mid-session.
  $ly = $gp.sThumbLY; if ($ly -eq -32768) { $ly = -32767 }
  $ry = $gp.sThumbRY; if ($ry -eq -32768) { $ry = -32767 }

  $hatX = 1; $hatY = 1
  if ($gp.wButtons -band $XI.DPadLeft)  { $hatX = 0 }
  if ($gp.wButtons -band $XI.DPadRight) { $hatX = 2 }
  if ($gp.wButtons -band $XI.DPadUp)    { $hatY = 0 }
  if ($gp.wButtons -band $XI.DPadDown)  { $hatY = 2 }

  $p = New-Object byte[] 18
  [Array]::Copy($MAGIC, 0, $p, 0, 4)
  [Array]::Copy([BitConverter]::GetBytes([uint16]$b),          0, $p,  4, 2)
  [Array]::Copy([BitConverter]::GetBytes([int16]$gp.sThumbLX), 0, $p,  6, 2)
  [Array]::Copy([BitConverter]::GetBytes([int16](-$ly)),       0, $p,  8, 2)
  [Array]::Copy([BitConverter]::GetBytes([int16]$gp.sThumbRX), 0, $p, 10, 2)
  [Array]::Copy([BitConverter]::GetBytes([int16](-$ry)),       0, $p, 12, 2)
  $p[14] = $gp.bLeftTrigger
  $p[15] = $gp.bRightTrigger
  $p[16] = [byte]$hatX
  $p[17] = [byte]$hatY
  return $p
}

# ------------------------------------------------------------------- main ----
Write-Host ""
Write-Host "== controller bridge" -ForegroundColor Cyan

$slot = -1
if ($Index -eq 'auto') {
  $slot = Get-ConnectedPadIndex
  if ($slot -lt 0) {
    Warn "no XInput controller found in any of the four slots."
    Say  "Plug an Xbox-compatible pad in, or press its Guide button to wake it."
    Say  ""
    Say  "A DualSense, DualShock or 8BitDo in DirectInput mode is invisible to"
    Say  "XInput and will never appear here. Most have a switch or a key combo"
    Say  "that puts them into XInput mode - that is the supported route."
    Fail "no controller to bridge"
  }
} else {
  $slot = [int]$Index
}
Ok "XInput slot $slot"

$client = $null
try {
  $client = New-Object System.Net.Sockets.TcpClient
  # padd.py binds 127.0.0.1 only, and WSL2's localhost relay forwards Windows to
  # the VM on TCP. UDP would be simpler and is not an option: the relay is
  # TCP-only in NAT mode and Windows-to-WSL datagrams on 127.0.0.1 are silently
  # dropped. Reproduced twice, independently. Do not "optimise" this to UDP.
  $client.Connect('127.0.0.1', $Port)
  $client.NoDelay = $true
} catch {
  Fail "could not reach the virtual pad on 127.0.0.1:$Port.`n          Is the bench up? run-bench.ps1 -Controller starts padd.py inside WSL.`n          By hand:  wsl -d Ubuntu-24.04 -- python3 /opt/bench/padd.py"
}
$stream = $client.GetStream()
Ok "connected to the virtual pad on 127.0.0.1:$Port"
Say "streaming at $Hz Hz. Ctrl-C to stop; the pad stays usable on Windows."
Write-Host ""

$period = [int](1000 / $Hz)
$state = New-Object Bench.XInput+STATE
$missWarned = $false
try {
  while ($true) {
    $rc = [Bench.XInput]::XInputGetState($slot, [ref]$state)
    if ($rc -ne $ERROR_SUCCESS) {
      # The pad was unplugged or went to sleep. Keep the connection open and keep
      # sending NEUTRAL rather than stopping: padd.py centres on disconnect, but
      # only when the socket actually drops, and a bridge that simply stopped
      # would leave the last values latched. leftTrigger is bound to
      # arm.runFast() at 6 V in this project, so "stopped sending" is not a safe
      # state to be in - "sending zero" is.
      if (-not $missWarned) {
        Warn "controller not responding on slot $slot - sending neutral until it returns"
        $missWarned = $true
      }
      $neutral = New-Object Bench.XInput+GAMEPAD
      $stream.Write((ConvertTo-Packet $neutral), 0, 18)
      $stream.Flush()
      Start-Sleep -Milliseconds 200
      continue
    }
    if ($missWarned) { Ok "controller is back"; $missWarned = $false }
    $stream.Write((ConvertTo-Packet $state.Gamepad), 0, 18)
    $stream.Flush()
    Start-Sleep -Milliseconds $period
  }
} catch [System.Management.Automation.PipelineStoppedException] {
  # Ctrl-C. Fall through to the finally, which is what actually matters.
} catch {
  Warn "the link to the virtual pad dropped: $($_.Exception.Message)"
} finally {
  # Closing the socket is what re-centres the pad: padd.py neutralises every axis
  # and button the moment the connection ends, on every path. Do it explicitly
  # rather than leaving it to the garbage collector, so the robot sees neutral
  # promptly rather than whenever the finalizer happens to run.
  if ($stream) { try { $stream.Close() } catch { } }
  if ($client) { try { $client.Close() } catch { } }
  Write-Host ""
  Say "bridge stopped; the virtual pad has been re-centred."
}
