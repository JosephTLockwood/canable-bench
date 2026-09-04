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
| **WSL, updated** | Run `wsl --update` before anything else — on 2.7.9+ the kernel already has the CAN and joystick drivers and setup has nothing to build. `wsl --version` must answer with a version number; if it prints usage you have the old in-box WSL. If WSL is missing entirely, `wsl --install` in an **admin** PowerShell, then **reboot**. |
| **WPILib installed, and a project that builds** | Setup pins the Linux natives to the versions *your* project declares, so it needs one. `.\gradlew.bat build` should already work — the bench uses your existing Windows toolchain, it does not install a second one. |
| **Administrator, once** | Two steps genuinely need it: installing usbipd-win, and claiming the CANable for WSL. You will see UAC prompts. Nothing else is elevated. |

**Not an administrator on this computer?** Then none of the WSL row is available
to you, and the rest of this section does not apply. Skip to
[§8, school computers](#8-school-computers-no-wsl-no-hyper-v-no-administrator):
the same bench runs inside an emulated Linux guest with nothing installed, no
elevation and no driver. It is slower, and it needs an **slcan-firmware** CANable
(`16d0:117e`) rather than a candleLight one.

Also worth knowing before you start:

- **~5 GB of free disk.** A finished install measures 3.4 GB inside WSL: about
  1 GB of Ubuntu and JDK, 670 MB of Gradle cache, and 500 MB of CTRE and WPILib
  Linux natives. (Only a kernel build, which you should not need — see below —
  would add ~12 GB, temporarily.)
- **Network access** to the Ubuntu archive, CTRE's maven, and Gradle's CDN. A
  school proxy that intercepts TLS is the single most common reason setup stops
  partway.
- **Your WSL kernel version matters**, and it is the one prerequisite you cannot
  install your way out of. See [below](#does-the-wsl-version-matter).

### Does the WSL version matter?

It used to matter a great deal. On a current WSL it does not matter at all, and
the fix is one command.

The bench needs four kernel modules — `slcan`, `vcan`, `gs_usb` and `joydev` —
and a kernel module only loads into the exact kernel it was built against. **On
a 6.18 WSL kernel all four are already there**, because Microsoft turned them on
in that config:

```
CONFIG_CAN_SLCAN=m   CONFIG_CAN_VCAN=m   CONFIG_CAN_GS_USB=m
CONFIG_INPUT_JOYDEV=m   CONFIG_CAN_RX_OFFLOAD=y
```

Every 6.6 kernel has them off, which is why this repository carries a
`prebuilt/` folder at all. So:

```powershell
wsl --version                          # WSL 2.7.9+ ships a 6.18 kernel
wsl -d Ubuntu-24.04 -- uname -r        # 6.18.x = nothing to build, ever
```

| Your kernel | What setup does |
|---|---|
| **6.18.x** (WSL ≥ 2.7.9) | Loads the kernel's own drivers. No build, no prebuilt, no kernel version to keep in step. `gs_usb` adapters work properly here and only here. |
| **6.6.87.2** | Uses `prebuilt/6.6.87.2-.../`. About ten minutes, nearly all of it downloading. |
| **anything else** | Setup **stops** and tells you to run `wsl --update`, rather than spending 30 minutes and 12 GB building what an update makes unnecessary. `BENCH_BUILD_MODULES=1` overrides that if you genuinely cannot update. |

**So the answer to "what if a new machine has a slightly different version" is:
run `wsl --update` first and the question stops existing.** Do that before
`setup.ps1` and every machine takes the same short path, whatever it started on.

One consequence still worth knowing: **`wsl --update` on a machine already set
up against 6.6 changes the kernel** and the staged modules stop matching. The
bench says `kernel changed underneath the bench`; re-run `setup.ps1` and it gets
*shorter*, because the new kernel needs nothing built.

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

**Time:** about 10 minutes, and it is 10 minutes of downloading rather than
anything clever — the Gradle distribution and every WPILib/CTRE `linuxx86-64`
native, into a Linux-side Gradle cache that starts empty. That cost used to be
paid on the first launch; setup absorbs it now so sessions start fast.

Nothing in that 10 minutes is a kernel build. On a 6.18 kernel there is nothing
to build; on 6.6.87.2 the modules are in `prebuilt/`; on any other kernel setup
stops and points you at `wsl --update` instead of compiling for half an hour.
See [Does the WSL version matter?](#does-the-wsl-version-matter).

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
| `-TunerOnly` | Tuner X only: no robot code, no GUI, and the bus armed. [Section 6](#6-tuner-x) |
| `-ArmMinutes <n>` | How long `-TunerOnly` stays armed. Default 30; `0` removes the limit |
| `-WebDS` | Your code, with Enable/OpMode/gamepads in a **browser** instead of the GUI. [Below](#the-driver-station-in-a-browser--webds) |
| `-WebDSPort <n>` | Which port to serve it on. Default 5809 |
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
drives nothing. That is what it is for — running *your code* with no window, and
machines where the GUI will not open. **For Tuner X work, reach for `-TunerOnly`
instead** ([section 6](#tuner-x-with-no-robot-code)): it
runs no robot code at all and holds the enable itself, so the Control tab can
actually drive something. `-NoGui` predates it and is the weaker answer to that
particular question. A gamepad alongside it has nothing to
drive: `halsim_gui` is the only extension that enumerates a joystick and pumps
its state into the HAL, and `-NoGui` does not load it, so the pads are never
read at all.

### The driver station in a browser: `-WebDS`

```powershell
C:\path\to\canable-bench\run-bench.ps1 -WebDS
```

Your code runs exactly as it does on a normal launch. What changes is where the
driver station is: **Enable, the OpMode dropdown, the live log and the gamepads
are served to your browser** on `http://127.0.0.1:5809/`, and no Simulation GUI
opens. The bench opens the page for you about ten seconds in.

This is not a viewer. The page's Enable writes the **same HAL control word** the
GUI's Enable button writes — one 64-bit word carrying the OpMode hash, the robot
mode, and the enabled / e-stop / DS-attached bits — so a motor is exactly as live
as it ever was. `wsl/BenchDS.java` is the whole of it: it brings the HAL up,
registers the OpMode-options callback, starts a small `com.sun.net.httpserver`
server, and then calls your jar's own `Main-Class` by reflection, so the robot
runs *inside* the driver station's process rather than beside it.

**It exists for the machine where the GUI cannot open.** That is every machine in
the school-computer edition, where the bench runs inside an emulated Linux with no
display at all. It works just as well here, and it is the third answer to the
question `-NoGui` and `-TunerOnly` answer differently:

| | runs your code | has an Enable | needs a window |
|---|---|---|---|
| normal | yes | yes, in the GUI | yes |
| `-NoGui` | yes | **no** | no |
| `-TunerOnly` | no | yes, held by the bench | no |
| `-WebDS` | yes | yes, in the browser | no |

#### What holds the enable up

A heartbeat from the page, and nothing else. The browser POSTs fifty times a
second while enabled; **400 ms of silence disables the robot and centres every
joystick**, and it does not matter why the beats stopped — tab closed, laptop
asleep, browser crashed, Wi-Fi gone, student walked off. The page also disables
deliberately when it stops being visible, which is the same rule the real FRC
Driver Station applies to its own window losing focus: a driver station you cannot
see is one you are not driving.

Three separate things stop a motor here, and only the first is code:

1. the heartbeat watchdog, at 400 ms;
2. the Phoenix enable lease — `Unmanaged.feedEnable` is good for 100 ms, so
   anything that stops the process at all takes the actuators down within a tenth
   of a second, with no Java needing to run;
3. Ctrl-C in the terminal, which disables whatever the browser thinks.

Enable is **owned**: whichever page most recently pressed it holds it, and
heartbeats from any other tab are ignored, so a forgotten second tab cannot keep a
bus armed behind your back. Disable and E-stop are never ownership-checked — any
tab, any time — because the one thing a second window must always be able to do is
stop the robot. E-stop **latches**; clearing it is a deliberate second click, and
an Enable while it is latched is refused.

The port is bound to loopback and there is no authentication of any kind: the
Enable button is a POST with no credential. Do not forward it.

#### The gamepads, and the trap in them

Pads come from the browser's own Gamepad API. Nothing is handed to WSL, no virtual
devices are created, and `padd.py`, uinput, joydev and `pad-bridge.ps1` are all out
of the picture in this mode — the whole chain is one POST. Press a button on a
controller to wake it; browsers hide a gamepad until it is used.

**Which `Joystick[]` a pad drives** defaults to the browser's own slot, which is
stable for the life of a connection and is not reused while a pad still holds it —
so unplugging the pad on `Joystick[0]` leaves `Joystick[1]` where it was. That is
the property [`INDEX N IS XINPUT SLOT N`](#which-pad-is-which) was protecting. It
is *not* the XInput slot, though: no browser exposes that. Where the two disagree,
the dropdown beside each pad is how you say which you meant.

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
(`CommandNiDsXboxController`). A `-WebDS` run whose sticks meant something
different from a GUI run would be the worst kind of difference between the two
modes — silent, and only visible on the hardware. The dropdown at the bottom of the
gamepad panel switches to the `Gamepad` layout, takes effect on the next 20 ms
tick, is remembered in the browser, and is written into the log so a session where
the pad did the wrong thing can be diagnosed afterwards.

Both mappings are asserted rather than believed. `tools/check-webds-page.js` runs
the page's own script against a stub DOM and a synthetic pad and checks every axis
and button lands where it should; run it after touching the table.

#### What was measured

On the WSL bench, against a Talon FX over the CANable at 1 Mbit:

| | |
|---|---|
| DS control tick | **20.15 ms mean, 20.18 ms worst** (asking for 20) |
| CAN frames in the session | 50,618 rx / 15,828 tx, **0 errors, 0 drops, 0 missed** |
| Enable → robot mode | `TELEOPERATED`, from the browser |
| Heartbeat stops → disabled | at 400 ms, joysticks centred, and it stays off |
| Ctrl-C | `bus DISARMED`, Phoenix shut down cleanly |

And on the wire, which is the only evidence that counts. Capturing `candump` for
five seconds either side of pressing Enable, with the left trigger held at 80%:

| CAN ID | disabled | enabled |
|---|---|---|
| `000401BF` — CTRE's enable broadcast | `34 00 80 …` | **`35 00 80 …`** |
| `02041D9F` — device `0x1F` = **Talon FX 31** | absent | **428 frames**, `00 02 77 01 …` |

The first row is the Driver Station enable bit flipping because a button in a
browser was clicked. The second is the whole chain in one line: the browser's
Gamepad API → an HTTP POST → HAL joystick axis 2 → `leftTrigger()` →
`arm.runFast()` → a frame on the wire addressed to the arm's Talon.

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

#### Two findings worth keeping

**Java's dual-stack sockets are invisible to WSL2's localhost relay.** Java binds
IPv6 dual-stack by default, so a listener on `127.0.0.1` appears as
`[::ffff:127.0.0.1]:5809` — and Windows cannot reach it. Measured with four
listeners on four ports at once:

| bind | default JVM | with `-Djava.net.preferIPv4Stack=true` |
|---|---|---|
| loopback | `[::ffff:127.0.0.1]` — **refused** | `127.0.0.1` — HTTP 200 |
| wildcard | `*:5809` — **refused** | `0.0.0.0` — HTTP 200 |

This is the same shape of problem as [the UDP one below](#why-there-is-no-driver-station-shortcut-checked-not-assumed):
the relay is narrower than it looks, and the failure is a silently refused
connection that names no cause. `run-robot.sh` passes the flag. It reaches only
Java sockets — NetworkTables and Phoenix's diagnostics server are native and were
binding IPv4 already.

**The log pane is a tail of a file, not a wrapper around `System.out`.** The one
line that proves a session is real — `CANbus Connected: canivore` — is printed by
Phoenix's native library straight to file descriptor 1 and never passes through
`java.lang.System.out`, so a Java-side tee would show every line except the one
that matters. `run-robot.sh` sends the whole process through `tee -i` instead
(`-i` so Ctrl-C reaches the JVM while the thing writing its last words down is
still alive), and `stdbuf -oL -eL` with it, because redirecting stdout into a pipe
flips libc from line-buffered to 4 KB-block-buffered for everything the native
libraries print.

### From inside VS Code, without a terminal

`setup.ps1` adds three commands to WPILib's VS Code, next to the ones you already
use. Press **Ctrl+Shift+P** and type "CAN":

| Command | What it does |
|---|---|
| `WPILib: CAN Simulate Robot Code` | Runs against the real hardware, gamepads included |
| `WPILib: CAN Bench: Tuner X only (no robot code, bus armed)` | Tuner X with nothing of yours running — and the bus armed |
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

**So the bench grew its own.** All three obstacles above are about a *protocol* —
a DS process talking to a robot process over a socket that is either a stub, or
UDP that WSL will not carry, or too narrow to describe an OpMode. None of them
applies to a driver station that is already inside the robot's JVM and writes the
HAL control word directly, which is what `wsl/BenchDS.java` does and what
[`-WebDS`](#the-driver-station-in-a-browser--webds) runs. It is the Simulation
GUI's Enable button with the window taken off and a browser put on instead, and it
is measured against a Talon FX there rather than reasoned about here.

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

It only exists while something the bench started is running. Close the sim and
Tuner X disconnects; that is expected, not a fault.

### Tuner X with no robot code

```powershell
C:\path\to\canable-bench\run-bench.ps1 -TunerOnly
```

This is the CANivore-on-a-desk workflow. Nothing of yours is built and nothing of
yours runs: the bench brings the bus up, starts the diagnostics server, and holds
the actuator enable itself, so **Tuner X's Control tab can drive a device with no
Enable to press anywhere.** Ctrl-C stops it, and it stops itself after 30 minutes
(`-ArmMinutes`).

**Why that works, since it is the thing everyone assumes needs a Driver Station.**
CTRE actuators switch their output off unless they keep receiving an enable
signal — roughly every 100 ms. On a robot that comes from the Driver Station. On
a CANivore bench it comes from Tuner X, whose built-in CANivore USB server calls
`Unmanaged.feedEnable()` for you while Control is enabled. Here it comes from the
bench writing the **HAL DriverStation control word** directly — the same word
`libhalsim_gui`'s Enable button writes, which is why no GUI is needed to write it
and why `-NoGui` can never enable anything.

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

**Verified end to end on real hardware**, no robot code and no GUI: Tuner X's
Control tab driving a Talon FX at `deviceEnable=Enabled`, `motorV=1.5 V`,
`vel=13.4 rot/s`, with the slider's value visible changing on the wire.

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
closed terminal, a killed process, `wsl --shutdown` or a JVM crash all take the
output down within a tenth of a second, without needing any code of ours to run.

---

## 7. Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `running scripts is disabled on this system` | PowerShell's execution policy, on a bench downloaded as a ZIP rather than cloned. Either use the installer exe, or `Get-ChildItem -Recurse <bench> \| Unblock-File` and launch with `powershell -ExecutionPolicy Bypass -File ...`. |
| "Windows protected your PC" on the installer | Expected. `canable-bench-setup.exe` is not code-signed. **More info** → **Run anyway**, or clone the repository and run `setup.ps1` instead. |
| `this machine has the old in-box WSL` | Windows shipped a WSL that cannot install a distro without prompting for a username, and setup would hang on that prompt. `wsl --update`, reboot, re-run. |
| `stopping rather than spending 30 minutes on something an update removes` | Your kernel has neither the drivers nor a prebuilt set here. Run `wsl --update` and `wsl --shutdown`, then re-run setup: a 6.18 kernel has all four built in. Only if you genuinely cannot update, re-run with `BENCH_BUILD_MODULES=1` to build them (30 min, 12 GB) — it caches into `prebuilt/<kernel>/`, so **commit and push that folder**. |
| `gs_usb will not load on this kernel` | A candleLight adapter on a 6.6 kernel whose `can-dev` lacks `CONFIG_CAN_RX_OFFLOAD`. Re-run `setup.ps1` (it now builds a matching `can-dev`), or `wsl --update` to a 6.18 kernel where it works out of the box. slcan-firmware adapters are unaffected. |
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
| Motor won't move | The robot is disabled. Press **Enable** in the GUI. If you started with `-NoGui` there is no GUI and no Enable — nothing can enable that run, so restart without it, or use `-TunerOnly` if what you actually want is Tuner X. |
| Motor won't move under `-TunerOnly` | Ask the device rather than the bench — `unmanaged feed: true` in the banner is a **local flag** and says nothing about what the device believes. `DriverStation enabled: true` is the line that matters. If both are true and it still will not move, the usual cause is a **stale Tuner X session**: restarting the bench drops the diagnostics connection, and a Control tab left open from the previous run keeps its slider but commands nothing. Reconnect Tuner X to `127.0.0.1`, re-enable Control, and drag again. |
| Tuner X shows the device but the Control tab does nothing | Same thing, nearly always. Watch the device's `mode` — if it reads `VoltageOut` while the output stays at 0, Tuner has latched a mode but is sending no live value, which is what a dead control session looks like. Reconnect. |
| `no javac in ...` | `-TunerOnly` compiles `TunerServer.java` at launch, so it needs a JDK where the other modes need only a runtime. Re-run `setup.ps1`. |
| `no jar in build\libs to take Phoenix and WPILib from` | `-TunerOnly` runs no robot code but still borrows Phoenix and WPILib from your shadow jar, because that is the copy known to match the natives. Any jar will do, however old: `.\gradlew.bat shadowJar` once. |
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

## 8. School computers: no WSL, no Hyper-V, no administrator

Everything above needs WSL2, and WSL2 needs `wsl --install` in an administrator
PowerShell and a reboot. On a school computer a student has neither, and asking
IT to install a Linux subsystem on a lab machine is not a conversation that ends
well. This section is the answer to that: the same bench, the same code, the same
hardware, in a Linux guest running under QEMU **in pure software emulation** —
which needs no hypervisor, no driver, no service and no elevation at any point.

Download **`canable-bench-vm-setup.exe`** from the
[releases page](https://github.com/JosephTLockwood/canable-bench/releases) and
run it. It unpacks the bench into `%USERPROFILE%\canable-bench`, fetches two more
files from the same release, and writes a `run-bench.cmd` you double-click every
session after that.

### Why this works where the normal edition does not

Four separate things had to be true, and each of them is a decision rather than a
lucky accident:

1. **QEMU is a plain user-mode program.** It is a folder of DLLs and one .exe,
   unpacked into your own profile. Nothing is registered, installed or
   configured, and nothing asks for elevation.
2. **The guest runs in TCG — software emulation — not virtualisation.** Hardware
   acceleration on Windows means the Windows Hypervisor Platform, which is a
   Windows *feature* and therefore an administrator. TCG needs none of it. If
   somebody has already enabled WHPX the bench uses it and gets faster; that is a
   bonus and never a requirement.
3. **The CANable never leaves Windows.** It is an slcan-firmware adapter, which
   Windows presents as a COM port on its own in-box `usbser` driver — no driver
   to install, and no `usbipd` to hand the device to Linux. `vm\can-relay.ps1`
   copies its bytes between that COM port and a socket, and the guest sees a
   virtio console it drives `slcand` on. **A candleLight/gs_usb adapter cannot
   work here** — it is a raw USB device with no serial interface, so reaching it
   would need USB passthrough, which needs a driver, which needs an
   administrator.
4. **There is no window to open.** A headless guest has no display, so the
   Simulation GUI cannot run — which is exactly why
   [`-WebDS`](#the-driver-station-in-a-browser--webds) was built first. Enable,
   the OpMode list, the live log and the gamepads are served to your browser
   through a forwarded port, and that port is the only thing that has to get out
   of the VM.

### Running it

```powershell
%USERPROFILE%\canable-bench\run-bench.cmd
```

or, spelled out:

```powershell
C:\path\to\canable-bench\run-bench.ps1 -Backend vm
```

`-Backend` decides which Linux the bench reaches — `wsl`, `vm`, or `auto`, which
picks `wsl` when that distribution is present and `vm` when it is not. On a
machine with no `wsl.exe` that is not a preference but the only answer. The
installer pins `-Backend vm` into `run-bench.cmd` deliberately: if WSL ever
appears on the machine, that is not a reason to start using a bench nobody set up.

Everything else is the same. `-TunerOnly`, `-SmokeTest` and `-WebDS` all work on
both backends, the same scripts run inside Linux, and the session says the same
things in the same order — which is what makes a problem on one reproducible on
the other.

The VM is left **running between sessions** on purpose. Booting costs forty
seconds and everything expensive a session builds lives on its disk, so starting
the bench twice in a lesson should cost one boot. Manage it directly with:

```powershell
vm\start-vm.ps1 -Status     # what is running, and on which ports
vm\start-vm.ps1 -Stop       # shut the guest down cleanly
vm\start-vm.ps1 -Reset      # throw its disk away and start again
```

`-Reset` is cheap because the published image is never written to: the guest
writes to a copy-on-write overlay (`vm\disk.qcow2`) layered over it, so resetting
deletes one file instead of costing another 800 MB download — and the image's
SHA-256 stays checkable for the life of the install.

### What it costs

Measured on this machine (Ryzen 7 5800H), guest at 4 vCPU and 3 GB, against a
Talon FX over the CANable at 1 Mbit:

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
native extraction described below — **713 seconds against 57** for the same
session once the guest has done it. A second client polling the driver station (a
browser *and* a script, say) moves the control tick to about 24 ms mean and 29 ms
worst; the robot's own loop is 20 ms, so there is room but not a lot of it.

These are with the CPU model the bench actually asks for. `-cpu max` boots in
38 s and does the cold session in 543, and it is **not** what ships — see the note
on SIGILL below. Fourteen seconds of boot is a cheap price for a bench that does
the same thing twice.

And on the wire, which is the only evidence that counts. `candump` for five
seconds either side of pressing Enable in the browser, with the left trigger held:

| CAN ID | disabled | enabled |
|---|---|---|
| `000401BF` — CTRE's enable broadcast | `34 00 80 …` | **`35 00 80 …`** |
| `02041D9F` — device `0x1F` = **Talon FX 31** | absent | **403 frames** |

Identical to the same test on the WSL bench. A browser on Windows pressed a
button, and a motor on an emulated Linux machine's CAN bus turned.

Downloads, once: the guest image is **802 MB** compressed and QEMU is **42 MB**
zipped (123 MB unpacked, trimmed from a 1.2 GB upstream build down to the import
closure of the two programs the bench actually runs).

### The natives problem, and what it costs

This is the honest weak point of the VM edition, so it is worth stating plainly.

The one thing Windows cannot produce is the **Linux** JNI natives — a Windows
build extracts `.dll` files, and the shadow jar embeds no natives at all. On the
WSL backend those are extracted by running Gradle inside Linux
([why](#4-run-it-every-session)), keyed on a fingerprint of the files that declare
the build. The VM backend does exactly the same thing, in a guest with an emulated
CPU, and **that one step is the difference between a 53-second session and a
543-second one** — Gradle downloads itself, resolves the project's dependencies
and extracts 46 shared libraries, all on a CPU being simulated in software. It
happens:

- on the **first run** of a project on a given machine, and
- whenever `build.gradle`, `settings.gradle`, `gradle.properties`,
  `vendordeps/` or the Gradle wrapper properties change — because any of those
  can change which natives resolve.

It does **not** happen on an ordinary session. The launcher reads the fingerprint
out of the guest before it starts anything expensive and says which kind of run
this is going to be, so nobody is left watching a silent terminal wondering.

Two things make it bearable, and a third would make it go away:

- The guest keeps its Gradle cache, so a later refresh re-extracts from local
  zips and never returns to the network.
- The VM stays up between sessions, so a lesson pays this once at most.
- **`benchd` accepts a pre-extracted natives bundle** over `POST /natives`, which
  is the route out: one team project has one fingerprint, so a bundle extracted
  once on a machine with a real CPU would let every school PC skip Gradle
  entirely. That is not wired into the launcher yet — the endpoint and the
  fingerprint reporting exist so that it can be.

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
  -Path .\canable-bench-vm-setup.exe -User Everyone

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
only where it runs. `-WebDS` serves the driver station over HTTP, so a single
Linux machine the team owns (an old laptop, a Raspberry Pi 4 or better) with the
CANable plugged into it *is* the bench, and every student reaches it with a
browser. No installer, no policy, nothing on the school PC but a URL.

The Linux half mostly carries over, and the parts that do not are the parts that
exist *because* of WSL. `bench-up.sh`, `stage.sh`, `run-robot.sh`, `BenchDS.java`
and `benchd.py` are ordinary Linux and need nothing changed. `setup.sh` is the
exception: much of it builds and installs kernel modules that Microsoft's WSL
kernel does not ship, and a real distribution ships `slcan`, `vcan` and `can-dev`
already — so on a normal box you want its package list (`can-utils`, `rsync`,
`unzip`, `curl`, `gawk`, `binutils`, `psmisc`, a JDK) and its `fetch_natives`
function, not the module work. `vm/build-image.sh`'s cloud-init block is the
shortest description of what a from-scratch bench box actually needs.

Then, with the CANable on `/dev/ttyACM0` and `/opt/bench` populated:

```bash
sudo BENCH_RUN_ID=box BENCH_PADS=0 /opt/bench/bench-up.sh canivore
BENCH_WEBDS_BIND=0.0.0.0 WEBDS=1 BENCH_BUS=canivore /opt/bench/run-robot.sh
```

**Read this before you do that.** `BENCH_WEBDS_BIND=0.0.0.0` puts the Enable
button on the network, and there is **no authentication of any kind** on it: the
Enable is a POST with no credential, and anyone who can reach the port can arm the
bus. That is fine on an isolated switch or a robot-lab VLAN and is not fine on a
school network. The heartbeat, the ownership rule and the 100 ms Phoenix lease all
still hold — whoever last pressed Enable holds it, and it dies with their page —
but none of those decide *who* is allowed to press it.

---

## What it is actually doing

Worth understanding, because the failure modes are otherwise baffling.

**The 6.6 WSL kernel is missing three things.** It ships the SocketCAN protocol
stack (`CONFIG_CAN`, `CAN_RAW`, `CAN_DEV`) but **no CAN interface drivers at
all** — no `slcan`, no `gs_usb`, not even `vcan` — and **no joystick support**
(`CONFIG_INPUT_JOYDEV` unset). So an adapter and a gamepad both enumerate and do
nothing, and the bench has to supply `slcan`, `vcan`, `gs_usb` and `joydev`
itself. (`evdev` is the one the sim needs: GLFW — which is what `libhalsim_gui`
uses to read joysticks — scans `/dev/input` for `^event[0-9]+$` and has no
`joydev` path at all. `joydev` is staged anyway, because it is what creates the
`/dev/input/js*` nodes that `jstest` and the bench's own device listing read.)

**Microsoft fixed this in the 6.18 kernel**, which enables all four plus a dozen
other CAN adapters. Setup reads `/proc/config.gz` and, when the kernel already
has them, stages nothing at all — so on a current WSL none of the machinery
below runs. It reads the *config*, not `/lib/modules`, because on a machine that
has run the bench once the overlay already contains the bench's own copies and
looking at files on disk would answer its own question.

**`gs_usb` is the exception that proves it.** On 6.6, `gs_usb.ko` calls
`can_rx_offload_*` symbols that Microsoft's `can-dev.ko` — built without
`CONFIG_CAN_RX_OFFLOAD` — does not export, so it fails to load with eight
`Unknown symbol` lines. Setup now builds a matching `can-dev` alongside it and
`bench-up.sh` loads that first; 6.18 sets `CONFIG_CAN_RX_OFFLOAD=y` and the
problem does not arise. If you have a candleLight/gs_usb adapter (`1d50:606f`),
a 6.18 kernel is the path of least resistance by some margin.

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
