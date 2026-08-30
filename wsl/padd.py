#!/usr/bin/env python3
"""Virtual Xbox gamepad inside WSL, fed from Windows over TCP.

Run by bench-up.sh / run-bench.ps1; not normally started by hand.

    padd.py [--port 9877] [--name NAME] [--verbose]

WHY THIS EXISTS

The old route handed the physical pad to WSL with usbipd: two UAC prompts, an
unplug/replug dance the first time, a kernel module (xpad) we build ourselves,
and the pad unusable on Windows for as long as the bench was up. None of that is
needed. Windows can read the pad perfectly well; only the STATE has to cross the
boundary. So Windows reads it with XInput and streams it here, and this daemon
replays it into a uinput device that Linux cannot tell from a real controller.

That also fixes an ordering trap for free. The Simulation GUI enumerates
joysticks once, at startup, and WSL does not deliver hotplug events reliably, so
a pad that appeared late was invisible until the sim was restarted. A virtual pad
can be created BEFORE the robot launches, every time.

WHAT IT PRETENDS TO BE

A wired Xbox 360 controller: BUS_USB, vendor 0x045e, product 0x028e. That
identity is not cosmetic. SDL's game-controller database - which is what GLFW,
and therefore the Simulation GUI, uses to decide that a device is a gamepad and
which physical control is which - keys off vendor/product. Identify as anything
else and the sim sees an anonymous joystick with the axes in whatever order the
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
import ctypes
import fcntl
import os
import signal
import socket
import struct
import sys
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


def _ioctl(fd, request, arg):
    fcntl.ioctl(fd, request, arg)


class VirtualPad:
    """A uinput device that presents as a wired Xbox 360 controller."""

    def __init__(self, name="canable-bench virtual Xbox 360 pad"):
        self.name = name
        self.fd = None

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

    def emit(self, etype, code, value):
        # A zero timeval is normal for synthetic events; the kernel stamps them.
        os.write(self.fd, struct.pack(INPUT_EVENT, 0, 0, etype, code, int(value)))

    def sync(self):
        self.emit(EV_SYN, SYN_REPORT, 0)

    def neutral(self):
        """Centre everything. Called before the first packet and on every
        disconnect - see the comment at the call site; this is the safety
        property the whole daemon turns on."""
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


# ------------------------------------------------------------- wire format --
# One fixed-size little-endian packet per update, so a partial read can never be
# mistaken for a complete one:
#   magic 'CBP1' | u16 buttons | s16 lx, ly, rx, ry | u8 lt, rt | u8 hatx, haty
# The hat bytes carry -1..1 biased by 1 (0,1,2) to keep the struct unsigned.
PACKET = "<4sHhhhhBBBB"
PACKET_SIZE = struct.calcsize(PACKET)
MAGIC = b"CBP1"

# Bit order in the u16, chosen to match the BUTTONS list above index for index,
# so neither side has to carry a translation table.
#   0 A, 1 B, 2 X, 3 Y, 4 LB, 5 RB, 6 Back, 7 Start, 8 Guide, 9 LS, 10 RS


def serve(pad, port, verbose):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    # 127.0.0.1 only. WSL2's localhost relay forwards Windows -> here on TCP, and
    # binding the wildcard would additionally expose the pad on the VM's routable
    # address for anything else on the machine's network to drive.
    srv.bind(("127.0.0.1", port))
    srv.listen(1)
    print("   [ok]   virtual pad ready, listening on 127.0.0.1:%d" % port, flush=True)

    while True:
        conn, _addr = srv.accept()
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        # If Windows goes away without closing (a killed terminal, a suspended
        # host) the socket would otherwise sit readable-never and the pad would
        # hold whatever it was last sent. A read timeout turns that into a
        # disconnect, which re-centres. See the neutral() call below.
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
                # Only ever apply whole packets, and only the most recent one:
                # if we are behind, replaying the backlog would walk the sticks
                # through stale positions instead of jumping to the current one.
                while len(buf) >= PACKET_SIZE:
                    packet, buf = buf[:PACKET_SIZE], buf[PACKET_SIZE:]
                    if len(buf) >= PACKET_SIZE:
                        continue
                    apply_packet(pad, packet, verbose)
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
            # everything the moment Windows stops talking, every time, on every
            # exit path out of the loop above.
            pad.neutral()
            if verbose:
                print("   pad re-centred", flush=True)


def apply_packet(pad, packet, verbose):
    magic, buttons, lx, ly, rx, ry, lt, rt, hatx, haty = struct.unpack(PACKET, packet)
    if magic != MAGIC:
        # Do not try to resynchronise by hunting for the magic in the stream. A
        # desynchronised sender is a bug on the Windows side, and quietly
        # re-aligning would replay whatever garbage happened to align - on a
        # device wired to a motor. Drop the connection and re-centre.
        raise ConnectionError("bad magic %r - sender out of step" % (magic,))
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


def main():
    ap = argparse.ArgumentParser(description="virtual Xbox pad fed from Windows over TCP")
    ap.add_argument("--port", type=int, default=9877)
    ap.add_argument("--name", default="canable-bench virtual Xbox 360 pad")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    # Turn a kill into an ORDERLY exit, so the neutral-on-exit guarantee below is
    # real rather than best-effort.
    #
    # This is not hypothetical: bench-up.sh runs `pkill -f '[p]add.py'` at the
    # start of every single session, to clear a stale daemon. Python's default
    # SIGTERM disposition terminates the process inside the kernel, so no `finally`
    # anywhere in this file would run - not serve()'s neutral(), not the
    # UI_DEV_DESTROY below. A second run-bench.ps1 started while somebody is
    # holding the left trigger would therefore kill this daemon with ABS_Z still
    # at 255, which is arm.runFast() at 6 V, and nothing here would ever have sent
    # the zero. (run-robot.sh's lock comment describes that exact ordering as one
    # that happens in practice.)
    #
    # Raising SystemExit from the handler unwinds through the same finallys as
    # Ctrl-C, so the pad is centred and the device destroyed in that order. SIGHUP
    # too, for a closed terminal.
    def _exit_cleanly(_signum, _frame):
        raise SystemExit(0)

    for _sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(_sig, _exit_cleanly)

    pad = VirtualPad(args.name)
    pad.open()
    # Settle before announcing. udev has to create the node and joydev has to
    # claim it; the sim enumerates once at startup, so a pad announced before it
    # is readable is a pad the sim may look straight past.
    time.sleep(0.3)
    pad.neutral()
    try:
        serve(pad, args.port, args.verbose)
    except (KeyboardInterrupt, SystemExit):
        pass
    finally:
        # UI_DEV_DESTROY removes the node cleanly. Without it a killed daemon can
        # leave an orphan js device that the next sim start will happily
        # enumerate and that nothing will ever feed.
        pad.close()


if __name__ == "__main__":
    main()
