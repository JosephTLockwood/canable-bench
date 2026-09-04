#!/bin/bash
# Launches the robot jar built on Windows against REAL hardware.
#
# GradleRIO extracts Phoenix's *_Sim* natives for desktop simulation, which route
# every device to a simulator regardless of the CAN bus string. CTRE also ships
# real linuxx86-64 hardware builds of the same libraries; they are ABI-identical,
# so we overlay them under the _Sim filenames and launch the jar directly rather
# than through `gradlew simulateJava` (which would re-extract the sim ones).
#
# Every step that could leave a HALF-SWAPPED library set is fatal here. A silent
# partial overlay would put a motor on an undefined transport, so there is no
# "best effort" path: it either stages completely or it refuses to launch.
set -u

BENCH=/opt/bench
JNI="${JNI:-$BENCH/jni}"        # pristine linux natives from stage.sh. Read-only to us.
DEPS="${DEPS:-$BENCH/deps}"     # source-less gradle project (we only read vendordeps/)
LIB="${LIB:-$BENCH/hwlib}"      # what we build and hand to java.library.path
HWSRC="${HWSRC:-$BENCH/hwnative}"
JAR="${JAR:-$BENCH/run/robot.jar}"
NOGUI="${NOGUI:-0}"
# TUNER=1 launches TunerServer.java instead of the robot jar: a Phoenix
# diagnostics server and an enable signal, and no robot code at all. Everything
# above the launch - the version drift gate, the SocketCAN identity test, the ABI
# parity check, the session lock, the overlay and its verification - is the same
# work in both modes, and deliberately so. A mode that arms a bus with nothing
# watching it is the LAST place to start trusting an unverified library set.
TUNER="${TUNER:-0}"
# WEBDS=1 launches BenchDS.java, which runs the student's jar exactly as the
# normal mode does but puts Enable, the OpMode picker and the gamepads on a web
# page instead of in the Simulation GUI. It is the mode for a machine where the
# GUI cannot open - a headless VM, which is the whole point of the school-computer
# edition - and it is what makes -NoGui's "no Enable, ever" stop being the only
# alternative to a window.
WEBDS="${WEBDS:-0}"
# Which bus the server opens, and how long it stays armed. Both come from
# run-bench.ps1, which has already resolved the name out of the project's source.
TUNER_BUS="${BENCH_BUS:-}"
TUNER_MINUTES="${BENCH_TUNER_MINUTES:-30}"
# The port the web driver station listens on, and the file it tails to fill the
# log pane. 5809 is inside the 5800-5810 block FRC leaves open for team use and is
# not one of the ones already spoken for here (5810 NetworkTables, 1250 Phoenix).
WEBDS_PORT="${BENCH_WEBDS_PORT:-5809}"
WEBDS_LOG="${BENCH_WEBDS_LOG:-$BENCH/webds.log}"
# Which address the driver station listens on. Loopback here, because under WSL
# that is enough - Windows reaches it through WSL2's localhost relay - and it is
# the address nothing on the network can dial. The QEMU backend overrides it to
# 0.0.0.0, because slirp's port forward addresses the guest's own IP and cannot
# reach the guest's loopback at all; that guest network exists only inside the
# QEMU process, so the wildcard there is reachable from less than this is.
WEBDS_BIND="${BENCH_WEBDS_BIND:-127.0.0.1}"
# The robot runs with its working directory set to the student's own repo on the
# Windows side, so simgui layout, networktables.json and src/main/deploy resolve
# exactly as they do for a normal desktop simulation. Falls back to the bench.
RUNDIR="${BENCH_CWD:-$BENCH/run}"

ok()   { echo "   [ok]   $*"; }
info() { echo "   $*"; }
warn() { echo "   [warn] $*"; }
die()  { echo "" >&2; echo "   [FAIL] $*" >&2; exit 1; }

JH="$(cat $BENCH/JAVA_HOME 2>/dev/null)"
[ -x "${JH:-}/bin/java" ] || JH=/opt/jdk25
[ -x "$JH/bin/java" ] || JH="$(dirname "$(dirname "$(readlink -f "$(command -v java 2>/dev/null)" 2>/dev/null)" 2>/dev/null)" 2>/dev/null)"
[ -x "${JH:-}/bin/java" ] || die "no JDK found - run setup.ps1"
# The tuner server is a single-file SOURCE program - the JDK compiles it in
# memory at launch - so this mode needs a compiler where the robot mode needs
# only a runtime. Checked here rather than discovered at the exec, because
# `java Foo.java` on a JRE fails with a message about the file rather than about
# the missing compiler.
if [ "$TUNER" = "1" ] && [ ! -x "$JH/bin/javac" ]; then
  die "no javac in $JH - the Tuner X server is compiled at launch and this
          looks like a JRE rather than a JDK. Re-run setup.ps1."
fi
if [ "$WEBDS" = "1" ] && [ ! -x "$JH/bin/javac" ]; then
  die "no javac in $JH - the web driver station is compiled at launch and this
          looks like a JRE rather than a JDK. Re-run setup.ps1."
fi
if [ "$TUNER" = "1" ] && [ "$WEBDS" = "1" ]; then
  # Two different programs, one exec. TUNER runs no robot code at all and WEBDS
  # exists to run it, so there is no reading of "both" that means anything, and
  # silently preferring one would arm a bus in a mode nobody asked for.
  die "TUNER=1 and WEBDS=1 together - those are two different programs.
          -TunerOnly runs no robot code; -WebDS runs yours. Pick one."
fi
if [ "$TUNER" = "1" ] && [ -z "$TUNER_BUS" ]; then
  die "TUNER=1 with no BENCH_BUS - nothing said which bus to open.
          Launch this through run-bench.ps1 -TunerOnly, which resolves the name
          out of your own source."
fi
if [ "$WEBDS" = "1" ]; then
  # The web driver station does not open the bus - the robot program does - but it
  # reports the interface's own frame counters, straight out of
  # /sys/class/net/<bus>/statistics, and those are the only numbers on that page
  # which come from the wire rather than from something the bench believes. A
  # status pane that cannot fetch them would show a healthy-looking dash.
  [ -n "$TUNER_BUS" ] || die "WEBDS=1 with no BENCH_BUS - nothing said which interface
          the status pane should be counting frames on.
          Launch this through run-bench.ps1 -WebDS, which resolves the name out
          of your own source."
  case "$WEBDS_PORT" in
    ''|*[!0-9]*)
      die "BENCH_WEBDS_PORT='$WEBDS_PORT' is not a whole number.
          Refusing to guess which port to put the Enable button on." ;;
  esac
  [ "$WEBDS_PORT" -ge 1 ] && [ "$WEBDS_PORT" -le 65535 ] \
    || die "BENCH_WEBDS_PORT=$WEBDS_PORT is outside 1-65535."
fi
if [ "$TUNER" = "1" ]; then
  case "$TUNER_MINUTES" in
    ''|*[!0-9]*)
      die "BENCH_TUNER_MINUTES='$TUNER_MINUTES' is not a whole number of minutes.
          Refusing to arm a bus for a length of time nothing can state." ;;
  esac
fi

# --- Phoenix version drift -------------------------------------------------
# If the vendordep was upgraded, the cached hardware natives are stale: they
# would either fail to load or, worse, mismatch silently. Refresh rather than
# guess. stage.sh keeps $DEPS/vendordeps mirrored from the student's repo.
#
# python3 reads the version out of the vendordep below, and its absence is fatal
# for the same reason nm's is: without it this gate cannot run, and a gate that
# cannot run is a gate that failed. Guarding it here also keeps "the tool is
# absent" separate from "the file will not parse" - the parse is silenced with
# 2>/dev/null, so both leave the version empty and look identical, and only one
# of them is fixed by touching the vendordep. python3 is in setup.sh's package
# list; if it is not here, the machine is not set up.
command -v python3 >/dev/null 2>&1 \
  || die "python3 is missing, so the Phoenix version drift check cannot run.
          Refusing to launch on natives nothing has verified.
          Install it:  wsl -d Ubuntu-24.04 -u root -- apt-get install -y python3"

# There must be exactly ONE Phoenix6 vendordep. This used to be `ls ... | head -1`,
# which quietly took the alphabetically first of however many were present, and
# alphabetical order is not version order: '-' sorts before '.', so
# Phoenix6-26.50.0-alpha-1.json beats Phoenix6-26.50.0.json, and Phoenix6-25.4.0.json
# beats both. `ls` collation is locale-dependent besides, so there is not even a
# stable rule to reason about. Two files means something added one without removing
# the other - a hand-copied vendordep, a merge that kept both sides, an offline
# install sitting next to an online one - and that is precisely when this gate
# matters: it would compare the cached natives against the version the code is NOT
# built against and wave a genuinely stale set through. So it does here what
# run-bench.ps1 does when it finds two shadow jars: shows what it found, and
# refuses to guess.
VDJ=""
VDN=0
VDLIST=""
WANT=""
for f in "$DEPS"/vendordeps/Phoenix6-*.json; do
  # nullglob is not set here, and turning it on would change how every other glob
  # in this file behaves, so a pattern that matches nothing arrives as the literal
  # pattern text. The -r test drops that, and counts only files we can really read.
  [ -r "$f" ] || continue
  VDN=$((VDN + 1))
  VDJ="$f"
  WANT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$f" 2>/dev/null)"
  VDLIST="$VDLIST
            $(basename "$f")   version ${WANT:-UNREADABLE}   $(date -r "$f" '+%Y-%m-%d %H:%M' 2>/dev/null)"
done
if [ "$VDN" -gt 1 ]; then
  # The version is the column that decides this, so print it rather than making the
  # reader open two files; the mtime is what usually identifies the leftover.
  die "more than one Phoenix6 vendordep is mirrored into $DEPS/vendordeps:$VDLIST
          Nothing here can tell which one your code is actually built against, so
          the check that the hardware natives match your Phoenix version cannot
          run - and a gate that cannot run is a gate that failed.
          These files are a MIRROR of your project's vendordeps/ directory. Delete
          the stale one there, not here (this copy is overwritten on every run),
          then re-run run-bench.ps1."
fi
if [ -n "$VDJ" ]; then
  HAVE="$(cat "$HWSRC/VERSION" 2>/dev/null)"
  # WANT is the version the loop above read out of that one vendordep. It used to be
  # allowed to be empty - the test below was `[ -n "$WANT" ] && [ "$WANT" != "$HAVE" ]`
  # - so a vendordep that would not parse, or carried no "version" key, skipped the
  # comparison in silence and launched anyway. Same rule as the missing-vendordep
  # branch below: no version, no gate, no launch. python3 is already known to be
  # present, so the file itself is the only cause left and the advice below fits it.
  [ -n "$WANT" ] || die "could not read a \"version\" out of $(basename "$VDJ").
          Without it nothing can check that the hardware natives on disk
          (${HAVE:-none}) match the Phoenix your code uses, and an unverified
          library set must not reach a motor.
          Is the file valid JSON? Re-add the vendordep in VS Code."
  if [ "$WANT" != "$HAVE" ]; then
    # No self-heal branch here any more. It used to re-run setup.sh --natives-only
    # when this happened to be running as root, but run-bench.ps1 already does that
    # as root on every launch, before we get here - so reaching this point means
    # the refresh has ALREADY been tried and did not take. Retrying it silently
    # from a path that normally cannot run (this script runs as the bench user)
    # would only turn a clear stop into a confusing one.
    die "hardware natives are stale for Phoenix $WANT (on disk: ${HAVE:-none}).
          Re-run setup.ps1 to fetch matching natives, or
          run-bench.ps1 -RefreshNatives to force it."
  fi
else
  # Not a warning. This is the gate that catches a Phoenix upgrade leaving stale
  # hardware natives behind, and a gate that cannot run is a gate that failed.
  # (Reaching here also means stage.sh never mirrored the vendordeps, so the
  # whole /opt/bench/deps tree is suspect.)
  die "no Phoenix6 vendordep found in $DEPS/vendordeps.
          Nothing can verify the hardware natives match the Phoenix your code uses.
          Re-run run-bench.ps1, which mirrors it across."
fi

# --- locate the pieces -----------------------------------------------------
HW6="$HWSRC/api-cpp/linux/x86-64/shared/libCTRE_Phoenix6.so"
HWT="$HWSRC/tools/linux/x86-64/shared/libCTRE_PhoenixTools.so"
# BOTH halves must exist. Overlaying only one leaves the hardware Phoenix6
# talking to a simulation PhoenixTools, which is undefined behaviour.
[ -r "$HW6" ] || die "hardware native missing: $HW6
          Re-run setup.ps1"
[ -r "$HWT" ] || die "hardware native missing: $HWT
          The tools archive did not extract as expected. Re-run setup.ps1."

[ -d "$JNI" ] || die "no linux natives at $JNI - run setup.ps1"
SIM6="$JNI/libCTRE_Phoenix6_Sim.so"
SIMT="$JNI/libCTRE_PhoenixTools_Sim.so"
[ -r "$SIM6" ] || die "missing $SIM6 - the native extraction did not complete"
[ -r "$SIMT" ] || die "missing $SIMT - the native extraction did not complete"

if [ "$TUNER" = "1" ]; then
  # The tuner server runs none of this jar. It is on the classpath as a LIBRARY
  # BUNDLE: the copy of Phoenix and WPILib that is known to match the natives
  # staged beside it, which is exactly the property a jar pulled from anywhere
  # else would not have. So a stale jar is fine here - it only has to contain a
  # Phoenix of the right version - and that is worth knowing on the day the code
  # will not compile and you want to turn a motor anyway.
  [ -r "$JAR" ] || die "no jar at $JAR to take Phoenix and WPILib from.
          -TunerOnly runs no robot code, but it still needs a copy of the
          libraries that matches the natives, and the jar you already build is
          the one thing guaranteed to be it. An old jar will do.
          Build one once:  .\\gradlew.bat shadowJar"
  [ -r "$BENCH/TunerServer.java" ] || die "no $BENCH/TunerServer.java
          The bench did not finish copying itself into WSL. Re-run run-bench.ps1."
else
  [ -r "$JAR" ] || die "no robot jar at $JAR
          Build on Windows first:  .\\gradlew.bat shadowJar"
  if [ "$WEBDS" = "1" ]; then
    [ -r "$BENCH/BenchDS.java" ] || die "no $BENCH/BenchDS.java
          The bench did not finish copying itself into WSL. Re-run run-bench.ps1."
  fi
fi

# --- are these really the libraries we think they are? ---------------------
# The gates below compare the hardware build against $JNI's PRISTINE sim build.
# That comparison is only meaningful while $JNI actually holds sim libraries. If
# anything ever copies the hardware set into $JNI, every check downstream passes
# trivially and we would launch on an unverified library set believing it had
# been checked.
#
# SocketCAN is the one thing only the hardware build has: the linux hardware
# libCTRE_PhoenixTools.so contains the string "socketcan", the sim build contains
# it zero times. That makes it a direct identity test, not a proxy.
if grep -aq socketcan "$HWT"; then
  :
else
  die "$HWT contains no SocketCAN code.
          That is not CTRE's linux HARDWARE build - it cannot reach a CAN bus.
          Re-run setup.ps1 to refetch the natives."
fi
if grep -aq socketcan "$SIMT"; then
  die "$SIMT contains SocketCAN code, so it is NOT the pristine simulation build.
          Something has overwritten $JNI with hardware libraries, which makes the
          ABI checks below meaningless. Delete $JNI and re-run setup.ps1."
fi

# --- ABI parity check ------------------------------------------------------
# The overlay only works because both builds export the same JNI surface. Check
# BOTH libraries: Phoenix6 is the API layer, but PhoenixTools is the one that
# carries the CAN transport and is where a hardware/sim divergence would actually
# show up first.
# Fatal if nm is missing, not a warning. This used to warn and carry on, which is
# the worst of both: the half-swap gate silently does not run, and the smoke test's
# summary filter does not even show the warning - so PASS gets printed for a launch
# where nothing was ever checked. binutils is in setup.sh's package list; if it is
# not here, the machine is not set up.
command -v nm >/dev/null 2>&1 \
  || die "nm is missing, so the JNI ABI parity check cannot run.
          Refusing to launch on an unverified library set.
          Install it:  wsl -d Ubuntu-24.04 -u root -- apt-get install -y binutils"
for pair in "Phoenix6:$HW6:$SIM6" "PhoenixTools:$HWT:$SIMT"; do
  name="${pair%%:*}"; rest="${pair#*:}"; hw="${rest%%:*}"; sm="${rest#*:}"
  n_hw=$(nm -D --defined-only "$hw" 2>/dev/null | grep -c ' T Java_')
  n_sm=$(nm -D --defined-only "$sm" 2>/dev/null | grep -c ' T Java_')
  [ "${n_hw:-0}" -gt 0 ] || die "read zero JNI exports from $hw - is it truncated?"
  [ "${n_sm:-0}" -gt 0 ] || die "read zero JNI exports from $sm - is it truncated?"
  [ "$n_hw" = "$n_sm" ] || die "JNI ABI mismatch in $name: hardware exports $n_hw, sim exports $n_sm.
          The hardware natives are no longer a drop-in for this Phoenix release.
          Do NOT work around this - understand it first."
  ok "JNI ABI parity $name $n_hw/$n_sm"
done

# --- one session at a time -------------------------------------------------
# Everything below rewrites ~255 MB of shared libraries in $LIB in place and
# then hands that directory to a JVM which keeps every one of them mapped for
# the rest of the session. `cp -f` opens the destination with O_TRUNC and writes
# through it, so a second run-bench.ps1 started while the first is still up
# would rewrite those files underneath the first one's live JVM. One CAN adapter
# means one session in practice, so this is unlikely rather than impossible -
# but "the libraries changed under a running robot" is not a failure anybody
# could diagnose from the symptoms, which is reason enough to make it loud.
#
# The lock has to outlive this script, because the last thing here is
# `exec java`; a lock that died with the shell would be released at the exact
# moment the JVM starts using what it protects. flock(2) locks belong to the
# OPEN FILE DESCRIPTION rather than to the process, and execve(2) preserves
# descriptors, so the whole trick is to open the lock file on a descriptor and
# never close it. flock(1) runs as a child, but it inherits fd 9 as a dup of the
# same description, so the lock outlives it too.
#
# Two details there are load-bearing. The descriptor is an explicitly NUMBERED
# redirection rather than bash's {fd} form, because nothing marks a numbered one
# close-on-exec, while {fd} allocates from 10 up - the range bash reserves for
# descriptors it saves for itself and does mark close-on-exec - and whether a
# given bash marks the {fd} ones too has moved between releases. A descriptor
# that silently vanished at exec would leave the JVM running with no lock at
# all. And the redirection APPENDS rather than truncates, because truncation
# happens at open time, which is before the lock is taken: it would write inside
# the other session's critical section. Nothing is ever written here anyway; the
# file exists only to have a descriptor pointing at it.
#
# That is also why there is no cleanup path and no way to wedge the bench. The
# kernel drops the lock when the last descriptor on it closes - normal exit,
# Ctrl-C, `timeout` firing on the smoke test, SIGKILL, a closed terminal,
# `wsl --shutdown`. A leftover lock FILE holds nothing at all. A PID file or a
# mkdir lock would need a cleanup trap, and a trap does not run on SIGKILL:
# that is the design that strands a student behind a lock nobody holds.
#
# It lives under /opt/bench, on the VM's own ext4. Never on /mnt/c: flock across
# the Windows drvfs mount does not mean what it says, and both sessions would
# take it happily.
LOCKFILE="$BENCH/hwlib.lock"
# Fatal if flock is missing, and for a sharper reason than the usual one: here a
# missing flock is not an absent feature, it is a WRONG ANSWER. The test below
# cannot tell "held by someone else" (exit 1) from "command not found" (exit
# 127), so without this gate a machine without flock would refuse every launch,
# forever, with a message blaming a session that does not exist. util-linux is
# an Essential package on Ubuntu, so it is deliberately not added to setup.sh's
# install list the way gawk and binutils are; if it has genuinely gone, the one
# useful thing to do is say which thing has gone.
command -v flock >/dev/null 2>&1 \
  || die "flock is missing, so nothing can stop a second session rewriting these
          libraries underneath this one. Refusing to launch unprotected.
          Install it:  wsl -d Ubuntu-24.04 -u root -- apt-get install -y util-linux"
# A failed redirection on `exec` may make bash report it and exit before the
# `|| die` gets a say. Either way the session stops with the reason on screen,
# which is the outcome that matters; this message is for the case where it does
# run, and that case is almost always a lock file left behind owned by root.
exec 9>>"$LOCKFILE" \
  || die "cannot open the bench lock at $LOCKFILE
          The same ownership clash as 'could not copy natives into ...' below:
          something ran as a different user.
          Fix with: wsl -d Ubuntu-24.04 -u root -- chown -R frc:frc $BENCH"
if ! flock -n 9; then
  # Fail fast; do not queue behind the other session.
  #
  # Waiting would read as a hang. The holder is a Simulation GUI session that
  # lives until somebody closes the window, so "block until it frees up" means a
  # silent terminal for the rest of the lesson with nothing on screen saying
  # why, and a student reads that as a broken bench.
  #
  # There is a stronger reason. This is an interlock, not concurrency support:
  # by the time control reaches here, run-bench.ps1 has ALREADY re-run
  # bench-up.sh as root, which pkills slcand and deletes and re-creates the CAN
  # interface - out from under the first session's live JVM. The two sessions
  # collided at the bus before this lock got a say, and no amount of waiting
  # repairs that. Blocking would hide the collision behind a spinner and then
  # start a second robot on a bus the first one no longer owns. Stopping says it
  # out loud, while there is still something to be done about it.
  #
  # Naming the holder is a courtesy, not a gate: it turns "close the other
  # window" from a guess into an instruction. If ps says nothing we still stop,
  # so this must never be able to fail a launch on its own.
  #
  # Every remedy below is spelled the way somebody standing at a POWERSHELL
  # prompt can paste it, because that is where the reader is. A bare `kill 4211`
  # there is PowerShell's alias for Stop-Process and acts on a WINDOWS pid: at
  # best "no such process", at worst it stops an unrelated Windows program.
  HOLDER="$(ps -o pid=,etime=,args= -C java 2>/dev/null | grep -F "$JAR" | head -3 | sed 's/^ */            /')"
  [ -n "$HOLDER" ] || HOLDER="            (nothing on this jar - look for any java process)"
  die "another bench session already owns $LIB.
          Staging the hardware natives now would rewrite ~255 MB of libraries
          underneath that session's running JVM.

          Java on this bench right now:
$HOLDER

          Close that session's Simulation GUI window, or Ctrl-C the terminal it
          is running in, then start this one again.

          If there is no such window - the terminal was closed and the process
          was orphaned - stop it by pid, from PowerShell:
            wsl -d Ubuntu-24.04 -- kill <pid>
          or, bluntly:
            wsl -d Ubuntu-24.04 -- pkill -f \"[r]obot.jar\"
          The brackets are not a typo: a bare pattern can match its own wrapper.

          There is no file to delete. The kernel drops this lock the instant the
          holding process dies, however it dies, so it is never stale - if this
          keeps appearing, that java really is still up."
fi
# $$ is the pid the JVM will inherit: exec replaces the process image without
# changing the pid, so once java is running /proc/$$/fd/9 still points at the
# lock file. That is the one observation which proves the descriptor survived.
ok "bench session lock held (pid $$, fd 9)"

# --- stage the native library dir ------------------------------------------
mkdir -p "$LIB" || die "cannot create $LIB"
# Start from the pristine set (WPILib HAL, ntcore, halsim extensions...). ~250 MB
# and under a second on a local filesystem; $JNI itself is never written to.
cp -f "$JNI"/*.so* "$LIB/" \
  || die "could not copy natives into $LIB.
          Usually a permissions clash: something ran as a different user.
          Fix with: wsl -d Ubuntu-24.04 -u root -- chown -R \$(id -un):\$(id -gn) $LIB"

# Overlay the hardware build under both the _Sim and plain SONAMEs. Both names
# are load-bearing: the hardware libCTRE_Phoenix6.so has a DT_NEEDED on the PLAIN
# libCTRE_PhoenixTools.so, while the sim one needs the _Sim name, and after the
# overlay a single process resolves both.
OVERLAY="$HW6:libCTRE_Phoenix6_Sim.so $HWT:libCTRE_PhoenixTools_Sim.so
         $HW6:libCTRE_Phoenix6.so     $HWT:libCTRE_PhoenixTools.so"
for pair in $OVERLAY; do
  src="${pair%%:*}"; dst="${pair##*:}"
  cp -f "$src" "$LIB/$dst" || die "could not overlay $dst into $LIB - refusing to launch half-swapped"
done
# Prove the overlay actually took, rather than trusting four exit codes. cp can
# report success and still leave the old bytes in place - onto a file another
# process holds mapped, or a full filesystem that only fails on flush. Comparing
# is cheap here (everything is in page cache, it was just written) and it is the
# difference between "we ran the copy" and "the hardware library is on disk".
for pair in $OVERLAY; do
  src="${pair%%:*}"; dst="${pair##*:}"
  cmp -s "$src" "$LIB/$dst" \
    || die "$LIB/$dst does not match $src after the overlay.
          The library set is half-swapped. Refusing to launch."
done
ok "hardware natives staged ($(cat "$HWSRC/VERSION" 2>/dev/null))"

EXT="$LIB/libhalsim_gui.so:$LIB/libhalsim_ds_socket.so"
[ "$NOGUI" = "1" ] && EXT="$LIB/libhalsim_ds_socket.so"
# The tuner server loads NO halsim extension. There is no robot framework here to
# feed, no OpMode to pick and no Enable to press: the enable it uses is fed
# directly, in-process, and an extension that exists to move DriverStation state
# into a HAL nothing reads would be a moving part with no job.
[ "$TUNER" = "1" ] && EXT=""
# Nor does the web driver station, and for a sharper reason than the tuner's. The
# GUI extension is the thing that cannot start here - a headless VM has no display
# to open one on, and libhalsim_gui failing to initialise takes the JVM with it -
# and halsim_ds_socket is the stub that binds no port (SETUP.md section 5). BenchDS
# writes the control word this file's own header describes, in-process, so both
# extensions would be moving parts with no job even where they could load.
[ "$WEBDS" = "1" ] && EXT=""
for e in $(echo "$EXT" | tr ':' ' '); do
  [ -r "$e" ] || die "halsim extension missing: $e"
done

[ -d "$RUNDIR" ] || die "working directory does not exist: $RUNDIR"

if [ "$TUNER" = "1" ]; then
  info "classpath: $JAR ($(stat -c %s "$JAR" 2>/dev/null) bytes, $(date -r "$JAR" '+%Y-%m-%d %H:%M' 2>/dev/null))"
  info "           libraries only - no code from this jar is run"
else
  info "jar: $JAR ($(stat -c %s "$JAR" 2>/dev/null) bytes, $(date -r "$JAR" '+%Y-%m-%d %H:%M' 2>/dev/null))"
fi
info "cwd: $RUNDIR"
echo ""
if [ "$TUNER" = "1" ]; then
  echo "   Tuner X: connect to 127.0.0.1, then Control -> ENABLED to drive a device"
  echo "   Ctrl-C here disarms the bus"
elif [ "$WEBDS" = "1" ]; then
  echo "   Driver station: http://127.0.0.1:$WEBDS_PORT/  (Enable, OpMode, gamepads)"
  echo "   Tuner X: connect to 127.0.0.1 while this is running"
  echo "   Ctrl-C here stops the robot program and disables"
else
  echo "   Tuner X: connect to 127.0.0.1 while this is running"
  echo "   Ctrl-C here stops the robot program"
fi
echo ""

cd "$RUNDIR" || die "cannot cd $RUNDIR"

# --- how long is the robot allowed to run? ---------------------------------
# Empty on a normal launch, and that is load-bearing: an unquoted empty expansion
# contributes no words at all, so the exec below stays the launch it has always
# been - java becomes THIS process, which is what keeps Ctrl-C reaching it.
#
# The smoke test sets BENCH_RUN_SECONDS, and the window it asks for is applied
# HERE, around java alone. It used to be applied on the Windows side, wrapped
# around this whole script, and that quietly made the gate weakest on the slowest
# machines: everything above - the ~250 MB native copy, four nm reads, four cmps -
# happens inside the same window, so on a cold page cache most of it went on
# staging and "did the robot stay up?" was being answered by disk I/O. Worse, when
# staging left java too few seconds to reach the bus, the run failed one gate lower
# as "Phoenix reported 'sim'" and sent the reader off to look at natives that were
# never the problem. Bounding java itself gives the robot the same number of
# seconds on every machine, however slow the staging before it was.
#
# The stamp is what lets the Windows side measure the robot's lifetime without
# consulting `timeout`'s exit status, which does not mean here what it looks like
# it means: a run that plainly lasted 24 of its 25 seconds still reported 0 rather
# than 124. run-bench.ps1 writes a second stamp the instant this script returns and
# subtracts. Both readings come off THIS machine's clock; one from each side of the
# boundary would drift apart across a host sleep.
#
# -k 5 because a JVM that ignores SIGTERM would otherwise leave `timeout` waiting
# on a child that is never coming back, and the smoke test would hang on a wedged
# robot instead of reporting one.
RUNNER=""
if [ -n "${BENCH_RUN_SECONDS:-}" ]; then
  # Every check in this branch runs BEFORE the stamp is printed, and that order is
  # the point. The stamp is read back on the Windows side as "java started here";
  # printing it and then failing to exec would report a robot that lived zero
  # seconds - a different fault from the one that actually happened, and one that
  # sends the reader hunting a crash that never was.
  #
  # The value is also word-split unquoted onto the exec line below, so it is
  # whitelisted here for the same reason $BusName is whitelisted on the Windows
  # side: same rule, one place, no path around it.
  case "$BENCH_RUN_SECONDS" in
    ''|*[!0-9]*)
      die "BENCH_RUN_SECONDS='$BENCH_RUN_SECONDS' is not a whole number of seconds.
          Refusing to launch a run that nothing can time." ;;
  esac
  # Zero is the dangerous digit: to `timeout` it means NO limit, so it would
  # disable the bound rather than tighten it and the run would end only when the
  # Windows-side backstop fired, minutes later, with a misleading story.
  [ "$BENCH_RUN_SECONDS" -gt 0 ] \
    || die "BENCH_RUN_SECONDS=0 means 'no limit' to timeout, not a zero-length run.
          Refusing to launch a run that nothing can time."
  command -v timeout >/dev/null 2>&1 \
    || die "timeout is missing, so the smoke test cannot bound the robot's run.
          Refusing to launch a run that nothing can time."
  RUNNER="timeout -k 5 $BENCH_RUN_SECONDS"
  # /proc/uptime, not `date +%s`. CLOCK_REALTIME is not a safe way to measure a
  # duration in this VM: WSL2 resyncs it against the host and it steps BACKWARDS
  # by whole seconds while a run is in progress. Measured here against `timeout`
  # as the reference, which sleeps on the monotonic clock: a 10 s window advanced
  # realtime by 10 s, but a 20 s window advanced it by 17, and a 40 s robot run
  # by 35. Both stamps are subtracted to answer "did the robot stay up?", so a
  # clock that loses seconds underneath the measurement reports a healthy rig as
  # one that died early - the exact failure this gate was rewritten to stop.
  # /proc/uptime is CLOCK_MONOTONIC, the same clock `timeout` is counting on, so
  # the two can no longer disagree. Field 1 is fractional seconds, and the
  # fraction is kept rather than truncated so the comparison does not also carry
  # a second of rounding at each end.
  info "[bench] robot launch at $(cut -d' ' -f1 /proc/uptime), window ${BENCH_RUN_SECONDS}s"
fi

if [ "$TUNER" = "1" ]; then
  # Source-file mode: the JDK compiles TunerServer.java in memory against the jar
  # on the classpath and runs it. No build step, no artefact, and no chance of the
  # thing that runs being a stale copy of the thing in this repo.
  #
  # -cp rather than -jar, and that is not a detail: -jar would ignore the
  # classpath entirely and run the shadow jar's own Main-Class, which is the
  # student's robot program - the precise thing this mode exists not to do.
  #
  # HALSIM_EXTENSIONS is deliberately not exported here at all, rather than
  # exported empty. An empty value is still a value, and the HAL is entitled to
  # read it as "load this list", which is not what "there are no extensions"
  # should have to mean.
  CTR_TARGET=Hardware \
  LD_LIBRARY_PATH="$LIB" \
  exec $RUNNER "$JH/bin/java" \
    -Djava.library.path="$LIB" \
    --add-opens java.base/jdk.internal.vm=ALL-UNNAMED \
    --add-opens java.base/java.lang=ALL-UNNAMED \
    --enable-native-access=ALL-UNNAMED \
    -cp "$JAR" \
    "$BENCH/TunerServer.java" "$TUNER_BUS" "$TUNER_MINUTES"
  # Unreachable: a failed exec exits a non-interactive shell rather than
  # returning. It is here because of what the next statement in this file is - if
  # that assumption were ever wrong, control would fall through into the ROBOT
  # launch, and -TunerOnly would silently run the student's code on an armed bus.
  # That is not a failure mode to leave resting on a shell rule.
  die "exec of the Tuner X server returned - refusing to fall through to the robot"
fi

if [ "$WEBDS" = "1" ]; then
  # --- everything this process says, to the terminal AND to a file ------------
  # The web page's log pane is a tail of $WEBDS_LOG, and it has to be a FILE
  # rather than a wrapper around java.lang.System.out, because the one line that
  # proves this session is real - "CANbus Connected: <bus>" - is printed by
  # Phoenix's native library straight to file descriptor 1 and never passes
  # through System.out at all. A Java-side tee would show every line except the
  # one that matters.
  #
  # `tee -i`, not plain tee: -i makes it ignore SIGINT, so Ctrl-C at the terminal
  # reaches java (which disarms and prints "bus DISARMED") while the thing meant
  # to be writing that message down is still alive to write it. Without -i the
  # reader dies first and the last words of the session go to a closed pipe.
  #
  # This is a redirection-only exec: the shell keeps running, and the java exec
  # below is still the exec that makes java THIS process, which is what keeps
  # Ctrl-C reaching it.
  : > "$WEBDS_LOG" 2>/dev/null || die "cannot write the driver station log at $WEBDS_LOG"
  exec > >(tee -i "$WEBDS_LOG") 2>&1

  # stdbuf, because the redirection above just turned stdout from a terminal into
  # a pipe, and that flips libc from line-buffered to 4 KB-block-buffered for
  # everything the NATIVE libraries print. Phoenix's bus messages would then sit
  # in a buffer inside the JVM - absent from the page, absent from the terminal,
  # and arriving in a lump minutes later or not at all. Java's own System.out is
  # unaffected either way (it writes with write(2) and autoflushes on println);
  # this is entirely about the C side.
  #
  # Verified not to disturb the library path: coreutils 9.4's stdbuf passes the
  # full path of libstdbuf.so in LD_PRELOAD and leaves LD_LIBRARY_PATH alone.
  # Older ones overwrote LD_LIBRARY_PATH, which here would unhook the hardware
  # natives from their dependencies, so this is checked rather than assumed.
  STDBUF=""
  if command -v stdbuf >/dev/null 2>&1; then
    STDBUF="stdbuf -oL -eL"
  else
    warn "stdbuf is missing - Phoenix's native output may reach the page late."
  fi

  # Source-file mode again, and -cp again for the same reason as above: -jar would
  # ignore the classpath and run the student's Main-Class directly, with no driver
  # station in the process and therefore no way to enable it. BenchDS reads that
  # same Main-Class out of the manifest and calls it itself, once the HAL is up and
  # the OpMode callback is registered.
  #
  # -Djava.net.preferIPv4Stack=true is NOT decoration, and it is the difference
  # between a driver station Windows can open and one it cannot. Java binds
  # dual-stack sockets by default, so a listener on 127.0.0.1 appears as
  # `[::ffff:127.0.0.1]:5809` - and WSL2's localhost relay does not forward to
  # those. Measured on this machine, four listeners on four ports at once:
  #
  #     bind          default JVM              with preferIPv4Stack
  #     loopback      [::ffff:127.0.0.1]  FAIL   127.0.0.1   HTTP 200
  #     wildcard      *:5809              FAIL   0.0.0.0     HTTP 200
  #
  # This is the same shape of problem as the UDP one in SETUP.md section 5: the
  # relay is narrower than it looks, and the failure is a silent refused
  # connection rather than anything that names a cause. The flag reaches only Java
  # sockets - NetworkTables and Phoenix's diagnostics server are native and were
  # binding IPv4 already - so nothing else in the process notices.
  CTR_TARGET=Hardware \
  LD_LIBRARY_PATH="$LIB" \
  BENCH_WEBDS_LOG="$WEBDS_LOG" \
  BENCH_WEBDS_BIND="$WEBDS_BIND" \
  exec $RUNNER $STDBUF "$JH/bin/java" \
    -Djava.net.preferIPv4Stack=true \
    -Djava.library.path="$LIB" \
    --add-opens java.base/jdk.internal.vm=ALL-UNNAMED \
    --add-opens java.base/java.lang=ALL-UNNAMED \
    --enable-native-access=ALL-UNNAMED \
    -cp "$JAR" \
    "$BENCH/BenchDS.java" "$WEBDS_PORT" "$TUNER_BUS" "$JAR"
  die "exec of the web driver station returned - refusing to fall through"
fi

CTR_TARGET=Hardware \
HALSIM_EXTENSIONS="$EXT" \
LD_LIBRARY_PATH="$LIB" \
exec $RUNNER "$JH/bin/java" \
  -Djava.library.path="$LIB" \
  --add-opens java.base/jdk.internal.vm=ALL-UNNAMED \
  --add-opens java.base/java.lang=ALL-UNNAMED \
  --enable-native-access=ALL-UNNAMED \
  -jar "$JAR"
