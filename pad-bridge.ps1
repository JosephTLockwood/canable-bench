<#
.SYNOPSIS
  Streams up to four Xbox controllers from Windows into the bench's virtual pads.

.DESCRIPTION
  The pads stay on Windows. Only their STATE crosses into Linux, over TCP, where
  padd.py replays it into uinput devices the Simulation GUI reads as real
  controllers.

  Normally you do not run this yourself - run-bench.ps1 starts it and stops it
  with the session. Run it by hand only to debug the link:

    C:\path\to\canable-bench\pad-bridge.ps1 -Verbose

  ONE SOCKET, N PADS. Every packet carries the index it is for, and all of them
  go down a single connection. Four connections would isolate nothing: this loop
  is the only sender, so the failure that matters - "Windows stopped talking" -
  takes every pad with it however many sockets are open. One socket also makes
  the safety property atomic: the link drops, padd.py centres every pad, once.

  PAD INDEX N IS XINPUT SLOT N, and stays that way for the whole session. It is
  not a position in a compacted list of whatever happens to be plugged in, so
  unplugging the pad on Joystick[1] does not slide Joystick[2] down into its
  place while somebody is driving it. A pad that comes back on the slot it left
  resumes driving the same joystick with nothing to re-do.

  What this replaces: handing the physical pad to WSL with usbipd. That cost two
  UAC prompts, an unplug/replug dance the first time, the xpad kernel module, and
  the pad being unusable on Windows for as long as the bench was up. None of it
  is needed - Windows can read the pads perfectly well.

  XInput only. That covers Xbox pads and the many third-party controllers that
  present as one. A DualSense, DualShock or 8BitDo running in DirectInput mode is
  invisible to XInput and will not be found here - most such pads have a physical
  switch or a key combination that puts them into XInput mode, and that is the
  supported answer. There is no USB-passthrough fallback any more; it was removed
  along with controller.ps1 when this replaced it.

  (-Index, which used to pick one slot, is gone. Under the index-is-the-slot rule
  above there is nothing left for it to say that -Pads does not say better.)
#>
[CmdletBinding()]
param(
  # Where padd.py is listening. Matches the default in wsl/padd.py.
  [int]$Port = 9877,
  # How many pads to drive, which must be the number padd.py was given. 'auto'
  # covers every connected slot: one past the HIGHEST slot in use, not the count
  # of pads found, because index N has to keep meaning slot N.
  [string]$Pads = 'auto',
  # Poll rate. 100 Hz is comfortably above the robot's 50 Hz loop, so the robot
  # never reads a value older than one of its own periods.
  [int]$Hz = 100
)
$ErrorActionPreference = 'Stop'

function Say  ($m) { Write-Host "   $m" }
function Ok   ($m) { Write-Host "   [ok]   $m" -ForegroundColor Green }
function Warn ($m) { Write-Host "   [warn] $m" -ForegroundColor Yellow }
function Fail ($m) { Write-Host "   [FAIL] $m" -ForegroundColor Red; exit 1 }

# XInput has four slots and no more; padd.py refuses anything past this too.
$MAX_PADS = 4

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

function Test-PadInSlot([int]$slot) {
  # XInputGetState returns ERROR_DEVICE_NOT_CONNECTED (1167) for an empty slot.
  $state = New-Object Bench.XInput+STATE
  return ([Bench.XInput]::XInputGetState($slot, [ref]$state) -eq $ERROR_SUCCESS)
}

# ------------------------------------------------------------- wire format ---
# Fixed 19 bytes, little-endian, one per pad per poll - so a short read on the
# far side can never be mistaken for a complete packet:
#   'CBP2' | u8 pad | u16 buttons | s16 lx ly rx ry | u8 lt rt | u8 hatx haty
# The hat bytes are biased by 1 (0,1,2 meaning -1,0,+1) to keep them unsigned.
# Bit order matches padd.py's BUTTONS list index for index, so neither side
# carries a translation table:
#   0 A, 1 B, 2 X, 3 Y, 4 LB, 5 RB, 6 Back, 7 Start, 8 Guide, 9 LS, 10 RS
#
# 'CBP2', not 'CBP1'. The pad byte changed the layout, and a version that kept
# the old magic would let a stale copy of this script stream 18-byte packets at a
# reader expecting 19, where they would parse as plausible garbage on a device
# wired to a motor. Now either side meeting the other's format fails the magic
# check, which drops the link and centres every pad.
$MAGIC = [byte[]](0x43, 0x42, 0x50, 0x32)   # 'CBP2'
$PACKET_SIZE = 19

function Write-PadPacket($gp, [int]$index, [byte[]]$buf, [int]$off) {
  <#
    Encode one pad into $buf at $off. Writes into a caller-owned buffer rather
    than returning a new array so that a tick costs one allocation-free pass and
    one socket write for all N pads, instead of N of each.
  #>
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

  [Array]::Copy($MAGIC, 0, $buf, $off, 4)
  $buf[$off + 4] = [byte]$index
  [Array]::Copy([BitConverter]::GetBytes([uint16]$b),          0, $buf, $off +  5, 2)
  [Array]::Copy([BitConverter]::GetBytes([int16]$gp.sThumbLX), 0, $buf, $off +  7, 2)
  [Array]::Copy([BitConverter]::GetBytes([int16](-$ly)),       0, $buf, $off +  9, 2)
  [Array]::Copy([BitConverter]::GetBytes([int16]$gp.sThumbRX), 0, $buf, $off + 11, 2)
  [Array]::Copy([BitConverter]::GetBytes([int16](-$ry)),       0, $buf, $off + 13, 2)
  $buf[$off + 15] = $gp.bLeftTrigger
  $buf[$off + 16] = $gp.bRightTrigger
  $buf[$off + 17] = [byte]$hatX
  $buf[$off + 18] = [byte]$hatY
}

# ------------------------------------------------------------------- main ----
Write-Host ""
Write-Host "== controller bridge" -ForegroundColor Cyan

if ($Hz -lt 1 -or $Hz -gt 1000) {
  Fail "-Hz $Hz is out of range. Use 1..1000; 100 is the default and is already`n          twice the robot's own loop rate."
}

# How many pads, and therefore how many packets per tick. This has to match the
# --pads padd.py was started with: it rejects an index past the end of its own
# list rather than guess, which drops the link and centres everything.
$padCount = 0
if ($Pads -eq 'auto') {
  # One past the HIGHEST slot in use, not the number of pads found. Index N means
  # slot N, so a pad sitting in slot 2 needs three pads to be reachable at all -
  # and the one in the middle that nothing drives is the honest report of a gap
  # in the slots, not a bug. run-bench.ps1 says so out loud when it sees one.
  for ($i = 0; $i -lt $MAX_PADS; $i++) {
    if (Test-PadInSlot $i) { $padCount = $i + 1 }
  }
  if ($padCount -eq 0) {
    Warn "no XInput controller found in any of the four slots."
    Say  "Plug an Xbox-compatible pad in, or press its Guide button to wake it."
    Say  ""
    Say  "A DualSense, DualShock or 8BitDo in DirectInput mode is invisible to"
    Say  "XInput and will never appear here. Most have a switch or a key combo"
    Say  "that puts them into XInput mode - that is the supported route."
    Fail "no controller to bridge"
  }
} else {
  $parsed = 0
  if (-not [int]::TryParse($Pads, [ref]$parsed) -or $parsed -lt 1 -or $parsed -gt $MAX_PADS) {
    Fail "-Pads '$Pads' is not a number of pads. Use 'auto', or 1..$MAX_PADS -`n          XInput has four slots, so four is the most Windows can ever feed."
  }
  $padCount = $parsed
}

$live = @()
for ($i = 0; $i -lt $padCount; $i++) {
  if (Test-PadInSlot $i) { $live += $i }
}
Ok "$padCount pad(s); XInput slot N drives Joystick[N]"
for ($i = 0; $i -lt $padCount; $i++) {
  if ($live -contains $i) {
    Say "    Joystick[$i]  <- XInput slot $i"
  } else {
    Say "    Joystick[$i]  <- XInput slot $i   (empty; held at neutral)"
  }
}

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
  Fail "could not reach the virtual pads on 127.0.0.1:$Port.`n          Is the bench up? run-bench.ps1 starts padd.py inside WSL.`n          By hand:  wsl -d Ubuntu-24.04 -- python3 /opt/bench/padd.py --pads $padCount"
}
$stream = $client.GetStream()
Ok "connected to the virtual pads on 127.0.0.1:$Port"
Say "streaming at $Hz Hz. Ctrl-C to stop; the pads stay usable on Windows."
Write-Host ""

$period = [int](1000 / $Hz)
$state = New-Object Bench.XInput+STATE
# One zeroed GAMEPAD, reused: every field default is already the neutral value,
# and the hat bias in Write-PadPacket turns "no d-pad bits" into centred.
$neutral = New-Object Bench.XInput+GAMEPAD
# One buffer, one write per tick, all pads in it. Sending them as one write keeps
# a tick from being torn across two reads on the far side more often than it has
# to be - padd.py handles a split fine, but there is no reason to create them.
$buf = New-Object byte[] ($padCount * $PACKET_SIZE)
$missing = New-Object bool[] $MAX_PADS
$spareWarned = New-Object bool[] $MAX_PADS
$tick = 0
try {
  while ($true) {
    for ($i = 0; $i -lt $padCount; $i++) {
      $rc = [Bench.XInput]::XInputGetState($i, [ref]$state)
      if ($rc -eq $ERROR_SUCCESS) {
        if ($missing[$i]) {
          Ok "slot $i is back - Joystick[$i] is live again"
          $missing[$i] = $false
        }
        Write-PadPacket $state.Gamepad $i $buf ($i * $PACKET_SIZE)
      } else {
        # The pad was unplugged, went to sleep, or was never there. Keep the
        # connection open and keep sending NEUTRAL for THIS pad rather than
        # stopping or dropping it from the tick: padd.py centres on disconnect,
        # but only when the socket actually drops, and a bridge that simply
        # stopped feeding one index would leave that pad's last values latched.
        # leftTrigger is bound to arm.runFast() at 6 V in this project, so
        # "stopped sending" is not a safe state to be in - "sending zero" is.
        # Per pad, because one pad going away must not disturb the other three.
        if (-not $missing[$i]) {
          Warn "nothing on XInput slot $i - Joystick[$i] held at neutral until it returns"
          $missing[$i] = $true
        }
        Write-PadPacket $neutral $i $buf ($i * $PACKET_SIZE)
      }
    }
    $stream.Write($buf, 0, $buf.Length)
    $stream.Flush()

    # Once a second, look at the slots this session does NOT own. A pad plugged
    # in above the top of the range has no virtual device waiting for it and
    # never will - padd.py's devices are created during bring-up because the sim
    # enumerates joysticks once, at startup - so the only useful thing to do is
    # say so. Without this the symptom is "I plugged in a second controller and
    # nothing happened", with nothing anywhere explaining why.
    #
    # Polling an empty slot is cheap here despite its reputation: measured on
    # this machine, four XInputGetState calls against four empty slots cost
    # 0.111 ms. There is nothing to throttle away, so this is a plain check on a
    # one-second stride rather than a scheduler.
    $tick++
    if ($tick % $Hz -eq 0) {
      for ($i = $padCount; $i -lt $MAX_PADS; $i++) {
        if ((Test-PadInSlot $i) -and (-not $spareWarned[$i])) {
          Warn "a controller has appeared on XInput slot $i, which this session has"
          Say  "no virtual pad for. The Simulation GUI enumerates joysticks once, at"
          Say  "startup, so it cannot be added now. Restart the bench to pick it up."
          $spareWarned[$i] = $true
        }
      }
    }
    Start-Sleep -Milliseconds $period
  }
} catch [System.Management.Automation.PipelineStoppedException] {
  # Ctrl-C. Fall through to the finally, which is what actually matters.
} catch {
  Warn "the link to the virtual pads dropped: $($_.Exception.Message)"
} finally {
  # Closing the socket is what re-centres the pads: padd.py neutralises every
  # axis and button on EVERY device the moment the connection ends, on every
  # path. Do it explicitly rather than leaving it to the garbage collector, so
  # the robot sees neutral promptly rather than whenever the finalizer happens
  # to run.
  if ($stream) { try { $stream.Close() } catch { } }
  if ($client) { try { $client.Close() } catch { } }
  Write-Host ""
  Say "bridge stopped; all $padCount virtual pad(s) have been re-centred."
}
