#!/bin/bash
# Fetches CTRE's linuxx86-64 HARDWARE natives for whatever Phoenix version the
# student's project declares. Run as root inside the guest, by benchd, on every
# launch.
#
#   natives.sh <project-dir>
#
# WHY THIS IS A SCRIPT OF ITS OWN
#
# It is all that is left of a 393-line setup.sh. That file used to install
# packages, build kernel modules WSL's kernel did not ship, coax them in with
# depmod, install a JDK, create the bench user and its directories, and then do
# this. All of that is baked into the guest image now - vm/build-image.sh does it
# once, under KVM, and every machine gets the result - and what remains is the one
# job that CANNOT be done in advance, because it depends on the project.
#
# The download is version-pinned to the project's own vendordep and re-checked on
# every launch, because a Phoenix upgrade with stale hardware natives on disk is a
# library set that either fails to load or, far worse, mismatches silently.
set -u

BENCH=/opt/bench
PROJECT="${1:?usage: natives.sh <project-dir>}"

ok()   { echo "   [ok]   $*"; }
info() { echo "   $*"; }
die()  { echo "   [FAIL] $*" >&2; exit 1; }

[ "$(id -u)" = "0" ] || die "must run as root"
[ -d "$PROJECT/vendordeps" ] || die "no vendordeps/ at $PROJECT - is that a WPILib project?"

# There must be exactly ONE Phoenix6 vendordep. This used to be `ls ... | head -1`,
# which took the alphabetically first of however many were there, and alphabetical
# order is not version order: '-' sorts before '.', so Phoenix6-26.50.0-alpha-1.json
# beats Phoenix6-26.50.0.json, and Phoenix6-25.4.0.json beats both. `ls` collation
# is locale-dependent besides, so it is not even a stable rule to reason about.
#
# Of the two places that resolve this glob, THIS is the one that must not guess.
# It chooses which version to download from CTRE and then writes
# $BENCH/hwnative/VERSION, the exact string run-robot.sh's drift gate compares
# against. That gate globs the same filenames through the same collation, so a
# wrong pick here does not trip it: the gate agrees with the mistake and reports a
# clean pass on natives that do not match the jar. Nor is this an install-time-only
# path - benchd runs this on every single launch. So it stops, exactly as the gate
# stops, and as run-bench.ps1 stops on two shadow jars.
vdn=0; vdj=""; vdlist=""
for f in "$PROJECT"/vendordeps/Phoenix6-*.json; do
  # nullglob is not set, so a pattern matching nothing arrives as the literal
  # pattern text. The -r test drops that, and counts only files we can really read.
  [ -r "$f" ] || continue
  vdn=$((vdn + 1)); vdj="$f"
  v="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$f" 2>/dev/null)"
  vdlist="$vdlist
            $(basename "$f")   version ${v:-UNREADABLE}   $(date -r "$f" '+%Y-%m-%d %H:%M' 2>/dev/null)"
done
if [ "$vdn" -gt 1 ]; then
  die "more than one Phoenix6 vendordep in $PROJECT/vendordeps:$vdlist
          Choosing between these by filename would decide on a coin flip which
          natives get downloaded AND what goes into $BENCH/hwnative/VERSION, which
          is the only thing run-robot.sh's drift gate has to compare against - so
          the wrong choice would be confirmed downstream rather than caught.
          Delete the stale one from your project's vendordeps/ and run again."
fi
[ -n "$vdj" ] || die "no Phoenix6 vendordep found in $PROJECT/vendordeps"

pver="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$vdj")" \
  || die "could not read version from $(basename "$vdj")"
maven="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["mavenUrls"][0].rstrip("/"))' "$vdj")"
info "Phoenix version $pver"

# Validate BOTH halves. A VERSION file next to only one of them would let
# run-robot.sh overlay a hardware Phoenix6 onto a simulation PhoenixTools.
# BENCH_FORCE_NATIVES makes -RefreshNatives mean what it says. Without it the
# switch refreshed only the WPILib side while these CTRE libraries stayed cached
# on a version STRING - so a re-published alpha (which is how alphas work) left
# you with hardware .so files that no longer matched the jar, and no way to say so.
if [ "${BENCH_FORCE_NATIVES:-0}" != "1" ] \
   && [ "$(cat $BENCH/hwnative/VERSION 2>/dev/null)" = "$pver" ] \
   && [ -r "$BENCH/hwnative/api-cpp/linux/x86-64/shared/libCTRE_Phoenix6.so" ] \
   && [ -r "$BENCH/hwnative/tools/linux/x86-64/shared/libCTRE_PhoenixTools.so" ]; then
  ok "hardware natives already present for $pver"
  exit 0
fi

info "fetching linuxx86-64 hardware natives from CTRE maven"
rm -rf "$BENCH/hwnative"; mkdir -p "$BENCH/hwnative"
cd "$BENCH/hwnative" || die "cannot cd $BENCH/hwnative"
for a in api-cpp tools; do
  curl -fsSL -o "$a.zip" "$maven/com/ctre/phoenix6/$a/$pver/$a-$pver-linuxx86-64.zip" \
    || die "download failed: $a $pver
          The guest reaches the network through QEMU's NAT, so this is the first
          thing to fail behind a proxy that intercepts TLS. Check that the version
          really exists at $maven, then try again."
  unzip -oq "$a.zip" -d "$a" || die "unzip failed: $a"
  rm -f "$a.zip"
done
# VERSION is written only once BOTH libraries are confirmed on disk - it is the
# marker run-robot.sh trusts, so it must never claim a partial fetch.
[ -r "$BENCH/hwnative/api-cpp/linux/x86-64/shared/libCTRE_Phoenix6.so" ] \
  || die "libCTRE_Phoenix6.so missing after extract (archive layout changed?)"
[ -r "$BENCH/hwnative/tools/linux/x86-64/shared/libCTRE_PhoenixTools.so" ] \
  || die "libCTRE_PhoenixTools.so missing after extract (archive layout changed?)"
echo "$pver" > "$BENCH/hwnative/VERSION"
chown -R frc:frc "$BENCH/hwnative"
ok "hardware natives staged for $pver"
