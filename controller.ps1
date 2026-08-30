<#
.SYNOPSIS
  Hands the game controller back and forth between Windows and the Linux sim.

.DESCRIPTION
  A USB device can only be owned by one side at a time. This script moves it,
  prompting for admin only for the steps that genuinely need it.

    C:\path\to\canable-bench\controller.ps1 status     who has it right now
    C:\path\to\canable-bench\controller.ps1 wsl        give it to the sim
    C:\path\to\canable-bench\controller.ps1 windows    give it back to Windows

  "windows" fully restores it: Steam, games and the Xbox app will see it again.
  Unlike setup.ps1 and run-bench.ps1 this one touches no robot project, so it
  needs no -Project and can be run from anywhere.
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [ValidateSet('status', 'wsl', 'windows')]
  [string]$Action = 'status',

  # Override if auto-detection picks the wrong device (e.g. '045e:0b12').
  [string]$VidPid = '',

  [string]$Distro = 'Ubuntu-24.04'
)
$ErrorActionPreference = 'Stop'
$Bench = $PSScriptRoot

function Say  ($m) { Write-Host "   $m" }
function Ok   ($m) { Write-Host "   [ok]   $m"   -ForegroundColor Green }
function Warn ($m) { Write-Host "   [warn] $m"   -ForegroundColor Yellow }
function Fail ($m) { Write-Host "   [FAIL] $m"   -ForegroundColor Red; exit 1 }
function Head ($m) { Write-Host ""; Write-Host "== $m" -ForegroundColor Cyan }

if (-not (Get-Command usbipd -ErrorAction SilentlyContinue)) {
  Fail "usbipd is not installed. Run $Bench\setup.ps1 first."
}
. (Join-Path $Bench 'lib\Usb.ps1')

function Get-Pad { return Get-BenchController $VidPid }

$pad = Get-Pad
if (-not $pad) {
  # Auto-detection deliberately matches on the DESCRIPTION rather than the vendor
  # id, because 'wsl' force-binds whatever it picks and a vendor-id match would
  # happily hand over a Microsoft or Logitech mouse. A pad that describes itself as
  # something generic will not be found - so list what IS here and let the user say.
  Head "controller"
  Warn "no device that looks like a game controller was found."
  Say  ""
  Say  "Connected USB devices:"
  foreach ($d in Get-BenchUsbDevices) { Say ("    {0,-11} {1}" -f $d.VidPid, $d.Name) }
  Say  ""
  Say  "If your pad is in that list, name it explicitly:"
  Say  "    $Bench\controller.ps1 $Action -VidPid <vid:pid>"
  Fail "no game controller found"
}

function Show-Status {
  $p = Get-Pad
  Head "controller"
  Say  "device : $($p.Name)  [$($p.VidPid)]  busid $($p.BusId)"
  # Exact match on typed state - no regex, so "Not shared" can never be caught
  # by a looser 'Shared' pattern the way a case-insensitive switch -Regex would.
  # The explicit `break`s matter: PowerShell's switch runs EVERY matching arm,
  # not just the first, so without them a looser set of patterns would print
  # two contradictory ownership lines.
  switch ($p.State) {
    'Attached'  { Ok   "owner  : LINUX SIM  (the WPILib sim can read it)"; break }
    'Shared'    {
      if ($p.IsForced) {
        Warn "owner  : NEITHER    (bound to USB/IP; no side is using it)"
        Say  "         run '$Bench\controller.ps1 windows' to restore it"
      } else {
        Warn "owner  : WINDOWS    (shared but not handed over)"
      }
      break
    }
    'NotShared' { Ok   "owner  : WINDOWS    (normal - games and Steam can use it)"; break }
    default     { Say  "owner  : $($p.State)"; break }
  }
}

function Invoke-Usbipd([string[]]$ArgList, [switch]$Elevated) {
  if ($Elevated) {
    Say "requesting administrator (usbipd $($ArgList -join ' '))"
    $rc = Invoke-BenchElevated -FilePath 'usbipd' -ArgList $ArgList
    if ($null -eq $rc) { return 1 }   # UAC declined, or the process never started
    return $rc
  }
  # No `2>&1`. In PowerShell 5.1 that wraps every stderr line from a native exe in a
  # NativeCommandError, and $ErrorActionPreference='Stop' promotes the first one to
  # a TERMINATING error - so a single chatty line from usbipd aborted this script,
  # and (because run-bench.ps1 calls it with `&`) took that down too.
  & usbipd @ArgList | ForEach-Object { if ($_ -notmatch 'info:') { Say $_ } }
  return $LASTEXITCODE
}

switch ($Action) {

  'status' { Show-Status }

  'wsl' {
    Head "giving the controller to the Linux sim"
    if ($pad.State -eq 'Attached') { Ok "already attached"; Show-Status; break }

    if (-not $pad.IsForced) {
      # Windows' Game Input stack holds Xbox pads permanently, so a plain bind
      # is not enough - only --force swaps in the USB/IP stub driver.
      if ((Invoke-Usbipd @('bind', '--force', '--busid', $pad.BusId) -Elevated) -ne 0) {
        Fail "bind failed (was the UAC prompt declined?)"
      }
      Ok "bound"
    }

    # Pin the distro, like run-bench.ps1 does. The distribution is an optional
    # VALUE of --wsl; omitting it picks whichever v2 distro happens to be running.
    Invoke-Usbipd @('attach', '--wsl', $Distro, '--busid', $pad.BusId) | Out-Null
    Start-Sleep -Seconds 3
    $pad = Get-Pad
    if ($pad.State -ne 'Attached') {
      Warn "attach did not take - Windows had not released the device yet."
      Warn "UNPLUG the controller, plug it back in, then re-run this command."
      exit 1
    }
    Ok "attached to WSL"

    $js = (wsl -d $Distro -u root -- bash -c "chmod a+rw /dev/input/* 2>/dev/null; cat /sys/class/input/js0/device/name 2>/dev/null")
    if ($js) { Ok "Linux sees: $js" } else { Warn "no js0 yet - is xpad loaded? run bench-up" }
    Write-Host ""
    Say "Restart the sim so its GUI enumerates the joystick at startup."
  }

  'windows' {
    Head "giving the controller back to Windows"
    if ($pad.State -eq 'Attached') {
      Invoke-Usbipd @('detach', '--busid', $pad.BusId) | Out-Null
      Ok "detached from WSL"
    }
    # detach alone is not enough after a --force bind: the stub driver stays
    # installed, so Windows still cannot use the device until it is unbound.
    # Only unbind if it is actually bound - usbipd returns non-zero otherwise,
    # which would burn a UAC prompt and then report the wrong reason for failing.
    $pad = Get-Pad
    if ($pad.State -eq 'NotShared') {
      Ok "already owned by Windows - nothing to do"
      Show-Status
      break
    }
    if ((Invoke-Usbipd @('unbind', '--busid', $pad.BusId) -Elevated) -ne 0) {
      Fail "unbind failed (was the UAC prompt declined?)"
    }
    Start-Sleep -Seconds 3
    $pad = Get-Pad
    if ($pad.State -eq 'NotShared') {
      Ok "restored to Windows - Steam, games and the Xbox app can use it again"
    } else {
      Warn "state is '$($pad.State)'. If Windows still cannot see it, unplug and replug."
    }
    Show-Status
  }
}
