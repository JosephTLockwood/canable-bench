<#
.SYNOPSIS
  Runs a WPILib robot project against real CTRE hardware over a CANable adapter.

.DESCRIPTION
  Run this every session. It attaches the USB devices, brings up the CAN bus,
  builds your project ON WINDOWS the way you normally would, copies the resulting
  jar into WSL, and launches it with the WPILib Simulation GUI so you can pick an
  OpMode, hit Enable, and drive with a controller.

  Nothing but the jar crosses into Linux. Your source is not copied anywhere and
  the code that runs is exactly the code you just built.

  The bench is a standalone tool. It lives outside your robot project and works on
  any of them; by default it operates on the directory you are standing in.

    cd C:\path\to\YourRobotProject
    C:\path\to\canable-bench\run-bench.ps1

  or point it explicitly, from anywhere:

    C:\path\to\canable-bench\run-bench.ps1 -Project C:\path\to\YourRobotProject

    -NoController      do not stream a gamepad into the sim
    -Pads <n>          force n virtual pads (default: enough for what is plugged in)
    -NoIdentify        do not buzz each pad to say which Joystick it is
    -SmokeTest         verify the rig, no GUI, no motion
    -TunerOnly         Tuner X and nothing else - no robot code, no Enable
    -ArmMinutes <n>    how long -TunerOnly stays armed (default 30, 0 = no limit)
    -WebDS             Enable, OpMode and gamepads in a browser instead of the GUI
    -WebDSPort <n>     which port to serve it on (default 5809)
    -Backend vm        run the bench in a QEMU guest: no WSL, no admin (see below)
    -NoGui             no GUI, and so no Enable (see below)
    -SkipBuild         relaunch the jar you already built
    -BusName <name>    force an interface name
    -AllowBusMismatch  run despite a bus-name mismatch
    -RefreshNatives    re-extract the Linux natives

  -NoGui is not "the same run, without a window". Enable and OpMode selection
  live in the Simulation GUI and nowhere else, and the DriverStation socket
  extension in this WPILib alpha binds no port at all, so nothing on either side
  of the boundary can enable a -NoGui run: it stays disabled start to finish.
  It opens the real bus, serves Tuner X and NetworkTables and streams telemetry,
  but Phoenix gates motor output on the enable state, so it reads and reports and
  drives nothing. Right for Tuner X work, for reading a device, and on a machine
  whose GUI will not open; wrong if you intend to move something.

  -TunerOnly is the other end of that thought. It brings the bus up and starts
  Phoenix's diagnostics server with NO robot program at all - nothing of yours is
  built and nothing of yours runs - and holds the actuator enable itself, so
  Tuner X's Control tab can drive a device with no Enable to press anywhere. It
  holds that enable the same way the GUI's Enable button does - by writing the HAL
  DriverStation control word - so it is the familiar behaviour with the robot
  lifted off the top, not a new way to energise hardware. (Unmanaged.feedEnable
  alone does NOT do it; see SETUP.md section 6 for the measurements.) It arms the
  bus for 30 minutes and then stops on its own.

  -WebDS is the third answer to the same question, and the one that does not need
  a window at all. It runs your code exactly as a normal launch does, but Enable,
  the OpMode dropdown, the live log and the gamepads are served to your browser on
  http://127.0.0.1:5809/ instead of drawn in the Simulation GUI. It writes the same
  HAL control word the GUI's Enable button writes, so a motor is as live as it ever
  was; the browser is the panel, not a viewer.

  The enable is held by the page: close the tab, hide it, put the laptop to sleep
  or lose the connection and the robot is disabled inside 400 ms. Gamepads come
  from the browser's own Gamepad API, so nothing is handed to WSL and no virtual
  pads are created - press a button on a controller to wake it up.

  It exists for the machine where the GUI cannot open, which is every machine in
  the school-computer edition where the bench runs inside an emulated Linux with
  no display. It works just as well here.

  -Backend chooses which Linux this reaches. 'wsl' is the distribution setup.ps1
  installed, and is faster in every way that matters. 'vm' runs the same bench
  inside a Linux guest under QEMU, in pure software emulation - no WSL, no
  Hyper-V, no administrator - which is the only way it can work on a locked school
  PC. The default, 'auto', picks wsl when that distribution is present and vm when
  it is not, because on a machine with no wsl.exe that is not a preference but the
  only answer.

  Everything below the backend line is written once and runs on both. The verbs
  live in lib\Backend.ps1 and there is deliberately no "run this shell command"
  among them: the VM's only door is a TCP port, and every step a session takes is
  something the guest daemon already knows how to do.

  On the VM backend the adapter never leaves Windows - it stays a COM port and its
  bytes are relayed into the guest - so there is no usbipd, no driver and no admin
  prompt anywhere in the session.

  Ctrl-C stops the robot. Tuner X connects to 127.0.0.1 while it runs.
  Run setup.ps1 once first.
#>
[CmdletBinding()]
param(
  # The robot project to build and run. Defaults to the current directory.
  [string]$Project  = '',
  [string]$Distro   = 'Ubuntu-24.04',
  # Which Linux this bench reaches.
  #
  #   wsl   the distribution setup.ps1 installed. Fast, and needs WSL2, which
  #         needs an administrator once.
  #   vm    a Linux guest under QEMU, in pure software emulation. No WSL, no
  #         Hyper-V, no administrator - the school-computer edition.
  #   auto  wsl if that distribution is here, vm otherwise. On a school PC there
  #         is no wsl.exe at all, so auto is not a preference, it is the answer.
  #
  # Everything below this line is written once and runs on both. The verbs live
  # in lib\Backend.ps1; nothing in this file runs a shell in Linux directly.
  [ValidateSet('auto', 'wsl', 'vm')]
  [string]$Backend = 'auto',
  # -Backend vm only. The guest's control port, and how hard QEMU is allowed to
  # try: 'auto' asks for WHPX and falls back to the emulator, 'tcg' forces the
  # emulator that always works. WHPX needs a Windows feature that needs an
  # administrator, so it is a free upgrade where somebody has already enabled it
  # and never something to depend on.
  [int]$BenchdPort = 5808,
  [ValidateSet('auto', 'tcg', 'whpx')]
  [string]$Accel = 'auto',
  # 'auto' reads the bus name out of your own source. Override only if you know
  # you need to.
  [string]$BusName  = 'auto',
  # A gamepad is streamed in BY DEFAULT.
  #
  # That was not always the right call. When the pad had to be handed to WSL over
  # usbipd it cost two admin prompts, an unplug/replug dance, and the pad being
  # unusable in Windows for the whole session - so it plainly had to be asked for.
  # None of that is true any more: the pad never leaves Windows and the cost is one
  # small process. The flag that used to protect you from all that had become just
  # a step between a student and a working controller.
  #
  # -Controller is kept, and now does nothing, so older notes and scripts still run.
  [switch]$Controller,
  # Opt OUT. Worth keeping: it makes a session with no pad completely silent, and
  # it is the switch to reach for if the bridge ever gets in the way.
  [switch]$NoController,
  # How many virtual pads to create. 'auto' creates enough to reach the highest
  # occupied XInput slot, and never fewer than one - see the controller section
  # below for why the count is one past the highest slot rather than the number
  # of pads found.
  #
  # Force it when the pads will arrive AFTER the bench is up. The Simulation GUI
  # enumerates joysticks once, at startup, so a device that does not exist by then
  # can never be used this session; -Pads 4 reserves all four, and a controller
  # plugged into any slot later starts driving its joystick with nothing to
  # restart. The cost is joysticks in the sim's list that nothing is holding, so
  # it is opt-in rather than the default.
  [string]$Pads = 'auto',
  # Skip the buzz that says which physical pad became which Joystick. It only
  # happens with two or more pads anyway; this is for a shared room, or a set of
  # controllers with no rumble motors, where it would be noise either way.
  [switch]$NoIdentify,
  [switch]$SmokeTest,
  # Tuner X with no robot program: bring the bus up, start Phoenix's diagnostics
  # server, hold the actuator enable, and stop there. Nothing of the student's is
  # built and nothing of it runs - the jar is on the classpath only because it is
  # the copy of Phoenix and WPILib known to match the natives.
  #
  # It skips the Gradle build for the same reason it skips the GUI: there is no
  # code of theirs in this mode to be out of date. That is not only a saved
  # minute - it is what makes this the mode to reach for on the day the project
  # will not compile and somebody still needs to turn a motor.
  [switch]$TunerOnly,
  # How long -TunerOnly keeps the bus armed before it exits on its own. A bench
  # that arms itself and then waits for somebody to remember it is a different
  # object from one that is being used, and the difference is not visible in the
  # room. 0 disables the limit, loudly.
  [int]$ArmMinutes = 30,
  # Run the robot with its driver station in a browser instead of in the Simulation
  # GUI. Same code, same jar, same enable - the control word BenchDS.java writes is
  # the one libhalsim_gui's Enable button writes - but the panel travels over a TCP
  # port, which is the one thing that gets out of a headless VM for free.
  #
  # It supersedes -NoGui rather than extending it: -NoGui is "no window, and
  # therefore no Enable at all", and this is "no window, and the Enable is over
  # here". Asking for both is asking for two different runs, and is refused below.
  [switch]$WebDS,
  # 5809 is inside the 5800-5810 block FRC leaves open for team use and is not one
  # of the ports this bench already occupies (5810 NetworkTables, 1250 Phoenix).
  # Worth changing only if something else on the machine already has it.
  [int]$WebDSPort = 5809,
  # No Simulation GUI - and so no Enable either: the HAL control word is written
  # by libhalsim_gui and by nothing else, and halsim_ds_socket is a stub in this
  # alpha that binds no socket. Phoenix gates motor output on that enable state,
  # so a -NoGui run reads and reports and drives nothing - which is exactly what
  # you want for Tuner X, for telemetry, and on a machine with no working GUI.
  # The smoke test does not read this switch; it sets NOGUI=1 itself.
  [switch]$NoGui,
  # Skip the Windows Gradle build and launch the jar already in build\libs.
  [switch]$SkipBuild,
  # Run even when the bus name does not appear in your source. You will almost
  # certainly reach no hardware; only useful if the name is behind a constant.
  [switch]$AllowBusMismatch,
  # Force the Linux JNI natives to be re-extracted even if nothing changed.
  [switch]$RefreshNatives
)
$ErrorActionPreference = 'Stop'
$Bench = $PSScriptRoot

function Say  ($m) { Write-Host "   $m" }
function Ok   ($m) { Write-Host "   [ok]   $m" -ForegroundColor Green }
function Warn ($m) { Write-Host "   [warn] $m" -ForegroundColor Yellow }
function Fail ($m) {
  Write-Host "   [FAIL] $m" -ForegroundColor Red
  # Every exit through here has to take the backend's own processes with it, and
  # the CAN relay is the one that matters: it holds the CANable's COM port, so a
  # leaked one stops the NEXT session from starting a relay at all. This used to
  # leak on every Fail after the backend came up, and the symptom was the next run
  # reporting "the CAN relay stopped immediately" - true, and about the wrong
  # relay. Guarded because Fail is defined before lib\Backend.ps1 is loaded.
  if (Get-Command Stop-BenchBackend -ErrorAction SilentlyContinue) { Stop-BenchBackend }
  exit 1
}
function Head ($m) { Write-Host ""; Write-Host "== $m" -ForegroundColor Cyan }

. (Join-Path $Bench 'lib\Usb.ps1')
. (Join-Path $Bench 'lib\Backend.ps1')

# Said here, before anything is attached or brought up, because both of these are
# a person asking for two different runs at once and neither has a sensible
# reading. -SmokeTest proves the rig and moves nothing; -TunerOnly arms the bus
# and is for moving things. Picking one silently would be picking which of those
# two the bench does, which is not a choice to make on somebody's behalf.
if ($TunerOnly -and $SmokeTest) {
  Fail "-TunerOnly and -SmokeTest ask for opposite runs: one arms the bus, the
          other proves the rig without moving anything. Pick one."
}
if ($ArmMinutes -lt 0) {
  Fail "-ArmMinutes $ArmMinutes is not a length of time. Use 0 for no limit."
}
if ($TunerOnly -and $NoGui) {
  Warn "-NoGui with -TunerOnly does nothing: there is no GUI in this mode anyway."
}
# The same rule as -TunerOnly and -SmokeTest, applied to the pair that is easiest
# to type by accident. Both of these turn the Simulation GUI off, and that is the
# whole of what they have in common: -NoGui turns the Enable off with it and is
# for a session that reads and reports, -WebDS moves the Enable to a browser and
# is for a session that moves something. Silently letting one win would decide,
# on somebody's behalf, whether this run can drive a motor.
if ($WebDS -and $NoGui) {
  Fail "-WebDS and -NoGui ask for opposite runs. -NoGui means there is no Enable
          anywhere and nothing will move; -WebDS puts the Enable in your browser.
          Both drop the GUI, which is all they agree on. Pick one."
}
if ($WebDS -and $TunerOnly) {
  Fail "-WebDS and -TunerOnly ask for opposite runs. -TunerOnly runs no robot code
          at all and holds the enable itself; -WebDS runs yours and hands you the
          Enable. Pick one."
}
if ($WebDS -and $SmokeTest) {
  # Not fatal: the smoke test's job is to prove the rig, and it does that with no
  # GUI, no enable and nothing moving. A driver station would be a panel nobody is
  # standing at during a 25-second automated run.
  Warn "-WebDS is ignored by -SmokeTest: that run has no Enable and moves nothing."
}
if ($WebDS -and ($WebDSPort -lt 1 -or $WebDSPort -gt 65535)) {
  Fail "-WebDSPort $WebDSPort is outside 1-65535."
}

if (-not $Project) { $Project = (Get-Location).Path }
# -LiteralPath throughout. A directory containing [ or ] is a WILDCARD to every
# PowerShell path cmdlet, so the normal -Path form would resolve to nothing and
# report a perfectly reasonable-looking "not found" for a directory that is there.
$resolved = Resolve-Path -LiteralPath $Project -ErrorAction SilentlyContinue
if (-not $resolved) { Fail "no such directory: $Project" }
$Project = $resolved.Path

# BOTH paths end up interpolated into `bash -c` calls, one of which runs as root.
$pathErr = Test-BenchPathUsable $Project 'robot project'
if ($pathErr) { Fail $pathErr }
$pathErr = Test-BenchPathUsable $Bench 'canable-bench directory'
if ($pathErr) { Fail $pathErr }

# Say so here, in a sentence, rather than three steps later as a Gradle error.
foreach ($needed in @('build.gradle', 'gradlew.bat', 'vendordeps')) {
  if (-not (Test-Path -LiteralPath (Join-Path $Project $needed))) {
    Fail "this does not look like a WPILib robot project - no $needed in:`n          $Project`n`n          cd into your robot project first, or pass -Project <path>."
  }
}

if (-not (Get-Command usbipd -ErrorAction SilentlyContinue)) {
  Fail "usbipd not installed. Run $Bench\setup.ps1 first."
}

# -Pads is CHECKED here, at the top, and READ much further down. A typo in an
# argument must not be allowed to cost an admin prompt and a USB attach first:
# every other gate that can be decided from the command line alone is up here for
# the same reason. What cannot move up is the look at which XInput slots are
# occupied - that decides how many virtual pads bench-up.sh creates, and belongs
# next to the bring-up that consumes it, not four steps earlier.
#
# 0 means "auto". NOT named $pads: PowerShell variable names are case-INSENSITIVE,
# so $pads is the [string]$Pads parameter and assigning an int to it is a
# terminating type error.
$padForced = 0
if ($Pads -ne 'auto') {
  $parsedPads = 0
  if (-not [int]::TryParse($Pads, [ref]$parsedPads) -or $parsedPads -lt 1 -or $parsedPads -gt 4) {
    Fail "-Pads '$Pads' is not a number of pads. Use 'auto', or 1..4 - XInput has`n          four slots, so four is the most Windows can ever feed."
  }
  $padForced = $parsedPads
}

function Get-ProjectBusStrings([string]$repo) {
  <#
    Every string the project passes to `new CANBus(...)`, most-used first.
    Returns @{ All = <every literal, even unusable ones>; Usable = <group objects> }.

    Phoenix opens any SocketCAN interface by name, so instead of rewriting the
    student's source we name the interface after whatever the source asks for.
    Nobody has to know, or agree on, a bus name.
  #>
  $empty = @{ All = @(); Usable = @() }
  $src = Join-Path $repo 'src'
  # -LiteralPath here too: a project directory containing [ or ] is a WILDCARD to
  # every PowerShell path cmdlet, and the loose form would find no .java files at
  # all - so the harness would report that the student's source declares no CAN bus.
  if (-not (Test-Path -LiteralPath $src)) { return $empty }
  $hits = @()
  foreach ($f in Get-ChildItem -LiteralPath $src -Recurse -Filter *.java -ErrorAction SilentlyContinue) {
    $text = Get-Content $f.FullName -Raw -ErrorAction SilentlyContinue
    # Get-Content -Raw on a 0-byte file yields AutomationNull, which does NOT
    # coerce to "" in .NET method binding - [regex]::Matches would throw
    # ArgumentNullException. One empty .java file (a new class, a bad merge)
    # would otherwise crash this with a raw stack trace.
    if (-not $text) { continue }
    foreach ($m in [regex]::Matches($text, 'new\s+CANBus\s*\(\s*"([^"]*)"')) {
      $hits += $m.Groups[1].Value
    }
  }
  if ($hits.Count -eq 0) { return $empty }
  # -CaseSensitive. Everything downstream compares these case-sensitively - the
  # -cnotcontains gate below, and -ceq/-cne against the bus report - because Linux
  # interface names ARE case-sensitive. Group-Object folds case by DEFAULT, so a
  # project with CANBus("CANivore") in one file and CANBus("canivore") in another
  # collapsed into ONE group: the multi-bus refusal below never fired, one spelling
  # was erased from the list entirely, and every device declared on the losing
  # spelling sat on an interface that does not exist - while the smoke test counted
  # frames on the one that did and printed PASS. That is exactly the failure the
  # refusal below says it exists to prevent.
  $groups = @($hits | Group-Object -CaseSensitive | Sort-Object Count -Descending)
  # Whitelist rather than blacklist. This value is interpolated into a root
  # `bash -c` later, so restricting it to characters that are legal in a Linux
  # interface name ALSO makes that quoting safe by construction - a bus string
  # containing a quote would otherwise break out of it. 15 chars because
  # IFNAMSIZ is 16 including the NUL. "rio" is a legal name but wrong semantics.
  $usable = @($groups | Where-Object {
    $_.Name -match '^[A-Za-z0-9_.-]{1,15}$' -and
    $_.Name -ne 'rio' -and $_.Name -ne '.' -and $_.Name -ne '..'
  })
  return @{ All = @($groups | ForEach-Object { $_.Name }); Usable = $usable }
}

# ---------------------------------------------------------------- backend ---
Head "backend"
try {
  Initialize-Bench -Backend $Backend -Distro $Distro -BenchDir $Bench `
                   -BenchdPort $BenchdPort -WebDSPort $WebDSPort -Accel $Accel
} catch {
  Fail $_.Exception.Message
}
$Backend = Get-BenchBackendName
if ($Backend -eq 'wsl') {
  Ok "WSL, distribution '$Distro'"
} else {
  Ok "QEMU guest, reached on 127.0.0.1:$BenchdPort - no WSL, no admin"
}

# The VM has no display, so there is no Simulation GUI to open and no Enable in
# one. The web driver station is not a fallback there, it IS the driver station -
# so asking for a normal launch on this backend means asking for -WebDS, and the
# kindest thing is to say so once rather than open a window that never appears.
if ($Backend -eq 'vm' -and -not $WebDS -and -not $TunerOnly -and -not $SmokeTest) {
  if ($NoGui) {
    Fail "-NoGui on the VM backend is a run with no Enable anywhere and no window
          either, which is every disadvantage of both. Use -WebDS, or -SmokeTest
          if you meant to verify the rig."
  }
  Say "no Simulation GUI in a headless guest - using the web driver station"
  $WebDS = $true
}

# Said once, here, where -WebDS is finally decided - it can be set by the backend
# a few lines above as well as on the command line. -NoController takes away the
# bridge and the virtual pads, and in this mode there are neither: the page reads
# the pad itself with the browser's Gamepad API. So the flag is not being ignored
# for want of trying; there is nothing in this mode for it to switch off.
if ($NoController -and $WebDS) {
  Warn "-NoController does nothing with the web driver station: the page reads"
  Say  "gamepads in the browser, so there is no bridge and no virtual pad to skip."
  Say  "Unplug the controller, or do not press anything on it."
}

if ($Backend -eq 'wsl') {
  # ---------------------------------------------------------- keep alive ----
  Head "starting $Distro"
  # usbipd refuses to attach to a stopped distro, so something must hold it open.
  # Reuse an existing keepalive rather than stacking one per invocation.
  if (-not (Assert-BenchKeepalive $Distro)) {
    Warn "could not start the WSL keepalive - if 'usbipd attach' fails below, that is why"
  }
  if (-not (Test-BenchInstalled)) {
    Fail "no /opt/bench in '$Distro' - the distro is missing, or setup never ran.`n          Check:  wsl -l -v`n          Then:   $Bench\setup.ps1"
  }
  Ok "running"
}

# ------------------------------------------------------------ CAN adapter ---
# Only the WSL backend hands the adapter over. In the VM it never leaves Windows:
# it stays a COM port on the in-box usbser driver and can-relay.ps1 copies its
# bytes into the guest's virtio console - which is the entire reason that edition
# needs no driver, no usbipd, and no administrator prompt. Initialize-Bench has
# already started that relay and refused to continue if it could not.
if ($Backend -eq 'wsl') {
  Head "CAN adapter"
  # The other backend's relay holds the adapter's COM port for as long as its VM
  # lives, and usbipd cannot claim a device somebody else has open. Said here
  # rather than left to surface as a puzzling attach failure - and it names the
  # one command that fixes it, which also happens to be the right thing to do
  # when you have finished with the VM.
  foreach ($p in @(Get-Process powershell -ErrorAction SilentlyContinue)) {
    if ($p.Id -eq $PID) { continue }
    $cl = ''
    try { $cl = (Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -ErrorAction Stop).CommandLine } catch { }
    if ($cl -match 'can-relay\.ps1') {
      Fail "the VM backend's CAN relay is running (pid $($p.Id)) and holding the
          adapter's COM port, so WSL cannot be given the device.

          Stop the VM, which stops the relay with it:
            $Bench\vm\start-vm.ps1 -Stop
          then run this again. Or stay on that backend:  -Backend vm"
    }
  }
  $can = Get-BenchCanAdapter
  if (-not $can) { Fail "no CANable found. Is it plugged in? (usbipd state)" }

  if ($can.State -eq 'Attached' -and (Test-BenchDeviceInDistro $can.VidPid $Distro)) {
    Ok "already attached ($($can.VidPid))"
  } else {
    if ($can.State -eq 'Attached') {
      # Stale. Detach so the attach below has something to do; this needs no admin.
      Warn "usbipd says the adapter is attached, but $Distro cannot see it"
      Say  "re-attaching (the distro was rebuilt or the VM restarted)"
      usbipd detach --busid $can.BusId | Out-Null
      Start-Sleep -Seconds 2
      $can = Get-BenchCanAdapter
      if (-not $can) { Fail "the adapter disappeared while detaching it" }
    }
    if ($can.State -eq 'NotShared') {
      Say "binding (admin prompt)"
      $rc = Invoke-BenchElevated -FilePath 'usbipd' -ArgList @('bind', '--busid', $can.BusId)
      if ($null -eq $rc) { Fail "the administrator prompt was declined - the adapter cannot be shared with WSL without it." }
      if ($rc -ne 0)     { Fail "usbipd bind failed (exit $rc)" }
    }
    # `--wsl $Distro`, not a bare `--wsl`. The distribution is an optional VALUE of
    # --wsl (there is no --distribution option; usbipd 5.1 spells it
    # `-w, --wsl <[DISTRIBUTION]>`). Omitting it picks whichever v2 distro happens to
    # be running, which is harmless in practice - all WSL2 distros share one VM and
    # one devtmpfs - but every other call here pins $Distro and this one should too.
    #
    # usbipd writes chatter to STDERR - "info: Selecting a specific distribution is
    # no longer required", and three more like it - on a completely successful
    # attach. Under $ErrorActionPreference='Stop', PowerShell 5.1 wraps each of
    # those lines in a NativeCommandError and promotes it to a TERMINATING error, so
    # a working attach aborts this script with a .NET stack trace naming a line that
    # did nothing wrong.
    #
    # Leaving the stderr alone does not help: it surfaces the moment anything
    # upstream merges the streams, which is what happens the first time somebody
    # runs this with `2>&1` to capture a transcript. The only reliable fix is to
    # stop treating this one native command's stderr as an error at all - so the
    # preference is lowered around it, and restored in a `finally` so nothing
    # further down inherits a script that no longer stops on failure.
    $eapWas = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      $attachOut = usbipd attach --wsl $Distro --busid $can.BusId 2>&1
    } finally {
      $ErrorActionPreference = $eapWas
    }
    foreach ($line in @($attachOut)) {
      # Stringified, because with the streams merged these are ErrorRecords rather
      # than strings and -notmatch on an ErrorRecord tests its ToString() anyway -
      # being explicit is one less thing that depends on that.
      $text = "$line"
      if ($text -and $text -notmatch 'info:') { Say $text }
    }
    Start-Sleep -Seconds 3
    $can = Get-BenchCanAdapter
    if (-not $can -or $can.State -ne 'Attached') { Fail "attach failed. Try unplugging and replugging the adapter." }
    Ok "attached ($($can.VidPid))"
  }
}

# ------------------------------------------------------------- controller ---
# The controller is handled after the bring-up, not here: bench-up.sh is what
# creates the virtual pad, so there is nothing to connect a bridge to yet.
$bridge = $null

# --------------------------------------------------------------- bus name ---
# Decided here, on the Windows side, against the source you are actually editing.
# Nothing rewrites your code; the Linux interface is named to match it.
Head "bus name"
$scan = Get-ProjectBusStrings $Project
if ($BusName -eq 'auto') {
  if ($scan.Usable.Count -gt 1) {
    # One adapter serves exactly one bus. Picking silently would light up the
    # devices on the chosen bus - enough for the smoke test to report PASS -
    # while every device on the other bus stays dead. Make it an explicit choice.
    Write-Host ""
    Warn "this project declares more than one CAN bus:"
    foreach ($g in $scan.Usable) { Say "    $($g.Name)   ($($g.Count) device(s))" }
    Warn "a single adapter can only serve one of them, and the others will be"
    Warn "silently unreachable - including in the smoke test."
    Say  ""
    Say  "Pick one explicitly:"
    Say  "    $Bench\run-bench.ps1 -BusName $($scan.Usable[0].Name)"
    Fail "refusing to guess which bus you meant"
  }
  if ($scan.Usable.Count -eq 1) {
    $BusName = $scan.Usable[0].Name
    Ok "detected CANBus(`"$BusName`") in your source - naming the interface to match"
  } else {
    if ($scan.All.Count -gt 0) {
      Warn "project uses bus string(s) [$($scan.All -join ', ')] which cannot name a Linux interface"
    }
    $BusName = 'can0'
    Warn "could not detect a usable bus name in src\ - falling back to '$BusName'"
  }
}

# Whatever $BusName finally is - auto-detected or handed in with -BusName - it is
# about to be interpolated into a `bash -c` that runs as ROOT. Auto-detected names
# went through the whitelist in Get-ProjectBusStrings; a name supplied on the
# command line has been through nothing at all, so it is checked here. Same rule,
# one place, no path around it.
if ($BusName -notmatch '^[A-Za-z0-9_.-]{1,15}$' -or $BusName -eq '.' -or $BusName -eq '..') {
  Fail "'$BusName' cannot name a Linux network interface.`n          Use letters, digits, dot, dash or underscore, 15 characters at most."
}

# This is FATAL, not a warning. If the code asks for a bus that will not exist on
# the bench, Phoenix reaches no hardware - and the launch would otherwise look
# completely successful. A routine refactor (hoisting the bus name into a
# constant, so the literal disappears) lands here, and must stop the session
# rather than annotate it.
# -cnotcontains, not -notcontains: PowerShell's default comparison is
# case-INsensitive, but Linux interface names are case-sensitive. CANBus("CANivore")
# with -BusName canivore would otherwise sail through this gate and then reach
# nothing, which is the exact failure this gate exists to prevent.
if ($scan.All -cnotcontains $BusName) {
  Write-Host ""
  Warn "the bench interface will be named '$BusName', but no CANBus(`"$BusName`")"
  Warn "appears in src\. Phoenix would connect to nothing."
  Say  ""
  Say  "Bus strings found in your source:"
  if ($scan.All.Count -gt 0) {
    foreach ($n in $scan.All) { Say "    new CANBus(`"$n`")" }
  } else {
    Say  "    (none - is the bus name held in a constant or variable?)"
  }
  Say  ""
  Say  "Fix by passing the name explicitly:"
  Say  "    $Bench\run-bench.ps1 -BusName <the name your code uses>"
  Say  "Or, if the name lives in a constant and you know it matches:"
  Say  "    $Bench\run-bench.ps1 -AllowBusMismatch"
  if (-not $AllowBusMismatch) { Fail "refusing to run against a bus your code never asks for" }
  Warn "continuing anyway (-AllowBusMismatch)"
}

# ------------------------------------------------------------ bring up bus --
# This is the ONLY step that runs as root (kernel modules, ip link). It repairs
# /opt/bench ownership on the way out, so the non-root steps below can write.
Head "bringing up $BusName"
# The /mnt/c path translation lives in lib\Backend.ps1 now, with the backend that
# is the only one it means anything to. There is no /mnt/c inside the QEMU guest
# and there is not meant to be: the project reaches it over a socket, which is the
# whole reason that edition needs nothing installed.
# One fresh token per invocation, handed to bench-up.sh and required to match when
# the bus report is read back further down. It answers "is this report from THIS
# bring-up" exactly - which is what a timestamp would have answered only fuzzily.
# Comparing a WSL-written clock against a Windows one needs a freshness window,
# and any window is either too tight for a slow machine or wide enough to accept
# last session's report anyway; worse, the two clocks genuinely disagree across a
# sleep/resume. A GUID is 32 hex characters, so unlike anything derived from a
# path there is nothing in it that could escape the quotes it lands inside.
$RunId = [guid]::NewGuid().ToString('N')
# *.py and *.java as well as *.sh now: padd.py is the virtual gamepad daemon and
# TunerServer.java is the -TunerOnly server, and both live alongside the shell
# scripts. Copying only *.sh meant padd.py never arrived, and the failure would
# have been a pad that silently never appeared. The CR strip covers all three:
# javac is not troubled by CRLF the way a shebang is, but a file that arrives
# byte-identical is one less difference to think about when something is wrong.
# One derived value, used everywhere below, so the default lives in exactly one
# place. NOT named $controller: PowerShell variable names are case-INSENSITIVE, so
# that would be the same variable as the [switch]$Controller parameter and
# assigning to it would be a terminating type error - the identical bug that
# shipped here as $nogui and aborted every GUI launch. Same rule for $padCount and
# $padSlots below: neither may be spelled $pads, which is the [string]$Pads
# parameter under a different capitalisation.
#
# -TunerOnly takes the pads out too, and not merely because it has no use for
# them: there is no HAL joystick in that mode for anything to read, so a bridge
# would be a process feeding a socket that feeds virtual devices nothing opens.
# The bring-up creates none, so there is nothing left behind either.
#
# -WebDS takes them out for the opposite reason - it HAS gamepads, and they take a
# shorter road. The browser reads the pad with the Gamepad API and posts its state
# to the driver station in the same process as the robot, so the whole chain of
# XInput -> pad-bridge.ps1 -> TCP -> padd.py -> uinput -> joydev -> GLFW -> the
# Simulation GUI is replaced by one POST. Nothing to bridge, nothing to create,
# and no virtual devices left in the distro afterwards.
# The VM backend is out for the same reason -WebDS is, and unconditionally: there
# is no Simulation GUI in a headless guest to read a joystick, the browser is the
# only thing that supplies one, and creating uinput devices in there would leave
# virtual pads that nothing opens. -SmokeTest on that backend would otherwise ask
# the guest for pads and then tell you nothing would read them.
$useController = (-not $NoController) -and (-not $TunerOnly) -and (-not $WebDS) -and ($Backend -ne 'vm')

# How many virtual pads bench-up.sh should create - decided HERE, before the
# bring-up, because bench-up.sh is what creates them and only Windows can see
# which XInput slots are occupied.
#
# The count is one past the HIGHEST occupied slot, not the number of pads found,
# because pad index N is XInput slot N and stays that way for the session. That
# is what keeps the mapping stable when a pad goes away mid-session: unplug the
# controller driving Joystick[1] and Joystick[2] carries on being Joystick[2],
# instead of every student above the gap silently sliding down one while they are
# driving. The price is that a gap in the slots leaves a joystick in the middle
# that nothing holds; it is reported rather than papered over.
#
# Never fewer than one, even with nothing plugged in. A pad that exists from
# bring-up can be picked up the moment a controller appears in its slot, and one
# that does not exist can never be used at all this session - the sim enumerates
# joysticks once, at startup. This is also what the bench has always done: the
# single-pad version created its device unconditionally too.
$padSlots = @()
$padCount = 0
if ($useController) {
  $padSlots = Get-BenchXInputSlots
  if ($padForced -gt 0) {
    $padCount = $padForced
  } else {
    $padCount = 1
    if ($padSlots.Count -gt 0) { $padCount = $padSlots[$padSlots.Count - 1] + 1 }
  }
}
# The harness's own Linux half, refreshed from this checkout on every launch so an
# edit to wsl/*.sh is live on the next run. A no-op on the VM backend, where they
# are baked into the image and there is no /mnt/c to copy them from.
try { Sync-BenchHarness -BenchDir $Bench } catch { Fail $_.Exception.Message }

# The files that DECLARE the build - build.gradle, vendordeps/, the wrapper
# properties - have to reach the bench before the bring-up, because the CTRE
# native refresh that follows it reads the Phoenix version out of vendordeps/. The
# jar cannot come with them: it does not exist yet, since the Windows build has
# not run. Nothing at all happens here on the WSL backend, which reads the
# project straight off /mnt/c.
if ($Backend -eq 'vm') {
  $pushed = Push-BenchProject -Project $Project
  Ok "pushed $($pushed.Files) project files ($([math]::Round($pushed.Bytes/1KB)) KB) in $($pushed.Seconds) s"
}

if (-not (Invoke-BenchBringUp -Bus $BusName -RunId $RunId -Pads $padCount `
            -ForceNatives:$RefreshNatives -Project $Project -BenchDir $Bench)) {
  Fail "bench bring-up failed - see output above"
}

# ------------------------------------------------------- controller bridge --
# Here, and not earlier, because bench-up.sh has just created the virtual pads:
# padd.py must be listening before anything connects to it, and the joystick nodes
# must exist before the sim enumerates - which it does once, at startup.
#
# The pads never leave Windows. Windows reads them with XInput and streams the
# state in; there is no usbipd bind, no admin prompt, no unplug/replug, and Steam
# and the Xbox app keep working while the bench runs. That is why this is on by
# default and why -NoController, not -Controller, is the flag worth having.
#
# One bridge process for all of them, on one socket, matching the one daemon on
# the far side. Four bridges would isolate nothing - they would all die with the
# same terminal - and would turn one teardown in the finally at the bottom of this
# file into four that all have to succeed for the pads to be centred.
if ($useController) {
  Head "controllers"
  if ($NoGui -or $SmokeTest) {
    # libhalsim_gui is the only extension that enumerates a joystick and pumps its
    # state into the HAL, and run-robot.sh drops it from HALSIM_EXTENSIONS whenever
    # NOGUI=1. In these two modes the pads are not merely ignored - nothing ever
    # reads them - so starting a bridge would burn a process to feed nobody. Note
    # this is NOT about enable state: joystick reads work fine on a disabled
    # robot; it is the GUI that is missing.
    Warn "no Simulation GUI in this mode, so nothing would read a gamepad"
    Say  "skipping the controller bridge"
  } else {
    # Said BEFORE the bridge starts, and in THIS console. The bridge prints the
    # same map, but it does so inside a minimised window that nobody reads - so
    # the one thing an operator most needs to know, which physical pad is which
    # joystick, would have been written where they were not looking.
    if ($padSlots.Count -eq 0) {
      Warn "no XInput controller found"
      Say  "$padCount joystick(s) exist anyway and read neutral, so the sim runs"
      Say  "either way - and a pad plugged in from now on picks up its joystick"
      Say  "without a restart, provided it lands in the first $padCount XInput slot(s)."
      Say  "A DualSense, DualShock or 8BitDo has to be switched into XInput mode"
      Say  "before Windows will show it at all."
    } else {
      Ok "$($padSlots.Count) controller(s) on $padCount virtual pad(s)"
      for ($padIdx = 0; $padIdx -lt $padCount; $padIdx++) {
        if ($padSlots -contains $padIdx) {
          Say "    Joystick[$padIdx]  <- XInput slot $padIdx"
        } else {
          Say "    Joystick[$padIdx]  <- XInput slot $padIdx   (nothing plugged in)"
        }
      }
    }
    # An empty slot BELOW an occupied one is a gap, and worth a sentence: the
    # joystick in the middle is a real device a student can bind to and then watch
    # do nothing. XInput fills slots from 0 upwards on connect, so a gap almost
    # always means a pad was unplugged and another plugged in; replugging in order
    # removes it.
    #
    # An empty slot ABOVE the last occupied one is a different thing entirely -
    # that is -Pads reserving room on purpose - and must not be reported as a
    # fault. Saying "slot 3 is empty below an occupied one" about a slot that is
    # plainly above one is the kind of wrong that costs somebody ten minutes.
    $padTop = -1
    if ($padSlots.Count -gt 0) { $padTop = $padSlots[$padSlots.Count - 1] }
    $padGap = @()
    $padSpare = @()
    for ($padIdx = 0; $padIdx -lt $padCount; $padIdx++) {
      if ($padSlots -contains $padIdx) { continue }
      if ($padIdx -lt $padTop) { $padGap += $padIdx } else { $padSpare += $padIdx }
    }
    if ($padGap.Count -gt 0) {
      Warn "XInput slot(s) $($padGap -join ', ') are empty below an occupied one, so"
      Warn "Joystick[$($padGap -join '], Joystick[')] will exist and do nothing."
      Say  "Unplug and replug the pads so they fill the slots from 0 upwards if you"
      Say  "want the joystick numbers to run without a hole."
    }
    if ($padSpare.Count -gt 0 -and $padSlots.Count -gt 0) {
      Say "Joystick[$($padSpare -join '], Joystick[')] are held open for pads plugged"
      Say "in later; they read neutral until something arrives in those slots."
    }
    # Buzz them, in order, so the mapping above reaches the person holding the
    # pad and not only the person reading the screen. Two or more pads only -
    # with one there is nothing to tell apart.
    if (-not $NoIdentify) { Invoke-BenchPadIdentify -Slots $padSlots }

    # Start-Process -ArgumentList adds NO quoting, so the argument line is built
    # here as ONE string with the script path explicitly quoted. A bench directory
    # containing a space would otherwise arrive as two arguments, and powershell
    # would report a script it cannot find - naming half a path.
    #
    # -Pads is passed explicitly rather than left to the bridge's own 'auto'. Both
    # sides have to agree on the count or padd.py drops the link, and there is no
    # reason to have two separate probes of the XInput slots - taken seconds
    # apart, across a bring-up, they could genuinely disagree if somebody plugged
    # a pad in while the bus was coming up.
    $bridgeScript = Join-Path $Bench 'pad-bridge.ps1'
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $bridgeScript + '" -Pads ' + $padCount
    $bridge = $null
    try {
      $bridge = Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -PassThru -WindowStyle Minimized
    } catch {
      $bridge = $null
    }
    if ($bridge) {
      Ok "controller bridge started (pid $($bridge.Id)) - the pads stay on Windows"
      Say "its window is minimised; it re-centres every pad when it stops"
    } else {
      Warn "could not start the controller bridge - continuing without it"
      Warn "the sim will run, but joystick bindings will do nothing"
    }
  }
}

# ------------------------------------------------------------------ build ---
# On WINDOWS, with the student's own Gradle and their own cache - the same build
# they run from the editor. Gradle's up-to-date checking is the authority on
# whether a rebuild is needed; we never guess from timestamps.
if ($TunerOnly) {
  # Not a silent skip. Somebody who typed -TunerOnly out of habit after editing
  # their code should be told, in the one sentence that matters, that the edit is
  # not in this run - because in every other mode of this script it would be.
  Head "no build"
  Say "-TunerOnly runs no robot code, so there is nothing of yours to build."
  Say "Your latest edits are NOT in this run. Nothing of yours runs in it at all."
} elseif (-not $SkipBuild) {
  Head "building on Windows"
  # Without this, a missing wrapper throws CommandNotFoundException out of the try
  # below and the student gets a red .NET stack trace instead of a sentence.
  if (-not (Test-Path (Join-Path $Project 'gradlew.bat'))) {
    Fail "no gradlew.bat in $Project - this does not look like a WPILib project."
  }
  # Seeded non-zero so that if the call below throws instead of returning, the
  # check after `finally` still treats it as a failed build rather than reading
  # an unset variable as success.
  $buildRc = 1
  Push-Location $Project
  try {
    & (Join-Path $Project 'gradlew.bat') 'shadowJar' '--console=plain'
    $buildRc = $LASTEXITCODE
  } finally { Pop-Location }
  if ($buildRc -ne 0) { Fail "the Windows build failed - fix it before running on hardware" }
  Ok "built"
} else {
  Warn "-SkipBuild: launching whatever is already in build\libs, which may be stale"
}

# The shadow jar is named after the Gradle project, which is the folder name.
# More than one means a leftover from a renamed folder is sitting next to the
# real one - and picking the wrong one runs code nobody can see.
$libs = Join-Path $Project 'build\libs'
$jars = @(Get-ChildItem -LiteralPath $libs -Filter '*-all.jar' -ErrorAction SilentlyContinue)
if ($jars.Count -eq 0) {
  if ($TunerOnly) {
    Fail "no jar in build\libs to take Phoenix and WPILib from.`n          -TunerOnly runs no robot code, but it still needs a copy of the`n          libraries that matches the natives, and the jar you already build`n          is the one thing guaranteed to be it. An old jar will do.`n          Build one once:  .\gradlew.bat shadowJar"
  }
  Fail "no shadow jar in build\libs.`n          Build it with:  .\gradlew.bat shadowJar"
}
if ($jars.Count -gt 1) {
  Warn "more than one shadow jar in build\libs:"
  foreach ($j in $jars) { Say "    $($j.Name)   $($j.LastWriteTime)" }
  # Fatal in every other mode, because there it decides which CODE runs and no
  # answer can be guessed. Under -TunerOnly it decides nothing of the sort: the
  # jar is a library bundle, none of it is executed, and both candidates carry the
  # same Phoenix. Refusing here would strand the mode that is meant to still work
  # when the project is in a state - which is the day you most want it.
  if ($TunerOnly) {
    $jars = @($jars | Sort-Object LastWriteTime -Descending)
    Warn "-TunerOnly runs none of it, so taking the newest for its libraries:"
    Say  "    $($jars[0].Name)"
  } else {
    Fail "cannot tell which one is yours. Delete build\libs and rebuild."
  }
}
# ------------------------------------------------------------------ stage ---
Head "staging"
if ($Backend -eq 'vm') {
  $sentJar = Push-BenchJar -Jar $jars[0].FullName
  Ok "jar pushed ($([math]::Round($sentJar.Bytes/1MB, 2)) MB in $($sentJar.Seconds) s)"
}
if (-not (Invoke-BenchStage -Project $Project -Jar $jars[0].FullName -Bus $BusName -RunId $RunId -ForceNatives:$RefreshNatives)) {
  Fail "staging failed - see output above"
}

# ------------------------------------------------------------- smoke test ---
if ($SmokeTest) {
  Head "smoke test (no GUI, no motion)"
  $log = "/opt/bench/smoke.log"
  # Same user as the real launch below - otherwise the smoke test would leave
  # root-owned libraries behind and "verify the rig" would break the rig.
  # rm first: without it a failed redirect would leave the PREVIOUS run's log
  # in place and a stale pass could be reported as this run's result.
  #
  # How long the ROBOT stayed up is measured, never inferred from `timeout`'s exit
  # status. That status does not mean here what it looks like it means: a run that
  # plainly lasted 24 of its 25 seconds still reported 0 rather than 124, so gating
  # on 124 failed a perfectly healthy rig.
  #
  # The window is handed to run-robot.sh as BENCH_RUN_SECONDS and applied over
  # there, around java alone. Wrapping this whole script in `timeout` instead -
  # which is what a stopwatch on this side was really timing - spent the window on
  # run-robot.sh's ~250 MB of native staging as well as on the robot, so the gate
  # was weakest exactly where the machine was slowest; and a robot squeezed out of
  # the seconds that were left was then reported one gate below as "Phoenix
  # reported 'sim'", which is a lie about natives that were fine.
  #
  # 25 s is deliberately the number that was already here. Around java alone it is
  # a strict superset of every robot budget this bench has ever run on - today the
  # robot gets 25 s minus staging - so nothing that passes now can start failing
  # because the budget shrank. Nobody has yet measured how long this robot really
  # takes to reach the bus; the "robot stayed up" line below is what will show the
  # headroom, and lowering this is a separate change with a measurement behind it.
  $window = 25
  # The backstop bounds the WHOLE far-side call - staging AND the window now inside
  # it - so it is written as the window plus an allowance for staging rather than as
  # a flat number that would silently squeeze staging every time the window grew. It
  # exists to stop a wedged staging step (a full disk, a cp that never returns)
  # hanging the session. It is not the liveness window and must never become one.
  $stagingAllowance = 90
  $backstop = $window + $stagingAllowance
  # The stopwatch stays, and it is no longer the gate: it is the only reading in
  # this measurement taken OUTSIDE Linux. Both stamps come out of a log the run
  # itself was supposed to write, and if the far side never executed - the VM
  # terminating under it is the same class of failure the keepalive and
  # Test-BenchDeviceInDistro exist for - that log still holds the LAST session's
  # numbers, which would certify a pass for a run that never happened. Nothing
  # inside Linux can notice that. This can.
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $started = Invoke-BenchSmoke -Bus $BusName -Cwd $Project -RunSeconds $window -Backstop $backstop -Log $log -RunId $RunId
  $sw.Stop()
  $wall = $sw.Elapsed.TotalSeconds
  if (-not $started) {
    Fail "FAIL - the smoke run could not be started.
          Nothing ran, so nothing was measured, and any log below is the PREVIOUS
          run's. On the WSL backend check:  wsl -l -v
          On the VM backend check:  vm\start-vm.ps1 -Status"
  }

  # ONE fetch of the log, then every question answered by reading the string.
  #
  # This used to be six separate `grep` calls inside the distro, each of which had
  # to work around wsl.exe prepending notices of its own to stdout - a real bug
  # that could replace a count with a sentence and take the verdict with it. There
  # is nothing to work around now, and the same code reads a log that came back
  # over HTTP from a VM.
  $logText = Get-BenchLogText -WslLog $log
  $launched = $null
  if ($logText -match 'robot launch at (\d+(?:\.\d+)?)') {
    $launched = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
  }
  $ended = $null
  if ($logText -match 'robot ended at (\d+(?:\.\d+)?)') {
    $ended = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
  }
  # 'Could not transmit CAN Frame' is Phoenix's own verdict that the wire is dead:
  # a CAN transmitter needs at least one other node to ACK, so it appears exactly
  # when nothing else is powered on the bus. Shown, not gated on - the pass/fail
  # decision stays with the frame count, which is measured rather than inferred.
  $interesting = @($logText -split "`n" |
    Where-Object { $_ -match 'CANbus Connected|JNI ABI|hardware natives|jar:|Could not transmit CAN Frame|FAIL' })
  if ($interesting.Count) { $interesting | ForEach-Object { Say $_.TrimEnd() } }
  else { Warn "no recognisable output in the run log" }
  # -cmatch, because Linux interface names are case-sensitive and PowerShell's
  # default comparison is not: a bus called 'CANivore' must not satisfy a check
  # written for 'canivore'.
  $real = ([regex]::Matches($logText, [regex]::Escape("CANbus Connected: $BusName"))).Count
  $sim  = ([regex]::Matches($logText, 'CANbus Connected: sim')).Count
  Write-Host ""

  # Checked before the log greps: "it did not stay up" explains everything else,
  # and run-robot.sh's own [FAIL] line is already in the log above saying why. The
  # failure this catches is a robot that prints "CANbus Connected" and then dies,
  # which otherwise satisfies every pattern below and reads as a clean pass.
  #
  # A missing stamp is a FAILURE, never a shrug. No launch stamp means run-robot.sh
  # stopped before java ever started - stale natives, a half-swapped overlay, no
  # JDK. That case used to fall through to the sim gate below and be reported as
  # "Phoenix reported 'sim'", which sent the reader off to look at natives that
  # were never the problem.
  if ($null -eq $launched) {
    Fail "FAIL - the robot program never started, so there is nothing to say about
          whether it stayed up. run-robot.sh stopped before the launch; the [FAIL]
          line above says why. If there is none, staging did not finish inside its
          ${backstop}s backstop.
          Full log: wsl -d $Distro -- cat $log"
  }
  if ($null -eq $ended) {
    Fail "FAIL - the smoke run left no end stamp, so nothing here can measure how
          long the robot lived. An unverified bench must not report a pass.
          Full log: wsl -d $Distro -- cat $log"
  }
  # Uptime readings, so [double] rather than [int64], and parsed with
  # InvariantCulture: [double]::Parse on "1234.56" under a locale whose decimal
  # separator is a comma returns 123456, and a hundred-thousand-second robot run
  # would trip the sanity bound below on a machine that is working perfectly.
  $lived = $ended - $launched
  $livedShown = [math]::Round($lived, 1)
  $wallShown = [math]::Round($wall, 1)
  # Monotonic time cannot run backwards while the VM is up, so a negative figure
  # is not a short run - it means /proc/uptime restarted at zero underneath the
  # measurement, i.e. the distro rebooted mid-run. Nothing measured this run, so
  # nothing may certify it.
  if ($lived -lt 0) {
    Fail "FAIL - the robot's start and end stamps are $livedShown s apart, which cannot
          happen on a monotonic clock. The distro restarted during the run, so
          nothing here measured it. Run it again.
          Full log: wsl -d $Distro -- cat $log"
  }
  # Both stamps come out of the distro, out of files this run was supposed to have
  # written. They can be perfectly self-consistent and still describe a different
  # run - the previous session's, if the launch never executed - or a real run
  # measured across a clock that jumped, which WSL2's does over a host sleep. One
  # bound catches both: the robot cannot have lived longer than the call that
  # contained it, and the length of that call is the one number here that was
  # measured outside the distro.
  if ($lived -gt ($wall + 2)) {
    Fail "FAIL - the stamps say the robot ran $livedShown s inside a call that lasted
          $wallShown s, which cannot have happened. Either the launch never ran and
          the previous run's log was read instead, or the distro's clock moved
          underneath the measurement. Nothing here measured this run, so it must
          not be called a pass. Run it again.
          Full log: wsl -d $Distro -- cat $log"
  }
  # Three seconds of margin, and it can afford to be that tight now: both stamps are
  # taken either side of java's life on one clock, so the only error left is the one
  # second of granularity in the uptime stamps. The old six seconds was not about
  # the robot, it was slack for a Windows stopwatch timing an interval that also
  # contained the staging.
  if ($lived -lt ($window - 3)) {
    # Which failure this is depends on what killed the robot. If the whole call ran
    # into its own backstop, the robot was cut off by THAT and blaming it would
    # point the reader at a crash that never happened. Asked only here, a couple of
    # seconds of slop in the test costs nothing: it chooses between two messages on
    # a run that is failing either way, and can never fail a healthy one.
    if ($wall -ge ($backstop - 2)) {
      Fail "FAIL - the smoke run hit its ${backstop}s backstop after $wallShown s, so
          the robot was cut off partway through its ${window}s rather than given it.
          Staging did not finish inside the ${stagingAllowance}s it is allowed. That
          is a slow or wedged machine, not a broken robot: look for a full disk or a
          stalled copy, and if the machine is simply this slow, give staging a bigger
          allowance in run-bench.ps1.
          Full log: wsl -d $Distro -- cat $log"
    }
    Fail "FAIL - the robot program only stayed up $livedShown s of its ${window}s window.
          It started and then quit. Any [FAIL] line above says why; if there is
          none, the full log has the stack trace.
          Full log: wsl -d $Distro -- cat $log"
  }
  Say "robot stayed up $livedShown s of its ${window}s window"

  # Split in two, because these are two different faults with two different fixes
  # and merging them printed the wrong one for the commoner case. 'sim' means the
  # hardware overlay did not take. Neither line at all means the robot ran its whole
  # window and never got as far as opening a bus - a real stop, but not a natives
  # problem, and the message must not send anyone there.
  if ([int]$sim -gt 0) {
    Fail "FAIL - Phoenix reported 'sim'. The hardware natives did not take effect.
          Full log: wsl -d $Distro -- cat $log"
  }
  if ([int]$real -eq 0) {
    Fail "FAIL - the robot stayed up for its whole ${window}s window but never printed
          'CANbus Connected: $BusName'. It never reached the bus at all, so nothing
          here can call this real hardware.
          Look for an exception in the full log. If the log simply stops partway
          through startup, this machine needs a window longer than ${window}s -
          that value now bounds the ROBOT only, so raising it costs nothing else.
          Full log: wsl -d $Distro -- cat $log"
  }

  # Opening the interface is not the same as reaching a device. Phoenix reports
  # "CANbus Connected" for an interface with absolutely nothing on it, so a bench
  # whose 12 V supply is off passes every software check above. Read the frame
  # count bench-up.sh recorded and refuse to call that a pass.
  $frames = $null
  $devices = ''
  $reportBus = ''
  $reportRun = ''
  # Every text field is trimmed on the way out of Get-BenchBusReport, because on
  # the WSL backend these lines come back through wsl.exe and a stray CR on the
  # end of "canivore" would make the case-sensitive comparison below fail on a
  # perfectly healthy bench. A gate that stops a good rig is worse than the
  # failure it was added to catch.
  $report = Get-BenchBusReport
  if ($report.ContainsKey('frames') -and $report['frames'] -match '^\d+$') { $frames = [int]$report['frames'] }
  if ($report.ContainsKey('devices')) { $devices   = $report['devices'] }
  if ($report.ContainsKey('bus'))     { $reportBus = $report['bus'] }
  if ($report.ContainsKey('run'))     { $reportRun = $report['run'] }
  if ($null -eq $frames) {
    Fail "FAIL - could not read the bus report from bench-up.sh.
          The natives are fine, but nothing here can tell you whether a device
          answered, and an unverified bench must not report a pass."
  }
  # The report has to say for itself which bus it is about. Until it did, the PASS
  # line below asserted a bus name that came from OUR side of the boundary and was
  # never confirmed by the side that actually counted the frames.
  # -cne, not -ne: PowerShell compares case-INsensitively by default and Linux
  # interface names are case-sensitive, so "CANivore" and "canivore" are two
  # different interfaces and at most one of them has hardware on it.
  # No tolerance for a missing bus= line, and none is needed: the same root command
  # that runs bench-up.sh copies it into /opt/bench first, so the writer and this
  # reader always ship together and an absent field is a real disagreement.
  if ($reportBus -cne $BusName) {
    Fail "FAIL - the bus report is about '$reportBus', not '$BusName'.
          The bring-up and this check have gone out of step, so the frame count
          describes an interface this session is not launching on, and an
          unverified bench must not report a pass."
  }
  # And which bring-up wrote it. bench-up.sh deletes the report before writing it,
  # so today a leftover cannot be read at all - this is what keeps that true the
  # day a flag skips the bring-up the way -SkipBuild already skips the build. A
  # report from an earlier session names the same bus and is otherwise identical,
  # so nothing else here could tell the two apart.
  if ($reportRun -cne $RunId) {
    Fail "FAIL - the bus report was written by a different run of bench-up.sh.
          Its frame count says nothing about the bus this session just brought up,
          and an unverified bench must not report a pass."
  }
  if ($frames -eq 0) {
    Fail "FAIL - nothing is talking on $BusName (0 frames in 2 s).
          The software half is good: Phoenix loaded the hardware natives and
          opened the real bus, not the simulator. No device answered on the wire.
          Check, in this order:
            1. the device's status LED - dark means it has no 12 V
            2. CAN_H (yellow) and CAN_L (green) not swapped
            3. 120 ohm termination on the bus
            4. the thin ground wire between the CANable and the supply"
  }

  Ok "PASS - Phoenix connected to $BusName, not the simulator"
  Say "devices answering on the bus: $devices"
  Write-Host ""
  Say "The rig is good. Run without -SmokeTest for the GUI."
  exit 0
}

# ------------------------------------------------------------------- run ----
if ($TunerOnly) { Head "starting the Tuner X server on real hardware" }
else            { Head "launching robot on real hardware" }
# The reality check that -SmokeTest does was, until now, only done by -SmokeTest.
# A normal launch on a dead bus gave you a GUI, an Enable button, and a robot that
# silently moves nothing - with the one clue two screens back in bench-up.sh's
# output. Not fatal here (you may well want the GUI on a bench with nothing wired
# up yet), but it has to be the last thing you read before the window opens.
$launchFrames = $null
$launchBus = ''
$launchRun = ''
$launchReport = Get-BenchBusReport
if ($launchReport.ContainsKey('frames') -and $launchReport['frames'] -match '^\d+$') {
  $launchFrames = [int]$launchReport['frames']
}
if ($launchReport.ContainsKey('bus')) { $launchBus = $launchReport['bus'] }
if ($launchReport.ContainsKey('run')) { $launchRun = $launchReport['run'] }
# Three outcomes here, not two - and the third one used to be SILENT. With no
# report at all $launchFrames stays $null, and in PowerShell `$null -eq 0` is
# FALSE, so a missing report skipped this warning entirely: the GUI opened, Enable
# worked, and nothing anywhere had checked the wire. A report about another bus or
# another bring-up means exactly the same thing - we did not check. Still not
# fatal, because you may well want the GUI on a bench with nothing wired up yet,
# but "we could not check" has to read differently from "we checked and it is fine".
# -ceq, not -eq: Linux interface names are case-sensitive, PowerShell's default
# comparison is not.
$reportIsOurs = ($null -ne $launchFrames) -and ($launchBus -ceq $BusName) -and ($launchRun -ceq $RunId)
# Every line below has to know about -NoGui as well as about the wire. These are
# printed BEFORE the launch banner and are therefore the ones actually read, so
# promising a GUI and a working Enable to somebody who asked for neither would be
# the same lie the -NoGui branch further down exists to stop telling.
if (-not $reportIsOurs) {
  Write-Host ""
  Warn "COULD NOT CONFIRM ANYTHING IS TALKING ON $BusName."
  Warn "bench-up.sh's bus report is missing, or describes another bring-up."
  if ($TunerOnly) {
    Warn "The server will start, but nothing has verified the wire this session."
  } elseif ($NoGui) {
    Warn "The robot will start, but nothing has verified the wire this session."
  } elseif ($WebDS) {
    Warn "The driver station will open, but nothing has verified the wire."
  } else {
    Warn "The GUI will open, but nothing has verified the wire this session."
  }
  Write-Host ""
} elseif ($launchFrames -eq 0) {
  Write-Host ""
  Warn "NOTHING IS TALKING ON $BusName - no device answered in 2 s."
  # Kept about the wire: under -NoGui two separate things stop a motor moving,
  # and this block is the one reporting on the bus. The enable half is said once,
  # at the launch banner, rather than twice in different words.
  if ($TunerOnly) {
    Warn "The server will start and open the bus, but Tuner X will list nothing."
  } elseif ($NoGui) {
    Warn "The robot will start and open the bus, but nothing is there to answer."
  } elseif ($WebDS) {
    Warn "The page's Enable will work, but no motor will move."
  } else {
    Warn "The GUI will open and Enable will work, but no motor will move."
  }
  Warn "Check the device's 12 V and its status LED before you blame your code."
  Write-Host ""
}
# The -NoGui flag used to be turned into a string here, and the line that did it
# was spelled $nogui - which PowerShell, whose variable names are case-INSENSITIVE,
# treats as the [switch]$NoGui parameter itself. Assigning '0' to a switch is a
# terminating ArgumentTransformationMetadataException, and it aborted every normal
# launch at exactly that line while -SmokeTest sailed past, because the smoke test
# exits several steps earlier. A green smoke test therefore said nothing whatever
# about whether the GUI launch worked.
#
# The conversion now happens inside Invoke-BenchLaunch, which takes the switch as a
# switch. The trap is worth remembering the next time this file grows a check:
# $padCount and $padSlots are named as they are for the same reason.
if ($TunerOnly) {
  # The last thing on the screen before a bus goes live, so it says the two
  # things somebody standing at the bench has to know: nothing of theirs is
  # deciding anything, and the motor is one Tuner X slider from moving.
  Warn "-TunerOnly: the bus will be ARMED with no robot code watching it."
  Say  "Nothing you wrote runs in this mode. Phoenix's enable is held by the"
  Say  "bench itself, so Tuner X's Control tab can drive a device with no"
  Say  "Enable to press. Unload the mechanism before you touch the slider."
  if ($ArmMinutes -eq 0) {
    Warn "-ArmMinutes 0: it stays armed until you stop it. Nothing will time out."
  } else {
    Say  "It disarms itself after $ArmMinutes minutes, or the moment you Ctrl-C."
  }
} elseif ($NoGui) {
  # Said here, at the launch, and not only in the help text. This is the last
  # thing on the screen before the program starts, and the person reading it may
  # otherwise sit waiting for a window that is never coming. Without
  # libhalsim_gui nothing writes the HAL control word, so the robot comes up
  # disabled and stays there; Phoenix gates motor output on that state, so it
  # will not drive a motor.
  Warn "-NoGui: no Simulation GUI, so there is no Enable - it stays disabled"
  Say  "Phoenix gates motor output on the enable state, so this run reads and"
  Say  "reports but drives nothing. Ctrl-C when you are done."
} elseif ($WebDS) {
  # The last thing on the screen before the robot starts, so it says where the
  # Enable went and what still holds it. The browser is opened below rather than
  # here, once the launch is actually under way.
  Say  "OpMode + Enable are in your browser:  http://127.0.0.1:$WebDSPort/"
  Say  "Gamepads come from the browser too - press a button on one to wake it."
  Warn "The page holds the enable. Close it, hide it, or let the machine sleep"
  Say  "and the robot is disabled within 400 ms. So is Ctrl-C here."
} else {
  Say "OpMode + Enable are in the Simulation GUI window"
}
Say "Tuner X: 127.0.0.1"

# Opened before the launch blocks, not after it returns, and on a background timer
# rather than inline: run-robot.sh has ~250 MB of natives to stage before the JVM
# even starts, and a browser pointed at a port nothing is listening on yet shows a
# connection error the student then has to know to reload past. Ten seconds is
# comfortably past the staging on a warm cache and short enough that nobody sits
# looking at a blank terminal wondering whether it worked. A page that does open
# early reconnects on its own - the event stream retries - so the worst case is a
# few seconds of "connection lost", not a dead tab.
$browser = $null
if ($WebDS) {
  $browser = Start-Job -ArgumentList $WebDSPort -ScriptBlock {
    param($port)
    Start-Sleep -Seconds 10
    Start-Process "http://127.0.0.1:$port/"
  }
}

try {
  # $BusName has already passed the whitelist above (letters, digits, dot, dash,
  # underscore) on its way into bench-up.sh, and $WebDSPort and $ArmMinutes are
  # [int]s that have been range-checked, so nothing here can carry anything that
  # would need quoting wherever it lands.
  $launchMode = if ($TunerOnly) { 'tuner' } elseif ($WebDS) { 'webds' } else { 'robot' }
  Invoke-BenchLaunch -Mode $launchMode -Bus $BusName -Cwd $Project `
    -WebDSPort $WebDSPort -ArmMinutes $ArmMinutes -RunId $RunId -NoGui:$NoGui | Out-Null
} finally {
  if ($browser) { Remove-Job -Job $browser -Force -ErrorAction SilentlyContinue }
  # On the VM backend this is what Ctrl-C means. There, the JVM is behind a socket
  # and Ctrl-C reaches only the poll loop above, so the session has to be ended
  # deliberately - benchd signals the whole process group, which is exactly what a
  # Ctrl-C in a terminal would have done. A no-op on the WSL backend, where the
  # signal already reached java directly.
  #
  # Not the only defence, and not the one that matters most: the enable is a
  # 100 ms Phoenix lease, so anything that stops that JVM at all - this, a closed
  # terminal, the VM being powered off - takes the actuators down within a tenth
  # of a second with no software of ours needing to run.
  Stop-BenchSession
  Stop-BenchBackend
  # Stopping the bridge is a SAFETY step, not tidying. Closing its socket is what
  # re-centres the virtual pads: padd.py neutralises every axis and button on
  # EVERY device the moment the connection drops. Without it a pad left
  # mid-trigger would go on commanding arm.runFast() - 6 V - to a robot that is
  # still enabled. One socket carries all the pads, so one close covers all of
  # them; there is no per-pad teardown to get half right.
  #
  # A finally does not run on every Ctrl-C path, so this is not the only defence:
  # bench-up.sh kills a stale padd.py at the start of every session, and an
  # orphaned bridge then fails its next write and exits on its own.
  if ($bridge) {
    if (-not $bridge.HasExited) {
      Stop-Process -Id $bridge.Id -Force -ErrorAction SilentlyContinue
    }
    Say "controller bridge stopped; all $padCount virtual pad(s) re-centred"
  }
}
