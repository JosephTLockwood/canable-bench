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

# An EMPTY store is not a broken install - it is what setup.sh leaves behind on
# a kernel that already ships slcan, vcan, gs_usb and joydev itself (Microsoft
# turned them on in the 6.18 WSL kernel). There is then nothing to reinstall
# after a boot, because nothing was ever added to the overlay.
if ls "$MODSTORE"/*.ko >/dev/null 2>&1; then
  # A WSL kernel update changes uname -r and silently invalidates every module we
  # built. Catch that here rather than as a confusing modprobe failure later.
  STAGED_VM="$(modinfo -F vermagic "$MODSTORE/slcan.ko" 2>/dev/null | awk '{print $1}')"
  if [ -n "$STAGED_VM" ] && [ "$STAGED_VM" != "$K" ]; then
    echo ""
    echo "   [FAIL] kernel changed underneath the bench."
    echo "          modules built for : $STAGED_VM"
    echo "          kernel running now: $K"
    echo "          WSL updated its kernel. Re-run setup.ps1."
    echo ""
    echo "          If the new kernel is 6.18 or later this gets SHORTER, not"
    echo "          longer: those ship the drivers, so setup has nothing to build."
    exit 1
  fi

  install -d "$KDST/drivers/net/can/slcan" "$KDST/drivers/net/can/usb" \
             "$KDST/drivers/net/can/dev" "$KDST/drivers/input/joystick" >/dev/null 2>&1
  cp -f "$MODSTORE/slcan.ko"   "$KDST/drivers/net/can/slcan/" 2>/dev/null
  cp -f "$MODSTORE/vcan.ko"    "$KDST/drivers/net/can/"       2>/dev/null
  # can-dev only exists in the store on a kernel whose own can-dev was built
  # without CONFIG_CAN_RX_OFFLOAD - ours exports the can_rx_offload_* symbols
  # gs_usb needs, and has to displace the stock one before gs_usb is loaded.
  cp -f "$MODSTORE/can-dev.ko" "$KDST/drivers/net/can/dev/"   2>/dev/null
  cp -f "$MODSTORE/gs_usb.ko"  "$KDST/drivers/net/can/usb/"   2>/dev/null
  cp -f "$MODSTORE/joydev.ko"  "$KDST/drivers/input/"         2>/dev/null
  depmod -a
  if [ -r "$MODSTORE/can-dev.ko" ]; then
    # Stock can-dev may already be resident from an earlier boot; the copy above
    # changes the file on disk but not what is loaded.
    rmmod can_dev 2>/dev/null
  fi
else
  ok "kernel ships its own CAN and joystick drivers - nothing to install"
fi
# No xpad any more. It existed to drive a PHYSICAL pad forwarded over usbipd,
# and the pads no longer cross the USB boundary at all - Windows reads them and
# streams the state to padd.py, which replays it through uinput.
#
# evdev is the one the sim needs. GLFW - which is what libhalsim_gui uses to read
# joysticks - scans /dev/input for names matching ^event[0-9]+$ and opens those;
# it has no joydev path at all. (The regex is visible in the shipped library:
# strings libhalsim_gui.so | grep event.) joydev stays anyway, because it is what
# creates the /dev/input/js* nodes that jstest and the checks below read, and
# those are how you confirm a pad's shape by hand.
for m in can can_raw slcan evdev joydev hid usbhid cdc_acm; do
  modprobe "$m" 2>/dev/null
done
modprobe slcan 2>/dev/null || die "slcan will not load - module/kernel mismatch"
ok "loaded (can, slcan, joydev, usbhid, cdc_acm)"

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

# BENCH_CAN_TTY short-circuits every bit of discovery below, and exists for the
# QEMU backend, where none of it can work. Inside the emulated guest the CANable
# is not a USB device at all: the adapter stays plugged into WINDOWS, and its COM
# port is relayed byte for byte into a virtio console the guest sees as
# /dev/hvc0. There is no USB bus to enumerate, no gs_usb driver that could bind
# to anything, and no /dev/ttyACM* to find - but slcand does not care what kind
# of character device it is handed, so the slcan path below works unchanged once
# it is told where to look.
#
# Set, it is also a promise the caller has to keep: nothing here can tell a CAN
# adapter from any other tty, so pointing this at the wrong device would drive
# slcan framing into whatever is on the other end. Only the launcher sets it, and
# it sets it to the console it created for exactly this.
CAN_TTY="${BENCH_CAN_TTY:-}"
if [ -n "$CAN_TTY" ]; then
  [ -c "$CAN_TTY" ] || die "BENCH_CAN_TTY=$CAN_TTY is not a character device.
          That is the console the CAN relay writes into, so without it there is
          no adapter here at all. Is the VM's virtio-serial console attached?"
  info "CAN console at $CAN_TTY (relayed from the host's COM port)"
  if ! slcand -o -c -"$BITRATE_CODE" "$CAN_TTY" "$IFNAME" 2>/dev/null; then
    warn "slcand failed, retrying"
    fuser -k "$CAN_TTY" 2>/dev/null; sleep 2
    slcand -o -c -"$BITRATE_CODE" "$CAN_TTY" "$IFNAME" || die "slcand failed twice on $CAN_TTY"
  fi
  sleep 0.5
  ip link set up "$IFNAME" || die "could not bring up $IFNAME"
  ok "$IFNAME up at $BITRATE_CODE via slcand on $CAN_TTY"
fi

# Two firmware families, two completely different bring-up paths:
#   candleLight / gs_usb  (1d50:606f) -> kernel netdev, configured over netlink
#   slcan       (16d0:117e)           -> CDC-ACM tty, driven by the slcand daemon
#
# Decide from the DRIVER, not from the presence of a can0 interface: `modprobe
# gs_usb` succeeds whether or not any gs_usb hardware is attached, so keying off
# the interface name would send an slcan adapter down the netlink path.
# NOT 2>/dev/null any more. This swallowed a real failure: on a 6.6 WSL kernel,
# a gs_usb.ko built here calls can_rx_offload_* symbols that Microsoft's own
# can-dev.ko does not export, so the load fails with eight "Unknown symbol"
# lines - and the silence meant a candleLight adapter simply never appeared,
# reported downstream as "no CAN adapter" with nothing pointing at the cause.
if [ -z "$CAN_TTY" ] && ! modprobe gs_usb 2>/tmp/bench-gs_usb.err; then
  if grep -q 'can_rx_offload' /tmp/bench-gs_usb.err 2>/dev/null \
     || dmesg 2>/dev/null | tail -40 | grep -q 'gs_usb: Unknown symbol can_rx_offload'; then
    warn "gs_usb will not load on this kernel: its can-dev has no CONFIG_CAN_RX_OFFLOAD."
    warn "candleLight/gs_usb adapters (1d50:606f) cannot work until that is fixed."
    warn "Re-run setup.ps1 - it now builds a matching can-dev - or update WSL,"
    warn "whose 6.18 kernel ships a gs_usb that loads."
  else
    warn "gs_usb did not load: $(tr -d '\n' < /tmp/bench-gs_usb.err 2>/dev/null)"
  fi
  warn "An slcan-firmware adapter (16d0:117e) is unaffected and still works."
fi
rm -f /tmp/bench-gs_usb.err
GS_IF=""
if [ -z "$CAN_TTY" ]; then
  for n in /sys/bus/usb/drivers/gs_usb/*/net/*; do
    if [ -e "$n" ]; then GS_IF="$(basename "$n")"; break; fi
  done
fi

if [ -n "$CAN_TTY" ]; then
  : # already up, above - fall through to the bus check
elif [ -n "$GS_IF" ]; then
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
# One line per field, identity FIRST: which bus this is about and which bring-up
# wrote it, before anything it counted. A report that cannot name its own bus is
# a number with no subject, and the reader then has to take the harness's word
# for what it means - which is the one thing every other gate here refuses to do.
# BENCH_RUN_ID comes from run-bench.ps1, one fresh value per invocation;
# ${BENCH_RUN_ID:-} because this script runs under set -u and can also be run by
# hand, where there is no session to name.
#
# The trailing space `tr` leaves on DEVICES is stripped here rather than left for
# the reader to .Trim() off. The reader still trims - it has a possible \r to
# worry about, coming back through wsl.exe - but what this file emits should be
# the value, not the value plus punctuation from how it was built.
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
          so this bench must not be reported as up. Usually the WSL disk is full:
          wsl -d Ubuntu-24.04 -- df -h /"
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
          the one line run-bench.ps1 parses. The file is there but nothing can
          read it, so this bench must not be reported as up. cat -A shows the
          padding or stray carriage return that did it:
          wsl -d Ubuntu-24.04 -- cat -A $REPORT"

# ------------------------------------------------------------ virtual pads ---
# The gamepads no longer cross the USB boundary at all. Windows reads them with
# XInput and streams the state to padd.py, which replays it into uinput devices
# here. That removes both UAC prompts, the unplug/replug dance and the xpad
# module - and it closes the enumeration race, because the pads can be made to
# exist BEFORE the sim starts rather than having to appear during it.
#
# Kill any previous daemon first, exactly as slcand is handled above: a stale
# padd from a killed session still holds /dev/uinput and port 9877, and the
# symptom would be a pad that never moves with nothing saying why. The bracketed
# pattern is not decoration - a bare `pkill -f padd.py` can match its own wrapper.
#
# Then WAIT for it to actually go, for the same reason the slcand kill above
# does. SIGTERM starts an orderly unwind in padd.py - centre every pad, destroy
# every device - and until that finishes the old process still holds the
# listening socket. SO_REUSEADDR does not help against a socket that is still
# being listened on, so racing it turns into "Address already in use" from a new
# daemon, which reads as a pad that never appeared. The wait grew teeth when the
# daemon grew pads: there are now up to four devices to tear down, not one.
pkill -f '[p]add.py' 2>/dev/null
for _ in $(seq 30); do
  pgrep -f '[p]add.py' >/dev/null 2>&1 || break
  sleep 0.1
done
modprobe uinput 2>/dev/null
if [ -e /dev/uinput ]; then
  # It arrives root-owned 0600. The bench user is already in the `input` group
  # (setup.sh puts it there), so granting the group is enough and nothing has to
  # run a network-listening daemon as root just to open a device node.
  chgrp input /dev/uinput 2>/dev/null
  chmod 660 /dev/uinput 2>/dev/null
fi

# How many pads to create. run-bench.ps1 counts the occupied XInput slots on the
# Windows side and passes the answer here, because index N is XInput slot N and
# only Windows can see which slots those are.
#
# BENCH_PAD=1 is still honoured, and means one pad. It was the old flag, it is
# what a note or a hand-run from before this change will say, and taking it as
# "the number of pads is one" costs a line and keeps those working.
PAD_COUNT="${BENCH_PADS:-}"
if [ -z "$PAD_COUNT" ]; then
  PAD_COUNT=0
  [ "${BENCH_PAD:-0}" = "1" ] && PAD_COUNT=1
fi
# A bad count means no pads, loudly - not a dead bench. run-bench.ps1 validates
# this before it ever gets here, so reaching this is a hand-run typo, and taking
# the CAN bus down over a gamepad would be the wrong trade. What it must not do
# is quietly create some other number of pads than the one asked for.
case "$PAD_COUNT" in
  ''|*[!0-9]*)
    warn "BENCH_PADS='$PAD_COUNT' is not a whole number of pads - creating none."
    PAD_COUNT=0 ;;
esac
if [ "$PAD_COUNT" -gt 4 ]; then
  warn "BENCH_PADS=$PAD_COUNT, but XInput has four slots and that is the most"
  warn "Windows could ever feed - creating none rather than guessing."
  PAD_COUNT=0
fi

if [ "$PAD_COUNT" -gt 0 ]; then
  step "virtual gamepads"
  if [ ! -e /dev/uinput ]; then
    warn "no /dev/uinput - the uinput module did not load, so there are no pads."
    warn "the bench will still run, but joystick bindings will do nothing."
  else
    PAD_USER="$(cat "$BENCH/BENCH_USER" 2>/dev/null || echo frc)"
    READY="$BENCH/padd.ready"
    # Deleted FIRST, and for the same reason the bus report is: an absent file
    # means "unknown", and a leftover from a previous session must not be able to
    # answer for this one. It is checked for the count as well as for existence,
    # so a stale file from a two-pad session cannot pass a three-pad bring-up.
    rm -f "$BENCH/padd.log" "$READY"
    su -s /bin/bash -c "setsid python3 $BENCH/padd.py --pads $PAD_COUNT --ready-file $READY --verbose </dev/null >$BENCH/padd.log 2>&1 &" "$PAD_USER"
    # Wait for the DEVICES, not for a fixed number of milliseconds. The sim
    # enumerates joysticks once, at startup, so "probably ready by now" is the
    # one thing this cannot afford to be.
    #
    # The daemon is the thing that knows, so it is the thing asked: it writes the
    # ready file only after every one of its devices has a /dev/input/event node
    # the kernel will answer for. Counting js* nodes here would be a guess by
    # comparison - it cannot tell our devices from anything else that happens to
    # be plugged in, and it is the wrong node besides, since GLFW (and so the
    # Simulation GUI) reads event*, not js*.
    PAD_OK=0
    for _ in $(seq 150); do
      [ "$(cat "$READY" 2>/dev/null)" = "$PAD_COUNT" ] && PAD_OK=1 && break
      sleep 0.1
    done
    if [ "$PAD_OK" = "1" ]; then
      # The daemon logged one line per pad naming its nodes; repeat them here so
      # the operator sees which pad is which without opening the log.
      grep -E '^   pad [0-9]' "$BENCH/padd.log" 2>/dev/null
      ok "$PAD_COUNT virtual pad(s) up, waiting for Windows on 127.0.0.1:9877"
      info "XInput slot N on Windows drives Joystick[N] in the sim"
    else
      warn "padd.py did not report $PAD_COUNT ready pad(s) - see $BENCH/padd.log"
      warn "the bench will still run, but joystick bindings will do nothing."
    fi
  fi
fi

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
elif [ "$PAD_COUNT" -gt 0 ]; then
  # Asked for pads and got none. The section above has already said why in more
  # detail; this is here so the device list does not read as if none were wanted.
  warn "no joystick nodes, but $PAD_COUNT pad(s) were asked for - see $BENCH/padd.log"
else
  info "no gamepad (optional)"
  # NOT "run-bench.ps1 -Controller". That flag is a no-op kept only so older
  # notes still run, so telling somebody to add it is telling them to do nothing
  # and then wonder why. Pads are on by DEFAULT, so something turned them off -
  # and there are two somethings now, which is why this no longer names one. It
  # used to say "this run passed -NoController", which became a small lie the day
  # -TunerOnly started asking for no pads: that mode has no robot program and so
  # nothing that could ever read a joystick.
  info "pads are streamed in by default - this run asked for none"
fi

echo ""
ok "bench is up"
# ownership repair runs from the EXIT trap set at the top
