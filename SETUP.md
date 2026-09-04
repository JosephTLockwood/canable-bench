# Setting up the CANable bench on a new computer

Run your robot code against **real** CTRE hardware over a ~$30 CANable adapter,
with Enable, an OpMode picker, a live log and up to four game controllers in your
browser, and Phoenix Tuner X alongside — no CANivore and no roboRIO.

One command: `run-bench.ps1`, every session. There is no setup step and there is
**no administrator at any point** — no WSL, no Hyper-V, no driver, no service,
nothing installed. The Linux side of the bench lives in a small guest running
under QEMU in pure software emulation, and the CANable stays a COM port on
Windows' own in-box driver. It is built for a locked-down school computer, and it
works the same on a machine where you are the administrator.

The bench is a **standalone tool**: it lives in its own folder, outside your
robot code, and works on any WPILib project. It operates on the directory you are
standing in, or on whatever you pass to `-Project`.

---

## 1. What you need

**Hardware**

| | |
|---|---|
| CANable adapter | USB-to-CAN with **slcan** firmware (`16d0:117e`), which Windows shows as a COM port |
| A CTRE device | Talon FX / Talon FXS / CANcoder, with **its own 12 V supply** |
| 120 Ω termination | On the bus. The CANable usually has a jumper or solder bridge |
| Game controller | Optional, and up to four. Xbox pads are known to work |

**A candleLight/gs_usb adapter (`1d50:606f`) cannot work here.** It is a raw USB
device with no serial interface, so reaching it needs USB passthrough, which needs
a driver, which needs the administrator this bench exists to do without. Check the
firmware before you buy: the two adapters look identical.

**Windows**

| | |
|---|---|
| **64-bit Windows 10 or 11** | No virtualization feature has to be on. The guest runs in software emulation. If somebody has already enabled the Windows Hypervisor Platform the bench uses it and gets several times faster — that is a bonus, never a requirement. |
| **WPILib installed, and a project that builds** | `.\gradlew.bat build` should already work. The bench uses your existing Windows toolchain; it does not install a second one. |
| **About 2 GB of free disk** | The guest image is 802 MB compressed, QEMU is 123 MB unpacked, and the guest's copy-on-write disk grows to a few hundred MB as it stages a project. |
| **Network access, once** | To this project's releases page, for the guest image and QEMU. After that the guest needs the Ubuntu archive, CTRE's maven and Gradle's CDN the first time it stages a project. A school proxy that intercepts TLS is the single most common reason a first run stops partway. For a room with no internet at all, see [`--assets`](#3-install-it-once). |

Nothing above needs elevation, and nothing the bench does at runtime asks for it.

### A note on running the scripts

If you used the installer, nothing here applies: the **CANable Bench** window
runs the scripts for you, hidden, and nobody types a command. If you cloned with
`git`, nothing here applies either. If you downloaded a ZIP from GitHub, every
file inside arrives marked as coming from the internet, and PowerShell's default
execution policy refuses to run unsigned `.ps1` files at all — `run-bench.ps1`
fails with *"running scripts is disabled on this system"* before it does
anything. Either use the [installer](#3-install-it-once), which side-steps both,
or unblock the folder once:

```powershell
Get-ChildItem -Recurse C:\path\to\canable-bench | Unblock-File
powershell -ExecutionPolicy Bypass -File C:\path\to\canable-bench\run-bench.ps1
```

---

## 2. Wire it up

FRC CAN colour code: **yellow = CAN_H, green = CAN_L**.

```
   12 V source (battery through a breaker, or a bench supply)
        │
    (+) ├──── fuse/breaker ────► RED    ─┐
        │                                │  CTRE device
    (−) ├──────────────────────► BLACK  ─┘
        │
        └──────────────────────► CANable  GND   (thin wire, signal reference only)

   device YELLOW ──────────────► CANable  CAN_H
   device GREEN  ──────────────► CANable  CAN_L
```

Three things that will ruin your day:

1. **Never put 12 V on any CANable pad.** It is a 3.3 V USB device. Only the
   thin ground wire goes to it. Red and black are power and belong on your
   supply, not the adapter.
2. **Check polarity.** Most CTRE controllers have no reverse-polarity
   protection. Red-to-negative destroys the device instantly.
3. **Tie the grounds.** The CANable's reference is your PC's USB ground; the
   device's is the battery. Without a wire between them the transceivers can
   disagree on 0 V and you get a bus that looks completely dead.

On a bench supply, **12 V with a 1–2 A limit** is plenty for the device to boot
and talk. You only need real current if you intend to move a motor under load.

A powered CTRE device transmits on its own. If the status LED is dark, it has no
power — fix that before blaming anything else.

---

## 3. Install it (once)

Download **`canable-bench-setup.exe`** from
[Releases](https://github.com/JosephTLockwood/canable-bench/releases) and run it.
A window opens with everything on one page:

| Field | What it does |
|---|---|
| **Robot project** | The folder with `build.gradle` in it. Optional — the app asks the first time if you leave it empty. |
| **Install to** | `%USERPROFILE%\canable-bench` by default. A local drive; see below. |
| **Shortcut on the desktop**, **Start menu** | Both ticked. They point at **CANable Bench**, the window you use every session. |
| **Add the CAN commands to WPILib's VS Code** | Ticked when it finds WPILib at `C:\Users\Public\wpilib`. Press *Change* if yours is elsewhere. If VS Code is open it asks you to close it, or to skip and do it later from the app's Tools menu. |
| **No internet here** | Take `bench.qcow2` and `qemu.zip` from a folder or memory stick instead of downloading. The checksum applies either way. |

Press **Install**. It unpacks the bench and the app, fetches the guest, writes
the shortcuts, adds the VS Code commands, and offers to open CANable Bench. There
is no `.cmd` and no terminal, then or later.

For a room full of machines, the same installer runs with no window:

```powershell
canable-bench-setup.exe --unattended --project C:\path\to\YourRobot
canable-bench-setup.exe --unattended --assets D:\           # the two big files from a stick
canable-bench-setup.exe --unattended --dir D:\tools\canable-bench --no-vscode
canable-bench-setup.exe --help                              # every switch
```

**Windows will say "Windows protected your PC."** The executable is not
code-signed — signing needs a certificate this project does not have. Click
**More info**, then **Run anyway**. If the machine refuses it outright instead,
that is a policy block rather than SmartScreen, and
[§6](#when-windows-will-not-let-it-run) is about telling those apart.

**What it downloads, once:** the guest image `bench.qcow2` (about 802 MB) and
`qemu.zip` (about 42 MB, 123 MB unpacked). Both are checked against a SHA-256
built into the exe, so a truncated or substituted download stops rather than
becoming a guest that behaves oddly. For a room with no internet, put the two
files on a memory stick and pass `--assets D:\` — the checksum applies either
way.

**Install on a local drive.** The guest's copy-on-write disk lives under the
install directory and QEMU writes to it constantly for the whole session; on a
network share that is slow enough to look broken and, on a disconnect, corrupts
the disk under a running guest. The installer refuses a UNC path for that reason.
Nothing about it needs to be in your profile, though — *Install to* (or `--dir`)
puts it anywhere local.

**Upgrading** is running the new installer over the old folder. It overwrites the
bench's own files and leaves the guest image, the guest's disk, QEMU and your
settings alone, so an upgrade does not cost the twelve-minute native extraction
again. Close CANable Bench first; the installer says so if you have not.

### Or from a clone

```powershell
git clone https://github.com/JosephTLockwood/canable-bench.git
cd C:\path\to\YourRobotProject
C:\path\to\canable-bench\run-bench.ps1
```

A clone has no `vm\qemu\` and no `vm\bench.qcow2` — those are release assets, not
repository contents — so put them there yourself: unzip `qemu.zip` into
`vm\qemu\` and drop `bench.qcow2` in `vm\`. `run-bench.ps1` says exactly that if
either is missing.

Clone rather than download a ZIP, or read
[the note above](#a-note-on-running-the-scripts) first.

### Verify without touching a motor

```powershell
C:\path\to\canable-bench\run-bench.ps1 -SmokeTest
```

A pass looks like this, and the last two lines are the ones that matter:

```
   frames in 2s: 372
   devices seen:
     CAN ID 31
      [ok]   JNI ABI parity Phoenix6 53/53
      [ok]   JNI ABI parity PhoenixTools 205/205
      jar: /opt/bench/run/robot.jar (5319439 bytes, 2027-01-14 09:12)
   [phoenix] CANbus Connected: canivore
   robot stayed up 25 s of its 25s window
   [ok]   PASS - Phoenix connected to canivore, not the simulator
   devices answering on the bus: 31
```

The smoke test checks **both halves** and will not pass on one. If Phoenix opens
the real bus but nothing answers on the wire, that is a `FAIL` telling you to go
look at the 12 V supply — not a pass. An interface with nothing on it still
reports `CANbus Connected`, so "connected" on its own proves very little.

**The first run on a project is the slow one.** Almost all of it is Gradle
extracting that project's Linux libraries on an emulated CPU: about twelve
minutes, against about a minute for every session after it. The launcher reads the
fingerprint out of the guest before it starts anything expensive and tells you
which kind of run this is going to be, so nobody is left watching a silent
terminal wondering. [Below](#the-natives-problem-and-what-it-costs) is why.

---

## 4. Run it (every session)

Open **CANable Bench** — the desktop shortcut, the Start menu, or
`canable-bench.exe` in the bench folder — check the robot project at the top,
and press **Run robot code**. From a clone, the same thing from a terminal is:

```powershell
C:\path\to\canable-bench\run-bench.ps1
```

Either way that starts the guest if it is not already up, starts the relay
between the CANable's COM port and the guest, brings up the bus, builds this
project **on Windows** with your own Gradle, pushes the resulting jar into the
guest, launches it, and opens the driver station in your browser. The window
streams the same log the terminal would have shown, with a status line above the
buttons saying which of those steps it is on, and **Stop** ends the session the
way Ctrl-C does — see [how to stop](#how-to-stop-the-robot-and-what-happens-if-it-stops-badly).

The window's three buttons and its **Advanced options** cover every flag below;
you only need the flags from a terminal.

Nothing but the jar crosses over. There is no copy of your source inside Linux
and no second Gradle build, so the code that runs is exactly the code you just
built — and a rebuild costs whatever your normal Windows build costs, which is a
few seconds once the Gradle daemon is warm.

On the page: pick an **OpMode**, press **Enable**, and your code drives the real
device. Enable is not optional — Phoenix gates motor output on DriverStation
enable state, so a disabled robot reads telemetry fine and moves nothing.

| Flag | Effect |
|---|---|
| `-Project <path>` | Work on that project instead of the current directory |
| `-SmokeTest` | Verify the rig. No driver station, no motion |
| `-TunerOnly` | Tuner X only: no robot code, and the bus armed. [Section 5](#5-tuner-x) |
| `-ArmMinutes <n>` | How long `-TunerOnly` stays armed. Default 30; `0` removes the limit |
| `-SkipBuild` | Skip the Windows build; launch the jar already in `build\libs` |
| `-BusName can1` | Force an interface name instead of auto-detecting |
| `-AllowBusMismatch` | Bring the bus up under a name your code does not ask for |
| `-RefreshNatives` | Re-extract the Linux JNI natives even if nothing changed |
| `-WebDSPort <n>` | Which port to serve the driver station on. Default 5809 |
| `-BenchdPort <n>` | Which port the guest daemon answers on. Default 5808 |
| `-Accel auto\|tcg\|whpx` | Emulate (`tcg`), or use the Windows Hypervisor Platform if it happens to be enabled. Default `auto` |

### The driver station in a browser

**Enable, the OpMode dropdown, the live log and the gamepads are served to your
browser** on `http://127.0.0.1:5809/`. The bench opens the page for you about ten
seconds in.

There is no Simulation GUI, and there cannot be: the guest is headless, so there
is no display for it to open on, and `libhalsim_gui` takes the JVM down with it
when it cannot initialise. So the driver station moved into a page.

This is not a viewer. The page's Enable writes the **same HAL control word** the
GUI's Enable button writes — one 64-bit word carrying the OpMode hash, the robot
mode, and the enabled / e-stop / DS-attached bits — so a motor is exactly as live
as it ever was. `guest/BenchDS.java` is the whole of it: it brings the HAL up,
registers the OpMode-options callback, starts a small `com.sun.net.httpserver`
server, and then calls your jar's own `Main-Class` by reflection, so the robot
runs *inside* the driver station's process rather than beside it.

The robot runs with its working directory set to a copy of **your project's**
`src/main/deploy` inside the guest, so deploy-directory reads behave as they do in
a normal desktop simulation.

**You never have to know the bus name.** Phoenix's Linux path opens *any*
SocketCAN interface by name, so the harness reads whatever your code already asks
for — `new CANBus("canivore")` — and names the interface to match. Your source
never leaves Windows and is never rewritten, so the code that runs is exactly the
code you built. If it cannot find a usable bus string it says so rather than
silently talking to nothing.

If your project declares **more than one** CAN bus, the harness stops and asks
you to pick with `-BusName`. One adapter serves one bus, and guessing would leave
every device on the other bus dead while still looking like a clean start.

#### What holds the enable up

A heartbeat from the page, and nothing else. The browser POSTs fifty times a
second while enabled; **400 ms of silence disables the robot and centres every
joystick**, and it does not matter why the beats stopped — tab closed, laptop
asleep, browser crashed, student walked off. The page also disables deliberately
when it stops being visible, which is the same rule the real FRC Driver Station
applies to its own window losing focus: a driver station you cannot see is one you
are not driving.

Three separate things stop a motor here, and only the first is code:

1. the heartbeat watchdog, at 400 ms;
2. the Phoenix enable lease — `Unmanaged.feedEnable` is good for 100 ms, so
   anything that stops the process at all takes the actuators down within a tenth
   of a second, with no Java needing to run;
3. Stop in CANable Bench (Ctrl-C in a terminal), which disables whatever the
   browser thinks.

Enable is **owned**: whichever page most recently pressed it holds it, and
heartbeats from any other tab are ignored, so a forgotten second tab cannot keep a
bus armed behind your back. Disable and E-stop are never ownership-checked — any
tab, any time — because the one thing a second window must always be able to do is
stop the robot. E-stop **latches**; clearing it is a deliberate second click, and
an Enable while it is latched is refused.

The port is bound to loopback and there is no authentication of any kind: the
Enable button is a POST with no credential. Do not forward it.

#### The gamepads, and the trap in them

Plug up to four Xbox pads into Windows. That is the whole procedure. Pads come
from the browser's own Gamepad API — nothing is handed to Linux, no virtual
devices are created, and the whole chain is one POST. Press a button on a
controller to wake it; browsers hide a gamepad until it is used. If none is
plugged in, the page says so and Enable still works.

**Xbox pads only,** as far as the browser's "standard mapping" goes. A DualSense
or 8BitDo running in DirectInput mode is either invisible or mapped differently;
most have a switch or key combination that puts them into XInput mode.

**Which `Joystick[]` a pad drives** defaults to the browser's own slot, which is
stable for the life of a connection and is not reused while a pad still holds it —
so unplugging the pad on `Joystick[0]` leaves `Joystick[1]` where it was. It is
*not* the XInput slot, though: no browser exposes that. Where the two disagree,
the dropdown beside each pad is how you say which you meant.

**A pad that goes away is held at neutral, not frozen.** Unplug one mid-session
and its joystick reads centred with every button released, while the other pads
carry on untouched. That matters more than it sounds: `leftTrigger` is bound to
`arm.runFast()` at 6 V in the workshop project, and a link that simply stopped
would leave the last value latched.

Now the trap, which cost nothing here only because it was found before a bench
session. **This WPILib alpha ships two Xbox-shaped controller classes that read the
same six HAL axes in different orders**, and your code has already picked one by
which class it imported:

| | axis 0 | 1 | 2 | 3 | 4 | 5 |
|---|---|---|---|---|---|---|
| `NiDsXboxController` | LX | LY | **LT** | **RT** | **RX** | **RY** |
| `Gamepad` | LX | LY | **RX** | **RY** | **LT** | **RT** |

Their buttons disagree too — `NiDsXboxController` has LeftBumper at 4 where
`Gamepad` has Back, and `Gamepad` carries a Guide button and four D-pad buttons
that `NiDsXboxController` has no numbers for at all. Six axes cannot serve both.
Pick the wrong one and **nothing errors: the right stick drives the triggers.**

The page defaults to the `NiDsXboxController` order, and that is not a preference.
It is what the Simulation GUI writes when **Map gamepad** is ticked, which is what
this bench has always delivered and what the workshop code reads
(`CommandNiDsXboxController`). The dropdown at the bottom of the gamepad panel
switches to the `Gamepad` layout, takes effect on the next 20 ms tick, is
remembered in the browser, and is written into the log so a session where the pad
did the wrong thing can be diagnosed afterwards.

Both mappings are asserted rather than believed. `tools/check-webds-page.js` runs
the page's own script against a stub DOM and a synthetic pad and checks every axis
and button lands where it should; run it after touching the table.

The alternative that needs no pad at all is `DriverStationSim.setJoystickAxis` /
`setJoystickButton`, injecting values from your own code.

#### What was measured

On this machine (Ryzen 7 5800H), guest at 4 vCPU and 3 GB, against a Talon FX
over the CANable at 1 Mbit:

| | pure emulation (TCG) | with WHPX, where it is enabled |
|---|---|---|
| Boot, to the guest answering | **52 s** | 10 s |
| A whole session, warm — push, stage, verify | **57 s** | 21 s |
| A whole session, **cold**, first run on a project | **713 s** | 55 s |
| `run` to the driver station serving, warm | **38 s** | 7 s |
| Driver-station control tick (asking for 20 ms) | **21.8 ms mean, 27.5 ms worst** | 20.8 / 22.5 ms |
| QEMU on the Windows side, robot running | ~105% of one core, 1.8 GB | lower |
| CAN frames in one session | 28,660 rx / 5,024 tx, **0 errors, 0 drops, 0 missed** | same |

The cold figure is the one to plan a lesson around, and almost all of it is the
native extraction described [below](#the-natives-problem-and-what-it-costs) —
**713 seconds against 57** for the same session once the guest has done it. A
second client polling the driver station (a browser *and* a script, say) moves the
control tick to about 24 ms mean and 29 ms worst; the robot's own loop is 20 ms,
so there is room but not a lot of it.

These are with the CPU model the bench actually asks for. `-cpu max` boots in
38 s and does the cold session in 543, and it is **not** what ships — see the note
on SIGILL below. Fourteen seconds of boot is a cheap price for a bench that does
the same thing twice.

And on the wire, which is the only evidence that counts. `candump` for five
seconds either side of pressing Enable in the browser, with the left trigger held
at 80%:

| CAN ID | disabled | enabled |
|---|---|---|
| `000401BF` — CTRE's enable broadcast | `34 00 80 …` | **`35 00 80 …`** |
| `02041D9F` — device `0x1F` = **Talon FX 31** | absent | **403 frames**, `00 02 77 01 …` |

The first row is the Driver Station enable bit flipping because a button in a
browser was clicked. The second is the whole chain in one line: the browser's
Gamepad API → an HTTP POST → HAL joystick axis 2 → `leftTrigger()` →
`arm.runFast()` → a frame on the wire addressed to the arm's Talon. A browser on
Windows pressed a button, and a motor on an emulated Linux machine's CAN bus
turned.

#### Two ways an emulated CPU lies, and what to do about them

Both of these are real, both are **intermittent**, and intermittent is worse than
broken — the same session does the same work correctly several times and then does
not.

**Do not run the guest with `-cpu max`.** That means "every feature the
accelerator claims to support", and under TCG some of those claims are not true.
The JVM reads CPUID, believes it, and the JIT emits an instruction the emulator
does not really implement:

```
#  SIGILL (0x4) at pc=0x00007e55b865d003
# Problematic frame:
# J 451 c1 java.net.URI.match(CJJ)Z java.base@25.0.4
```

which killed the Gradle daemon and failed the session as *"gradle could not
extract the linux natives"* — a message about the network, for a fault in the CPU.
`vm\start-vm.ps1` therefore asks for **Nehalem**: real silicon TCG models
faithfully, with SSE4.2 and POPCNT so the JVM still gets its common intrinsics. It
costs about fifteen seconds of boot time and buys a bench that does the same thing
twice. `-Cpu <model>` overrides it; do that with a measurement, not a hunch.

**The guest kernel sometimes panics on the way up**, roughly one boot in ten on a
busy machine:

```
Kernel panic - not syncing: IO-APIC + timer doesn't work!
```

That is the emulated timer failing calibration, not the image — the same image
boots either side of it. `start-vm.ps1` watches the console for it and restarts
the guest once by itself, which costs forty seconds and needs nobody to notice.
Twice in a row is a real signal and it stops and says so.

**A guest can also die mid-session**, and that one is not retried because there
is nothing useful to retry. Seen once, on a host that had 1.6 GB of 16 GB free at
the time:

```
Kernel panic - not syncing: Attempted to kill init! exitcode=0x0000008b
CPU: 2 PID: 1 Comm: systemd
```

— systemd taking a `SIGSEGV` after 32 minutes up, with no OOM kill, no
filesystem error and nothing else in the console before it. The cause was never
established, and host memory pressure is a suspicion rather than a finding.

What matters is what it cost, because that was designed for: nothing. QEMU stays
alive with a dead guest inside it, so the symptom is *benchd stops answering* —
which is the troubleshooting row that points here. `vm\start-vm.ps1 -Stop` and a
fresh start brought it back **in 13 s** with the copy-on-write overlay intact:
root filesystem clean, all 46 extracted natives still there under the same
fingerprint, the CTRE hardware natives and the staged jar still in place. Nothing
expensive had to be done again. Do **not** reach for `-Reset` when a guest dies
like this: restarting keeps the twelve minutes, and resetting throws them away.

#### Two findings worth keeping

**The log pane is a tail of a file, not a wrapper around `System.out`.** The one
line that proves a session is real — `CANbus Connected: canivore` — is printed by
Phoenix's native library straight to file descriptor 1 and never passes through
`java.lang.System.out`, so a Java-side tee would show every line except the one
that matters. `run-robot.sh` sends the whole process through `tee -i` instead
(`-i` so Ctrl-C reaches the JVM while the thing writing its last words down is
still alive), and `stdbuf -oL -eL` with it, because redirecting stdout into a pipe
flips libc from line-buffered to 4 KB-block-buffered for everything the native
libraries print.

**Java's dual-stack sockets are fine through QEMU's slirp, and were not fine
through WSL2's relay.** Java binds IPv6 dual-stack by default, so a listener on
`127.0.0.1` appears as `[::ffff:127.0.0.1]:5809`. WSL2's localhost forwarding
relay cannot reach that at all, and the failure is a refused connection that names
no cause — which is why an earlier version of this bench passed
`-Djava.net.preferIPv4Stack=true`. QEMU's `hostfwd` does forward to a dual-stack
listener; measured directly, `*:5809` in the guest answers HTTP 200 on the
Windows side. The flag is therefore **not** passed any more. Do not re-add it on
a hunch: there is a comment in `run-robot.sh` saying the same thing, because the
symptom it used to fix looks exactly like a broken port forward.

### Managing the guest

The guest is left **running between sessions** on purpose. Booting costs about a
minute under emulation and everything expensive a session builds lives on its
disk, so starting the bench twice in a lesson should cost one boot.

The **Guest** menu in CANable Bench has the three things you can do to it, and
from a terminal they are:

```powershell
vm\start-vm.ps1 -Status     # Guest > Status: what is running, and on which ports
vm\start-vm.ps1 -Stop       # Guest > Shut down: the guest, and the CAN relay with it
vm\start-vm.ps1 -Reset      # Guest > Reset the guest disk: throw its disk away
```

The window asks before the second and third, and says what the reset costs.

`-Reset` is cheap because the published image is never written to: the guest
writes to a copy-on-write overlay (`vm\disk.qcow2`) layered over it, so resetting
deletes one file instead of costing another 800 MB download — and the image's
SHA-256 stays checkable for the life of the install.

**The CAN relay's lifetime matches the guest's, and that is deliberate.** QEMU's
socket chardev keeps one connection and never releases a dead one, so a relay
restarted under a live guest can never be accepted again — the bus would go
silent on perfectly healthy hardware, with a `CloseWait` connection on port 9900
as the only evidence. So `run-bench.ps1` adopts a relay that is already running
rather than restarting it, and only `-Stop` kills one. If the launcher ever says
the CAN path is stuck, that is what it found, and `vm\start-vm.ps1 -Stop` followed
by a fresh run is the fix.

### From inside VS Code

The installer adds three commands to WPILib's VS Code, next to the ones you
already use. Press **Ctrl+Shift+P** and type "CAN":

| Command | What it does |
|---|---|
| `WPILib: CAN Simulate Robot Code` | Runs against the real hardware, gamepads included |
| `WPILib: CAN Bench: Tuner X only (no robot code, bus armed)` | Tuner X with nothing of yours running — and the bus armed |
| `WPILib: CAN Bench: Verify the rig (no driver station, no motion)` | The smoke test |

Each opens **CANable Bench** on the folder you have open and starts that run, so
nobody has to type a path or a bus name, and the Stop button is where it always
is. (From a bare clone with no `canable-bench.exe`, they fall back to a terminal
running `run-bench.ps1`, where Ctrl-C is the stop.)

WPILib ships VS Code in *portable* mode, which means its extensions live inside
the WPILib install rather than your user profile. A new WPILib version is a new,
empty extensions folder, so **after upgrading WPILib**, close VS Code and use
**Tools ▸ Add the CAN commands to VS Code** in CANable Bench. The installer runs
the same step and skips it, with a note, if VS Code is open at the time. From a
terminal it is `install-vscode.ps1`.

### The one file here that moves a motor: `reference/BenchAuto.java`

Everything else in the bench goes out of its way *not* to command motion, and
`-SmokeTest` is built that way on purpose. That leaves the last few inches
unproven: a smoke pass says Phoenix opened the real bus and that a device
answered on it, which is not the same as saying a `Command` you scheduled became
voltage at a motor.

`reference/BenchAuto.java` is the one thing here that closes that gap, and the
one thing here that will move a mechanism. Nothing loads it and no script
installs it. To use it, copy it into your project as:

```
src/main/java/first/robot/opmode/BenchAuto.java
```

The 2027 framework registers `@Autonomous` classes that live in the same package
as your `Robot` subclass or below it — `Robot` is in `first.robot`, so
`first.robot.opmode` qualifies — so there is nothing to register by hand.
Copying the file in is the whole install and deleting it is the whole uninstall.
Rebuild (an ordinary `run-bench.ps1` does), and **MOVES ARM - Bench Test**
appears in the OpMode list beside your own.

It is written against *this* workshop project: it wants a `Robot` with a public
`arm` field whose `runSlow()` and `stop()` return commands. On another project it
is a template to adapt, not a drop-in — and a mismatch is an ordinary Windows
build error (`the Windows build failed`), not a silent no-op.

**What sets it off.** The **disabled → enabled edge**, and nothing else. About
0.1 s after you press Enable it schedules `arm.runSlow()` — a hold at **3.0 V**
on the Talon FX at CAN 31 — and 0.6 s later (30 loops at 50 Hz) it cancels that
and schedules `arm.stop()`.

Two things about that trigger are worth knowing, because neither is guessable:

- **Picking it out of the list does nothing**, even if the robot is already
  enabled. That is deliberate, and it is a fix rather than a given: on WPILib
  2027 alpha-6 an OpMode's `periodic()` is registered at *selection* and is never
  gated on enable state, so the obvious tick-counter version of this file burned
  its whole window while still disabled — the test silently did nothing — and
  fired 3 V with no button press at all if you switched to it while already
  enabled. The file now arms in `start()`, which the framework calls only on the
  transition. **If the copy in your project has no `start()` method, it is the
  old version — replace it.**
- **Every Enable runs it again.** One pulse per Enable, not one per selection,
  because a fire-once latch would make every later Enable a silent no-op — the
  framework keeps the same object across an enable/disable cycle, so re-running
  would mean switching to another OpMode and back. This file exists to be re-run.
  The price is that while this entry is selected, Enable *always* means 3 V.
  **Select a different OpMode when you are done.**

**Why that is sharper than it reads.** Enable is a cheap input. The list entry
leads with `MOVES ARM` for that reason: the entry next to it is a `My Auto` whose
`periodic()` is empty, and in a dropdown the two would otherwise look identical.

Four things to settle before you enable it:

1. **Unload the mechanism and let it swing free** over its whole travel. 3 V is
   not a nudge on a geared arm.
2. **Nothing is watching the arm.** `runSlow()` is open-loop `VoltageOut` — no
   position feedback in the loop and no soft limits. It pushes for 0.6 s and
   stops wherever that left it.
3. **`stop()` does not hold it there.** The Talon is configured `Coast` so the
   arm is easy to move by hand, which also means gravity gets whatever the motor
   just handed it. The hazard outlasts the 0.6 s, so put nothing underneath.
4. **Give it real current.** The 1–2 A bench supply from [§2](#2-wire-it-up) is
   sized for a device that boots and talks, not one that turns. A current-limited
   supply sags when the 3 V goes on, and a browned-out Talon drops off the bus —
   which looks exactly like a wiring fault and is not one.

If all you want is confidence that the rig itself is healthy, you do not need
this file at all. `-SmokeTest` answers that question without moving anything.

### Why there is no Driver Station shortcut (checked, not assumed)

The obvious way to avoid writing a driver station is to let the real one on
Windows supply enable and joysticks over `halsim_ds_socket`. That does not work
on WPILib 2027 alpha-6, for three separate reasons — all measured on this bench
rather than inferred:

1. **The extension is a stub.** `HALSIM_InitExtension` in
   `libhalsim_ds_socket.so` prints `DriverStationSocket Initializing.`, registers
   itself, prints `DriverStationSocket Initialized!` and returns. It creates no
   thread and binds no socket. The packet-decoding code is all still compiled in —
   `DSCommPacket::DecodeUDP`, and a `SetupEventLoop` that binds UDP 1110 — but
   the only thing that would start it is an exported function named, in earnest,
   `ThisIsAHackDontCallThis()`, which has **zero call sites** in the library.
   Confirmed at runtime too: with the robot up and the extension reporting
   `Successfully loaded extension`, `ss -lunp` shows **no UDP 1110** and
   `ss -ltnp` shows **no TCP 1740**. The only ports the program listens on are
   5810 for NetworkTables and 1250 for Phoenix's own diagnostics server
   ([section 5](#5-tuner-x)). Waiting for the next alpha does not help — alpha-7
   drops this protocol entirely in favour of SystemCore's `mrclib`.

   If you want to check this yourself, the library on the bench matches allwpilib
   tag `v2027.0.0-alpha-6` (commit `878da3d`), and `ThisIsAHackDontCallThis` has
   no caller anywhere in that tree.

2. **A datagram would not reach the guest anyway.** The guest is behind QEMU's
   slirp networking and is reachable only through the TCP ports the launcher
   forwards by name. UDP 1110 is not one of them, and adding it would be adding a
   forward for a socket nothing binds.

3. **The DS protocol carries no OpMode.** In 2027 the active OpMode arrives
   through the HAL control word, written by `HALSIM_SetDriverStationOpMode`,
   which only `halsim_gui` calls. A Driver Station could set enable, mode and
   joysticks and the robot would still sit in `nonePeriodic()`.

The 2027 FIRST Driver Station itself is real and shipping — that part is fine. It
is the simulation-side plumbing that is not there yet, and 2027's move to
SystemCore replaces the robot↔DS transport, so the 2026 DS is not a fallback.

**So the bench grew its own.** All three obstacles above are about a *protocol* —
a DS process talking to a robot process over a socket that is either a stub, or a
datagram nothing carries, or too narrow to describe an OpMode. None of them
applies to a driver station that is already inside the robot's JVM and writes the
HAL control word directly, which is what `guest/BenchDS.java` does. It is the
Simulation GUI's Enable button with the window taken off and a browser put on
instead, and it is measured against a Talon FX above rather than reasoned about
here.

---

## 5. Tuner X

While `run-bench.ps1` is running, point Tuner X at:

```
127.0.0.1
```

Phoenix runs its diagnostics server **in-process** on port 1250 — the same
channel it uses against a roboRIO — and the launcher forwards that port out of
the guest to Windows localhost. You get device configuration, self-test and
firmware tools while your code is running, exactly as on a robot.

It only exists while something the bench started is running. Stop the robot and
Tuner X disconnects; that is expected, not a fault.

### Tuner X with no robot code

```powershell
C:\path\to\canable-bench\run-bench.ps1 -TunerOnly
```

This is the CANivore-on-a-desk workflow. Nothing of yours is built and nothing of
yours runs: the bench brings the bus up, starts the diagnostics server, and holds
the actuator enable itself, so **Tuner X's Control tab can drive a device with no
Enable to press anywhere.** Stop ends it, and it stops itself after 30 minutes
(*Tuner X armed for* under Advanced options, or `-ArmMinutes`).

**Why that works, since it is the thing everyone assumes needs a Driver Station.**
CTRE actuators switch their output off unless they keep receiving an enable
signal — roughly every 100 ms. On a robot that comes from the Driver Station. On
a CANivore bench it comes from Tuner X, whose built-in CANivore USB server calls
`Unmanaged.feedEnable()` for you while Control is enabled. Here it comes from the
bench writing the **HAL DriverStation control word** directly — the same word
`libhalsim_gui`'s Enable button writes, which is why no GUI is needed to write it.

**`Unmanaged.feedEnable()` on its own is not enough, and it fails in the most
misleading way available.** It is tempting to stop there, because Phoenix's
`AutoFeedEnable` is a 100 Hz notifier whose entire body is
`if (RobotState.isEnabled()) Unmanaged.feedEnable(...)` — which reads like proof
that the two are the same act. They are not. Measured on this bench, against a
Talon FX, with the HAL initialised:

| What the bench does | `Unmanaged.getEnableState()` | `talon.getRobotEnable()` | Motor |
|---|---|---|---|
| `feedEnable()` only | `true` | **`Disabled`** | dead |
| `+ DriverStationSim.setEnabled(true)` | `true` | **`Enabled`** | turns |

So the local flag says `true` through an entire session in which the device is
refusing. `AutoFeedEnable` is what the *Java* layer calls, not the whole of what
reaches the wire: with the HAL up and its DriverStation saying disabled, the frame
that goes out says disabled too. `-TunerOnly` therefore does both — writes the
control word **and** feeds the unmanaged enable.

One good consequence: because the enable it supplies *is* a Driver Station enable,
an **FRC locked** device is fine here. (CTRE actuators become locked once they
have been on a roboRIO CAN bus and then demand the Driver Station enable
specifically. No factory default is needed for this mode.)

**Verified end to end on real hardware**, no robot code and no driver station:
Tuner X's Control tab driving a Talon FX at `deviceEnable=Enabled`,
`motorV=1.5 V`, `vel=13.4 rot/s`, with the slider's value visible changing on the
wire.

**`-TunerOnly` needs a jar, but runs none of it.** It puts your project's shadow
jar on the classpath as a *library bundle* — it is the copy of Phoenix and WPILib
guaranteed to match the natives staged beside it — and launches
`TunerServer.java` instead, compiled from source at launch. A **stale** jar is
fine, which is the point: this is the mode that still works on the day your code
will not compile and a motor needs turning. If there is no jar at all, build one
once with `.\gradlew.bat shadowJar`.

**What it does not do.** It never commands a motor. The only device it creates is
a CANcoder — a sensor, with no output to command — and only because instantiating
some CTRE device is what opens the bus and starts diagnostics. Every control
request on the wire in this mode came from Tuner X.

**The safety shape is different from every other mode, so read this once.** The
bus is armed for the whole session with no robot code watching it and no Enable
that anyone has to press. Treat it the way you would a CANivore bench: unload the
mechanism first. What protects you is the enable's own 100 ms lease — Ctrl-C, a
closed terminal, a killed process, a stopped guest or a JVM crash all take the
output down within a tenth of a second, without needing any code of ours to run.

---

## 6. Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `running scripts is disabled on this system` | PowerShell's execution policy, on a bench downloaded as a ZIP rather than cloned. Either use the installer exe, or `Get-ChildItem -Recurse <bench> \| Unblock-File` and launch with `powershell -ExecutionPolicy Bypass -File ...`. |
| "Windows protected your PC" on the installer | Expected. `canable-bench-setup.exe` is not code-signed. **More info** → **Run anyway**, or clone the repository and read every line first. |
| The exe is blocked, quarantined or vanishes | Not SmartScreen. See [When Windows will not let it run](#when-windows-will-not-let-it-run). |
| `there is no vm\qemu\qemu-system-x86_64.exe` / `no guest image` | A clone rather than an install. Those two are release assets: unzip `qemu.zip` into `vm\qemu\` and put `bench.qcow2` in `vm\`. |
| `the guest never answered on 127.0.0.1:5808` | The guest did not finish booting. `vm\vm-console.log` is what it printed on the way up; `vm\vm-stderr.log` is what QEMU said. A kernel panic there is [a known intermittent](#two-ways-an-emulated-cpu-lies-and-what-to-do-about-them) and gets one automatic retry. |
| `qemu-system-x86_64.exe` exits instantly with nothing on screen | Usually Defender **ASR** — most often *Block executable files from running unless they meet a prevalence, age, or trusted list criterion*. Read `vm\vm-stderr.log` first in case it is something ordinary. |
| `protocol N, this launcher speaks 1` | The guest image and the checkout disagree. Update the bench, or `vm\start-vm.ps1 -Reset` if you replaced the image. |
| `the CAN path is stuck` | QEMU's socket chardev is holding a dead connection and will never accept another relay. `vm\start-vm.ps1 -Stop`, then run again. |
| `no CANable found` | Windows cannot see the adapter as a COM port. Check it is an **slcan** device (`16d0:117e`) and not a candleLight one — the latter cannot work here at all. `[System.IO.Ports.SerialPort]::GetPortNames()` lists what Windows has. |
| `more than one CANable is plugged in` | One relay carries one bus. Unplug the other, or name the port: `vm\can-relay.ps1 -Com COM7`. |
| `the CANable is attached to WSL` | Something on this machine handed the adapter to Linux with `usbipd`, and while it holds it Windows has no COM port at all. `usbipd detach --busid <n>` gives it back. Needs no administrator. |
| The COM port cannot be opened | Close Tuner X and any serial terminal — they take the port exclusively. If it still fails on a managed machine it is a device-installation or removable-storage policy. |
| `frames in 2s: 0` / `nothing is talking on <bus>` | Device unpowered, mis-wired, or unterminated. Check the status LED first — dark means no power. The software half of the rig is fine when you see this; do not go looking at natives. |
| `slcand failed` | Usually a race on the serial console. The script retries once; if it persists, stop the guest and run again. |
| `could not write the bus report` / `has no line reading frames=` | The bench will not say "bench is up" when it cannot record what answered on the wire, because every later check reads that one file. The first message is a full guest disk; the second means the file is there but nothing can parse it. |
| `the bus report was written by a different run` | Two sessions overlapping, or an interrupted one. Run again; if it repeats, `vm\start-vm.ps1 -Stop` and start clean. |
| `the Windows build failed` | It is your project's own build. Fix it in the editor; the bench never sees code Gradle refused to compile. |
| `no shadow jar in build\libs` | Run `.\gradlew.bat shadowJar` once. `-SkipBuild` cannot launch a jar that was never built. |
| `cannot tell which one is yours` | Two `*-all.jar` files, usually after renaming the project folder. Delete `build\libs` and rebuild. |
| `more than one Phoenix6 vendordep` | Two `Phoenix6-*.json` files in your project's `vendordeps/` — a hand-copied vendordep, or a merge that kept both sides. Nothing can tell which one your code is built against, so neither the natives download nor the version-drift check will guess. Delete the stale one and re-run. |
| `could not read a "version" out of ...` | The Phoenix vendordep is not valid JSON, or has no `version` key. Without it nothing can confirm the hardware natives match your code, so the launch stops. Re-add the vendordep in VS Code. |
| `build files changed since the natives were extracted` | Not an error, but not a quick run either: a vendordep or the GradleRIO version moved, so the Linux natives are being re-extracted on an emulated CPU. Expect about twelve minutes. |
| `gradle could not extract the linux natives` | Usually no network on a first run, or a vendordep version that does not exist. Re-run; `-RefreshNatives` forces a retry. A `SIGILL` in the log instead means the guest is running the wrong CPU model — see [above](#two-ways-an-emulated-cpu-lies-and-what-to-do-about-them). |
| `is NOT the pristine simulation build` | Something overwrote `/opt/bench/jni` with hardware libraries, which would make the ABI checks meaningless. `vm\start-vm.ps1 -Reset` and run again. |
| `Phoenix reported 'sim'` | Hardware natives did not load. Check the `JNI ABI parity` lines in the output; `-RefreshNatives` re-stages them. |
| `never printed 'CANbus Connected: <bus>'` | The robot ran its whole window and never opened a bus. Look for an exception in the full log; if the log simply stops partway through startup, this machine needs a longer window. Raise `$window` in `run-bench.ps1`; it bounds the robot only, so raising it costs nothing else. |
| `the robot program never started` | `run-robot.sh` stopped before it launched java. The `[FAIL]` line above it says why, usually stale natives or a half-swapped overlay. |
| `hit its ...s backstop` | Staging (the ~250 MB native copy) did not finish in time, so the robot was cut off rather than given its window. A slow or busy machine, not a broken robot. Re-run; if it repeats, give staging a bigger allowance in `run-bench.ps1`. |
| `JNI ABI mismatch` | A Phoenix upgrade broke the drop-in assumption. **Stop and investigate** — do not work around it. |
| `another bench session already owns ...` | A second `run-bench.ps1` while the first is still up. Both stage the same shared library directory, and the second would rewrite ~255 MB of `.so` files underneath the first one's running JVM. Stop the other session, then retry. There is no file to delete — the lock is held by the running process itself and the kernel drops it the moment that process dies, however it dies, so it is never stale. |
| `hardware native missing: ...PhoenixTools...` | The CTRE tools archive did not extract. `-RefreshNatives` re-fetches it; the harness refuses to launch half-swapped rather than run on a mixed library set. |
| `no javac in ...` | `-TunerOnly` compiles `TunerServer.java` at launch, so it needs a JDK. The guest image ships one; if this appears, the image is not the one this checkout expects. |
| `no jar in build\libs to take Phoenix and WPILib from` | `-TunerOnly` runs no robot code but still borrows Phoenix and WPILib from your shadow jar, because that is the copy known to match the natives. Any jar will do, however old: `.\gradlew.bat shadowJar` once. |
| The driver station page is blank or will not load | It is served from inside the guest on 5809. Give it the ten seconds the launcher warns about; if it never comes, the end of the log in the window says whether the JVM started. |
| No gamepad on the page | Press a button on it. Browsers hide a gamepad until it is used. If it still does not appear, it is not in XInput mode. |
| The right stick drives the triggers | The layout dropdown. Your code imports `Gamepad`, not `NiDsXboxController`. [The trap](#the-gamepads-and-the-trap-in-them). |
| Motor will not move | The robot is disabled. Press **Enable** on the page — and check the page is *visible*, because a hidden tab disables deliberately. |
| Motor will not move under `-TunerOnly` | Ask the device rather than the bench — `unmanaged feed: true` in the banner is a **local flag** and says nothing about what the device believes. `DriverStation enabled: true` is the line that matters. If both are true and it still will not move, the usual cause is a **stale Tuner X session**: restarting the bench drops the diagnostics connection, and a Control tab left open from the previous run keeps its slider but commands nothing. Reconnect Tuner X to `127.0.0.1`, re-enable Control, and drag again. |
| Tuner X shows the device but the Control tab does nothing | Same thing, nearly always. Watch the device's `mode` — if it reads `VoltageOut` while the output stays at 0, Tuner has latched a mode but is sending no live value, which is what a dead control session looks like. Reconnect. |

### When Windows will not let it run

Three completely different things block a downloaded executable on a managed
machine, they look similar, and only one of them has a student-side answer. Tell
them apart before asking anybody for anything.

| What you see | What it is | What to do |
|---|---|---|
| **"Windows protected your PC"**, with *More info* → *Run anyway* | **SmartScreen** reputation. The exe is not code-signed, so it has no reputation. This is the expected first-run experience and is not a policy block. | Click *More info*, then *Run anyway*. Nothing else is needed. |
| **"This app has been blocked by your system administrator"**, or the exe simply refuses with no dialog you can dismiss | **AppLocker** or **WDAC** application-control policy. A student cannot override this and no switch in this project can either. | Ask IT to allow `%USERPROFILE%\canable-bench\`, or use the fallback below. |
| The download **disappears**, or "the file contains a virus", or Protection History shows a detection | **Endpoint protection** — Defender or a third-party AV — quarantined it. An unsigned self-extracting installer that unpacks an emulator is a fair description of something worth looking at. | Ask IT for a folder exclusion. Do not disable the AV. |
| The installer runs, but `qemu-system-x86_64.exe` exits instantly with nothing on screen | Usually a Defender **ASR** rule — most often *Block executable files from running unless they meet a prevalence, age, or trusted list criterion*. | Ask IT to exclude the folder from that rule. `vm\vm-stderr.log` is worth reading first, in case it is something ordinary. |
| The bench starts, but the CANable's COM port cannot be opened | A **device installation** or **removable storage** policy, or something else already has the port. | Close Tuner X and any serial terminal first. If it still fails, it is policy. |

To tell an application-control block from an antivirus one without guessing:

```powershell
# Is application control blocking this exact file? (may need IT to run)
Get-AppLockerPolicy -Effective -Xml | Out-File "$env:TEMP\policy.xml" -Encoding utf8
Test-AppLockerPolicy -XmlPolicy "$env:TEMP\policy.xml" `
  -Path .\canable-bench-setup.exe -User Everyone

# Did antivirus take it?
Get-MpThreatDetection | Select-Object -Last 5 InitialDetectionTime, Resources
```

An AppLocker denial is also logged to *Applications and Services Logs → Microsoft
→ Windows → AppLocker → EXE and DLL* as event **8004**; an ASR block appears in
*Microsoft-Windows-Windows Defender/Operational* as event **1121**. Both of those
are usually readable only by IT, which is itself useful information: if you cannot
see the log, you cannot fix the cause either, and the fallback is the answer.

### The fallback: one Linux box the whole team browses to

If a school PC will not run the installer, nothing about the bench has to change —
only where it runs. The driver station is served over HTTP, so a single Linux
machine the team owns (an old laptop, a Raspberry Pi 4 or better) with the CANable
plugged into it *is* the bench, and every student reaches it with a browser. No
installer, no policy, nothing on the school PC but a URL.

Everything in `guest/` is ordinary Linux and needs nothing changed —
`bench-up.sh`, `natives.sh`, `stage.sh`, `run-robot.sh`, `BenchDS.java` and
`benchd.py` all run on a normal distribution as they are. What a from-scratch
bench box needs installed is exactly the package list in `vm/build-image.sh`'s
cloud-init block: `can-utils`, `rsync`, `unzip`, `curl`, `gawk`, `binutils`,
`psmisc`, `linux-modules-extra-$(uname -r)` and a JDK. On a real distribution the
CANable is a plain `/dev/ttyACM0` and there is no relay in the picture at all.

Then, with `/opt/bench` populated:

```bash
sudo BENCH_RUN_ID=box BENCH_CAN_TTY=/dev/ttyACM0 /opt/bench/bench-up.sh canivore
MODE=webds BENCH_BUS=canivore /opt/bench/run-robot.sh
```

**Read this before you do that.** The driver station binds the wildcard address
by default (`BENCH_WEBDS_BIND`, `0.0.0.0`), which is harmless inside the guest —
nothing reaches it there but one forwarded port on Windows loopback — and is a
different thing entirely on a box plugged into a school network. There is **no
authentication of any kind** on that page: the Enable is a POST with no
credential, and anyone who can reach the port can arm the bus. That is fine on an
isolated switch or a robot-lab VLAN. The heartbeat, the ownership rule and the
100 ms Phoenix lease all still hold — whoever last pressed Enable holds it, and it
dies with their page — but none of those decide *who* is allowed to press it. Set
`BENCH_WEBDS_BIND=127.0.0.1` if the box is the only thing that should drive it.

---

## What it is actually doing

Worth understanding, because the failure modes are otherwise baffling.

**Windows never runs a shell in the guest.** There is no `wsl.exe` to reach
through and no SSH the launcher depends on, so everything Linux-side happens
through one HTTP daemon: `guest/benchd.py`, on a forwarded port. The launcher
pushes files to it, asks it to run one phase at a time, and polls a byte offset
for the log. `lib\Benchd.ps1` is the only thing that talks to it, and it speaks
nothing but PowerShell 5.1's own `Invoke-WebRequest` — because the machine this
was built for has nothing else installed.

**The CANable never leaves Windows.** It is an slcan-firmware adapter, which
Windows presents as a COM port on its own in-box `usbser` driver. `vm\can-relay.ps1`
copies bytes between that COM port and a QEMU socket chardev; inside the guest
that chardev is a virtio console (`/dev/hvc0`) which `slcand` drives, producing an
ordinary SocketCAN interface. So there is no driver to install and no device to
hand over — and that one property is what makes the whole thing possible without
an administrator.

**Only the jar crosses the boundary.** You build on Windows; the launcher pushes
`build/libs/*-all.jar` to `/opt/bench/run/robot.jar` and nothing else. That is
safe because the shadow jar contains **zero** native libraries — every `.so` is
loaded from `java.library.path` — so the same jar is correct on either platform.
Checked, not assumed: a Windows-built and a Linux-built jar of this project match
entry for entry, all 3127 of them, CRC by CRC.

### The natives problem, and what it costs

This is the honest weak point, so it is worth stating plainly.

The one thing Windows cannot produce is the **Linux** JNI natives. A Windows build
extracts `.dll` files, and WPILib publishes no `linuxx86-64` artifacts into the
offline maven repo that ships with the Windows installer. So `/opt/bench/deps`
holds a Gradle project with **no source at all** — just `build.gradle`,
`settings.gradle`, `vendordeps/`, `gradle/wrapper/` and `.wpilib/` — and
GradleRIO's `extractReleaseNative` task runs there to produce the 46 Linux
libraries. That task has no dependency on `compileJava`, which is what makes a
source-less project work.

On a real CPU that takes about five seconds. On an emulated one it is **the
difference between a 57-second session and a 713-second one** — Gradle downloads
itself, resolves the project's dependencies and extracts 46 shared libraries, all
on a CPU being simulated in software. It happens:

- on the **first run** of a project on a given machine, and
- whenever `build.gradle`, `settings.gradle`, `gradle.properties`,
  `vendordeps/` or the Gradle wrapper properties change — because any of those
  can change which natives resolve.

It does **not** happen on an ordinary session. `stage.sh` hashes those files and
stores the hash next to the libraries it produced, and writes that stamp **last**,
only after the libraries are confirmed on disk — so a refresh interrupted halfway
is retried rather than trusted. The launcher reads that fingerprint out of the
guest before it starts anything expensive and says which kind of run this is going
to be.

One thing that check cannot see: an artifact **re-published under the same version
string**, which alphas do. Gradle caches by coordinate, so nothing anywhere would
notice. `-RefreshNatives` is the escape hatch; reach for it if a WPILib alpha is
re-cut without the version moving.

Two things make it bearable, and a third would make it go away:

- The guest keeps its Gradle cache, so a later refresh re-extracts from local
  zips and never returns to the network.
- The guest stays up between sessions, so a lesson pays this once at most.
- **`benchd` accepts a pre-extracted natives bundle** over `POST /natives`, which
  is the route out: one team project has one fingerprint, so a bundle extracted
  once on a machine with a real CPU would let every school PC skip Gradle
  entirely. That is not wired into the launcher yet — the endpoint and the
  fingerprint reporting exist so that it can be.

Gradle drops the libraries in `/opt/bench/deps/build` and `stage.sh` syncs them
into `/opt/bench/jni`, leaving two byte-identical copies of the same 46 files. It
deletes Gradle's once the sync has been verified and stamped — about 250 MB, and
nothing reads it again. Only the *extracted* copy goes: the downloaded artifacts
stay in that coordinate-keyed cache.

### GradleRIO loads the wrong Phoenix native

For desktop simulation it extracts Phoenix's `*_Sim*` libraries, which route every
device to a simulator regardless of the CAN bus string — silently, reporting
`StatusCode.OK` and `isConnected() == true` for a bus that cannot exist. CTRE also
ships real `linuxx86-64` hardware builds in the same vendordep, and they are
ABI-identical — Phoenix6 exports 53 JNI symbols either way, PhoenixTools 205 — so
the bench overlays them under the `_Sim` filenames and launches the jar directly
instead of via `gradlew simulateJava`. `run-robot.sh` re-checks both libraries'
export parity on every launch and refuses to start if it ever breaks.

Both names matter. The hardware `libCTRE_Phoenix6.so` has a `DT_NEEDED` on the
*plain* `libCTRE_PhoenixTools.so` while the sim build needs the `_Sim` name, so
the overlay writes all four filenames and then compares each staged file against
its source — `cp` reporting success is not the same as the bytes being on disk.

Parity alone would be a weak gate if the pristine copy could ever be replaced by
the hardware one, because then it would be comparing a library with itself. So
the harness also checks identity directly: the hardware `libCTRE_PhoenixTools.so`
contains the string `socketcan`, and the simulation build contains it zero times.
Hardware without it, or a "pristine" copy with it, stops the launch.

---

## Why this needs Linux at all

Reasonable question, since everything else in the workflow is on Windows.

`SocketCAN` is a **Linux kernel API**. `can0` has no meaning on Windows, and
Phoenix's Windows build reaches hardware exactly one way: CTRE's own USB
protocol to a CANivore. This was checked against CTRE's actual shipped binaries
rather than assumed — searching them for SocketCAN support:

| Build | `socketcan` | `can0` | `CANivore` |
|---|---|---|---|
| Windows `CTRE_PhoenixTools.dll` | **0** | **0** | 172 |
| Windows `CTRE_Phoenix6.dll` | **0** | **0** | 1 |
| Linux `libCTRE_PhoenixTools.so` | 1 | 1 | 313 |

There is no SocketCAN code in the Windows build. A pure-Windows version of this
rig is not a matter of effort — the code does not exist to call. Linux is doing
the one job only it can do: being the CAN transport. Which is also why it is worth
carrying a whole emulated operating system around to get it.

### How to stop the robot, and what happens if it stops badly

**The Stop button in CANable Bench, or Ctrl-C in a terminal.** That is the clean
stop: the JVM runs its shutdown hooks, Phoenix commands neutral and closes the
bus, and the harness's own cleanup runs after it. The two are the same act — the
button asks the guest to end the session exactly as Ctrl-C's cleanup did, and
only if the script is somewhere with no session to end (a Windows build, a guest
still booting) does it stop the script itself. Closing the window asks first.

Closing the browser tab is *safe* but is not the same act. It stops the heartbeat,
which disables the robot inside 400 ms and centres every joystick — so nothing is
moving — but the robot program is still running and the bus is still open. Stop
is what ends the session.

That distinction matters for more than tidiness. **A crash runs no shutdown
hooks**, so Phoenix never commands neutral. What stops the motor then is the
*device's own* control-frame timeout — a Phoenix 6 device needs a periodic signal
from the robot program to stay enabled and disables its output when that signal
stops. That is hardware doing the right thing rather than software, and with the
workshop `Arm` configured `NeutralMode.Coast` it coasts to a stop rather than
braking.

So never use "kill the window" as the way to stop something that is moving.
Release the control or disable first, then stop, then close. It is also why the
mechanism should be unloaded and free for any first test: on this rig the software
is not the last line of defence, and once in a while it is not a line of defence
at all.

**Worth saying plainly:** a CANivore costs about $300 and is the supported,
plug-in-and-go answer. This rig trades money for complexity. If the goal is
"students plug in and it works", buying CANivores may genuinely be the better
call, and this is the free fallback or the second station.

## Limits

- **Not a supported CTRE configuration.** Substituting natives inside a
  vendordep is a deliberate override. Nothing obliges CTRE to keep the two
  builds ABI-identical in future releases.
- **Do not tune closed-loop gains on this rig.** slcan is a serial protocol and
  materially slower than a CANivore, software emulation adds its own jitter on
  top, and the timing was never characterised. Gains you find here will not
  transfer to the robot.
- **Good for:** verifying wiring and device IDs, exercising command and OpMode
  logic, teaching the framework, and Tuner X configuration.
- **Trust the bus line, not the status code.** Assert on
  `[phoenix] CANbus Connected: can0` or on `isNetworkFD`. `StatusCode.OK` is
  returned by the simulator too.
- **The driver station has no authentication.** It is bound to loopback for that
  reason. The Enable button is a POST with no credential.
