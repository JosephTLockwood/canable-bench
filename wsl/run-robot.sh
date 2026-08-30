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

# --- Phoenix version drift -------------------------------------------------
# If the vendordep was upgraded, the cached hardware natives are stale: they
# would either fail to load or, worse, mismatch silently. Refresh rather than
# guess. stage.sh keeps $DEPS/vendordeps mirrored from the student's repo.
VDJ="$(ls "$DEPS"/vendordeps/Phoenix6-*.json 2>/dev/null | head -1)"
if [ -n "$VDJ" ]; then
  WANT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$VDJ" 2>/dev/null)"
  HAVE="$(cat "$HWSRC/VERSION" 2>/dev/null)"
  if [ -n "$WANT" ] && [ "$WANT" != "$HAVE" ]; then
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

[ -r "$JAR" ] || die "no robot jar at $JAR
          Build on Windows first:  .\\gradlew.bat shadowJar"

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
for e in $(echo "$EXT" | tr ':' ' '); do
  [ -r "$e" ] || die "halsim extension missing: $e"
done

[ -d "$RUNDIR" ] || die "working directory does not exist: $RUNDIR"

info "jar: $JAR ($(stat -c %s "$JAR" 2>/dev/null) bytes, $(date -r "$JAR" '+%Y-%m-%d %H:%M' 2>/dev/null))"
info "cwd: $RUNDIR"
echo ""
echo "   Tuner X: connect to 127.0.0.1 while this is running"
echo "   Ctrl-C here stops the robot program"
echo ""

cd "$RUNDIR" || die "cannot cd $RUNDIR"
CTR_TARGET=Hardware \
HALSIM_EXTENSIONS="$EXT" \
LD_LIBRARY_PATH="$LIB" \
exec "$JH/bin/java" \
  -Djava.library.path="$LIB" \
  --add-opens java.base/jdk.internal.vm=ALL-UNNAMED \
  --add-opens java.base/java.lang=ALL-UNNAMED \
  --enable-native-access=ALL-UNNAMED \
  -jar "$JAR"
