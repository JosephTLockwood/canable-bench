#!/bin/bash
# Stages what the bench needs to LAUNCH, without building anything here.
#
#   stage.sh <project-dir> <jar-path|->
#
# Students build on Windows, in their normal workflow. This script takes the jar
# they just built and puts it where run-robot.sh expects it. It does NOT copy
# their source and it does NOT run their build.
#
# The one thing Windows cannot produce is the LINUX desktop JNI natives - a
# Windows build extracts .dll files, and the shadow jar embeds no natives at all
# (verified: 0 .so/.dll entries). So a source-less Gradle project lives at
# /opt/bench/deps holding nothing but the files that DECLARE dependencies
# (build.gradle, settings.gradle, vendordeps/, gradle/wrapper/). GradleRIO's
# `extractReleaseNative` task runs there with no src/ present and drops the 46
# Linux .so files we need. That runs only when those declaring files change.
#
# Pass "-" as the jar to refresh natives only.
set -u

BENCH=/opt/bench
DEPS="$BENCH/deps"          # source-less gradle project, ONLY for native extraction
JNI="$BENCH/jni"            # pristine linux natives. NOTHING may write here but us.
RUN="$BENCH/run"            # the jar we launch

REPO="${1:?usage: stage.sh <project-dir> <jar-path|->}"
JARSRC="${2:?usage: stage.sh <project-dir> <jar-path|->}"

ok()   { echo "   [ok]   $*"; }
info() { echo "   $*"; }
warn() { echo "   [warn] $*"; }
die()  { echo "" >&2; echo "   [FAIL] $*" >&2; exit 1; }

[ -d "$REPO" ] || die "no project tree at $REPO
          benchd writes it there as the launcher pushes the files across, so an
          empty one means the push did not happen or did not finish."

# Earlier versions rsynced the whole repo to /opt/bench/stage3 and built it here.
# That copy is dead now, and leaving it is worse than untidy: someone will
# eventually edit /opt/bench/stage3/src and wonder why nothing changes. It is our
# own scratch directory - never anything the student wrote - so remove it, once,
# and say so rather than reclaiming a quarter of a gigabyte silently.
if [ -d "$BENCH/stage3" ]; then
  info "removing the old hidden source copy at $BENCH/stage3 ($(du -sh "$BENCH/stage3" 2>/dev/null | cut -f1))"
  rm -rf "$BENCH/stage3" || warn "could not remove $BENCH/stage3 - it is only wasted disk, carrying on"
fi

# The files whose CONTENT decides which natives get resolved. If any byte here
# changes, the cached natives are suspect and we re-extract. .wpilib/ is copied
# too (GradleRIO reads the team number during configuration and throws without
# it) but is deliberately NOT fingerprinted: a team number cannot change which
# native artifacts resolve, and making it trigger a re-extract would just be
# a confusing 60-second stall.
#
# gradle.properties is in the list because it can change what Gradle RESOLVES -
# a corporate proxy, a repository override, a version property. Without it the
# extraction here would quietly resolve differently from the Windows build that
# produced the jar, which is the one thing this whole design must not allow.
FINGERPRINT_PATHS="build.gradle settings.gradle gradle.properties vendordeps gradle/wrapper/gradle-wrapper.properties"

fingerprint_of() {
  # Hash the bytes Gradle will actually read, computed HERE - never half on
  # Windows and half in here, which is how "the hashes never match" bugs start.
  # -print0/-0 so a path with a space cannot silently drop a file from the hash.
  ( cd "$1" 2>/dev/null || exit 1
    find $FINGERPRINT_PATHS -type f -print0 2>/dev/null \
      | LC_ALL=C sort -z \
      | xargs -0 -r sha256sum 2>/dev/null \
      | sha256sum | cut -d' ' -f1 )
}

# --- mirror the declaring files out of the repo --------------------------------
mkdir -p "$DEPS" "$JNI" "$RUN" || die "cannot create bench directories under $BENCH"

for f in build.gradle settings.gradle gradlew; do
  [ -r "$REPO/$f" ] || die "$f missing from $REPO - is that really a WPILib project?"
  cp -f "$REPO/$f" "$DEPS/$f" || die "could not copy $f into $DEPS"
done
# Optional, but mirrored BOTH ways: copied when the project has one, and deleted
# here when the project drops it - otherwise a stale copy would keep steering
# Gradle after the student removed the real file.
if [ -r "$REPO/gradle.properties" ]; then
  cp -f "$REPO/gradle.properties" "$DEPS/gradle.properties" || die "could not copy gradle.properties"
else
  rm -f "$DEPS/gradle.properties"
fi
# --delete on the directories: a vendordep that was REMOVED from the project must
# disappear here too, or we would keep resolving natives for a library the code
# no longer uses - and the fingerprint would never notice, because it only ever
# sees files that exist.
for d in vendordeps gradle; do
  [ -d "$REPO/$d" ] || die "$d/ missing from $REPO"
  rsync -a --delete "$REPO/$d/" "$DEPS/$d/" || die "could not mirror $d/ into $DEPS"
done
if [ -d "$REPO/.wpilib" ]; then
  rsync -a --delete "$REPO/.wpilib/" "$DEPS/.wpilib/" || die "could not mirror .wpilib/"
fi
sed -i 's/\r$//' "$DEPS/gradlew" 2>/dev/null
chmod +x "$DEPS/gradlew" 2>/dev/null

# --- decide whether the cached natives are still good --------------------------
WANT="$(fingerprint_of "$DEPS")"
[ -n "$WANT" ] || die "could not fingerprint the build files in $DEPS"
# Hashing NOTHING yields a hash - sha256 of the empty string - that looks perfectly
# valid and would compare equal to the last empty run, so a deps tree that failed to
# populate would read as "up to date" forever. Count what went into it.
FPFILES="$( cd "$DEPS" && find $FINGERPRINT_PATHS -type f 2>/dev/null | wc -l )"
[ "${FPFILES:-0}" -ge 3 ] || die "only ${FPFILES:-0} build file(s) found in $DEPS.
          The mirror from $REPO did not populate, and a fingerprint over nothing
          would compare equal on every future run. The launcher pushes these
          files before it stages, so this means that push did not land."
HAVE="$(cat "$JNI/FINGERPRINT" 2>/dev/null || true)"

# Everything a session reaches for by name. If the extraction ever half-lands,
# this is what catches it - a missing library must stop the session, not surface
# later as a mystery.
#
# The two halsim extensions used to be on this list and no longer are, because
# nothing loads them: libhalsim_gui draws the Simulation GUI, which needs a
# display this guest does not have, and libhalsim_ds_socket is a stub in this
# alpha. See the long note in run-robot.sh. The count floor below is what covers
# a partial extraction now.
REQUIRED="libCTRE_Phoenix6_Sim.so libCTRE_PhoenixTools_Sim.so libwpiHal.so
          libwpiHaljni.so"

natives_complete() {
  local m
  for m in $REQUIRED; do [ -r "$JNI/$m" ] || return 1; done
  # A count floor as well as a name list: the named files existing does not prove
  # the other 40 (ntcore, wpimath, opencv...) came across.
  [ "$(ls "$JNI"/*.so* 2>/dev/null | wc -l)" -ge 40 ] || return 1
  return 0
}

NEED=0
if [ "${BENCH_FORCE_NATIVES:-0}" = "1" ]; then
  info "forced native refresh (-RefreshNatives)"
  NEED=1
elif ! natives_complete; then
  info "no usable linux natives cached yet"
  NEED=1
elif [ "$WANT" != "$HAVE" ]; then
  info "build files changed since the natives were extracted"
  info "  cached : ${HAVE:-none}"
  info "  current: $WANT"
  NEED=1
fi

if [ "$NEED" = "1" ]; then
  echo ""
  echo "== refreshing linux natives (only happens when dependencies change)"
  JH="$(cat "$BENCH/JAVA_HOME" 2>/dev/null || true)"
  [ -x "${JH:-}/bin/java" ] || die "no JDK recorded at $BENCH/JAVA_HOME.
          The guest image writes that file and installs the JDK it names, so this
          guest's disk is damaged:  vm\\start-vm.ps1 -Reset"

  # Clear the stamp FIRST. If the extraction below dies, or the machine loses
  # power midway, the next run must see "no fingerprint" and redo it - never
  # inherit a stamp that describes libraries which are now a mix of two versions.
  rm -f "$JNI/FINGERPRINT"

  # --no-daemon deliberately: this runs rarely, and a lingering Gradle daemon
  # holding ~1 GB of a 3 GB guest for the rest of the session buys nothing.
  ( cd "$DEPS" && JAVA_HOME="$JH" ./gradlew extractReleaseNative --no-daemon -q \
      -Dorg.gradle.java.home="$JH" ) \
    || die "gradle could not extract the linux natives.
          Usually no network on first run, or a vendordep version that does not exist.
          The guest reaches the network through QEMU's NAT, so a proxy that
          intercepts TLS stops it here. Try again; if it keeps failing, look at
          whether this machine can reach services.gradle.org at all."

  SRC="$DEPS/build/jni/release"
  [ -d "$SRC" ] || die "gradle reported success but produced no $SRC"
  rsync -a --delete "$SRC/" "$JNI/" || die "could not sync natives into $JNI"

  natives_complete || die "native extraction is incomplete - refusing to leave a
          half-populated $JNI behind. Throw the guest disk away and let the
          next run extract them again:  vm\\start-vm.ps1 -Reset"

  # Stamp LAST, once the libraries are confirmed on disk. This file is the only
  # thing later runs trust, so it must never describe a partial extraction.
  echo "$WANT" > "$JNI/FINGERPRINT" || die "could not write $JNI/FINGERPRINT"
  ok "linux natives refreshed ($(ls "$JNI"/*.so* | wc -l) libraries)"
else
  ok "linux natives up to date ($(ls "$JNI"/*.so* | wc -l) libraries)"
fi

# --- reclaim gradle's copy of the natives --------------------------------------
# Gradle leaves a byte-identical copy of everything now in $JNI behind in
# $DEPS/build - about 250 MB of the ~760 MB this bench occupies. The refresh block
# above is the only thing in the harness that ever reads it, and run-robot.sh opens
# $DEPS for vendordeps/ and nothing else, so drop it now that the copy that matters
# has been synced, verified and stamped.
#
# Outside that block on purpose, not inside it. Inside, the delete would only ever
# run on the refresh path - and the tree that actually needs clearing is the one
# left sitting next to an already-stamped $JNI, which is the UP-TO-DATE path: it is
# every bench that ran before this code existed, and it is where we land if the rm
# fails once - root-owned tree, full filesystem - and only takes on a later session.
# Out here it is retried every session until it does. Sitting after the whole
# if/else also keeps it strictly AFTER the FINGERPRINT write, so the
# stamp-written-last sequence gains no new step it can be interrupted inside; and
# because every failure up there leaves through die(), a refresh that went wrong
# never reaches this line and its half-extracted tree stays on disk to look at.
#
# Only the EXTRACTED copy goes. The downloads live in the gradle module cache under
# the bench user's home, so a later refresh re-extracts from local zips and never
# returns to the network, and $DEPS/.gradle is left alone so gradle simply sees its
# outputs are missing and re-runs the task. The price is that it can no longer skip
# what did not move: a refresh re-extracts all 46 libraries rather than some.
# Seconds, and rare - refreshes are gated on the content fingerprint above, which
# is the stricter of the two tests, so nothing here was leaning on gradle's.
#
# Best effort rather than fatal. Every other check in this file guards something a
# motor depends on and dies; this one guards disk, so it takes the same call - and
# deliberately the same wording - as the stage3 removal at the top of the file.
if [ -d "$DEPS/build" ]; then
  info "reclaiming $(du -sh "$DEPS/build" 2>/dev/null | cut -f1) from gradle's extraction tree"
  rm -rf "$DEPS/build" || warn "could not remove $DEPS/build - it is only wasted disk, carrying on"
fi

# --- install the jar -----------------------------------------------------------
if [ "$JARSRC" = "-" ]; then
  info "natives only - no jar requested"
  exit 0
fi

[ -r "$JARSRC" ] || die "jar not readable: $JARSRC"
SIZE="$(stat -c %s "$JARSRC" 2>/dev/null || echo 0)"
# A shadow jar for this project is ~5 MB. Anything tiny is a truncated copy or a
# thin jar built without shadow, and would fail much later with a bare
# NoClassDefFoundError.
[ "$SIZE" -gt 500000 ] || die "jar at $JARSRC is only $SIZE bytes.
          That is not a shadow jar. Build with: .\\gradlew.bat shadowJar"

# Copy to a temp name and move into place, so a jar interrupted mid-copy can
# never be the jar we launch.
rm -f "$RUN/robot.jar.tmp"
# --preserve=timestamps so the launcher can report WHEN THE JAR WAS BUILT rather
# than when it was copied. "the jar is from 09:14" is the line that catches a
# -SkipBuild session running yesterday's code.
cp -f --preserve=timestamps "$JARSRC" "$RUN/robot.jar.tmp" || die "could not copy the jar into $RUN"
COPIED="$(stat -c %s "$RUN/robot.jar.tmp" 2>/dev/null || echo 0)"
[ "$COPIED" = "$SIZE" ] || die "jar copy is $COPIED bytes but the source is $SIZE - copy was truncated"
mv -f "$RUN/robot.jar.tmp" "$RUN/robot.jar" || die "could not install the jar"

ok "jar staged ($(numfmt --to=iec "$SIZE" 2>/dev/null || echo "$SIZE bytes"), built $(date -r "$JARSRC" '+%H:%M:%S' 2>/dev/null || echo '?'))"
