#!/bin/bash
# Brings up can0 from a USB-CAN adapter inside WSL. Run as root.
#
# WSL rebuilds /lib/modules as a fresh overlay on every boot (lowerdir=/modules),
# which silently wipes custom modules. This reinstalls them from the persistent
# store at /opt/bench/modules every time, so a `wsl --shutdown` costs nothing.
set -u

BENCH=/opt/bench
MODSTORE="${MODSTORE:-$BENCH/modules}"
BITRATE_CODE="${BITRATE_CODE:-s8}"        # s8 = 1 Mbit (FRC). s6 = 500k.
BITRATE_HZ="${BITRATE_HZ:-1000000}"
# Phoenix's Linux path opens ANY SocketCAN interface by name, so we name the
# interface after whatever bus string the project already uses. That means the
# team's source runs unmodified - no rewriting a hidden copy.
IFNAME="${1:-${IFNAME:-can0}}"
K="$(uname -r)"
KDST="/lib/modules/$K/kernel"

ok()   { echo "   [ok]   $*"; }
info() { echo "   $*"; }
warn() { echo "   [warn] $*"; }
die()  { echo "   [FAIL] $*" >&2; exit 1; }
step() { echo ""; echo "== $*"; }

[ "$(id -u)" = "0" ] || die "must run as root"

# This script is the only part that needs root, and root touching /opt/bench
# leaves root-owned files the (non-root) robot session then cannot overwrite -
# which surfaces later as stale native libraries rather than a permission error.
# On a trap so it also runs on the EARLY EXIT paths below (missing adapter,
# kernel mismatch), not only on success.
repair_ownership() {
  BENCH_USER="$(cat "$BENCH/BENCH_USER" 2>/dev/null || echo frc)"
  if id "$BENCH_USER" >/dev/null 2>&1; then
    chown -R "$BENCH_USER":"$BENCH_USER" "$BENCH" 2>/dev/null
  fi
}
trap repair_ownership EXIT

# ---------------------------------------------------------------- modules ---
step "kernel modules"
[ -d "$MODSTORE" ] || die "no module store at $MODSTORE - run setup first"

# A WSL kernel update changes uname -r and silently invalidates every module we
# built. Catch that here rather than as a confusing modprobe failure later.
STAGED_VM="$(modinfo -F vermagic "$MODSTORE/slcan.ko" 2>/dev/null | awk '{print $1}')"
if [ -n "$STAGED_VM" ] && [ "$STAGED_VM" != "$K" ]; then
  echo ""
  echo "   [FAIL] kernel changed underneath the bench."
  echo "          modules built for : $STAGED_VM"
  echo "          kernel running now: $K"
  echo "          WSL updated its kernel. Re-run setup.ps1 to rebuild the modules."
  exit 1
fi

install -d "$KDST/drivers/net/can/slcan" "$KDST/drivers/net/can/usb" \
           "$KDST/drivers/input/joystick" >/dev/null 2>&1
cp -f "$MODSTORE/slcan.ko"  "$KDST/drivers/net/can/slcan/"  2>/dev/null
cp -f "$MODSTORE/vcan.ko"   "$KDST/drivers/net/can/"        2>/dev/null
cp -f "$MODSTORE/vxcan.ko"  "$KDST/drivers/net/can/"        2>/dev/null
cp -f "$MODSTORE/gs_usb.ko" "$KDST/drivers/net/can/usb/"    2>/dev/null
cp -f "$MODSTORE/xpad.ko"   "$KDST/drivers/input/joystick/" 2>/dev/null
cp -f "$MODSTORE/joydev.ko" "$KDST/drivers/input/"          2>/dev/null
depmod -a
for m in can can_raw slcan evdev joydev hid usbhid xpad cdc_acm; do
  modprobe "$m" 2>/dev/null
done
modprobe slcan 2>/dev/null || die "slcan will not load - module/kernel mismatch"
ok "loaded (can, slcan, xpad, joydev, usbhid, cdc_acm)"

# ---------------------------------------------------------------- adapter ---
step "CAN adapter"
# An slcan can0 belongs to the tty line discipline and registers no
# rtnl_link_ops, so `ip link del` on it returns "Operation not supported" - it
# only disappears once slcand exits and closes the tty. Kill first, then WAIT
# for it to actually go, then delete anything non-slcan left over. Doing this in
# the other order leaves a stale can0 that makes the gs_usb probe below misfire.
pkill slcand 2>/dev/null
for _ in $(seq 20); do
  ip link show "$IFNAME" >/dev/null 2>&1 || break
  sleep 0.1
done
ip link del "$IFNAME" 2>/dev/null

# Two firmware families, two completely different bring-up paths:
#   candleLight / gs_usb  (1d50:606f) -> kernel netdev, configured over netlink
#   slcan       (16d0:117e)           -> CDC-ACM tty, driven by the slcand daemon
#
# Decide from the DRIVER, not from the presence of a can0 interface: `modprobe
# gs_usb` succeeds whether or not any gs_usb hardware is attached, so keying off
# the interface name would send an slcan adapter down the netlink path.
modprobe gs_usb 2>/dev/null
GS_IF=""
for n in /sys/bus/usb/drivers/gs_usb/*/net/*; do
  if [ -e "$n" ]; then GS_IF="$(basename "$n")"; break; fi
done

if [ -n "$GS_IF" ]; then
  info "gs_usb adapter detected (netdev $GS_IF)"
  ip link set "$GS_IF" down 2>/dev/null
  if [ "$GS_IF" != "$IFNAME" ]; then
    ip link set "$GS_IF" name "$IFNAME" || die "could not rename $GS_IF to $IFNAME"
  fi
  ip link set "$IFNAME" up type can bitrate "$BITRATE_HZ" || die "netlink bring-up failed"
  ok "$IFNAME up at $BITRATE_HZ via gs_usb"
else
  TTY=""
  for t in /dev/ttyACM0 /dev/ttyACM1 /dev/ttyACM2; do [ -e "$t" ] && TTY="$t" && break; done
  if [ -z "$TTY" ]; then
    echo ""
    echo "   [FAIL] no CAN adapter visible in WSL."
    echo "          Neither a gs_usb netdev nor a /dev/ttyACM* serial device is present."
    echo "          The adapter is probably still owned by Windows. From PowerShell:"
    echo "            usbipd list                      (find the adapter's BUSID)"
    echo "            usbipd attach --wsl --busid <n>"
    exit 1
  fi
  info "slcan adapter on $TTY"
  # slcand can lose a race with cdc_acm settling; one retry clears it.
  if ! slcand -o -c -"$BITRATE_CODE" "$TTY" "$IFNAME" 2>/dev/null; then
    warn "slcand failed, retrying"
    fuser -k "$TTY" 2>/dev/null; sleep 2
    slcand -o -c -"$BITRATE_CODE" "$TTY" "$IFNAME" || die "slcand failed twice on $TTY"
  fi
  sleep 0.5
  ip link set up "$IFNAME" || die "could not bring up $IFNAME"
  ok "$IFNAME up at $BITRATE_CODE via slcand"
fi

# ------------------------------------------------------------------- bus ----
step "bus check"
# Written for run-bench.ps1 to read. A bus with nothing on it still lets Phoenix
# report "CANbus Connected", so without this the smoke test happily prints PASS
# over a bench where no device is powered. Deleted FIRST: an absent report means
# "unknown", and callers must treat unknown as a failure rather than inherit a
# healthier session's result.
REPORT="$BENCH/bus-report"
rm -f "$REPORT"

COUNT=$(timeout 2 candump "$IFNAME" 2>/dev/null | wc -l)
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
printf 'frames=%s\ndevices=%s\n' "$COUNT" "$DEVICES" > "$REPORT" 2>/dev/null

# ---------------------------------------------------------------- joystick ---
step "input devices"
# Test for an actual joystick node, not the directory: /dev/input always exists
# under WSL2's devtmpfs, so `[ -d /dev/input ]` would never take the else branch
# and the friendly "no gamepad" message would be unreachable.
JS_PRESENT=0
for j in /dev/input/js*; do
  if [ -e "$j" ]; then JS_PRESENT=1; break; fi
done
if [ "$JS_PRESENT" = "1" ]; then
  # WSL creates these root:root 0600; the GUI runs as a normal user and needs them.
  chmod a+rw /dev/input/event* /dev/input/js* 2>/dev/null
  for d in /sys/class/input/js*; do
    [ -e "$d/device/name" ] && info "$(basename "$d"): $(cat "$d/device/name")"
  done
else
  info "no gamepad attached (optional)"
  info "to attach one:  controller.ps1 wsl"
fi

echo ""
ok "bench is up"
# ownership repair runs from the EXIT trap set at the top
