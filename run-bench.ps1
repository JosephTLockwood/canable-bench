<#
.SYNOPSIS
  Runs a WPILib robot project against real CTRE hardware over a CANable adapter,
  on a computer you are not an administrator on.

.DESCRIPTION
  Run this every session. It starts a Linux guest under QEMU, brings up the CAN
  bus, builds your project ON WINDOWS the way you normally would, pushes the jar
  across, and launches it with a driver station in your browser so you can pick
  an OpMode, hit Enable, and drive with a controller.

  Nothing but the jar and the files that declare your build crosses into Linux.
  Your source is not copied anywhere and the code that runs is exactly the code
  you just built.

  NOTHING HERE NEEDS ELEVATION. QEMU is a plain user-mode program unpacked into
  your own profile; the guest runs in software emulation, so no hypervisor feature
  has to be turned on; and the CANable stays a COM port on Windows' own in-box
  driver, so there is no device to hand over. That is the whole point - on a
  school PC none of those things are available.

  The bench is a standalone tool. It lives outside your robot project and works on
  any of them; by default it operates on the directory you are standing in.

    cd C:\path\to\YourRobotProject
    C:\path\to\canable-bench\run-bench.ps1

  or point it explicitly, from anywhere:

    C:\path\to\canable-bench\run-bench.ps1 -Project C:\path\to\YourRobotProject

    -SmokeTest         verify the rig, no driver station, no motion
    -TunerOnly         Tuner X and nothing else - no robot code, no Enable
    -ArmMinutes <n>    how long -TunerOnly stays armed (default 30, 0 = no limit)
    -WebDSPort <n>     which port to serve the driver station on (default 5809)
    -SkipBuild         relaunch the jar you already built
    -BusName <name>    force an interface name
    -AllowBusMismatch  run despite a bus-name mismatch
    -RefreshNatives    re-extract the Linux natives
    -Accel <mode>      auto (default), tcg, or whpx

  STUDENTS DO NOT RUN THIS DIRECTLY. canable-bench.exe - the CANable Bench window
  the installer puts on the desktop - runs it hidden with these same switches and
  shows its output; its Stop button is this script's Ctrl-C. Everything the bench
  does is still here, and a terminal is still a fine way to drive it.

  THE DRIVER STATION IS A WEB PAGE, and not as a stylistic choice. The guest is
  headless: there is no display for the WPILib Simulation GUI to open on, and
  libhalsim_gui takes the JVM down with it when it cannot initialise. So Enable,
  the OpMode dropdown, the live log and the gamepads are served on
  http://127.0.0.1:5809/ instead, and the page writes the same HAL control word
  the GUI's Enable button writes. A motor is exactly as live as it ever was.

  The enable is held by the page. Close the tab, hide it, put the laptop to sleep
  or lose the connection and the robot is disabled inside 400 ms. Under that sits
  Phoenix's own 100 ms enable lease, which needs no software of ours to run.

  -TunerOnly is the other end of that thought. It brings the bus up and starts
  Phoenix's diagnostics server with NO robot program at all - nothing of yours is
  built and nothing of yours runs - and holds the actuator enable itself, so
  Tuner X's Control tab can drive a device with no Enable to press anywhere.
  (Unmanaged.feedEnable alone does NOT do it; see SETUP.md for the measurements.)
  It arms the bus for 30 minutes and then stops on its own.

  THE GUEST STAYS RUNNING between sessions, on purpose. Booting it costs about a
  minute under emulation, and everything expensive a session builds - the
  extracted natives, the staged library set - lives on its disk. Manage it with
  vm\start-vm.ps1 (-Status, -Stop, -Reset).

  Ctrl-C stops the robot. Tuner X connects to 127.0.0.1 while it runs.
#>
[CmdletBinding()]
param(
  # The robot project to build and run. Defaults to the current directory.
  [string]$Project = '',
  # 'auto' reads the bus name out of your own source. Override only if you know
  # you need to.
  [string]$BusName = 'auto',
  # Verify the rig: bring the bus up, stage, run the robot for 25 seconds with no
  # driver station of any kind, and report what answered. Nothing can enable it,
  # so nothing can move.
  [switch]$SmokeTest,
  # Tuner X with no robot program: bring the bus up, start Phoenix's diagnostics
  # server, hold the actuator enable, and stop there. Nothing of the student's is
  # built and nothing of it runs - the jar is on the classpath only because it is
  # the copy of Phoenix and WPILib known to match the natives.
  #
  # It skips the Gradle build for the same reason it skips the driver station:
  # there is no code of theirs in this mode to be out of date. That is not only a
  # saved minute - it is what makes this the mode to reach for on the day the
  # project will not compile and somebody still needs to turn a motor.
  [switch]$TunerOnly,
  # How long -TunerOnly keeps the bus armed before it exits on its own. A bench
  # that arms itself and then waits for somebody to remember it is a different
  # object from one that is being used, and the difference is not visible in the
  # room. 0 disables the limit, loudly.
  [int]$ArmMinutes = 30,
  # 5809 is inside the 5800-5810 block FRC leaves open for team use and is not one
  # of the ports this bench already occupies (5810 NetworkTables, 1250 Phoenix).
  # Worth changing only if something else on the machine already has it.
  [int]$WebDSPort = 5809,
  # The guest's control port, and how hard QEMU is allowed to try. 'auto' asks for
  # WHPX and falls back to the emulator; 'tcg' forces the emulator that always
  # works. WHPX needs a Windows feature that needs an administrator, so it is a
  # free upgrade where somebody has already enabled it and never something to
  # depend on.
  [int]$BenchdPort = 5808,
  [ValidateSet('auto', 'tcg', 'whpx')]
  [string]$Accel = 'auto',
  # Skip the Windows Gradle build and launch the jar already in build\libs.
  [switch]$SkipBuild,
  # Run even when the bus name does not appear in your source. You will almost
  # certainly reach no hardware; only useful if the name is behind a constant.
  [switch]$AllowBusMismatch,
  # Force the Linux JNI natives to be re-extracted even if nothing changed. Under
  # emulation this is the expensive one - minutes, not seconds.
  [switch]$RefreshNatives
)
$ErrorActionPreference = 'Stop'
$Bench = $PSScriptRoot

function Say  ($m) { Write-Host "   $m" }
function Ok   ($m) { Write-Host "   [ok]   $m" -ForegroundColor Green }
function Warn ($m) { Write-Host "   [warn] $m" -ForegroundColor Yellow }
function Head ($m) { Write-Host ""; Write-Host "== $m" -ForegroundColor Cyan }
function Fail ($m) {
  Write-Host "   [FAIL] $m" -ForegroundColor Red
  # Any exit through here has to end a session that may already be running, and
  # the guest is behind a socket - Ctrl-C and a `return` both reach only this
  # process. benchd signals the whole process group, exactly as a Ctrl-C in a
  # terminal would have. Guarded because Fail is defined before the client is
  # loaded. The guest and the CAN relay are deliberately NOT stopped: see
  # Initialize-Bench for why the relay outlives a session.
  if (Get-Command Stop-BenchSession -ErrorAction SilentlyContinue) { Stop-BenchSession }
  exit 1
}

. (Join-Path $Bench 'lib\Benchd.ps1')

# Said here, before the guest is started or a bus is armed, because both of these
# are a person asking for two different runs at once and neither has a sensible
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
if ($WebDSPort -lt 1 -or $WebDSPort -gt 65535) {
  Fail "-WebDSPort $WebDSPort is outside 1-65535."
}
if ($BenchdPort -lt 1 -or $BenchdPort -gt 65535) {
  Fail "-BenchdPort $BenchdPort is outside 1-65535."
}

if (-not $Project) { $Project = (Get-Location).Path }
# -LiteralPath throughout. A directory containing [ or ] is a WILDCARD to every
# PowerShell path cmdlet, so the normal -Path form would resolve to nothing and
# report a perfectly reasonable-looking "not found" for a directory that is there.
$resolved = Resolve-Path -LiteralPath $Project -ErrorAction SilentlyContinue
if (-not $resolved) { Fail "no such directory: $Project" }
$Project = $resolved.Path

# The apostrophe and network-path checks that used to be here are gone with the
# reason for them. Both existed because every path was interpolated into a
# single-quoted `bash -c` string, one of them as root. Nothing crosses into Linux
# as a path any more - the files are read here and posted over HTTP - so a project
# on a UNC share or in a directory called D'Arcy is now simply fine.

# Say so here, in a sentence, rather than three steps later as a Gradle error.
foreach ($needed in @('build.gradle', 'gradlew.bat', 'vendordeps')) {
  if (-not (Test-Path -LiteralPath (Join-Path $Project $needed))) {
    Fail "this does not look like a WPILib robot project - no $needed in:`n          $Project`n`n          cd into your robot project first, or pass -Project <path>."
  }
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

# ------------------------------------------------------------------ guest ----
Head "bench guest"
try {
  Initialize-Bench -BenchDir $Bench -Port $BenchdPort -WebDSPort $WebDSPort -Accel $Accel
} catch {
  Fail $_.Exception.Message
}
Ok "reached on 127.0.0.1:$BenchdPort - no WSL, no Hyper-V, no admin"

# One fresh token per invocation, handed to bench-up.sh and required to match when
# the bus report is read back further down. It answers "is this report from THIS
# bring-up" exactly - which is what a timestamp would have answered only fuzzily.
# Comparing a guest-written clock against a Windows one needs a freshness window,
# and any window is either too tight for a slow machine or wide enough to accept
# last session's report anyway; worse, the two clocks genuinely disagree across a
# host sleep and across an emulated CPU's idea of time. A GUID is 32 hex
# characters, so unlike anything derived from a path there is nothing in it that
# could escape the quotes it lands inside.
$RunId = [guid]::NewGuid().ToString('N')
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
    Say  "Pick one explicitly - type it in the Bus name box under Advanced options"
    Say  "in CANable Bench, or from a terminal:"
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
  Say  "Fix by naming the bus your code uses: the Bus name box under Advanced"
  Say  "options in CANable Bench, or from a terminal:"
  Say  "    $Bench\run-bench.ps1 -BusName <the name your code uses>"
  Say  "Or, if the name lives in a constant and you know it matches, tick"
  Say  "'Allow bus mismatch' (or pass -AllowBusMismatch)."
  if (-not $AllowBusMismatch) { Fail "refusing to run against a bus your code never asks for" }
  Warn "continuing anyway (-AllowBusMismatch)"
}


# ------------------------------------------------------------ bring up bus --
Head "bringing up $BusName"
if (-not (Invoke-BenchPhase -Phase up -Bus $BusName -RunId $RunId)) {
  Fail "bench bring-up failed - see output above"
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
# The declaring files first, then the jar, then the staging itself. That order is
# not arbitrary: staging refreshes CTRE's hardware natives, and it reads which
# Phoenix version to fetch out of the vendordep in the pushed tree - so the files
# have to be over there before it runs, and the jar cannot come with them because
# the Windows build only just produced it.
$pushed = Push-BenchProject -Project $Project
Ok "pushed $($pushed.Files) project files ($([math]::Round($pushed.Bytes / 1KB)) KB) in $($pushed.Seconds) s"
$sentJar = Push-BenchJar -Jar $jars[0].FullName
Ok "jar pushed ($([math]::Round($sentJar.Bytes / 1MB, 2)) MB in $($sentJar.Seconds) s)"

# Whether this run is about to pay the expensive one, said BEFORE it happens. The
# native extraction runs Gradle on an emulated CPU and is the difference between a
# session of about a minute and one of twelve; a student watching a silent
# terminal for ten minutes with no idea whether it is working is the failure this
# line exists to prevent.
try {
  $before = Get-BenchStatus
  if ($RefreshNatives) {
    Warn "-RefreshNatives: the Linux natives will be re-extracted with Gradle."
    Say  "On an emulated CPU that is several minutes. Later runs skip it."
  } elseif ($before.projectFingerprint -and
            $before.projectFingerprint -eq $before.nativesFingerprint) {
    Say "the guest's Linux natives already match this project - no extraction needed"
  } else {
    Warn "this project's Linux natives are not in the guest yet, so this run will"
    Say  "extract them with Gradle. That is several minutes on an emulated CPU,"
    Say  "and it happens once per project - later runs skip it."
  }
} catch {
  # A status read that fails is not a reason to refuse a session; it only costs
  # this warning.
  Say "could not read the guest's native fingerprint - carrying on"
}

if (-not (Invoke-BenchPhase -Phase stage -Bus $BusName -RunId $RunId -ForceNatives:$RefreshNatives)) {
  Fail "staging failed - see output above"
}
# ------------------------------------------------------------- smoke test ---
if ($SmokeTest) {
  Head "smoke test (no driver station, no motion)"
  # The session log benchd already keeps; there is no second file to name.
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
  $started = Invoke-BenchSmoke -Bus $BusName -RunId $RunId -RunSeconds $window -Backstop $backstop
  $sw.Stop()
  $wall = $sw.Elapsed.TotalSeconds
  if (-not $started) {
    Fail "FAIL - the smoke run could not be started.
          Nothing ran, so nothing was measured, and any log below is the PREVIOUS
          run's. Check the guest is really there:  vm\start-vm.ps1 -Status"
  }

  # ONE fetch of the log, then every question answered by reading the string.
  #
  # This used to be six separate `grep` calls run inside Linux, each of which had
  # to work around the shell wrapper prepending notices of its own to stdout - a
  # real bug that could replace a frame count with a sentence and take the verdict
  # with it. The log comes back over HTTP now, whole, and every reading below is
  # a regex against a string this process already holds.
  $logText = Get-BenchLogText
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
          The whole log is above, and http://127.0.0.1:$BenchdPort/log?from=0 still has it."
  }
  if ($null -eq $ended) {
    Fail "FAIL - the smoke run left no end stamp, so nothing here can measure how
          long the robot lived. An unverified bench must not report a pass.
          The whole log is above, and http://127.0.0.1:$BenchdPort/log?from=0 still has it."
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
  # measurement, i.e. the guest rebooted mid-run. Nothing measured this run, so
  # nothing may certify it.
  if ($lived -lt 0) {
    Fail "FAIL - the robot's start and end stamps are $livedShown s apart, which cannot
          happen on a monotonic clock. The guest restarted during the run, so
          nothing here measured it. Run it again.
          The whole log is above, and http://127.0.0.1:$BenchdPort/log?from=0 still has it."
  }
  # Both stamps come out of the guest, out of a log this run was supposed to have
  # written. They can be perfectly self-consistent and still describe a different
  # run - the previous session's, if the launch never executed - or a real run
  # measured across a clock that jumped, which a guest's does when the host sleeps
  # underneath it. One bound catches both: the robot cannot have lived longer than
  # the call that contained it, and the length of that call is the one number here
  # that was measured outside the guest.
  if ($lived -gt ($wall + 2)) {
    Fail "FAIL - the stamps say the robot ran $livedShown s inside a call that lasted
          $wallShown s, which cannot have happened. Either the launch never ran and
          the previous run's log was read instead, or the guest's clock moved
          underneath the measurement. Nothing here measured this run, so it must
          not be called a pass. Run it again.
          The whole log is above, and http://127.0.0.1:$BenchdPort/log?from=0 still has it."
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
          The whole log is above, and http://127.0.0.1:$BenchdPort/log?from=0 still has it."
    }
    Fail "FAIL - the robot program only stayed up $livedShown s of its ${window}s window.
          It started and then quit. Any [FAIL] line above says why; if there is
          none, the full log has the stack trace.
          The whole log is above, and http://127.0.0.1:$BenchdPort/log?from=0 still has it."
  }
  Say "robot stayed up $livedShown s of its ${window}s window"

  # Split in two, because these are two different faults with two different fixes
  # and merging them printed the wrong one for the commoner case. 'sim' means the
  # hardware overlay did not take. Neither line at all means the robot ran its whole
  # window and never got as far as opening a bus - a real stop, but not a natives
  # problem, and the message must not send anyone there.
  if ([int]$sim -gt 0) {
    Fail "FAIL - Phoenix reported 'sim'. The hardware natives did not take effect.
          The whole log is above, and http://127.0.0.1:$BenchdPort/log?from=0 still has it."
  }
  if ([int]$real -eq 0) {
    Fail "FAIL - the robot stayed up for its whole ${window}s window but never printed
          'CANbus Connected: $BusName'. It never reached the bus at all, so nothing
          here can call this real hardware.
          Look for an exception in the full log. If the log simply stops partway
          through startup, this machine needs a window longer than ${window}s -
          that value now bounds the ROBOT only, so raising it costs nothing else.
          The whole log is above, and http://127.0.0.1:$BenchdPort/log?from=0 still has it."
  }

  # Opening the interface is not the same as reaching a device. Phoenix reports
  # "CANbus Connected" for an interface with absolutely nothing on it, so a bench
  # whose 12 V supply is off passes every software check above. Read the frame
  # count bench-up.sh recorded and refuse to call that a pass.
  $frames = $null
  $devices = ''
  $reportBus = ''
  $reportRun = ''
  # Every text field is trimmed on the way out of Get-BenchBusReport. It matters
  # because the comparison below is case- and byte-sensitive on purpose - Linux
  # interface names are - so a stray space or carriage return on the end of
  # "canivore" would fail this gate on a perfectly healthy bench. A gate that
  # stops a good rig is worse than the failure it was added to catch.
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
  Say "The rig is good. Press Run robot code (or run without -SmokeTest) for the driver station."
  exit 0
}


# ------------------------------------------------------------------- run ----
if ($TunerOnly) { Head "starting the Tuner X server on real hardware" }
else            { Head "launching robot on real hardware" }
# The reality check that -SmokeTest does, done here too. A normal launch on a dead
# bus gives you a driver station, an Enable button, and a robot that silently moves
# nothing - with the one clue two screens back in bench-up.sh's output. Not fatal
# here (you may well want the page up on a bench with nothing wired yet), but it
# has to be the last thing you read before the browser opens.
$launchReport = Get-BenchBusReport
$launchFrames = $null
$launchBus = ''
$launchRun = ''
if ($launchReport.ContainsKey('frames') -and $launchReport['frames'] -match '^\d+$') {
  $launchFrames = [int]$launchReport['frames']
}
if ($launchReport.ContainsKey('bus')) { $launchBus = $launchReport['bus'] }
if ($launchReport.ContainsKey('run')) { $launchRun = $launchReport['run'] }

# Three outcomes here, not two - and the third one used to be SILENT. With no
# report at all $launchFrames stays $null, and in PowerShell `$null -eq 0` is
# FALSE, so a missing report skipped this warning entirely: the page opened, Enable
# worked, and nothing anywhere had checked the wire. A report about another bus or
# another bring-up means exactly the same thing - we did not check. Still not
# fatal, because you may well want the page up on a bench with nothing wired yet,
# but "we could not check" has to read differently from "we checked and it is fine".
# -ceq, not -eq: Linux interface names are case-sensitive, PowerShell's default
# comparison is not.
$reportIsOurs = ($null -ne $launchFrames) -and ($launchBus -ceq $BusName) -and ($launchRun -ceq $RunId)
if (-not $reportIsOurs) {
  Write-Host ""
  Warn "COULD NOT CONFIRM ANYTHING IS TALKING ON $BusName."
  Warn "bench-up.sh's bus report is missing, or describes another bring-up."
  if ($TunerOnly) {
    Warn "The server will start, but nothing has verified the wire this session."
  } else {
    Warn "The driver station will open, but nothing has verified the wire."
  }
  Write-Host ""
} elseif ($launchFrames -eq 0) {
  Write-Host ""
  Warn "NOTHING IS TALKING ON $BusName - no device answered in 2 s."
  if ($TunerOnly) {
    Warn "The server will start and open the bus, but Tuner X will list nothing."
  } else {
    Warn "The page's Enable will work, but no motor will move."
  }
  Warn "Check the device's 12 V and its status LED before you blame your code."
  Write-Host ""
}

if ($TunerOnly) {
  # The last thing on the screen before a bus goes live, so it says the two things
  # somebody standing at the bench has to know: nothing of theirs is deciding
  # anything, and the motor is one Tuner X slider from moving.
  Warn "-TunerOnly: the bus will be ARMED with no robot code watching it."
  Say  "Nothing you wrote runs in this mode. Phoenix's enable is held by the"
  Say  "bench itself, so Tuner X's Control tab can drive a device with no"
  Say  "Enable to press. Unload the mechanism before you touch the slider."
  if ($ArmMinutes -eq 0) {
    Warn "-ArmMinutes 0: it stays armed until you stop it. Nothing will time out."
  } else {
    Say  "It disarms itself after $ArmMinutes minutes, or the moment you press Stop (Ctrl-C here)."
  }
} else {
  Say  "OpMode + Enable are in your browser:  http://127.0.0.1:$WebDSPort/"
  Say  "Gamepads come from the browser too - press a button on one to wake it."
  Warn "The page holds the enable. Close it, hide it, or let the machine sleep"
  Say  "and the robot is disabled within 400 ms. So does Stop (Ctrl-C here)."
}
Say "Tuner X: 127.0.0.1"

# Opened before the launch blocks, not after it returns, and on a background timer
# rather than inline: there is ~250 MB of natives to stage before the JVM even
# starts, and a browser pointed at a port nothing is listening on yet shows a
# connection error the student then has to know to reload past. Fifteen seconds is
# comfortably past the staging on an emulated CPU and short enough that nobody
# sits looking at a blank terminal wondering whether it worked. A page that does
# open early reconnects on its own - the event stream retries - so the worst case
# is a few seconds of "connection lost", not a dead tab.
$browser = $null
if (-not $TunerOnly) {
  $browser = Start-Job -ArgumentList $WebDSPort -ScriptBlock {
    param($port)
    Start-Sleep -Seconds 15
    Start-Process "http://127.0.0.1:$port/"
  }
}

try {
  # $BusName has already passed the whitelist above (letters, digits, dot, dash,
  # underscore) on its way into bench-up.sh, and $WebDSPort and $ArmMinutes are
  # [int]s that have been range-checked, so nothing here can carry anything that
  # would need quoting wherever it lands.
  $launchMode = if ($TunerOnly) { 'tuner' } else { 'webds' }
  Invoke-BenchLaunch -Mode $launchMode -Bus $BusName -RunId $RunId `
    -WebDSPort $WebDSPort -ArmMinutes $ArmMinutes | Out-Null
} finally {
  if ($browser) { Remove-Job -Job $browser -Force -ErrorAction SilentlyContinue }
  # This is what Ctrl-C means here. The JVM is behind a socket, so the signal
  # reaches only the poll loop above and the session has to be ended deliberately;
  # benchd signals the whole process group, exactly as a Ctrl-C in a terminal
  # would have.
  #
  # Not the only defence, and not the one that matters most: the enable is a
  # 100 ms Phoenix lease, so anything that stops that JVM at all - this, a closed
  # terminal, the guest being powered off - takes the actuators down within a
  # tenth of a second with no software of ours needing to run.
  #
  # The guest and the CAN relay are deliberately left running. Booting the guest
  # again would cost a minute and lose a warm cache, and restarting the relay
  # cannot work while the guest lives - QEMU's socket chardev never releases a
  # dead connection. `vm\start-vm.ps1 -Stop` ends both, together, when you are
  # actually finished.
  Stop-BenchSession
}
