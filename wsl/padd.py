#!/usr/bin/env python3
"""Virtual Xbox gamepads inside WSL, fed from Windows over TCP.

Run by bench-up.sh / run-bench.ps1; not normally started by hand.

    padd.py [--port 9877] [--pads 1..4] [--ready-file PATH] [--verbose]

WHY THIS EXISTS

The old route handed the physical pad to WSL with usbipd: two UAC prompts, an
unplug/replug dance the first time, a kernel module (xpad) we build ourselves,
and the pad unusable on Windows for as long as the bench was up. None of that is
needed. Windows can read the pad perfectly well; only the STATE has to cross the
boundary. So Windows reads it with XInput and streams it here, and this daemon
replays it into uinput devices that Linux cannot tell from real controllers.

That also fixes an ordering trap for free. The Simulation GUI enumerates
joysticks once, at startup, and WSL does not deliver hotplug events reliably, so
a pad that appeared late was invisible until the sim was restarted. Virtual pads
can be created BEFORE the robot launches, every time.

FOUR PADS, ONE SOCKET

--pads N creates N devices, and every packet carries the index it is for. There
is exactly one TCP connection for all of them, and that is a deliberate choice
over one port per pad:

  * There is only ever ONE sender. pad-bridge.ps1 polls all four XInput slots in
    a single loop, so four sockets would not isolate anything - the failure that
    matters is "Windows stopped talking", and that takes every pad with it
    however many sockets are open. Four sockets would only mean four accept
    loops, four read timeouts and four ways to be half-connected, all of which
    would have to agree before the neutral-on-disconnect guarantee below meant
    anything.
  * One socket makes that guarantee atomic. The link drops, every pad centres,
    in one place, on one path.

INDEX N IS XINPUT SLOT N

The index in the packet is the Windows XInput slot number, not a position in a
compacted list of the pads that happen to be plugged in. That is what makes the
mapping stable: unplug the pad driving Joystick[1] mid-session and Joystick[2]
keeps being Joystick[2], instead of every student above the hole silently
sliding down one. It also means a pad that comes back on the slot it left
resumes driving the same joystick with nothing to re-do.

The cost is that a gap in the slots (pads in XInput 0 and 2, nothing in 1)
leaves a device in the middle that nothing drives. run-bench.ps1 says so when it
sees one; the alternative renumbers people mid-session, which is worse.

WHAT THEY PRETEND TO BE

Wired Xbox 360 controllers: BUS_USB, vendor 0x045e, product 0x028e, version
0x0114. That identity is not cosmetic. GLFW - which is what the Simulation GUI
uses to read joysticks - builds the SDL controller-database key straight out of
those four numbers and nothing else:

    bus 0003  vendor 045e  product 028e  version 0114
      -> 030000005e0400008e02000014010000   "Xbox 360 Controller"

which is why each pad's NAME below can carry its index without disturbing
anything: the name only reaches that key when one of the four numbers is zero,
and none of ours is. (The same conclusion is readable off the GUID itself -
every byte of it is accounted for by the four ids.) Identify as anything else
and the sim sees an anonymous joystick with the axes in whatever order the
kernel happened to report them.

For the same reason the control set below is the FULL xpad layout, including
BTN_MODE (the guide button) and the D-pad hat, even though the bench never sends
them. joydev numbers buttons in ascending event-code order, so a missing code
does not leave a hole - it shifts every button above it down by one, and an SDL
mapping written for a real pad then reads B where it wanted A. Emitting the whole
layout costs two lines and removes that entire class of bug.

NO EXTRA PACKAGES

ctypes, fcntl and struct only. python3-evdev would be tidier, but it is not in
the distro and adding it to setup.sh's apt list buys one import at the cost of a
package that must resolve on every machine this is ever set up on. The uinput
ABI used here is the old UI_DEV_CREATE path, which is stable, ancient, and needs
no library at all.
"""

import argparse
import fcntl
import os
import signal
import socket
import struct
import time

# ---------------------------------------------------------------- uinput ABI --
# Verified working on this distro's kernel. These are the old-API ioctls; the
# newer UI_DEV_SETUP path needs a struct that has changed shape across releases,
# and buys nothing here.
UI_DEV_CREATE = 0x5501
UI_DEV_DESTROY = 0x5502
UI_SET_EVBIT = 0x40045564
UI_SET_KEYBIT = 0x40045565
UI_SET_ABSBIT = 0x40045567

EV_SYN, EV_KEY, EV_ABS = 0, 1, 3
SYN_REPORT = 0
BUS_USB = 0x03

# The full wired-X360 button set, in ascending code order, which is also the
# order joydev will number them.
BTN_A, BTN_B, BTN_X, BTN_Y = 0x130, 0x131, 0x133, 0x134
BTN_TL, BTN_TR = 0x136, 0x137
BTN_SELECT, BTN_START, BTN_MODE = 0x13A, 0x13B, 0x13C
BTN_THUMBL, BTN_THUMBR = 0x13D, 0x13E
BUTTONS = [BTN_A, BTN_B, BTN_X, BTN_Y, BTN_TL, BTN_TR,
           BTN_SELECT, BTN_START, BTN_MODE, BTN_THUMBL, BTN_THUMBR]

# Sticks and triggers. xpad reports triggers as ABS_Z / ABS_RZ with a 0..255
# range and the sticks as signed 16-bit; matching those ranges matters because
# SDL scales by the range the device advertises, not by what it receives.
ABS_X, ABS_Y, ABS_Z = 0x00, 0x01, 0x02
ABS_RX, ABS_RY, ABS_RZ = 0x03, 0x04, 0x05
ABS_HAT0X, ABS_HAT0Y = 0x10, 0x11

STICK_MIN, STICK_MAX, STICK_FLAT = -32768, 32767, 128
TRIG_MIN, TRIG_MAX = 0, 255
HAT_MIN, HAT_MAX = -1, 1

# code -> (min, max, fuzz, flat)
AXES = {
    ABS_X: (STICK_MIN, STICK_MAX, 16, STICK_FLAT),
    ABS_Y: (STICK_MIN, STICK_MAX, 16, STICK_FLAT),
    ABS_Z: (TRIG_MIN, TRIG_MAX, 0, 0),
    ABS_RX: (STICK_MIN, STICK_MAX, 16, STICK_FLAT),
    ABS_RY: (STICK_MIN, STICK_MAX, 16, STICK_FLAT),
    ABS_RZ: (TRIG_MIN, TRIG_MAX, 0, 0),
    ABS_HAT0X: (HAT_MIN, HAT_MAX, 0, 0),
    ABS_HAT0Y: (HAT_MIN, HAT_MAX, 0, 0),
}

# struct uinput_user_dev: char name[80]; struct input_id {u16 bustype, vendor,
# product, version}; u32 ff_effects_max; s32 absmax[64], absmin[64], absfuzz[64],
# absflat[64]. ABS_CNT is 64 on every kernel this will meet.
ABS_CNT = 64
UINPUT_USER_DEV = "80sHHHHi" + ("i" * ABS_CNT * 4)

# struct input_event on x86-64: struct timeval {long sec; long usec;} then
# u16 type, u16 code, s32 value.
INPUT_EVENT = "llHHi"

# XInput has four slots and no more, so four is the whole of what the Windows
# side can ever feed. The Simulation GUI has six DriverStation joystick slots,
# but the extra two could only ever hold a device nothing drives.
MAX_PADS = 4

# The index goes in the NAME, so the sim's "System Joysticks" list says which
# device is which without anybody having to count rows. Safe because the
# controller database is keyed on the four ids above and not on this - see the
# module docstring. Kept recognisable as an Xbox pad for the student who was
# told to look for one.
PAD_NAME_FMT = "canable-bench pad %d (Xbox 360 Controller)"


def _ioctl(fd, request, arg):
    fcntl.ioctl(fd, request, arg)


def _ui_get_sysname(fd):
    """The kernel's own name for the device just created, e.g. 'input7'.

    UI_GET_SYSNAME is _IOC(_IOC_READ, 'U', 44, len), and _IOC packs as
    (dir << 30) | (size << 16) | (type << 8) | nr - so with a 64-byte buffer
    that is 0x80000000 | (64 << 16) | (0x55 << 8) | 44.

    It is how a pad finds its own /dev/input nodes instead of assuming that the
    Nth device created is jsN. Purely a convenience: everything below degrades
    to "no node names to print" if the ioctl is not there, and nothing depends
    on the answer except the readiness wait, which has its own timeout.
    """
    length = 64
    request = 0x80000000 | (length << 16) | (0x55 << 8) | 44
    buf = bytearray(length)
    try:
        fcntl.ioctl(fd, request, buf)
    except (OSError, OverflowError, ValueError):
        return None
    name = buf.split(b"\x00")[0].decode("ascii", "replace")
    return name or None


class VirtualPad:
    """A uinput device that presents as a wired Xbox 360 controller."""

    def __init__(self, index, name=None):
        self.index = index
        self.name = name if name is not None else (PAD_NAME_FMT % index)
        self.fd = None
        self.sysname = None
        self.event_node = None
        self.js_node = None

    def open(self):
        try:
            self.fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
        except FileNotFoundError:
            raise SystemExit(
                "   [FAIL] /dev/uinput does not exist.\n"
                "          The uinput module is not loaded. bench-up.sh normally\n"
                "          does this; by hand it is:\n"
                "            wsl -d Ubuntu-24.04 -u root -- modprobe uinput")
        except PermissionError:
            raise SystemExit(
                "   [FAIL] cannot open /dev/uinput for writing.\n"
                "          It is root-owned 0600 by default. bench-up.sh grants the\n"
                "          bench user access on every bring-up; run run-bench.ps1\n"
                "          rather than starting this by hand.")

        _ioctl(self.fd, UI_SET_EVBIT, EV_KEY)
        _ioctl(self.fd, UI_SET_EVBIT, EV_ABS)
        _ioctl(self.fd, UI_SET_EVBIT, EV_SYN)
        for code in BUTTONS:
            _ioctl(self.fd, UI_SET_KEYBIT, code)
        for code in AXES:
            _ioctl(self.fd, UI_SET_ABSBIT, code)

        absmax = [0] * ABS_CNT
        absmin = [0] * ABS_CNT
        absfuzz = [0] * ABS_CNT
        absflat = [0] * ABS_CNT
        for code, (lo, hi, fuzz, flat) in AXES.items():
            absmin[code], absmax[code] = lo, hi
            absfuzz[code], absflat[code] = fuzz, flat

        payload = struct.pack(
            UINPUT_USER_DEV,
            self.name.encode("utf-8")[:79],
            BUS_USB, 0x045E, 0x028E, 0x0114,
            0,
            *(absmax + absmin + absfuzz + absflat))
        os.write(self.fd, payload)
        _ioctl(self.fd, UI_DEV_CREATE, 0)
        self.sysname = _ui_get_sysname(self.fd)

    def find_nodes(self):
        """Fill in event_node / js_node from sysfs, if the sysname is known."""
        if not self.sysname:
            return
        base = "/sys/class/input/%s" % self.sysname
        try:
            entries = os.listdir(base)
        except OSError:
            return
        for entry in sorted(entries):
            if entry.startswith("event") and self.event_node is None:
                self.event_node = entry
            elif entry.startswith("js") and self.js_node is None:
                self.js_node = entry

    def wait_for_event_node(self, timeout=3.0):
        """Block until the device is actually readable, or the timeout expires.

        The event node is the one that matters: GLFW - and so the Simulation GUI
        - scans /dev/input for names matching ^event[0-9]+$ and reads those. The
        js node is joydev's, which is what jstest and anything else on the old
        joystick API want; it is reported but not waited on.

        Three seconds is per device and this is called once per pad, so four pads
        can spend twelve. bench-up.sh waits fifteen for the ready file, and that
        ordering is deliberate: the caller must not give up while this is still
        working, or it reports a missing pad that was about to arrive. Nodes
        appear in milliseconds in practice; the margin is for a cold first boot.

        time.monotonic(), not time.time(): WSL2 resyncs CLOCK_REALTIME against
        the host and it steps BACKWARDS by whole seconds, which is exactly how a
        deadline built on it turns into a hang. run-robot.sh reads /proc/uptime
        for the same reason.
        """
        if not self.sysname:
            # No sysname, no way to ask. Give udev the same fixed settle the
            # single-pad version always used, and carry on.
            time.sleep(0.3)
            return False
        deadline = time.monotonic() + timeout
        while True:
            self.find_nodes()
            if self.event_node and os.path.exists("/dev/input/" + self.event_node):
                return True
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.05)

    def describe(self):
        nodes = []
        if self.event_node:
            nodes.append("/dev/input/" + self.event_node)
        if self.js_node:
            nodes.append("/dev/input/" + self.js_node)
        where = " ".join(nodes) if nodes else "(nodes not identified)"
        return "pad %d  %-28s %s" % (self.index, where, self.name)

    def emit(self, etype, code, value):
        # A zero timeval is normal for synthetic events; the kernel stamps them.
        if self.fd is None:
            return
        os.write(self.fd, struct.pack(INPUT_EVENT, 0, 0, etype, code, int(value)))

    def sync(self):
        self.emit(EV_SYN, SYN_REPORT, 0)

    def neutral(self):
        """Centre everything. Called before the first packet and on every
        disconnect - see the comment at the call site; this is the safety
        property the whole daemon turns on."""
        if self.fd is None:
            return
        for code, (lo, hi, _f, _fl) in AXES.items():
            if code in (ABS_Z, ABS_RZ):
                self.emit(EV_ABS, code, TRIG_MIN)     # triggers released
            elif code in (ABS_HAT0X, ABS_HAT0Y):
                self.emit(EV_ABS, code, 0)
            else:
                self.emit(EV_ABS, code, 0)            # sticks centred
        for code in BUTTONS:
            self.emit(EV_KEY, code, 0)
        self.sync()

    def close(self):
        if self.fd is not None:
            try:
                _ioctl(self.fd, UI_DEV_DESTROY, 0)
            except OSError:
                pass
            os.close(self.fd)
            self.fd = None


class PadSet:
    """The N pads, and the two operations that must never half-happen.

    Every loop in here catches per pad and keeps going. That is the whole reason
    this is a class rather than a list at the call sites: a bare
    `for pad in pads: pad.neutral()` stops at the first pad whose write fails,
    and the pads after it - which are fine, and may well be holding a trigger -
    are then never centred at all. One dead device must not be able to strand
    the others at full throttle.
    """

    def __init__(self, count):
        self.pads = [VirtualPad(i) for i in range(count)]

    def __len__(self):
        return len(self.pads)

    def __getitem__(self, i):
        return self.pads[i]

    def open_all(self):
        try:
            for pad in self.pads:
                pad.open()
        except BaseException:
            # Half-created is not a state to leave behind: the devices already
            # made would outlive this process as joysticks nothing feeds, and
            # the sim would enumerate them.
            self.close_all()
            raise

    def neutral_all(self):
        failed = []
        for pad in self.pads:
            try:
                pad.neutral()
            except OSError as exc:
                failed.append((pad.index, exc))
        for index, exc in failed:
            # Unconditional, not behind --verbose. A pad that could not be
            # centred is the one event in this file that must never be quiet:
            # on this bench leftTrigger is arm.runFast(), which is 6 V.
            print("   [FAIL] pad %d could NOT be centred: %s" % (index, exc),
                  flush=True)
        return not failed

    def close_all(self):
        for pad in self.pads:
            try:
                pad.close()
            except OSError:
                pass


# ------------------------------------------------------------- wire format --
# One fixed-size little-endian packet per pad per update, so a partial read can
# never be mistaken for a complete one:
#   magic 'CBP2' | u8 pad | u16 buttons | s16 lx, ly, rx, ry | u8 lt, rt
#                                                            | u8 hatx, haty
# The hat bytes carry -1..1 biased by 1 (0,1,2) to keep the struct unsigned.
#
# The magic is CBP2, not CBP1. The pad byte changed the layout, and a version
# that still said CBP1 would let an old bridge - a stale checkout, half an
# update - stream 18-byte packets into a reader expecting 19 and have them parse
# as plausible garbage on a device wired to a motor. Both directions now fail
# the magic check instead, which drops the connection and centres every pad.
PACKET = "<4sBHhhhhBBBB"
PACKET_SIZE = struct.calcsize(PACKET)
MAGIC = b"CBP2"

if PACKET_SIZE != 19:
    # pad-bridge.ps1 builds the packet by hand at fixed byte offsets and cannot
    # ask struct what it thinks the size is. If the two ever disagree the symptom
    # is a pad driven by misaligned bytes, so it is worth one line here to make
    # it a refusal to start instead.
    raise SystemExit("   [FAIL] wire packet is %d bytes, not 19 - padd.py and "
                     "pad-bridge.ps1 no longer agree" % PACKET_SIZE)

# Bit order in the u16, chosen to match the BUTTONS list above index for index,
# so neither side has to carry a translation table.
#   0 A, 1 B, 2 X, 3 Y, 4 LB, 5 RB, 6 Back, 7 Start, 8 Guide, 9 LS, 10 RS


def read_index(packet, count):
    """Validate a packet's header and return which pad it is for."""
    magic = packet[:4]
    if magic != MAGIC:
        # Do not try to resynchronise by hunting for the magic in the stream. A
        # desynchronised sender is a bug on the Windows side, and quietly
        # re-aligning would replay whatever garbage happened to align - on a
        # device wired to a motor. Drop the connection and re-centre.
        raise ConnectionError("bad magic %r - sender out of step" % (magic,))
    index = packet[4]
    if index >= count:
        # Same class of fault, same answer. The bridge is told how many pads
        # exist and addresses them by XInput slot; an index past the end means
        # the two sides disagree about the shape of the session, and guessing
        # which pad was meant is not a thing to do to a motor.
        raise ConnectionError(
            "packet for pad %d but only %d pad(s) exist - "
            "the bridge and this daemon disagree" % (index, count))
    return index


def apply_packet(pad, packet):
    (_magic, _index, buttons, lx, ly, rx, ry,
     lt, rt, hatx, haty) = struct.unpack(PACKET, packet)
    for i, code in enumerate(BUTTONS):
        pad.emit(EV_KEY, code, 1 if (buttons >> i) & 1 else 0)
    pad.emit(EV_ABS, ABS_X, lx)
    pad.emit(EV_ABS, ABS_Y, ly)
    pad.emit(EV_ABS, ABS_RX, rx)
    pad.emit(EV_ABS, ABS_RY, ry)
    pad.emit(EV_ABS, ABS_Z, lt)
    pad.emit(EV_ABS, ABS_RZ, rt)
    pad.emit(EV_ABS, ABS_HAT0X, hatx - 1)
    pad.emit(EV_ABS, ABS_HAT0Y, haty - 1)
    pad.sync()


def serve(pads, port, verbose):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    # 127.0.0.1 only. WSL2's localhost relay forwards Windows -> here on TCP, and
    # binding the wildcard would additionally expose the pads on the VM's routable
    # address for anything else on the machine's network to drive.
    srv.bind(("127.0.0.1", port))
    srv.listen(1)
    print("   [ok]   %d virtual pad(s) ready, listening on 127.0.0.1:%d"
          % (len(pads), port), flush=True)

    while True:
        conn, _addr = srv.accept()
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        # If Windows goes away without closing (a killed terminal, a suspended
        # host) the socket would otherwise sit readable-never and the pads would
        # hold whatever they were last sent. A read timeout turns that into a
        # disconnect, which re-centres. See the neutral_all() call below.
        conn.settimeout(2.0)
        if verbose:
            print("   windows connected", flush=True)
        buf = b""
        try:
            while True:
                try:
                    chunk = conn.recv(4096)
                except socket.timeout:
                    raise ConnectionError("no packet for 2 s")
                if not chunk:
                    break
                buf += chunk
                whole = len(buf) // PACKET_SIZE
                if not whole:
                    continue
                # Only ever apply whole packets, and only the most recent one
                # FOR EACH PAD: if we are behind, replaying the backlog would
                # walk the sticks through stale positions instead of jumping to
                # the current one.
                #
                # Per pad, and not "the last packet in the buffer" as the
                # single-pad version could get away with. The bridge writes all
                # N pads in one go, so the tail of any backlog is always the
                # highest-numbered pad - keeping only that one would freeze
                # every other pad for as long as the reader stayed behind, which
                # is a stuck stick rather than a lagging one.
                latest = {}
                for k in range(whole):
                    packet = buf[k * PACKET_SIZE:(k + 1) * PACKET_SIZE]
                    latest[read_index(packet, len(pads))] = packet
                buf = buf[whole * PACKET_SIZE:]
                for index in sorted(latest):
                    apply_packet(pads[index], latest[index])
        except (ConnectionError, OSError) as exc:
            if verbose:
                print("   windows disconnected (%s)" % exc, flush=True)
        finally:
            try:
                conn.close()
            except OSError:
                pass
            # THE SAFETY PROPERTY. A dropped connection must not leave the robot
            # holding the last thing it was told. In this project leftTrigger is
            # bound to arm.runFast(), which is 6 V on a real arm: a pad frozen
            # mid-pull with the terminal closed would keep commanding it. Centre
            # EVERY pad the moment Windows stops talking, every time, on every
            # exit path out of the loop above - one socket carries all of them,
            # so one drop means all of them are stale, not only the one whose
            # packet happened to be in flight.
            pads.neutral_all()
            if verbose:
                print("   all %d pad(s) re-centred" % len(pads), flush=True)


def main():
    ap = argparse.ArgumentParser(description="virtual Xbox pads fed from Windows over TCP")
    ap.add_argument("--port", type=int, default=9877)
    ap.add_argument("--pads", type=int, default=1,
                    help="how many pads to create, 1..%d. Index N is XInput "
                         "slot N on the Windows side." % MAX_PADS)
    ap.add_argument("--ready-file", default="",
                    help="write the pad count here once every device is readable, "
                         "and delete it on the way out. bench-up.sh waits on this "
                         "rather than on a line of log prose.")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    if not 1 <= args.pads <= MAX_PADS:
        raise SystemExit("   [FAIL] --pads %d is out of range. XInput has %d slots,\n"
                         "          so that is the most Windows could ever feed."
                         % (args.pads, MAX_PADS))

    # Turn a kill into an ORDERLY exit, so the neutral-on-exit guarantee below is
    # real rather than best-effort.
    #
    # This is not hypothetical: bench-up.sh runs `pkill -f '[p]add.py'` at the
    # start of every single session, to clear a stale daemon. Python's default
    # SIGTERM disposition terminates the process inside the kernel, so no `finally`
    # anywhere in this file would run - not serve()'s neutral_all(), not the
    # UI_DEV_DESTROY below. A second run-bench.ps1 started while somebody is
    # holding the left trigger would therefore kill this daemon with ABS_Z still
    # at 255, which is arm.runFast() at 6 V, and nothing here would ever have sent
    # the zero. (run-robot.sh's lock comment describes that exact ordering as one
    # that happens in practice.)
    #
    # Raising SystemExit from the handler unwinds through the same finallys as
    # Ctrl-C, so the pads are centred and the devices destroyed in that order.
    # SIGHUP too, for a closed terminal.
    def _exit_cleanly(_signum, _frame):
        raise SystemExit(0)

    for _sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(_sig, _exit_cleanly)

    pads = PadSet(args.pads)
    pads.open_all()
    try:
        # Settle before announcing. udev has to create the node and the input
        # handlers have to claim it; the sim enumerates once at startup, so a pad
        # announced before it is readable is a pad the sim may look straight past.
        # Waited for per device rather than slept off, because N devices take N
        # times as long to appear and a fixed sleep sized for one is a race for
        # four.
        late = [p.index for p in pads.pads if not p.wait_for_event_node()]
        pads.neutral_all()
        for pad in pads.pads:
            print("   " + pad.describe(), flush=True)
        if late:
            print("   [warn] no /dev/input/event node appeared for pad(s) %s."
                  % ", ".join(str(i) for i in late), flush=True)
            print("          The Simulation GUI reads event nodes, so those pads"
                  " will not appear in it.", flush=True)
        if args.ready_file:
            # Written last, after every device is real and centred, because
            # bench-up.sh treats it as "the pads exist" and lets the session
            # carry on the moment it lands.
            try:
                with open(args.ready_file, "w") as fh:
                    fh.write("%d\n" % len(pads))
            except OSError as exc:
                print("   [warn] could not write %s (%s); bring-up will wait the"
                      " full timeout" % (args.ready_file, exc), flush=True)
        serve(pads, args.port, args.verbose)
    except (KeyboardInterrupt, SystemExit):
        pass
    finally:
        # Centre first, THEN destroy. Reached from the paths serve()'s own finally
        # cannot cover - a signal while blocked in accept(), a failure during
        # start-up - and cheap enough on the paths it does. Destroying a device
        # emits no events of its own, so a pad torn down mid-trigger leaves the
        # last value it sent as the last value anything read.
        pads.neutral_all()
        # UI_DEV_DESTROY removes the nodes cleanly. Without it a killed daemon can
        # leave orphan js devices that the next sim start will happily enumerate
        # and that nothing will ever feed.
        pads.close_all()
        if args.ready_file:
            try:
                os.remove(args.ready_file)
            except OSError:
                pass


if __name__ == "__main__":
    main()
