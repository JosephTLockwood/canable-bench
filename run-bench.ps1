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

    -Controller        also hand the gamepad to the sim
    -SmokeTest         verify the rig, no GUI, no motion
    -NoGui             console only
    -SkipBuild         relaunch the jar you already built
    -BusName <name>    force an interface name
    -AllowBusMismatch  run despite a bus-name mismatch
    -RefreshNatives    re-extract the Linux natives

  Ctrl-C stops the robot. Tuner X connects to 127.0.0.1 while it runs.
  Run setup.ps1 once first.
#>
[CmdletBinding()]
param(
  # The robot project to build and run. Defaults to the current directory.
  [string]$Project  = '',
  [string]$Distro   = 'Ubuntu-24.04',
  # 'auto' reads the bus name out of your own source. Override only if you know
  # you need to.
  [string]$BusName  = 'auto',
  [switch]$Controller,
  [switch]$SmokeTest,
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
function Fail ($m) { Write-Host "   [FAIL] $m" -ForegroundColor Red; exit 1 }
function Head ($m) { Write-Host ""; Write-Host "== $m" -ForegroundColor Cyan }
function ToWslPath([string]$p) {
  # Works on any drive letter, not just C:.
  $drive = $p.Substring(0, 1).ToLower()
  return '/mnt/' + $drive + ($p.Substring(2) -replace '\\', '/')
}

. (Join-Path $Bench 'lib\Usb.ps1')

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
  if (-not (Test-Path $src)) { return $empty }
  $hits = @()
  foreach ($f in Get-ChildItem -Path $src -Recurse -Filter *.java -ErrorAction SilentlyContinue) {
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
  $groups = @($hits | Group-Object | Sort-Object Count -Descending)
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

# ------------------------------------------------------------ keep alive ----
Head "starting $Distro"
# usbipd refuses to attach to a stopped distro, so something must hold it open.
# Reuse an existing keepalive rather than stacking one per invocation.
if (-not (Assert-BenchKeepalive $Distro)) {
  Warn "could not start the WSL keepalive - if 'usbipd attach' fails below, that is why"
}
# -contains 'yes', not just "is the output non-empty". When the distro does not
# exist, wsl.exe prints its own error text and that text is perfectly truthy - so
# the loose form reported "[ok] running" for a distro that was never there, and
# the first real symptom arrived several steps later.
if (@(wsl.exe -d $Distro -u root -- bash -c "test -d /opt/bench && echo yes") -notcontains 'yes') {
  Fail "no /opt/bench in '$Distro' - the distro is missing, or setup never ran.`n          Check:  wsl -l -v`n          Then:   $Bench\setup.ps1"
}
Ok "running"

# ------------------------------------------------------------ CAN adapter ---
Head "CAN adapter"
$can = Get-BenchCanAdapter
if (-not $can) { Fail "no CANable found. Is it plugged in? (usbipd state)" }

function Test-AdapterInDistro([string]$VidPid) {
  <#
    Is the adapter actually on the distro's USB bus?

    usbipd's "Attached" is derived from a stored ClientIPAddress, and that outlives
    the client: unregister the distro, or let the VM shut down, and usbipd still
    reports Attached for a machine that no longer exists. Trusting it meant
    skipping the attach and only finding out two steps later, from bench-up.sh,
    that the adapter was nowhere.

    Reads sysfs rather than looking for /dev/ttyACM* or a gs_usb netdev, because
    both of those need modules that bench-up.sh has not loaded yet at this point.
    The USB device itself is visible as soon as usbip attaches it, driver or not.

    One grep, and deliberately no shell variables or $( ) anywhere: a loop reading
    $d/idVendor arrives at bash with the inner substitutions emptied when it is
    passed through `wsl.exe -- bash -c`, and fails as "cat: /idVendor: No such
    file". The uevent file carries the same information on one line.
  #>
  $parts = $VidPid -split ':'
  if ($parts.Count -ne 2) { return $false }
  # uevent writes PRODUCT=<vid>/<pid>/<bcd> with LEADING ZEROS STRIPPED, so a pad
  # at 045e:028e appears there as 45e/28e. Strip them or nothing ever matches.
  $v = $parts[0] -replace '^0+', ''
  $p = $parts[1] -replace '^0+', ''
  $probe = "grep -qsF -- 'PRODUCT=$v/$p/' /sys/bus/usb/devices/*/uevent && echo yes"
  return (@(wsl.exe -d $Distro -u root -- bash -c $probe) -contains 'yes')
}

if ($can.State -eq 'Attached' -and (Test-AdapterInDistro $can.VidPid)) {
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
  # No `2>&1` on a native exe. Under $ErrorActionPreference='Stop', PowerShell 5.1
  # wraps each stderr line in a NativeCommandError and promotes it to a TERMINATING
  # error - so merging usbipd's stderr would abort this script with a .NET stack
  # trace the moment usbipd said anything at all on stderr.
  usbipd attach --wsl $Distro --busid $can.BusId |
    ForEach-Object { if ($_ -notmatch 'info:') { Say $_ } }
  Start-Sleep -Seconds 3
  $can = Get-BenchCanAdapter
  if (-not $can -or $can.State -ne 'Attached') { Fail "attach failed. Try unplugging and replugging the adapter." }
  Ok "attached ($($can.VidPid))"
}

# ------------------------------------------------------------- controller ---
if ($Controller) {
  Head "controller"
  # -Distro, or the handoff probes whichever distro happens to be the default.
  #
  # $LASTEXITCODE is NOT a reliable result for `& somescript.ps1`: it is only set
  # when the script exits via `exit N`, and otherwise still holds whatever the last
  # NATIVE command set - anywhere, including inside that script. controller.ps1
  # falls off the end on success, so a successful handoff was being reported as a
  # failure whenever the last usbipd call inside it had a non-zero code. Clear it
  # first and treat "unchanged" as success.
  $global:LASTEXITCODE = 0
  & (Join-Path $Bench 'controller.ps1') wsl -Distro $Distro
  if ($LASTEXITCODE -ne 0) {
    Warn "controller was not attached - continuing without it"
    Warn "the sim will run, but joystick bindings will do nothing"
  }
}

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
# Two independent paths now that the bench is its own project: where the harness
# lives, and where the student's robot code lives. Nothing may conflate them.
$benchRootWsl = ToWslPath $Bench
$benchWsl     = ToWslPath (Join-Path $Bench 'wsl')
$repoWsl      = ToWslPath $Project
# sync-build.sh was retired when the harness stopped copying source into WSL.
# Delete any copy left over from an older checkout: it still runs, and it would
# quietly resurrect the hidden source tree this design exists to remove.
$force = '0'; if ($RefreshNatives) { $force = '1' }
wsl.exe -d $Distro -u root -- bash -c "rm -f /opt/bench/sync-build.sh && cp '$benchWsl'/*.sh /opt/bench/ && sed -i 's/\r`$//' /opt/bench/*.sh && chmod +x /opt/bench/*.sh && /opt/bench/bench-up.sh '$BusName' && BENCH_FORCE_NATIVES=$force PROJECT_WIN='$repoWsl' BENCH_WIN='$benchRootWsl' /opt/bench/setup.sh --natives-only"
if ($LASTEXITCODE -ne 0) { Fail "bench bring-up failed - see output above" }

# ------------------------------------------------------------------ build ---
# On WINDOWS, with the student's own Gradle and their own cache - the same build
# they run from the editor. Gradle's up-to-date checking is the authority on
# whether a rebuild is needed; we never guess from timestamps.
if (-not $SkipBuild) {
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
$jars = @(Get-ChildItem -Path $libs -Filter '*-all.jar' -ErrorAction SilentlyContinue)
if ($jars.Count -eq 0) {
  Fail "no shadow jar in build\libs.`n          Build it with:  .\gradlew.bat shadowJar"
}
if ($jars.Count -gt 1) {
  Warn "more than one shadow jar in build\libs:"
  foreach ($j in $jars) { Say "    $($j.Name)   $($j.LastWriteTime)" }
  Fail "cannot tell which one is yours. Delete build\libs and rebuild."
}
$jarWsl = ToWslPath $jars[0].FullName

# ------------------------------------------------------------------ stage ---
Head "staging"
wsl.exe -d $Distro -- bash -c "BENCH_FORCE_NATIVES=$force /opt/bench/stage.sh '$repoWsl' '$jarWsl'"
if ($LASTEXITCODE -ne 0) { Fail "staging failed - see output above" }

# ------------------------------------------------------------- smoke test ---
if ($SmokeTest) {
  Head "smoke test (no GUI, no motion)"
  $log = "/opt/bench/smoke.log"
  # Same user as the real launch below - otherwise the smoke test would leave
  # root-owned libraries behind and "verify the rig" would break the rig.
  # rm first: without it a failed redirect would leave the PREVIOUS run's log
  # in place and a stale pass could be reported as this run's result.
  # How long the program stayed up is measured HERE, on the stopwatch, rather than
  # inferred from `timeout`'s exit status. That status turned out not to mean what
  # it looks like it means: a run that plainly lasted 24 of its 25 seconds still
  # reported 0 rather than 124, so gating on 124 failed a perfectly healthy rig.
  # Wall-clock duration answers the only question being asked - did it stay up? -
  # and needs no $? plumbing through two layers of quoting to get back here.
  $window = 25
  $runCmd = ('rm -f {0}; NOGUI=1 BENCH_CWD=''{1}'' timeout {2} /opt/bench/run-robot.sh > {0} 2>&1; true' -f $log, $repoWsl, $window)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  wsl.exe -d $Distro -- bash -c $runCmd
  $sw.Stop()
  $lived = [math]::Round($sw.Elapsed.TotalSeconds, 1)
  # 'Could not transmit CAN Frame' is Phoenix's own verdict that the wire is dead:
  # a CAN transmitter needs at least one other node to ACK, so it appears exactly
  # when nothing else is powered on the bus. Shown, not gated on - the pass/fail
  # decision stays with the frame count, which is measured rather than inferred.
  $out = wsl.exe -d $Distro -- bash -c "grep -E 'CANbus Connected|JNI ABI|hardware natives|jar:|Could not transmit CAN Frame|FAIL' $log 2>/dev/null"
  if ($out) { $out | ForEach-Object { Say $_ } } else { Warn "no recognisable output in $log" }
  # wsl.exe can prepend its own notices to stdout, so grep -c's count may not be
  # the only line. Select the numeric line rather than flattening the array -
  # a raw cast exception here would replace the one message that tells the user
  # whether they are on real hardware or the simulator.
  $real = @(wsl.exe -d $Distro -- bash -c "grep -c 'CANbus Connected: $BusName' $log 2>/dev/null") |
          Where-Object { $_ -match '^\s*\d+\s*$' } | Select-Object -Last 1
  $sim  = @(wsl.exe -d $Distro -- bash -c "grep -c 'CANbus Connected: sim' $log 2>/dev/null") |
          Where-Object { $_ -match '^\s*\d+\s*$' } | Select-Object -Last 1
  if (-not $real) { $real = '0' }   # [int]$null is 0, but be explicit
  if (-not $sim)  { $sim  = '0' }
  Write-Host ""

  # Checked before the log greps: "it did not stay up" explains everything else,
  # and run-robot.sh's own [FAIL] line is already in the log above saying why. The
  # failure this catches is a robot that prints "CANbus Connected" and then dies,
  # which otherwise satisfies every pattern below and reads as a clean pass.
  # The margin is generous on purpose - the real failure mode is dying in the first
  # second or two, not finishing a whisker early.
  if ($lived -lt ($window - 6)) {
    Fail "FAIL - the robot program only stayed up $lived s of its ${window}s window.
          It started and then quit. Any [FAIL] line above says why; if there is
          none, the full log has the stack trace.
          Full log: wsl -d $Distro -- cat $log"
  }
  if ([int]$real -eq 0 -or [int]$sim -gt 0) {
    Fail "FAIL - Phoenix reported 'sim' or never connected. Hardware natives did not take effect.
          Full log: wsl -d $Distro -- cat $log"
  }

  # Opening the interface is not the same as reaching a device. Phoenix reports
  # "CANbus Connected" for an interface with absolutely nothing on it, so a bench
  # whose 12 V supply is off passes every software check above. Read the frame
  # count bench-up.sh recorded and refuse to call that a pass.
  $frames = $null
  $devices = ''
  foreach ($line in @(wsl.exe -d $Distro -- bash -c "cat /opt/bench/bus-report 2>/dev/null")) {
    if ($line -match '^frames=(\d+)')  { $frames  = [int]$Matches[1] }
    if ($line -match '^devices=(.*)$') { $devices = $Matches[1].Trim() }
  }
  if ($null -eq $frames) {
    Fail "FAIL - could not read the bus report from bench-up.sh.
          The natives are fine, but nothing here can tell you whether a device
          answered, and an unverified bench must not report a pass."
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
Head "launching robot on real hardware"
# The reality check that -SmokeTest does was, until now, only done by -SmokeTest.
# A normal launch on a dead bus gave you a GUI, an Enable button, and a robot that
# silently moves nothing - with the one clue two screens back in bench-up.sh's
# output. Not fatal here (you may well want the GUI on a bench with nothing wired
# up yet), but it has to be the last thing you read before the window opens.
$launchFrames = $null
foreach ($line in @(wsl.exe -d $Distro -- bash -c "cat /opt/bench/bus-report 2>/dev/null")) {
  if ($line -match '^frames=(\d+)') { $launchFrames = [int]$Matches[1] }
}
if ($launchFrames -eq 0) {
  Write-Host ""
  Warn "NOTHING IS TALKING ON $BusName - no device answered in 2 s."
  Warn "The GUI will open and Enable will work, but no motor will move."
  Warn "Check the device's 12 V and its status LED before you blame your code."
  Write-Host ""
}
$nogui = '0'; if ($NoGui) { $nogui = '1' }
Say "OpMode + Enable are in the Simulation GUI window"
Say "Tuner X: 127.0.0.1"
wsl.exe -d $Distro -- bash -c "NOGUI=$nogui BENCH_CWD='$repoWsl' /opt/bench/run-robot.sh"
