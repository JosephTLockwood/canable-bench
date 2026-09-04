#!/usr/bin/env python3
"""The bench, driven over one TCP port, for a Windows machine that has no shell here.

Run by systemd inside the QEMU guest; not normally started by hand.

    benchd.py [--port 5808] [--bind 0.0.0.0] [--bench /opt/bench]

WHY THIS EXISTS

On the WSL backend, run-bench.ps1 does everything by running `wsl.exe -- bash -c`:
it has a shell inside Linux, so it copies files with cp, brings the bus up by
calling bench-up.sh, and launches the robot by calling run-robot.sh. Inside a QEMU
guest there is no such door. There is a NAT'd network with a handful of forwarded
ports and nothing else - no shared filesystem, no `wsl.exe`, and (on a locked
school PC) no ssh client that PowerShell 5.1 can be sure of.

So the door is an HTTP port. Everything run-bench.ps1 used to do with `bash -c` it
does here with Invoke-WebRequest, which is in the box on every Windows since 2012
and needs nothing installed. That constraint is why this speaks the dumbest
protocol that will work: query strings for arguments, raw bodies for files, plain
text for answers, and a byte offset for the log. There is no JSON parser on the
PowerShell 5.1 side that this file relies on beyond ConvertFrom-Json, and no
multipart encoding anywhere - `Invoke-WebRequest -InFile` posts a file as a raw
body, so a raw body is what this reads.

WHAT IT IS NOT

It is not an authenticated service and it must never be exposed. It writes files
and starts processes on request. What keeps that honest is where it listens: the
guest's only network is QEMU's slirp NAT, which exists inside the QEMU process on
one machine and is reachable from the host's 127.0.0.1 forward and from nothing
else at all - not the LAN, not another user on the same PC without the port. The
same reasoning as BenchDS.java's bind, and the same rule: do not forward it.

THE SAFETY PROPERTY

This daemon can start a session that arms a CAN bus. Every path that ends a
session ends the arm with it:

  * the robot's enable is held by the browser's heartbeat and dies with it
    (BenchDS.java), and by the 100 ms Phoenix lease under that;
  * /stop signals the whole process GROUP, not just the shell, because the thing
    holding the enable is java several execs down from it;
  * a second /run refuses while one is live rather than racing it onto the bus;
  * killing this daemon, or powering the VM off, takes the JVM with it.

None of that is new machinery. It is the same set of stops the WSL backend has,
reached through a socket instead of a terminal.
"""

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote_plus

# The protocol version. run-bench.ps1's vm backend checks it at /health and stops
# if it does not recognise the answer, because a launcher talking to an older
# guest image would otherwise fail somewhere further in, with a message about
# whatever endpoint happened to have changed rather than about the mismatch.
PROTOCOL = 1

BENCH = "/opt/bench"

# Where the pushed project lands. Shaped like the student's repo, because that is
# what stage.sh reads: it mirrors build.gradle, settings.gradle, vendordeps/,
# gradle/wrapper/ and .wpilib/ out of a directory it is handed, and fingerprints
# their bytes to decide whether the cached Linux natives are still good.
PROJECT = BENCH + "/project"
INCOMING = BENCH + "/incoming"

# One session log, appended to by the whole chain - bench-up, the native refresh,
# stage, and the robot itself - and served by byte offset. The offset is what lets
# PowerShell poll for new output with no state on the server and no streaming
# response to keep alive across a flaky forward.
SESSION_LOG = BENCH + "/benchd-session.log"

# What a client may write, and nothing else. Prefix-matched against a path that
# has already been normalised, so "vendordeps/../../etc/passwd" is gone before it
# gets here - this list is the second gate, not the first.
#
# src/main/deploy is on it for a reason worth stating: run-robot.sh launches with
# the working directory set to the student's own repo on the WSL backend, so
# Filesystem.getDeployDirectory() resolves exactly as it does in a desktop
# simulation. There is no repo inside this guest, so the files have to come across
# or a project that reads a deploy file would fail on the VM and nowhere else.
ALLOWED = (
    "build.gradle",
    "settings.gradle",
    "gradle.properties",
    "gradlew",
    "vendordeps/",
    "gradle/",
    ".wpilib/",
    "src/main/deploy/",
)

# Caps, because an unbounded read from a socket is how a 3 GB guest runs out of
# memory. A shadow jar for a real robot project is 5-8 MB; the natives bundle is
# ~250 MB of .so files; everything else is a text file.
MAX_FILE = 8 * 1024 * 1024
MAX_JAR = 128 * 1024 * 1024
MAX_TAR = 768 * 1024 * 1024


def log(message):
    print("   benchd: " + message, flush=True)


class Session:
    """The one running bench session, and the lock that keeps it the only one.

    Deliberately a single slot rather than a table. One CAN adapter means one
    session in practice, and run-robot.sh already refuses a second with a real
    flock - but by the time that refusal happens, bench-up.sh has re-created the
    CAN interface underneath the first session's live JVM. Refusing here, before
    anything has touched the bus, is the earlier and kinder of the two stops.
    """

    def __init__(self):
        self.lock = threading.Lock()
        self.proc = None
        self.mode = ""
        self.started = 0.0
        self.exit_code = None

    def running(self):
        with self.lock:
            return self.proc is not None and self.proc.poll() is None

    def start(self, script, mode):
        with self.lock:
            if self.proc is not None and self.proc.poll() is None:
                return False
            # Truncate rather than append. The log is served by offset, and a
            # client that starts a new session and asks from 0 must get this
            # session's output, not the tail of the last one.
            with open(SESSION_LOG, "wb"):
                pass
            out = open(SESSION_LOG, "ab", buffering=0)
            # start_new_session so this becomes a process group leader. The thing
            # that eventually holds the CAN enable is a JVM several execs below
            # this shell, and signalling the shell alone would leave it running.
            self.proc = subprocess.Popen(
                ["/bin/bash", "-c", script],
                stdout=out,
                stderr=subprocess.STDOUT,
                stdin=subprocess.DEVNULL,
                start_new_session=True,
            )
            out.close()
            self.mode = mode
            self.started = time.time()
            self.exit_code = None
            log("session started: %s (pid %d)" % (mode, self.proc.pid))
            return True

    def stop(self, grace=6.0):
        """SIGTERM the group, then SIGKILL what is left.

        The group, not the process. Ctrl-C in a terminal reaches every process in
        the foreground group, and that is what run-robot.sh's design assumes when
        it says the enable dies with the JVM; a bare kill on the bash wrapper
        would leave java holding a bus with nothing watching it.
        """
        with self.lock:
            proc = self.proc
        if proc is None or proc.poll() is not None:
            return "not running"
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
        except OSError as exc:
            return "could not signal: %s" % exc
        deadline = time.monotonic() + grace
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                return "stopped"
            time.sleep(0.1)
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        except OSError:
            pass
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            return "would not die"
        return "killed"

    def snapshot(self):
        with self.lock:
            if self.proc is None:
                return {"running": False, "mode": "", "exit": None, "seconds": 0}
            code = self.proc.poll()
            return {
                "running": code is None,
                "mode": self.mode,
                "exit": code,
                "seconds": int(time.time() - self.started),
            }


SESSION = Session()


# ------------------------------------------------------------------ status --

def read_first_line(path, default=""):
    try:
        with open(path, "r") as handle:
            return handle.readline().strip()
    except OSError:
        return default


def net_stat(iface, which):
    """A frame counter straight off the interface.

    The only number in the status that comes from the wire rather than from
    something this program believes. `ip -s link show` prints the same one.
    """
    try:
        with open("/sys/class/net/%s/statistics/%s" % (iface, which)) as handle:
            return int(handle.read().strip())
    except (OSError, ValueError):
        return -1


def status(bus):
    jni = BENCH + "/jni"
    try:
        natives = len([n for n in os.listdir(jni) if ".so" in n])
    except OSError:
        natives = 0
    # Two jars, reported separately, because they answer different questions.
    # "incoming" is what the launcher pushed and is the one to check after an
    # upload; "jar" is what stage.sh installed and is the one the robot will
    # actually run. They differ for the whole window between a push and a
    # successful stage, and collapsing them would make a failed stage look like a
    # successful one.
    def jar_at(path):
        try:
            st = os.stat(path)
            return {"present": True, "bytes": st.st_size, "mtime": int(st.st_mtime)}
        except OSError:
            return {"present": False, "bytes": 0, "mtime": 0}

    jar_info = jar_at(BENCH + "/run/robot.jar")
    out = {
        "protocol": PROTOCOL,
        "bus": bus,
        "busUp": os.path.isdir("/sys/class/net/" + bus) if bus else False,
        "rx": net_stat(bus, "rx_packets") if bus else -1,
        "tx": net_stat(bus, "tx_packets") if bus else -1,
        "canTty": os.path.exists("/dev/hvc0"),
        "natives": natives,
        "nativesFingerprint": read_first_line(jni + "/FINGERPRINT"),
        "phoenixNatives": read_first_line(BENCH + "/hwnative/VERSION"),
        "jar": jar_info,
        "incoming": jar_at(INCOMING + "/robot.jar"),
        "session": SESSION.snapshot(),
        "busReport": bus_report(),
        "uptime": int(float(read_first_line("/proc/uptime", "0 0").split()[0])),
    }
    out["projectFingerprint"] = project_fingerprint()
    return out


def project_fingerprint():
    """What stage.sh will compute for the project as pushed.

    Reported so the launcher can answer a question it otherwise could not: will
    this run trigger a Gradle native extraction? Under emulation that is the
    difference between a bench that comes up in a minute and one that takes ten,
    and a student deserves to be told which before it happens rather than after.

    Computed by asking stage.sh's own logic rather than reimplementing it, because
    two implementations of one hash is exactly how "the fingerprint never matches"
    starts. The paths and the pipeline below are copied from stage.sh and must stay
    copied - if that file's FINGERPRINT_PATHS changes, this changes with it.
    """
    if not os.path.isdir(PROJECT):
        return ""
    # The file count is not decoration. Hashing NOTHING still yields a hash - the
    # sha256 of the empty string, e3b0c442... - which looks perfectly valid and
    # compares equal to the last run over nothing, so an empty project directory
    # would report a fingerprint and be believed. stage.sh guards the same trap on
    # its own side with the same count; this reports "" instead, which is the only
    # honest answer to "what will the fingerprint be" before anything is pushed.
    script = (
        'cd "$1" || exit 1; '
        "set -- build.gradle settings.gradle gradle.properties vendordeps "
        "gradle/wrapper/gradle-wrapper.properties; "
        'n=$(find "$@" -type f 2>/dev/null | wc -l); '
        '[ "$n" -ge 3 ] || exit 1; '
        'find "$@" -type f -print0 2>/dev/null '
        "| LC_ALL=C sort -z | xargs -0 -r sha256sum 2>/dev/null "
        "| sha256sum | cut -d' ' -f1"
    )
    try:
        done = subprocess.run(
            ["/bin/bash", "-c", script, "_", PROJECT],
            capture_output=True, text=True, timeout=30,
        )
        return done.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


# ------------------------------------------------------------- the sessions --

def shell_quote(value):
    return "'" + str(value).replace("'", "'\\''") + "'"


def bus_report():
    """What bench-up.sh wrote about the wire, parsed for the launcher.

    The same three fields run-bench.ps1 reads off /opt/bench/bus-report on the WSL
    backend - how many frames answered, on which interface, during which run.
    Carried here so the launcher can ask the identical question of either backend
    and apply the identical rule: a report from another bring-up is not evidence
    about this one.
    """
    out = {}
    try:
        with open(BENCH + "/bus-report") as handle:
            for line in handle:
                key, _, value = line.strip().partition("=")
                if key:
                    out[key] = value
    except OSError:
        return None
    return out


def build_script(mode, bus, port, arm_minutes, force_natives, run_seconds, can_tty,
                 run_id, pads):
    """One step of a session, written out as a bash script.

    ONE step, and that is the whole design of this function. The launcher calls
    the same three phases in the same order on both backends - bring the bus up,
    stage, launch - and each mode here does exactly its own phase and nothing
    else:

        up      bench-up.sh: the CAN interface, and the bus report
        stage   the CTRE hardware natives, then stage.sh
        webds   run-robot.sh with the web driver station
        tuner   run-robot.sh with the Tuner X server, bus armed
        smoke   run-robot.sh with no GUI, bounded, nothing moving

    It was not always like that. Every mode used to begin by running bench-up.sh
    itself, which meant a single session brought the bus up THREE times - once
    for the launcher's explicit `up`, then again inside `stage`, then again inside
    the launch. Each of those kills slcand and deletes and re-creates the
    interface, and each rewrote the bus report with a run id of its own making -
    so the launcher's check that the report describes THIS bring-up failed on a
    perfectly healthy bench, which is the worst kind of gate. Doing one thing per
    call fixed the symptom and removed two needless bus resets with it.

    The cost is that the phases are now ordered, so the launch modes check that
    the bus is up and a jar is staged rather than assuming it. Saying "post
    mode=up first" is a better failure than opening a bus nobody asked for.

    `set -e` is deliberately absent and every step is checked by hand instead,
    because a step that fails must print WHY and stop there rather than have the
    shell exit silently on a non-zero status somewhere in a pipeline.
    """
    q = shell_quote
    run_id = run_id or ("vm-%d" % int(time.time()))
    # 'up' stops after the bring-up, and exists so the VM backend can walk the
    # same four steps in the same order as the WSL one rather than collapsing them
    # into a single opaque call. That order is what puts "nothing is talking on
    # this bus" on the screen BEFORE the Gradle bill is paid and before a robot
    # starts, which is where somebody can still do something about it.
    # The preamble every mode shares, and nothing more than a preamble.
    lines = [
        "set -u",
        # Everything, including stderr, into the one stream this daemon captured.
        "exec 2>&1",
        # Empty on a machine where the adapter really is a USB device - which is
        # the WSL bench, where this daemon is developed and tested against the
        # same hardware. bench-up.sh then discovers /dev/ttyACM* the way it always
        # has. In the QEMU guest there is no USB bus and the CANable arrives as a
        # virtio console, so the launcher names it here.
        ("export BENCH_CAN_TTY=%s" % q(can_tty)) if can_tty else "# no CAN console override; bench-up.sh will discover the adapter",
        # Everything below this line runs partly as root and partly as the bench
        # user, and the robot itself runs as frc with its working directory in the
        # project tree - so a tree still owned by root would be a robot that
        # cannot write its own networktables.json. Cheap, and it removes a whole
        # class of "works on WSL, fails in the VM" from consideration.
        "chown -R frc:frc %s %s 2>/dev/null || true" % (q(PROJECT), q(INCOMING)),
        "",
    ]

    if mode == "up":
        lines += [
            "# no heading here: run-bench.ps1 prints one on both backends, and two",
            "# would read as two bring-ups rather than one reported twice.",
            "BENCH_RUN_ID=%s BENCH_PADS=%d %s/bench-up.sh %s || { echo '   [FAIL] bring-up failed'; exit 11; }"
            % (q(run_id or "vm"), pads, BENCH, q(bus)),
        ]
        return "\n".join(lines) + "\n"

    if mode == "stage":
        lines += [
            # PROJECT_WIN is what setup.sh globs for the Phoenix6 vendordep, and
            # the name is a leftover from the WSL backend where it really was a
            # Windows path under /mnt/c. Here it is the tree benchd was handed -
            # the same files, arriving over a socket instead of a drive mount.
            "echo '== phoenix hardware natives'",
            "BENCH_FORCE_NATIVES=%d PROJECT_WIN=%s %s/setup.sh --natives-only || { echo '   [FAIL] could not fetch the CTRE hardware natives'; exit 12; }"
            % (1 if force_natives else 0, q(PROJECT), BENCH),
            "",
            "# see the note in the 'up' branch: the launcher owns this heading.",
            "sudo -u frc BENCH_FORCE_NATIVES=%d %s/stage.sh %s %s || { echo '   [FAIL] staging failed'; exit 13; }"
            % (1 if force_natives else 0, BENCH, q(PROJECT), q(INCOMING + "/robot.jar")),
        ]
        return "\n".join(lines) + "\n"

    if mode == "webds":
        env = [
            "WEBDS=1",
            "BENCH_BUS=%s" % q(bus),
            "BENCH_WEBDS_PORT=%d" % port,
            # 0.0.0.0, and not because loopback is not good enough. QEMU's port
            # forward addresses the GUEST'S OWN IP; nothing outside this guest can
            # reach its loopback at all, so a loopback bind here would be a driver
            # station Windows could never open. See BenchDS.java's startHttp.
            "BENCH_WEBDS_BIND=0.0.0.0",
            "BENCH_CWD=%s" % q(PROJECT),
        ]
        if run_seconds:
            env.append("BENCH_RUN_SECONDS=%d" % run_seconds)
        lines += [
            "echo '== driver station on port %d'" % port,
            "exec sudo -u frc %s %s/run-robot.sh" % (" ".join(env), BENCH),
        ]
    elif mode == "tuner":
        lines += [
            "echo '== tuner X server, bus ARMED'",
            "exec sudo -u frc TUNER=1 BENCH_BUS=%s BENCH_TUNER_MINUTES=%d BENCH_CWD=%s %s/run-robot.sh"
            % (q(bus), arm_minutes, q(PROJECT), BENCH),
        ]
    elif mode == "smoke":
        # No exec here, unlike every other mode, because something has to run
        # AFTER the robot: the end stamp. run-bench.ps1 measures how long the
        # robot really stayed up by subtracting two readings of /proc/uptime, and
        # a stamp that is never printed reads as "the robot never started".
        #
        # /proc/uptime and not `date`, on both backends, for the reason
        # run-robot.sh spells out: CLOCK_REALTIME is resynced against the host
        # mid-run and steps backwards, so a duration measured on it comes out
        # short and a healthy rig gets failed for dying early.
        #
        # Two commands rather than one echo with a $(...) in it. A command
        # substitution inside a string handed through `wsl.exe -- bash -c` arrives
        # emptied, so the WSL backend cannot write this line that way - and the
        # two backends printing the stamp differently is exactly the kind of
        # difference that makes one of them fail for reasons nobody can see.
        lines += [
            "# the launcher's own heading says this; see the 'up' branch.",
            "sudo -u frc NOGUI=1 BENCH_RUN_SECONDS=%d BENCH_CWD=%s %s/run-robot.sh"
            % (run_seconds or 25, q(PROJECT), BENCH),
            "printf 'robot ended at '",
            "cut -d' ' -f1 /proc/uptime",
        ]
    else:
        return None
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------- the server --

class Handler(BaseHTTPRequestHandler):
    # HTTP/1.1 with a correct Content-Length everywhere, so PowerShell's
    # Invoke-WebRequest can keep the connection alive instead of paying a fresh
    # TCP handshake through slirp for every poll.
    protocol_version = "HTTP/1.1"
    server_version = "benchd/%d" % PROTOCOL

    # The default logs a line per request to stderr, which at one poll a second
    # would bury the session output this daemon exists to carry.
    def log_message(self, fmt, *args):
        pass

    # -------------------------------------------------------------- plumbing --

    def send_bytes(self, code, body, content_type="text/plain; charset=utf-8", headers=None):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def text(self, code, message):
        self.send_bytes(code, (message + "\n").encode("utf-8"))

    def json(self, obj):
        self.send_bytes(200, json.dumps(obj).encode("utf-8"), "application/json")

    def query(self, key, default=None):
        _, _, rest = self.path.partition("?")
        for pair in rest.split("&"):
            name, _, value = pair.partition("=")
            if name == key:
                return unquote_plus(value)
        return default

    def int_query(self, key, default):
        raw = self.query(key)
        if raw is None or raw == "":
            return default
        try:
            return int(raw)
        except ValueError:
            return None

    def route(self):
        return self.path.partition("?")[0].rstrip("/") or "/"

    def read_body(self, cap):
        """Read exactly Content-Length bytes, or refuse.

        Never a bare rfile.read(): with keep-alive there is no EOF to stop at, so
        it would block until the client gave up and the request would look like a
        hang rather than a mistake.
        """
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return None, "Content-Length is not a number"
        if length <= 0:
            return None, "no body"
        if length > cap:
            return None, "body is %d bytes; the limit for this endpoint is %d" % (length, cap)
        data = self.rfile.read(length)
        if len(data) != length:
            return None, "short body: %d of %d bytes" % (len(data), length)
        return data, None

    # ---------------------------------------------------------------- routes --

    def guard(self, fn):
        """Turn a crash in a handler into an HTTP 500 that says what broke.

        Without this, an unhandled exception unwinds through socketserver, the
        connection is dropped with no response at all, and the client sees "the
        underlying connection was closed" - a message that names the transport
        and says nothing about the bug. That cost a debugging session: a
        TypeError in start_run looked exactly like a flaky port forward.
        """
        try:
            fn()
        except Exception:
            import traceback
            detail = traceback.format_exc()
            log("handler failed for " + self.path + "\n" + detail)
            try:
                self.text(500, "benchd failed handling %s:\n%s" % (self.path, detail))
            except Exception:
                pass

    def do_GET(self):
        self.guard(self.route_get)

    def do_POST(self):
        self.guard(self.route_post)

    def route_get(self):
        route = self.route()
        if route == "/health":
            self.text(200, "benchd %d ok" % PROTOCOL)
        elif route == "/status":
            self.json(status(self.server.bus))
        elif route == "/log":
            self.serve_log()
        else:
            self.text(404, "no such endpoint: " + route)

    def route_post(self):
        route = self.route()
        if route == "/file":
            self.take_file()
        elif route == "/jar":
            self.take_jar()
        elif route == "/natives":
            self.take_tar(BENCH + "/jni", "linux natives")
        elif route == "/hwnative":
            self.take_tar(BENCH + "/hwnative", "CTRE hardware natives")
        elif route == "/clean-project":
            self.clean_project()
        elif route == "/run":
            self.start_run()
        elif route == "/stop":
            self.text(200, SESSION.stop())
        elif route == "/shutdown":
            # Answer first, then go. A client waiting on a reply that will never
            # come cannot tell a clean shutdown from a hung guest.
            self.text(200, "going down")
            threading.Thread(target=self.poweroff, daemon=True).start()
        else:
            self.text(404, "no such endpoint: " + route)

    # ------------------------------------------------------------------ log --

    def serve_log(self):
        offset = self.int_query("from", 0)
        if offset is None or offset < 0:
            self.text(400, "from= must be a byte offset")
            return
        try:
            size = os.path.getsize(SESSION_LOG)
        except OSError:
            self.send_bytes(200, b"", headers={"X-Bench-Next": "0", "X-Bench-Session": "none"})
            return
        # A log shorter than the offset means a new session truncated it. Start
        # again rather than seek past the end and report silence for ever.
        if offset > size:
            offset = 0
        try:
            with open(SESSION_LOG, "rb") as handle:
                handle.seek(offset)
                # Bounded per request so one poll after a long silence cannot try
                # to hand PowerShell a megabyte in one string.
                data = handle.read(256 * 1024)
        except OSError as exc:
            self.text(500, "cannot read the session log: %s" % exc)
            return
        snap = SESSION.snapshot()
        self.send_bytes(200, data, "text/plain; charset=utf-8", {
            "X-Bench-Next": str(offset + len(data)),
            "X-Bench-Running": "1" if snap["running"] else "0",
            "X-Bench-Exit": "" if snap["exit"] is None else str(snap["exit"]),
        })

    # ------------------------------------------------------------- receiving --

    def safe_relpath(self, raw):
        """Turn a client-supplied path into one inside PROJECT, or refuse.

        Three gates, and all three are load-bearing: backslashes normalised
        because the other end is Windows and will send them; the path resolved and
        checked to be inside PROJECT, which is what stops `..`; and then a
        whitelist, which is what stops a valid-but-unwanted path like `.bashrc`.
        A single check would leave one of the three open.
        """
        if not raw:
            return None, "no p= given"
        cleaned = raw.replace("\\", "/").lstrip("/")
        if not re.fullmatch(r"[A-Za-z0-9._/+-]{1,200}", cleaned):
            return None, "path has characters this refuses to handle: %r" % raw
        full = os.path.normpath(os.path.join(PROJECT, cleaned))
        if full != PROJECT and not full.startswith(PROJECT + os.sep):
            return None, "path escapes the project directory: %r" % raw
        rel = os.path.relpath(full, PROJECT)
        for allowed in ALLOWED:
            if allowed.endswith("/"):
                if rel.startswith(allowed) or rel + "/" == allowed:
                    return full, None
            elif rel == allowed:
                return full, None
        return None, "%s is not one of the files this bench stages" % rel

    def take_file(self):
        full, why = self.safe_relpath(self.query("p"))
        if full is None:
            self.text(400, why)
            return
        data, why = self.read_body(MAX_FILE)
        if data is None:
            self.text(400, why)
            return
        os.makedirs(os.path.dirname(full), exist_ok=True)
        # Write beside and rename, so a transfer cut halfway can never leave a
        # truncated build.gradle that Gradle would then read and resolve wrongly.
        tmp = full + ".part"
        with open(tmp, "wb") as handle:
            handle.write(data)
        os.replace(tmp, full)
        self.text(200, "wrote %s (%d bytes)" % (os.path.relpath(full, PROJECT), len(data)))

    def take_jar(self):
        data, why = self.read_body(MAX_JAR)
        if data is None:
            self.text(400, why)
            return
        # stage.sh applies the real test - it refuses anything under 500 kB as
        # "not a shadow jar" - but catching it here names the endpoint that was
        # fed wrongly instead of failing three steps later.
        if len(data) < 500000:
            self.text(400, "that is %d bytes, which is not a shadow jar" % len(data))
            return
        if data[:2] != b"PK":
            self.text(400, "that is not a zip archive, so it is not a jar")
            return
        os.makedirs(INCOMING, exist_ok=True)
        tmp = INCOMING + "/robot.jar.part"
        with open(tmp, "wb") as handle:
            handle.write(data)
        os.replace(tmp, INCOMING + "/robot.jar")
        shutil.chown(INCOMING + "/robot.jar", "frc", "frc")
        self.text(200, "jar received (%d bytes)" % len(data))

    def take_tar(self, dest, what):
        """Unpack a natives bundle pushed from the host.

        The escape hatch from the slowest thing this guest can be asked to do. A
        native refresh means running Gradle in here, and under pure software
        emulation that is minutes; a bundle extracted once on a machine with a
        real CPU, published with the release, and pushed over this endpoint turns
        it into a copy. See the note on cost in SETUP.md.

        Extracted by hand rather than with extractall(): a tar is a list of paths
        chosen by whoever made it, and Python's own docs are blunt that
        extractall on an untrusted archive can write anywhere on the filesystem.
        """
        data, why = self.read_body(MAX_TAR)
        if data is None:
            self.text(400, why)
            return
        os.makedirs(INCOMING, exist_ok=True)
        blob = INCOMING + "/bundle.tar.gz"
        with open(blob, "wb") as handle:
            handle.write(data)
        staging = INCOMING + "/bundle"
        shutil.rmtree(staging, ignore_errors=True)
        os.makedirs(staging)
        count = 0
        try:
            with tarfile.open(blob, "r:*") as tar:
                for member in tar:
                    if not (member.isfile() or member.isdir()):
                        continue
                    target = os.path.normpath(os.path.join(staging, member.name))
                    if not target.startswith(staging + os.sep):
                        self.text(400, "the archive contains a path outside itself: %r" % member.name)
                        return
                    if member.isdir():
                        os.makedirs(target, exist_ok=True)
                        continue
                    os.makedirs(os.path.dirname(target), exist_ok=True)
                    src = tar.extractfile(member)
                    if src is None:
                        continue
                    with open(target, "wb") as handle:
                        shutil.copyfileobj(src, handle)
                    count += 1
        except (tarfile.TarError, OSError) as exc:
            self.text(400, "cannot read that archive: %s" % exc)
            return
        finally:
            try:
                os.remove(blob)
            except OSError:
                pass
        if count == 0:
            self.text(400, "the archive contained no files")
            return
        # Some bundles are made with a top-level directory and some without.
        # Accept both rather than making the caller know which.
        entries = os.listdir(staging)
        if len(entries) == 1 and os.path.isdir(os.path.join(staging, entries[0])):
            staging = os.path.join(staging, entries[0])
        shutil.rmtree(dest, ignore_errors=True)
        shutil.move(staging, dest)
        subprocess.run(["chown", "-R", "frc:frc", dest], check=False)
        self.text(200, "%s installed (%d files)" % (what, count))

    def clean_project(self):
        """Empty the project directory before a push.

        Not tidiness. stage.sh mirrors vendordeps/ with `rsync --delete` so a
        vendordep REMOVED from the project disappears on this side too - and the
        same has to be true one level up, or a vendordep the student deleted would
        live on here, get mirrored across, and keep resolving natives for a
        library their code no longer uses.
        """
        if SESSION.running():
            self.text(409, "a session is running; stop it first")
            return
        shutil.rmtree(PROJECT, ignore_errors=True)
        os.makedirs(PROJECT, exist_ok=True)
        shutil.chown(PROJECT, "frc", "frc")
        self.text(200, "project directory cleared")

    # ------------------------------------------------------------- launching --

    def start_run(self):
        if SESSION.running():
            self.text(409, "a session is already running; POST /stop first")
            return
        mode = self.query("mode", "webds")
        bus = self.query("bus", self.server.bus)
        if not re.fullmatch(r"[A-Za-z0-9._-]{1,15}", bus or ""):
            self.text(400, "bus name %r is not a plausible interface name" % bus)
            return
        port = self.int_query("port", 5809)
        arm = self.int_query("arm", 30)
        seconds = self.int_query("seconds", 0)
        pads = self.int_query("pads", 0)
        # The launcher's own id for this session. bench-up.sh stamps it into the
        # bus report, and the launcher then refuses to read a report that carries
        # somebody else's id - which is how "we checked the wire" is kept apart
        # from "we found a report about a different bring-up".
        run_id = self.query("runid", "") or ""
        if not re.fullmatch(r"[A-Za-z0-9._-]{0,40}", run_id):
            self.text(400, "runid may only be letters, digits, dot, dash, underscore")
            return
        if pads is None or not 0 <= pads <= 6:
            self.text(400, "pads= must be 0-6")
            return
        if port is None or not 1 <= port <= 65535:
            self.text(400, "port= must be 1-65535")
            return
        if arm is None or arm < 0 or seconds is None or seconds < 0:
            self.text(400, "arm= and seconds= must be whole numbers of minutes/seconds")
            return
        if mode in ("webds", "smoke", "tuner", "stage") and not os.path.exists(INCOMING + "/robot.jar"):
            self.text(400, "no jar has been pushed - POST it to /jar first")
            return
        # The phases are ordered, and saying so is better than doing the missing
        # one silently. Each mode does exactly its own work (see build_script), so
        # a launch without a bring-up would open a CAN interface that does not
        # exist, and a launch without a stage would run whatever library set was
        # left over from the last project - which is precisely the failure every
        # gate in run-robot.sh exists to prevent.
        if mode in ("webds", "smoke", "tuner"):
            if not os.path.isdir("/sys/class/net/" + bus):
                self.text(409, "%s is not up - POST /run?mode=up first" % bus)
                return
            if not os.path.exists(BENCH + "/run/robot.jar"):
                self.text(409, "nothing is staged - POST /run?mode=stage first")
                return
        force = self.query("force", "0") == "1"
        script = build_script(mode, bus, port, arm, force, seconds, self.server.can_tty,
                              run_id, pads)
        if script is None:
            self.text(400, "unknown mode %r - use up, stage, webds, tuner or smoke" % mode)
            return
        self.server.bus = bus
        if not SESSION.start(script, mode):
            self.text(409, "a session started between the check and the launch")
            return
        self.text(202, "started %s on %s" % (mode, bus))

    def poweroff(self):
        SESSION.stop()
        time.sleep(0.4)
        subprocess.run(["/sbin/poweroff"], check=False)


def main():
    parser = argparse.ArgumentParser(description="the bench, over one TCP port")
    parser.add_argument("--port", type=int, default=5808)
    # 0.0.0.0 by default, and see the note at the top of the file: the only
    # network this guest has is QEMU's slirp NAT, which is reachable from the
    # host's port forward and from nothing else. A loopback bind here would be
    # unreachable from Windows entirely, since slirp forwards to the guest's own
    # address rather than to its loopback.
    parser.add_argument("--bind", default="0.0.0.0")
    parser.add_argument("--bus", default="canivore")
    # The character device the CANable's bytes arrive on. /dev/hvc0 in the QEMU
    # guest, where the adapter never leaves Windows and its COM port is relayed
    # into a virtio console; empty on a machine with a real USB bus, where
    # bench-up.sh finds the adapter for itself.
    parser.add_argument("--can-tty", default="/dev/hvc0")
    args = parser.parse_args()

    for path in (PROJECT, INCOMING):
        os.makedirs(path, exist_ok=True)

    server = ThreadingHTTPServer((args.bind, args.port), Handler)
    server.daemon_threads = True
    server.bus = args.bus
    server.can_tty = args.can_tty
    log("listening on %s:%d, protocol %d" % (args.bind, args.port, PROTOCOL))
    log("bench at %s, project at %s" % (BENCH, PROJECT))
    log("CAN console: %s" % (args.can_tty or "(discovered by bench-up.sh)"))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        # Whatever stops this daemon stops the bench with it. Leaving a JVM
        # holding an armed bus behind a dead control channel is the one state
        # nobody in the room could see or stop.
        log("stopping; ending any running session")
        log(SESSION.stop())


if __name__ == "__main__":
    sys.exit(main())
