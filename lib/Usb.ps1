# Shared helpers for the CANable bench. Dot-source this:
#   . (Join-Path $PSScriptRoot 'lib\Usb.ps1')
#
# The USB parts use `usbipd state`, which emits JSON, rather than scraping
# `usbipd list`. The table output splits columns on runs of spaces (so any device
# name containing a double space corrupts the state field) and its state strings
# are localized on non-English Windows. The JSON is typed and locale-independent.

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
  $probe = "pgrep -f '[c]anable-bench-keepalive' >/dev/null 2>&1 && echo yes"
  if (@(wsl.exe -d $Distro -u root -- bash -c $probe) -contains 'yes') { return $true }

  $start = 'setsid bash -c ''exec -a canable-bench-keepalive sleep 86400'' </dev/null >/dev/null 2>&1 & ' +
           'for i in 1 2 3 4 5 6 7 8 9 10; do pgrep -f ''[c]anable-bench-keepalive'' >/dev/null 2>&1 && break; sleep 0.2; done; ' +
           'pgrep -f ''[c]anable-bench-keepalive'' >/dev/null 2>&1 && echo started'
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

function Get-BenchCanAdapter {
  # 16d0:117e = CANable slcan firmware, 1d50:606f = candleLight / gs_usb.
  return Get-BenchUsbDevices | Where-Object { $_.VidPid -match '^(16d0:117e|1d50:606f)$' } | Select-Object -First 1
}

function Get-BenchController([string]$VidPid = '') {
  $all = Get-BenchUsbDevices
  if ($VidPid) { return $all | Where-Object { $_.VidPid -eq $VidPid.ToLower() } | Select-Object -First 1 }

  # Match on the DESCRIPTION, not on the vendor id.
  #
  # This used to also match any device whose VID began 045e / 046d / 054c - i.e.
  # every Microsoft and Logitech mouse, keyboard, webcam and dongle. Whichever one
  # usbipd happened to enumerate first won, and `controller.ps1 wsl` would then
  # force-bind it: the fast path to handing your own mouse to Linux mid-session.
  # A gamepad's description reliably contains one of these words; a mouse's does not.
  $pads = @($all | Where-Object {
    $_.Name -match 'Controller|Gamepad|Joystick|Xbox|DualSense|DualShock|Wireless Adapter'
  })
  # Explicitly exclude the obvious false positives that DO carry those words, e.g.
  # "USB Composite Device" hubs are already out, but Xbox *adapters* for keyboards
  # and the "Controller" in "USB Host Controller" are not.
  $pads = @($pads | Where-Object { $_.Name -notmatch 'Host Controller|Hub|Mouse|Keyboard|Audio|Camera|Webcam|Storage' })
  return $pads | Select-Object -First 1
}
