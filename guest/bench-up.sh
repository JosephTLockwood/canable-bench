#!/bin/bash
# Brings the CAN interface up inside the guest, and reports what answered on it.
# Run as root, by benchd, at the start of every session.
#
#   bench-up.sh <interface-name>
#
# WHAT USED TO BE HERE
#
# Most of this file. It began as a WSL script and carried the machinery that
# needed: reinstalling kernel modules on every boot, because WSL rebuilds
# /lib/modules as a fresh overlay and wipes anything custom; a vermagic check,
# because a WSL kernel update silently invalidates every module built for the
# last one; a gs_usb path for candleLight adapters, with a diagnosis for the
# can_rx_offload symbols Microsoft's can-dev does not export; and four virtual
# uinput gamepads for the Simulation GUI to enumerate.
#
# None of it applies to a guest whose kernel we choose. This one ships slcan,
# vcan and can-dev itself (vm/build-image.sh installs linux-modules-extra), the
# adapter is never a USB device here at all, and the gamepads come from the
# browser. What is left is the part that was always the point: hand the CAN
# console to slcand, and then say honestly whether anything is talking on it.
set -u

BENCH=/opt/bench
BITRATE_CODE="${BITRATE_CODE:-s8}"        # s8 = 1 Mbit (FRC). s6 = 500k.
# Phoenix's Linux path opens ANY SocketCAN interface by name, so we name the
# interface after whatever bus string the project already uses. That means the
# team's source runs unmodified - no rewriting a hidden copy.
IFNAME="${1:-${IFNAME:-can0}}"

ok()   { echo "   [ok]   $*"; }
info() { echo "   $*"; }
warn() { echo "   [warn] $*"; }
die()  { echo "   [FAIL] $*" >&2; exit 1; }
step() { echo ""; echo "== $*"; }

[ "$(id -u)" = "0" ] || die "must run as root"

# This script is the only part of a session that needs root, and root touching
# /opt/bench leaves root-owned files the (non-root) robot session then cannot
# overwrite - which surfaces later as stale native libraries rather than a
# permission error. On a trap so it also runs on the EARLY EXIT paths below, not
# only on success.
repair_ownership() {
  BENCH_USER="$(cat "$BENCH/BENCH_USER" 2>/dev/null || echo frc)"
  if id "$BENCH_USER" >/dev/null 2>&1; then
    chown -R "$BENCH_USER":"$BENCH_USER" "$BENCH" 2>/dev/null
  fi
}
trap repair_ownership EXIT

# ---------------------------------------------------------------- adapter ---
step "CAN adapter"
# The CANable is not a USB device in here. It stays plugged into WINDOWS, where
# it is a COM port on the in-box usbser driver, and vm\can-relay.ps1 copies its
# bytes into a virtio console the guest sees as /dev/hvc0. So there is no USB bus
# to enumerate and no driver to bind - but slcand does not care what kind of
# character device it is handed, and SocketCAN above it cannot tell the
# difference.
#
# BENCH_CAN_TTY is a promise the caller has to keep: nothing here can tell a CAN
# adapter from any other tty, so pointing it at the wrong device would drive slcan
# framing into whatever is on the other end. Only benchd sets it, and it sets it
# to the console the launcher created for exactly this.
CAN_TTY="${BENCH_CAN_TTY:-/dev/hvc0}"
[ -c "$CAN_TTY" ] || die "$CAN_TTY is not a character device.
          That is the console the CAN relay writes into, so without it there is
          no adapter here at all. Is the VM's virtio-serial console attached?
          From Windows:  vm\start-vm.ps1 -Status"

# An slcan interface belongs to the tty line discipline and registers no
# rtnl_link_ops, so `ip link del` on it returns "Operation not supported" - it
# only disappears once slcand exits and closes the tty. Kill first, then WAIT for
# it to actually go, then delete anything left over.
pkill slcand 2>/dev/null
for _ in $(seq 20); do
  ip link show "$IFNAME" >/dev/null 2>&1 || break
  sleep 0.1
done
ip link del "$IFNAME" 2>/dev/null

info "CAN console at $CAN_TTY (relayed from the host's COM port)"
# slcand can lose a race with the console settling; one retry clears it.
if ! slcand -o -c -"$BITRATE_CODE" "$CAN_TTY" "$IFNAME" 2>/dev/null; then
  warn "slcand failed, retrying"
  fuser -k "$CAN_TTY" 2>/dev/null; sleep 2
  slcand -o -c -"$BITRATE_CODE" "$CAN_TTY" "$IFNAME" || die "slcand failed twice on $CAN_TTY"
fi
sleep 0.5
ip link set up "$IFNAME" || die "could not bring up $IFNAME"
ok "$IFNAME up at $BITRATE_CODE via slcand on $CAN_TTY"

# ------------------------------------------------------------------- bus ----
step "bus check"
# Written for run-bench.ps1 to read. A bus with nothing on it still lets Phoenix
# report "CANbus Connected", so without this the smoke test happily prints PASS
# over a bench where no device is powered. Deleted FIRST: an absent report means
# "unknown", and callers must treat unknown as a failure rather than inherit a
# healthier session's result.
REPORT="$BENCH/bus-report"
rm -f "$REPORT"

# Sampled twice before a bus is called silent, and the second sample is not
# superstition: measured on a CANable that had just been plugged in, the first
# two-second window caught 0 frames on a bus that was carrying 372 in the very
# next run, with the same wiring and the same powered device. slcand has only
# just opened the adapter at this point, the host end of the relay has only just
# opened the COM port, and a device that was powered on alongside the adapter is
# still booting. All three settle in about a second.
#
# The cost of the retry is two seconds on a genuinely dead bus. The cost of not
# retrying is telling a student to go and check their wiring, 12 V and
# termination when every one of those was already right - which is the most
# expensive wrong answer this script can give.
COUNT=$(timeout 2 candump "$IFNAME" 2>/dev/null | wc -l)
if [ "$COUNT" -eq 0 ]; then
  info "frames in 2s: 0 - waiting a moment and sampling again"
  sleep 2
  COUNT=$(timeout 2 candump "$IFNAME" 2>/dev/null | wc -l)
fi
info "frames in 2s: $COUNT"
DEVICES=""
if [ "$COUNT" -eq 0 ]; then
  warn "bus is SILENT. Check: 12V to the device, CAN_H(yellow)/CAN_L(green) wiring,"
  warn "120 ohm termination, and that the device's status LED is lit."
else
  echo "   devices seen:"
  # gawk explicitly: strtonum() and and() are GNU extensions. Ubuntu's default
  # awk is mawk, where this fails with "function strtonum never defined" - and
  # with no set -e that failure would pass unnoticed, hiding the device list.
  if command -v gawk >/dev/null 2>&1; then
    DEVICES=$(timeout 1 candump "$IFNAME" 2>/dev/null | awk '{print $2}' | sort -u | gawk '
      { id = strtonum("0x" $0); dev = and(id, 63); seen[dev] = 1 }
      END { for (d in seen) print d }' | sort -n -u | tr '\n' ' ')
    for d in $DEVICES; do echo "     CAN ID $d"; done
  else
    warn "gawk missing - cannot decode device IDs (raw arbitration IDs follow)"
    timeout 1 candump "$IFNAME" 2>/dev/null | awk '{print "     " $2}' | sort -u | head -8
  fi
fi
# One line per field, identity FIRST: which bus this is about and which bring-up
# wrote it, before anything it counted. A report that cannot name its own bus is
# a number with no subject, and the reader then has to take the harness's word
# for what it means - which is the one thing every other gate here refuses to do.
# BENCH_RUN_ID comes from run-bench.ps1, one fresh value per invocation;
# ${BENCH_RUN_ID:-} because this script runs under set -u and can also be run by
# hand, where there is no session to name.
#
# The trailing space `tr` leaves on DEVICES is stripped here rather than left for
# the reader to trim off. benchd parses this file into the JSON /status returns,
# and the reader trims anyway, but what this file emits should be the value and
# not the value plus punctuation from how it was built.
#
# NOT `2>/dev/null` any more, and no longer allowed to fail. This file is the
# only evidence anywhere that a device answered on the wire: if it cannot be
# written, nothing downstream can tell a silent bus from an unrecorded one, and
# this script would otherwise carry on and print "bench is up" over it. Let the
# shell's own "No space left on device" through, and stop.
printf 'bus=%s\nrun=%s\nframes=%s\ndevices=%s\n' \
  "$IFNAME" "${BENCH_RUN_ID:-}" "$COUNT" "${DEVICES% }" > "$REPORT" \
  || die "could not write the bus report to $REPORT.
          Nothing after this point can tell whether a device answered on $IFNAME,
          so this bench must not be reported as up. Usually the guest disk is
          full - the natives and the staged library set are about 750 MB, and a
          Gradle cache another 700:  df -h /
          From Windows, throwing the guest disk away is cheap and costs nothing
          but the next run's extraction:  vm\\start-vm.ps1 -Reset"
# Then check that the one line run-bench.ps1 actually parses is in the shape it
# parses. Deliberately NOT a read-back proving the bytes reached the platter - it
# could not be: this grep is served from the same page cache the printf just
# filled, so a filesystem that only fails on flush is precisely the failure it
# would miss, and a check whose comment promises more than it delivers is worse
# than no check. What it does catch is a malformed COUNT. `wc -l` padding its
# output sails through the arithmetic test above, writes "frames= 350", and then
# misses the reader's ^frames=(\d+) - at which point the smoke test says the bus
# report could not be READ and sends somebody hunting for a missing file that is
# sitting right here. One grep settles it while the file is still in front of us.
grep -qE '^frames=[0-9]+$' "$REPORT" \
  || die "the bus report at $REPORT has no line reading frames=<digits>, which is
          the one line the launcher parses. The file is there but nothing can
          read it, so this bench must not be reported as up. cat -A shows the
          padding or stray carriage return that did it:  cat -A $REPORT"


echo ""
ok "bench is up"
