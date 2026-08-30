# Shared helpers for the CANable bench. Dot-source this:
#   . (Join-Path $PSScriptRoot 'lib\Usb.ps1')
#
# The USB parts use `usbipd state`, which emits JSON, rather than scraping
# `usbipd list`. The table output splits columns on runs of spaces (so any device
# name containing a double space corrupts the state field) and its state strings
# are localized on non-English Windows. The JSON is typed and locale-independent.

function ToWslPath([string]$p) {
  <#
    C:\foo\bar -> /mnt/c/foo/bar. Works on any drive letter, not just C:.

    Lives here because all three entry points need it - setup.ps1, run-bench.ps1
    and bench-console.ps1 - and it was copy-pasted into the first two. A path
    conversion that exists in three places is a path conversion that will
    eventually differ in one of them, and every caller feeds the result into a
    `bash -c` string, one of which runs as root.
  #>
  $drive = $p.Substring(0, 1).ToLower()
  return '/mnt/' + $drive + ($p.Substring(2) -replace '\\', '/')
}

function Test-BenchPathUsable {
  <#
    Returns $null when the path can be handed to WSL safely, or a message saying
    why not. Both the robot project and the bench directory get interpolated into
    `bash -c "... '<path>' ..."` calls, one of which runs as root.
  #>
  param([string]$Path, [string]$What)
  if ($Path -match "'") {
    # An apostrophe closes the single-quoted argument and whatever follows runs as
    # a command. Reject rather than try to escape it.
    return "the $What path contains an apostrophe:`n          $Path`n          Move it somewhere without one."
  }
  if ($Path -notmatch '^[A-Za-z]:\\') {
    # ToWslPath only understands a local drive letter. A UNC path
    # (\\server\share\...) would silently become "/mnt/\\server..." and every WSL
    # step would then operate on a directory that does not exist.
    return "the $What must live on a local drive, not a network path:`n          $Path"
  }
  return $null
}

function Assert-BenchKeepalive {
  <#
    Makes sure something is holding the distro open, because usbipd refuses to
    attach to a stopped one. Returns $true if a keepalive is running afterwards.

    Two traps are baked into the strings below, both found the hard way:

    1. The probe pattern is '[c]anable...', not 'canable...'. `bash -c "pgrep -f X"`
       where the command is an && list does NOT exec-optimise: a parent bash stays
       alive whose /proc/<pid>/cmdline contains X, and pgrep -f excludes only its
       own pid - so the plain pattern matched itself, always answered "yes", and
       the keepalive was never started once. The character class matches the same
       processes but not the literal text of its own pattern.

    2. The command is a SINGLE-quoted PowerShell string. Interpolation must not
       touch it, and Start-Process is not used at all: PS 5.1's -ArgumentList joins
       with spaces and adds no quoting, so the spaced `bash -c ...` element arrived
       as separate argv entries and ran `exec` with no command - succeeding
       instantly and leaving nothing behind.

    The loop is also not cosmetic: backgrounding and returning immediately races
    the session teardown, and the process can die before setsid detaches it.
  #>
  param([string]$Distro)
  # Anchored with ^, not the old '[c]...' character-class trick. That trick stops a
  # pattern matching the literal text of ITSELF, which is not the problem in $start
  # below: the same command string also carries the name UNBRACKETED, in
  # `exec -a canable-bench-keepalive`, so the parent bash's own /proc cmdline
  # contained the very thing being searched for. The readiness loop therefore
  # matched its own parent, broke on the first iteration and waited for nothing.
  # `^` anchors to the start of the whole cmdline - argv[0] for the keepalive,
  # "bash" or "setsid" for any wrapper running this string - so no wrapper can
  # match, whatever else the string happens to contain.
  $probe = "pgrep -f '^canable-bench-keepalive ' >/dev/null 2>&1 && echo yes"
  if (@(wsl.exe -d $Distro -u root -- bash -c $probe) -contains 'yes') { return $true }

  $start = 'setsid bash -c ''exec -a canable-bench-keepalive sleep 86400'' </dev/null >/dev/null 2>&1 & ' +
           'for i in 1 2 3 4 5 6 7 8 9 10; do pgrep -f ''^canable-bench-keepalive '' >/dev/null 2>&1 && break; sleep 0.2; done; ' +
           'pgrep -f ''^canable-bench-keepalive '' >/dev/null 2>&1 && echo started'
  wsl.exe -d $Distro -u root -- bash -c $start | Out-Null
  return (@(wsl.exe -d $Distro -u root -- bash -c $probe) -contains 'yes')
}

function Invoke-BenchElevated {
  <#
    Runs a program elevated and returns its exit code, or $null if the elevation
    itself never happened.

    Start-Process -Verb RunAs does NOT return a non-zero exit code when the user
    declines the UAC prompt - it THROWS a Win32Exception ("The operation was
    canceled by the user"), which $ErrorActionPreference='Stop' turns into a
    terminating error. Every "was the UAC prompt declined?" message in this harness
    was therefore unreachable: declining produced a raw .NET stack trace instead.
    Catch it here so callers can actually say something useful.
  #>
  param([string]$FilePath, [string[]]$ArgList)
  try {
    $p = Start-Process -FilePath $FilePath -ArgumentList $ArgList -Verb RunAs -Wait -PassThru
  } catch {
    return $null
  }
  if (-not $p) { return $null }
  return $p.ExitCode
}

function Get-BenchUsbDevices {
  <#
    Returns one object per connected device:
      BusId    e.g. "2-1"
      VidPid   e.g. "045e:0b12"   (lower case, from InstanceId)
      Name     device description
      State    'Attached' | 'Shared' | 'NotShared'
      IsForced $true when bound with --force
  #>
  $raw = usbipd state 2>$null
  if (-not $raw) { return @() }
  try { $j = $raw | ConvertFrom-Json } catch { return @() }

  $out = @()
  foreach ($d in $j.Devices) {
    # Persisted-but-disconnected entries have no BusId; skip them.
    if (-not $d.BusId) { continue }

    $vp = ''
    if ($d.InstanceId -match 'VID_([0-9A-Fa-f]{4})&PID_([0-9A-Fa-f]{4})') {
      $vp = ($Matches[1] + ':' + $Matches[2]).ToLower()
    }

    # Precedence matters: a device handed to a client is Attached even though
    # it is also persisted/bound.
    $state = 'NotShared'
    if ($d.PersistedGuid)   { $state = 'Shared' }
    if ($d.ClientIPAddress) { $state = 'Attached' }

    $out += [pscustomobject]@{
      BusId    = $d.BusId
      VidPid   = $vp
      Name     = $d.Description
      State    = $state
      IsForced = [bool]$d.IsForced
    }
  }
  return $out
}

function Initialize-BenchXInput {
  <#
    Bring the XInput P/Invokes into the session. Separate from the two functions
    below only so that both can call it and neither has to know whether the other
    ran first - Add-Type refuses to redefine a type it has already compiled.
  #>
  if (-not ('Bench.XInputProbe' -as [type])) {
    Add-Type -Namespace Bench -Name XInputProbe -MemberDefinition @'
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
public struct PADSTATE {
  public uint dwPacketNumber;
  public ushort wButtons;
  public byte bLeftTrigger;
  public byte bRightTrigger;
  public short sThumbLX;
  public short sThumbLY;
  public short sThumbRX;
  public short sThumbRY;
}
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
public struct VIBRATION {
  public ushort wLeftMotorSpeed;
  public ushort wRightMotorSpeed;
}
[System.Runtime.InteropServices.DllImport("xinput1_4.dll")]
public static extern uint XInputGetState(uint dwUserIndex, out PADSTATE pState);
[System.Runtime.InteropServices.DllImport("xinput1_4.dll")]
public static extern uint XInputSetState(uint dwUserIndex, ref VIBRATION pVibration);
'@
  }
}

function Get-BenchXInputSlots {
  <#
    Every XInput slot that holds a controller, as an array of 0..3, ascending.
    Empty when there is none.

    Asked on the Windows side BEFORE the bench comes up, because the number of
    virtual pads padd.py has to create is decided from it and bench-up.sh is what
    creates them. It is also why "you have no pad plugged in" gets said in the main
    console where the operator is looking, rather than inside the bridge's own
    minimised window where nobody would see it.

    The SLOT NUMBERS matter, not just how many there are: pad index N is XInput
    slot N the whole way down, so a gap in the slots is a real thing the caller has
    to be able to see and report.

    XInput only, the same limit the bridge has: a DualSense, DualShock or 8BitDo
    running in DirectInput mode is invisible here and reports as no pad.

    A missing xinput1_4.dll throws rather than returning a code. It ships with
    Windows 8 and later so that should not happen, but a throw here would abort a
    launch that has nothing to do with controllers - so it is caught and reported
    as "no pads", which is the truth from the caller's point of view.
  #>
  $found = @()
  try {
    Initialize-BenchXInput
    for ($i = 0; $i -lt 4; $i++) {
      $st = New-Object Bench.XInputProbe+PADSTATE
      # 0 is ERROR_SUCCESS; an empty slot answers ERROR_DEVICE_NOT_CONNECTED.
      if ([Bench.XInputProbe]::XInputGetState($i, [ref]$st) -eq 0) { $found += $i }
    }
  } catch {
    return @()
  }
  # The comma stops PowerShell unrolling a one-element array into a bare int at
  # the return, which would make the caller's .Count read as $null.
  return ,$found
}

function Invoke-BenchPadIdentify {
  <#
    Buzz each pad in turn, saying which Joystick it will be.

    With one pad the question does not arise. With four it is the whole game: the
    slot numbers are invisible on the hardware - a wired Xbox pad has no quadrant
    light and nothing on it says "I am slot 2" - so without this the only way to
    find out which controller drives Joystick[1] is to enable the robot and push
    something, on a bench where pushing something is 6 V on a real arm.

    Rumble is the one channel that reaches the physical object in the student's
    hands, so it is the one that can answer the question. A pad with no motors
    (some third-party XInput controllers have none) simply stays quiet, which is
    why the printed line matters as much as the buzz: between them the operator
    gets the mapping either way.

    Motors are stopped in a finally, and then every slot is stopped again
    regardless - a pad left rumbling because something threw halfway through is
    exactly the class of "left the hardware in a state" this bench does not do.
  #>
  param(
    [int[]]$Slots,
    [int]$Milliseconds = 450
  )
  if (-not $Slots -or $Slots.Count -lt 2) { return }
  try {
    Initialize-BenchXInput
    $v = New-Object Bench.XInputProbe+VIBRATION
    try {
      foreach ($slot in $Slots) {
        Write-Host "   buzzing the pad in XInput slot $slot  ->  Joystick[$slot]"
        # Both motors, hard enough to feel through a hand but not the whole
        # range: this is a signal, not a rumble effect.
        $v.wLeftMotorSpeed = 40000
        $v.wRightMotorSpeed = 40000
        [void][Bench.XInputProbe]::XInputSetState($slot, [ref]$v)
        Start-Sleep -Milliseconds $Milliseconds
        $v.wLeftMotorSpeed = 0
        $v.wRightMotorSpeed = 0
        [void][Bench.XInputProbe]::XInputSetState($slot, [ref]$v)
        Start-Sleep -Milliseconds 250
      }
    } finally {
      $v.wLeftMotorSpeed = 0
      $v.wRightMotorSpeed = 0
      for ($i = 0; $i -lt 4; $i++) {
        try { [void][Bench.XInputProbe]::XInputSetState($i, [ref]$v) } catch { }
      }
    }
  } catch {
    # Never fail a launch over an identification aid.
    Write-Host "   [warn] could not buzz the pads ($($_.Exception.Message))" -ForegroundColor Yellow
  }
}

function Test-BenchDeviceInDistro {
  <#
    Is a USB device with this vid:pid actually on the distro's USB bus?

    usbipd's "Attached" is derived from a stored ClientIPAddress, and that outlives
    the client: unregister the distro, or let the VM shut down, and usbipd still
    reports Attached for a machine that no longer exists. Trusting it meant
    skipping the attach and only finding out two steps later that the device was
    nowhere.

    Reads sysfs rather than looking for /dev/ttyACM*, a gs_usb netdev or a js0
    node, because all of those need modules that bench-up.sh has not loaded yet at
    the point the callers ask. The USB device itself is visible as soon as usbip
    attaches it, driver or not.

    One grep, and deliberately no shell variables or $( ) anywhere: a loop reading
    $d/idVendor arrives at bash with the inner substitutions emptied when it is
    passed through `wsl.exe -- bash -c`, and fails as "cat: /idVendor: No such
    file". The uevent file carries the same information on one line.

    Lives here rather than in run-bench.ps1 because the controller path needs the
    identical check: a pad usbipd calls Attached, to a distro that has since been
    rebuilt, is the same stale state with the same silent ending.
  #>
  param([string]$VidPid, [string]$Distro)
  $parts = $VidPid -split ':'
  if ($parts.Count -ne 2) { return $false }
  # uevent writes PRODUCT=<vid>/<pid>/<bcd> with LEADING ZEROS STRIPPED, so a pad
  # at 045e:028e appears there as 45e/28e. Strip them or nothing ever matches.
  $v = $parts[0] -replace '^0+', ''
  $p = $parts[1] -replace '^0+', ''
  $probe = "grep -qsF -- 'PRODUCT=$v/$p/' /sys/bus/usb/devices/*/uevent && echo yes"
  return (@(wsl.exe -d $Distro -u root -- bash -c $probe) -contains 'yes')
}

function Get-BenchCanAdapter {
  # 16d0:117e = CANable slcan firmware, 1d50:606f = candleLight / gs_usb.
  return Get-BenchUsbDevices | Where-Object { $_.VidPid -match '^(16d0:117e|1d50:606f)$' } | Select-Object -First 1
}

# Get-BenchController lived here. It found a gamepad in `usbipd state` so that
# controller.ps1 could force-bind it and hand it to WSL. Both are gone: the pad
# stays on Windows now and only its state crosses, over TCP, so nothing here ever
# needs to identify a controller as a USB device again.
