# Setting up the CANable bench on a new computer

Run your robot code against **real** CTRE hardware over a ~$30 CANable adapter,
with the WPILib Simulation GUI, up to four game controllers, and Phoenix
Tuner X — no CANivore and no roboRIO.

Two commands. `setup.ps1` once per computer, `run-bench.ps1` every session.

The bench is a **standalone tool**: it lives in its own folder, outside your
robot code, and works on any WPILib project. Both commands operate on the
directory you are standing in, or on whatever you pass to `-Project`.

---

## 1. What you need

**Hardware**

| | |
|---|---|
| CANable adapter | USB-to-CAN, **slcan** firmware (`16d0:117e`) or candleLight/gs_usb (`1d50:606f`) |
| A CTRE device | Talon FX / Talon FXS / CANcoder, with **its own 12 V supply** |
| 120 Ω termination | On the bus. The CANable usually has a jumper or solder bridge |
| Game controller | Optional, and up to four. Xbox pads are known to work |

**Windows**

Four things have to be true before setup can start. Everything else it installs
for you.

| | |
|---|---|
| **64-bit Windows 10 (21H2+) or 11** | With virtualization enabled in BIOS/UEFI. On a laptop this is usually already on; on a desktop with a fresh BIOS it often is not. |
| **The modern WSL, updated** | `wsl --version` must answer with a version number. If it prints usage instead, you have the old in-box WSL — run `wsl --update`. If WSL is missing entirely, `wsl --install` in an **admin** PowerShell, then **reboot**. |
| **WPILib installed, and a project that builds** | Setup pins the Linux natives to the versions *your* project declares, so it needs one. `.\gradlew.bat build` should already work — the bench uses your existing Windows toolchain, it does not install a second one. |
| **Administrator, once** | Two steps genuinely need it: installing usbipd-win, and claiming the CANable for WSL. You will see UAC prompts. Nothing else is elevated. |

Also worth knowing before you start:

- **~15 GB of free disk**, mostly the Ubuntu distro and a Gradle cache that
  starts empty. If your WSL kernel has no prebuilt modules (see below), budget
  **another 12 GB** for the one-time kernel build.
- **Network access** to the Ubuntu archive, CTRE's maven, and Gradle's CDN. A
  school proxy that intercepts TLS is the single most common reason setup stops
  partway.
- **Your WSL kernel version matters**, and it is the one prerequisite you cannot
  install your way out of. See [below](#does-the-wsl-version-matter).

### Does the WSL version matter?

The WSL *app* version only has to be modern enough to install a distro without
prompting — anything from `wsl --update` is fine. The **kernel** version is the
one that decides whether setup takes ten minutes or forty.

WSL is missing the CAN and joystick drivers, so the bench supplies them as
kernel modules — and a kernel module only loads into the exact kernel it was
built against. This repository ships prebuilt ones:

```
prebuilt/
  6.6.87.2-microsoft-standard-WSL2/    slcan vcan vxcan gs_usb joydev
```

Check what you have, and compare:

```powershell
wsl -d Ubuntu-24.04 -- uname -r
```

- **It matches a folder above** — setup uses them and never opens a compiler.
  About ten minutes, nearly all of it downloading.
- **It doesn't** — setup builds them from Microsoft's kernel source. 20–30
  minutes and ~12 GB, once. It then caches the result into
  `prebuilt/<your-kernel>/`. **Commit that folder and push it**: every machine
  after this one on the same kernel skips the build entirely, which is the whole
  point of that directory being in the repository.

Two consequences worth planning around:

1. **Set up your machines on the same WSL version.** A lab of identical images
   pays the build cost once. Mixed versions pay it per kernel.
2. **`wsl --update` later changes the kernel**, and the modules stop loading.
   That is not a failure you have to debug — the bench says
   `kernel changed underneath the bench`, and re-running `setup.ps1` fixes it.

### A note on running the scripts

If you cloned with `git`, nothing here applies. If you downloaded a ZIP from
GitHub, every file inside arrives marked as coming from the internet, and
PowerShell's default execution policy refuses to run unsigned `.ps1` files at
all — `setup.ps1` will fail with *"running scripts is disabled on this system"*
before it does anything. Either use the [installer](#3-set-up-the-computer-once),
which side-steps both, or unblock the folder once:

```powershell
Get-ChildItem -Recurse C:\path\to\canable-bench | Unblock-File
powershell -ExecutionPolicy Bypass -File C:\path\to\canable-bench\setup.ps1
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

## 3. Set up the computer (once)

Plug the CANable in first — setup claims it for WSL while it is there.

### The installer

Download **`canable-bench-setup.exe`** from
[Releases](https://github.com/JosephTLockwood/canable-bench/releases) and run it.
It unpacks the bench to `%USERPROFILE%\canable-bench`, asks which robot project
to pin the natives to (or uses the folder you ran it from), and runs setup.

```powershell
canable-bench-setup.exe                                   # asks for the project
canable-bench-setup.exe --project C:\path\to\YourRobot    # or tell it
canable-bench-setup.exe --dir D:\tools\canable-bench      # unpack elsewhere
```

**Windows will say "Windows protected your PC."** The executable is not
code-signed — signing needs a certificate this project does not have. Click
**More info**, then **Run anyway**. If you would rather not trust an unsigned
binary, the clone below does exactly the same work and you can read every line
of it first.

When it finishes it leaves a `run-bench.cmd` next to the bench with your project
baked in, so every session after this one is a double-click.

### Or from a clone

```powershell
git clone https://github.com/JosephTLockwood/canable-bench.git
cd C:\path\to\YourRobotProject
C:\path\to\canable-bench\setup.ps1
```

Clone rather than download a ZIP, or read
[the note above](#a-note-on-running-the-scripts) first.

Setup needs a robot project because the natives it downloads are pinned to the
versions that project declares. That does not tie the bench to it — `run-bench`
re-checks the Phoenix version and the dependency fingerprint every session and
refreshes whatever moved, so the same bench serves every project on the machine.

Expect a few UAC prompts — those are the steps that genuinely need admin
(installing usbipd-win, claiming a USB device). It will:

- install WSL2 + Ubuntu 24.04 if missing
- install usbipd-win, the Linux toolchain, `can-utils` and JDK 25
- install the kernel modules WSL is missing (see [below](#what-it-is-actually-doing))
- download CTRE's Linux hardware natives, at the version your vendordep pins
- extract WPILib's Linux JNI natives (the one thing a Windows build cannot make)
- create a `frc` user and restart WSL

**Time:** about 10 minutes if the bench's `prebuilt/` folder has modules for your WSL
kernel. Most of that is one-off downloading: the Gradle distribution and every
WPILib/CTRE `linuxx86-64` native, on a Linux-side Gradle cache that starts empty.
That cost used to be paid on the first launch instead; setup absorbs it now so
sessions start fast.

If there are no prebuilt modules for your kernel, setup also builds them from
source — 20–30 minutes and ~12 GB of disk, once — then caches the result into the
bench's own `prebuilt/<kernel>/` folder. Commit that and the next machine with
the same WSL kernel skips the build entirely.

Verify without touching a motor:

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

---

## 4. Run it (every session)

```powershell
C:\path\to\canable-bench\run-bench.ps1
```

That attaches the adapter, brings up the bus, builds this project **on Windows**
with your own Gradle, copies the resulting jar into WSL, and launches it with the
Simulation GUI.

Nothing but the jar crosses over. There is no copy of your source inside Linux
and no second Gradle build, so the code that runs is exactly the code you just
built — and a rebuild costs whatever your normal Windows build costs, which is a
few seconds once the Gradle daemon is warm.

In the GUI: pick an **OpMode**, press **Enable**, and your code drives the real
device. Enable is not optional — Phoenix gates motor output on DriverStation
enable state, so a disabled robot reads telemetry fine and moves nothing.

| Flag | Effect |
|---|---|
| `-Project <path>` | Work on that project instead of the current directory |
| `-NoController` | Do not stream gamepads in. They are streamed by default |
| `-Pads 4` | Force four virtual pads, for controllers that arrive later |
| `-NoIdentify` | Do not buzz each pad to say which `Joystick[]` it is |
| `-SmokeTest` | Verify the rig, no GUI, no motion |
| `-NoGui` | No Simulation GUI — and therefore no **Enable** at all. See below |
| `-SkipBuild` | Skip the Windows build; launch the jar already in `build\libs` |
| `-BusName can1` | Force an interface name instead of auto-detecting |
| `-RefreshNatives` | Re-extract the Linux JNI natives even if nothing changed |

**`-NoGui` is not "the same run without a window".** Enable and OpMode selection
live in the Simulation GUI and nowhere else — the HAL control word is written by
`halsim_gui` and by no other code, and the DriverStation socket extension in this
alpha binds no port at all
([why](#why-there-is-no-driver-station-shortcut-checked-not-assumed)) — so there
is no route from anywhere to enable a robot started this way. It comes up
disabled and **stays disabled for the whole run**: it opens the CAN bus, serves
Tuner X on 1250 and NetworkTables on 5810 and streams telemetry, but Phoenix
gates motor output on the DriverStation enable state, so it reads and reports and
drives nothing. That is what it is for — Tuner X sessions, reading a device, and
machines where the GUI will not open. A gamepad alongside it has nothing to
drive: `halsim_gui` is the only extension that enumerates a joystick and pumps
its state into the HAL, and `-NoGui` does not load it, so the pads are never
read at all.

### From inside VS Code, without a terminal

`setup.ps1` adds three commands to WPILib's VS Code, next to the ones you already
use. Press **Ctrl+Shift+P** and type "CAN":

| Command | What it does |
|---|---|
| `WPILib: CAN Simulate Robot Code` | Runs against the real hardware, gamepads included |
| `WPILib: CAN Bench: Verify the rig (no GUI, no motion)` | The smoke test |

Each opens a terminal and runs `run-bench.ps1` on the folder you have open, so
nobody has to type a path, a bus name, `wsl`, or `usbipd`. **Ctrl-C in that
terminal is the clean way to stop the robot** — see the note below on why that
matters more than closing the window.

WPILib ships VS Code in *portable* mode, which means its extensions live inside
the WPILib install rather than your user profile. A new WPILib version is a new,
empty extensions folder, so re-run this after upgrading:

```powershell
C:\path\to\canable-bench\install-vscode.ps1
```

Close VS Code first — it owns its extension list and will overwrite changes made
underneath it.

The robot runs with its working directory set to **your repo**, so `simgui.json`,
`networktables.json` and `src/main/deploy` behave exactly as they do in a normal
desktop simulation. The GUI layout you set up on the bench is the one you get
back next time.

**You never have to know the bus name.** Phoenix's Linux path opens *any*
SocketCAN interface by name, so the harness reads whatever your code already
asks for — `new CANBus("canivore")` — and names the interface to match. Your
source never leaves Windows and is never rewritten, so the code that runs is
exactly the code you built. If it can't find a usable bus string it says so
rather than silently talking to nothing.

If your project declares **more than one** CAN bus, the harness stops and asks
you to pick with `-BusName`. One adapter serves one bus, and guessing would
leave every device on the other bus dead while still looking like a clean start.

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

**Why that is sharper than it reads.** Enable is a cheap input. The cheapest
other way to move this arm is a controller handed over to WSL and a trigger
deliberately pulled — the `setJoystickAxis` route in [§5](#5-the-controllers)
needs no pad, but it needs you to write the code first — whereas this costs one
click on the button whose entire job is to be clicked. The list entry leads with
`MOVES ARM` for that reason: the entry next to it is a `My Auto` whose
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

---

## 5. The controllers

Plug up to four Xbox pads into Windows. That is the whole procedure — gamepads
are streamed in by default, and if none is plugged in the bench says so and
carries on.

```powershell
C:\path\to\canable-bench\run-bench.ps1               # pads included
C:\path\to\canable-bench\run-bench.ps1 -NoController # without
C:\path\to\canable-bench\run-bench.ps1 -Pads 4       # room for four, plugged in or not
```

It was not always the default. While a pad had to be handed to WSL over usbipd
it cost two admin prompts, an unplug/replug and the pad being unusable in Windows
for the whole session, so it had to be asked for. Now that only its *state*
crosses, the flag was just a step between you and a working controller.

**The pads never leave Windows.** They are not handed to Linux, so there is no
admin prompt, no unplug/replug, and Steam and the Xbox app keep working while the
bench runs. Windows reads them with XInput and streams their state over TCP to a
small daemon in WSL, which replays it into `uinput` devices. Linux — and
therefore the Simulation GUI — sees ordinary wired Xbox 360 controllers.

That last part is deliberate rather than cosmetic. Each virtual pad declares
itself as `045e:028e` with the full `xpad` control set, which is the exact
identity and layout SDL's controller database has a mapping for. The GUI applies
that mapping, so the axes and buttons land where WPILib expects them for the same
reason they do with a real pad: it cannot tell the difference.

### Which pad is which

**XInput slot N drives `Joystick[N]`, for the whole session.** Nothing is
renumbered while you are driving: unplug the pad on `Joystick[1]` and
`Joystick[2]` carries on being `Joystick[2]`, and a pad plugged back into the
slot it left picks up its old joystick with nothing to re-do.

You cannot see slot numbers on the hardware — a wired Xbox pad has no quadrant
light — so with two or more pads the bench **buzzes each one in turn** during
bring-up and prints which `Joystick[]` it just buzzed. Hold the pads while it
does. `-NoIdentify` turns that off, and a third-party pad with no rumble motors
stays quiet, which is why the same mapping is printed on screen as well.

The virtual devices also carry their index in the *name* the GUI shows, so the
*System Joysticks* list reads `canable-bench pad 0 (Xbox 360 Controller)`,
`… pad 1`, and so on. **Drag each one onto the matching `Joysticks[]` slot** the
first time, and leave **Map gamepad** ticked. The bindings are saved in your
project's `simgui-ds.json`.

> All four pads share one controller-database GUID, because they share one
> identity — the same thing that happens with two identical real Xbox pads on a
> real Driver Station. The saved bindings are matched by that GUID, so if they
> ever come back attached to each other's slots, drag them again; the names in
> the list tell you which is which.

How many pads exist is decided at bring-up, from what is plugged in: enough to
reach the **highest** occupied XInput slot, and never fewer than one. Slots fill
from 0 upwards as you plug pads in, so that normally means "one per pad". If
there is a gap — pads in slots 0 and 2, nothing in 1 — the bench says so, and the
joystick in the middle exists and reads neutral. Unplug and replug the pads in
order if you would rather the numbers ran without a hole.

Three things to know:

- **Start the bench before you expect a pad to appear.** The GUI enumerates
  joysticks once, at startup. The bench creates the virtual pads during
  bring-up, before the robot launches, so they are always there in time — but a
  pad plugged into Windows *after* the sim window opens can only be used if a
  virtual pad was already waiting for its slot. A controller plugged into slot 0
  or 1 of a two-pad session picks up straight away; one plugged into slot 2 of
  that session cannot, and the bridge's window says so. **`-Pads 4` is the
  answer if people will be arriving with controllers** — it reserves all four
  joysticks up front, at the cost of joysticks in the sim's list that nothing is
  holding yet.
- **Xbox pads only.** XInput does not see a DualSense, DualShock or 8BitDo
  running in DirectInput mode. Most of those have a switch or a key combination
  that puts them into XInput mode; there is no USB-passthrough fallback any more.
- **A pad that goes away is held at neutral, not frozen.** Unplug one mid-session
  and its joystick reads centred with every button released, while the other pads
  carry on untouched.

If the bridge stops for any reason — you close its window, the session ends,
Windows stops talking — every axis and button on **every** pad is driven back to
neutral immediately. That matters more than it sounds: `leftTrigger` is bound to
`arm.runFast()` at 6 V in the workshop project, and a link that simply stopped
would leave the last value latched. All four pads travel down one TCP connection
precisely so that this is one event on one path rather than four that have to
agree.

The alternative that needs no pad at all is `DriverStationSim.setJoystickAxis` /
`setJoystickButton`, injecting values from your own code.

### Why there is no Driver Station shortcut (checked, not assumed)

The obvious way to avoid all of this is to let a Driver Station on Windows supply
the joysticks over `halsim_ds_socket`, which `run-robot.sh` already loads. That
does not work on WPILib 2027 alpha-6, for three separate reasons — all measured
on this bench rather than inferred:

1. **The extension is a stub.** `HALSIM_InitExtension` in
   `libhalsim_ds_socket.so` prints `DriverStationSocket Initializing.`, registers
   itself, prints `DriverStationSocket Initialized!` and returns. It creates no
   thread and binds no socket. The packet-decoding code is all still compiled in —
   `DSCommPacket::DecodeUDP`, and a `SetupEventLoop` that binds UDP 1110 — but
   the only thing that would start it is an exported function named, in earnest,
   `ThisIsAHackDontCallThis()`, which has **zero call sites** in the library.
   Confirmed at runtime too: with the robot up and the extension reporting
   `Successfully loaded extension`, `ss -lunp` shows **no UDP 1110** and
   `ss -ltnp` shows **no TCP 1740**. No DriverStation port is opened at all: the
   only ports this program listens on are 5810 for NetworkTables and 1250 for
   Phoenix's own diagnostics server (section 6). Waiting for the next alpha does not help — alpha-7 drops this
   protocol entirely in favour of SystemCore's `mrclib`.

   If you want to check this yourself, the library on the bench matches allwpilib
   tag `v2027.0.0-alpha-6` (commit `878da3d`), and `ThisIsAHackDontCallThis` has no
   caller anywhere in that tree:

   ```bash
   wsl -d Ubuntu-24.04 -- nm -DC /opt/bench/jni/libhalsim_ds_socket.so | grep Hack
   ```
2. **Windows cannot reach a WSL UDP port over `127.0.0.1` anyway.** WSL2's
   localhost forwarding relay is TCP-only in NAT mode. Bind UDP and TCP on the
   same wildcard port inside WSL and send to `127.0.0.1` from Windows: the TCP
   byte arrives, every datagram is dropped. UDP works fine addressed to the VM's
   own IP (`wsl -d Ubuntu-24.04 -- hostname -I`), which changes on every boot.
   This is why Tuner X on `127.0.0.1` works — 1250 is TCP.
3. **The DS protocol carries no OpMode.** In 2027 the active OpMode arrives
   through the HAL control word, written by `HALSIM_SetDriverStationOpMode`,
   which only `halsim_gui` calls. A Driver Station could set enable, mode and
   joysticks and the robot would still sit in `nonePeriodic()`.

The 2027 FIRST Driver Station itself is real and shipping — that part is fine. It
is the simulation-side plumbing that is not there yet, and 2027's move to
SystemCore replaces the robot↔DS transport, so the 2026 DS is not a fallback.

**Do not try `networkingMode=mirrored` to fix the localhost problem.** On this
Windows build (25H2, 26200.9168, with `fse.sys` 10.0.26100.8972 from KB5121003)
mirrored mode is reported to fail outright — the switch extension vetoes the NIC
and WSL comes up with no network at all, rather than falling back to NAT.

---

## 6. Tuner X

While `run-bench.ps1` is running, point Tuner X at:

```
127.0.0.1
```

Phoenix runs its diagnostics server **in-process** on port 1250 — the same
channel it uses against a roboRIO — and WSL2 forwards listening ports to Windows
localhost. You get device configuration, self-test and firmware tools while your
code is running, exactly as on a robot.

It only exists while the robot program is running. Close the sim and Tuner X
disconnects; that is expected, not a fault.

---

## 7. Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `running scripts is disabled on this system` | PowerShell's execution policy, on a bench downloaded as a ZIP rather than cloned. Either use the installer exe, or `Get-ChildItem -Recurse <bench> \| Unblock-File` and launch with `powershell -ExecutionPolicy Bypass -File ...`. |
| "Windows protected your PC" on the installer | Expected. `canable-bench-setup.exe` is not code-signed. **More info** → **Run anyway**, or clone the repository and run `setup.ps1` instead. |
| `this machine has the old in-box WSL` | Windows shipped a WSL that cannot install a distro without prompting for a username, and setup would hang on that prompt. `wsl --update`, reboot, re-run. |
| Setup spends half an hour "building from source" | Your WSL kernel has no prebuilt modules. Expected once — and it caches the result into `prebuilt/<kernel>/`. **Commit and push that folder** so the next machine skips it. See [Does the WSL version matter?](#does-the-wsl-version-matter) |
| `frames in 2s: 0` / `nothing is talking on <bus>` | Device unpowered, mis-wired, or unterminated. Check the status LED first — dark means no power. The software half of the rig is fine when you see this; do not go looking at natives. |
| `could not write the bus report` / `has no line reading frames=` | The bench will not say "bench is up" when it cannot record what answered on the wire, because every later check of the bus reads that one file. The first message is a full or read-only WSL disk - check it with `wsl -d Ubuntu-24.04 -- df -h /`. The second means the file is there but nothing can parse it; `wsl -d Ubuntu-24.04 -- cat -A /opt/bench/bus-report` shows the padding or stray carriage return that did it. |
| `the Windows build failed` | It is your project's own build. Fix it in the editor; the bench never sees code Gradle refused to compile. |
| `no shadow jar in build\libs` | Run `.\gradlew.bat shadowJar` once. `-SkipBuild` cannot launch a jar that was never built. |
| `cannot tell which one is yours` | Two `*-all.jar` files, usually after renaming the project folder. Delete `build\libs` and rebuild. |
| `more than one Phoenix6 vendordep` | Two `Phoenix6-*.json` files in your project's `vendordeps/` — a hand-copied vendordep, or a merge that kept both sides. Nothing can tell which one your code is built against, so neither the natives download nor the version-drift check will guess. Delete the stale one and re-run. |
| `could not read a "version" out of ...` | The Phoenix vendordep is not valid JSON, or has no `version` key. Without it nothing can confirm the hardware natives match your code, so the launch stops. Re-add the vendordep in VS Code. |
| `build files changed since the natives were extracted` | Not an error. A vendordep or the GradleRIO version moved, so the Linux natives are being refreshed. Takes a few seconds. |
| `gradle could not extract the linux natives` | Usually no network on a first run, or a vendordep version that does not exist. Re-run; `-RefreshNatives` forces a retry. |
| `is NOT the pristine simulation build` | Something overwrote `/opt/bench/jni` with hardware libraries, which would make the ABI checks meaningless. `wsl -d Ubuntu-24.04 -- rm -rf /opt/bench/jni`, then re-run. |
| `no CAN adapter visible in WSL` | Adapter still owned by Windows. `usbipd list`, then `usbipd attach --wsl --busid <n>`. |
| `kernel changed underneath the bench` | WSL updated its kernel, so the modules no longer match. Re-run `setup.ps1`. |
| `Phoenix reported 'sim'` | Hardware natives didn't load. Re-run `setup.ps1`; check `JNI ABI parity` in the output. |
| `never printed 'CANbus Connected: <bus>'` | The robot ran its whole window and never opened a bus. Look for an exception in the full log; if the log simply stops partway through startup, this machine needs a longer window. Raise `$window` in `run-bench.ps1`; it bounds the robot only, so raising it costs nothing else. |
| `the robot program never started` | `run-robot.sh` stopped before it launched java. The `[FAIL]` line above it says why, usually stale natives or a half-swapped overlay. |
| `hit its ...s backstop` | Staging (the ~250 MB native copy) did not finish in time, so the robot was cut off rather than given its window. A slow or busy machine, not a broken robot. Re-run; if it repeats, give staging a bigger allowance in `run-bench.ps1`. |
| `JNI ABI mismatch` | A Phoenix upgrade broke the drop-in assumption. **Stop and investigate** — do not work around it. |
| `could not copy natives into ...` / `cannot open the bench lock at ...` | Ownership clash from something running as the wrong user. `wsl -d Ubuntu-24.04 -u root -- chown -R frc:frc /opt/bench`, then re-run. |
| `another bench session already owns ...` | A second `run-bench.ps1` while the first is still up. Both stage the same shared library directory, and the second would rewrite ~255 MB of `.so` files underneath the first one's running JVM. Close the other Simulation GUI window, or Ctrl-C its terminal, then retry. If there is no window — the terminal was closed and the process was orphaned — stop it from PowerShell with `wsl -d Ubuntu-24.04 -- kill <pid>` (the message prints the pid), or bluntly `wsl -d Ubuntu-24.04 -- pkill -f "[r]obot.jar"`. Do **not** type `kill <pid>` on its own: in PowerShell that is `Stop-Process` against a *Windows* pid. There is no file to delete — the lock is held by the running process itself and the kernel drops it the moment that process dies, however it dies, so it is never stale. |
| `hardware native missing: ...PhoenixTools...` | The CTRE tools archive didn't extract. Re-run `setup.ps1`; the harness refuses to launch half-swapped rather than run on a mixed library set. |
| Controller not in the GUI | Drag it from *System Joysticks* onto the matching *Joysticks[]* slot and tick **Map gamepad**. If it is not in *System Joysticks* at all, the bridge is not running — re-run and check the bridge's minimised window for an error. If the bench said "no XInput controller found", Windows cannot see the pad at all — wake it with its Guide button, or switch it into XInput mode. |
| `no XInput controller found` | The pad is off, asleep, or in DirectInput mode. Press its Guide button to wake it; for a DualSense or 8BitDo, switch it to XInput mode. `Joystick[0]` still exists and reads neutral, and a pad plugged in during the session picks it up without a restart. |
| A second pad does nothing | It went into an XInput slot this session has no virtual pad for. The number of pads is fixed at bring-up because the GUI enumerates joysticks once, at startup. Restart with `-Pads 4` to reserve all four up front. The bridge's minimised window says which slot the new pad landed in. |
| Two pads, and the bindings are swapped | Drag them onto the slots you want in *System Joysticks* — the device names carry the index (`canable-bench pad 0`, `… pad 1`). All the pads share one GUID, so a saved `simgui-ds.json` cannot always tell them apart, exactly as with two identical real Xbox pads. |
| Pads did not buzz during bring-up | Only happens with two or more, and never with `-NoIdentify`. Some third-party XInput pads have no rumble motors; the printed `Joystick[N] <- XInput slot N` map says the same thing. |
| `Device busy (exported)` | Unplug and replug the controller, then retry. |
| Motor won't move | The robot is disabled. Press **Enable** in the GUI. If you started with `-NoGui` there is no GUI and no Enable — nothing can enable that run, so restart without it. |
| `SIGSEGV ... libhalsim_gui.so ... wpi::glass::Window::Display()` | You closed the **GUI window** rather than pressing Ctrl-C in the terminal. The faulting instruction is the first member access in that function, so the GUI called `Display()` on a window it had already freed: closing the window starts tearing the window list down while the robot's display loop is still walking it. A WPILib alpha race, not yours and not the bench's — but you can avoid it entirely. **Stop the robot with Ctrl-C in the terminal**, and close the window afterwards if it is still there. It is intermittent, it happens after the robot has stopped, and the `hs_err_pid*.log` it leaves in your project is empty (the JVM died too hard to write it); delete it. **See the safety note below** — a crash means no clean shutdown. |
| `slcand failed` | Usually a race with `cdc_acm`. The script retries once; if it persists, replug the adapter. |

Reclaim space after a from-source module build:

```powershell
wsl -d Ubuntu-24.04 -u root -- rm -rf /usr/src/wsl-kernel   # ~12 GB
```

Setup re-clones it automatically if it is ever needed again. Note the WSL virtual
disk does not shrink on its own; use `wsl --manage Ubuntu-24.04 --resize` or
`Optimize-VHD` if you want the space back on Windows.

---

## What it is actually doing

Worth understanding, because the failure modes are otherwise baffling.

**WSL's kernel is missing three things.** It ships the SocketCAN protocol stack
(`CONFIG_CAN`, `CAN_RAW`, `CAN_DEV`) but **no CAN interface drivers at all** —
no `slcan`, no `gs_usb`, not even `vcan` — and **no joystick support**
(`CONFIG_INPUT_JOYDEV` unset, no `CONFIG_JOYSTICK_XPAD`). So an adapter and a
gamepad both enumerate and do nothing. We build `slcan`, `vcan`, `vxcan`,
`gs_usb` and `joydev` against the running kernel. (`evdev` is the one the sim
needs: GLFW — which is what `libhalsim_gui` uses to read joysticks — scans
`/dev/input` for `^event[0-9]+$` and has no `joydev` path at all. `joydev` is
built anyway, because it is what creates the `/dev/input/js*` nodes that `jstest`
and the bench's own device listing read.)

**WSL wipes those modules on every boot.** `/lib/modules` is an overlay rebuilt
from a read-only lower layer each time the VM starts, so a `wsl --shutdown`
silently removes them. `bench-up.sh` reinstalls them from `/opt/bench/modules`
at every bring-up, which is why this is invisible to you.

**Only the jar crosses the boundary.** You build on Windows; the launcher copies
`build/libs/*-all.jar` to `/opt/bench/run/robot.jar` and nothing else. That is
safe because the shadow jar contains **zero** native libraries — every `.so` is
loaded from `java.library.path` — so the same jar is correct on either platform.
Checked, not assumed: a Windows-built and a WSL-built jar of this project match
entry for entry, all 3127 of them, CRC by CRC.

**Except the Linux natives, which Windows cannot produce.** A Windows build
extracts `.dll` files, and WPILib publishes no `linuxx86-64` artifacts into the
offline maven repo that ships with the Windows installer. So `/opt/bench/deps`
holds a Gradle project with **no source at all** — just `build.gradle`,
`settings.gradle`, `vendordeps/`, `gradle/wrapper/` and `.wpilib/` — and
GradleRIO's `extractReleaseNative` task runs there in about five seconds to
produce the 46 Linux libraries. That task has no dependency on `compileJava`,
which is what makes a source-less project work.

That extraction is re-run only when the files that *declare* dependencies change.
`stage.sh` hashes them and stores the hash next to the libraries it produced, and
writes that stamp **last**, only after the libraries are confirmed on disk — so a
refresh interrupted halfway is retried rather than trusted. Bumping the GradleRIO
version in `build.gradle`, or a vendordep, changes the hash and forces a refresh;
previously nothing at all watched the WPILib version.

One thing that check cannot see: an artifact **re-published under the same version
string**, which alphas do. Gradle caches by coordinate, so nothing anywhere would
notice. `-RefreshNatives` is the escape hatch; reach for it if a WPILib alpha is
re-cut without the version moving.

Gradle drops the libraries in `/opt/bench/deps/build` and `stage.sh` syncs them
into `/opt/bench/jni`, leaving two byte-identical copies of the same 46 files. It
deletes Gradle's once the sync has been verified and stamped — about 250 MB, and
nothing reads it again. Only the *extracted* copy goes: the downloaded artifacts
stay in that coordinate-keyed cache, so a later refresh re-extracts from local
zips and never returns to the network. (As with the kernel tree earlier, this
frees space inside the distro; the WSL virtual disk does not shrink on its own.)

**GradleRIO loads the wrong Phoenix native.** For desktop simulation it extracts
Phoenix's `*_Sim*` libraries, which route every device to a simulator regardless
of the CAN bus string — silently, reporting `StatusCode.OK` and
`isConnected() == true` for a bus that cannot exist. CTRE also ships real
`linuxx86-64` hardware builds in the same vendordep, and they are ABI-identical
— Phoenix6 exports 53 JNI symbols either way, PhoenixTools 205 — so we overlay
them under the `_Sim` filenames and launch the jar directly instead of via
`gradlew simulateJava`. `run-robot.sh` re-checks both libraries' export parity on
every launch and refuses to start if it ever breaks.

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
the one job only it can do: being the CAN transport.

### How to stop the robot, and what happens if it stops badly

**Ctrl-C in the terminal.** That is the clean stop: the JVM runs its shutdown
hooks, Phoenix commands neutral and closes the bus, and the harness's own cleanup
runs after it. Closing the GUI window instead can race the window teardown against
the display loop and take the JVM down with a `SIGSEGV` (see the troubleshooting
row above).

That distinction matters for more than tidiness. **A crash runs no shutdown
hooks**, so Phoenix never commands neutral. What stops the motor then is the
*device's own* control-frame timeout — a Phoenix 6 device needs a periodic signal
from the robot program to stay enabled and disables its output when that signal
stops. That is hardware doing the right thing rather than software, and with the
workshop `Arm` configured `NeutralMode.Coast` it coasts to a stop rather than
braking.

So never use "close the window" as the way to stop something that is moving.
Release the control or disable first, then stop, then close. It is also why the
mechanism should be unloaded and free for any first test: on this rig the software
is not the last line of defence, and once in a while it is not a line of defence
at all.

**Worth saying plainly:** a CANivore costs about $100 and is the supported,
plug-in-and-go answer. This rig trades money for complexity. If the goal is
"students plug in and it works", buying CANivores may genuinely be the better
call, and this is the free fallback or the second station.

## Limits

- **Not a supported CTRE configuration.** Substituting natives inside a
  vendordep is a deliberate override. Nothing obliges CTRE to keep the two
  builds ABI-identical in future releases.
- **Do not tune closed-loop gains on this rig.** slcan is a serial protocol and
  materially slower than a CANivore. Timing was never characterised. Gains you
  find here will not transfer to the robot.
- **Good for:** verifying wiring and device IDs, exercising command and OpMode
  logic, teaching the framework, and Tuner X configuration.
- **Trust the bus line, not the status code.** Assert on
  `[phoenix] CANbus Connected: can0` or on `isNetworkFD`. `StatusCode.OK` is
  returned by the simulator too.
