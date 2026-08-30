# Setting up the CANable bench on a new computer

Run your robot code against **real** CTRE hardware over a ~$30 CANable adapter,
with the WPILib Simulation GUI, a game controller, and Phoenix Tuner X — no
CANivore and no roboRIO.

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
| Game controller | Optional. Xbox pads are known to work |

**Windows**

- Windows 10/11 with virtualization enabled in BIOS
- WSL2 (`wsl --install` in an admin PowerShell, then reboot, if you don't have it)
- Everything else is installed for you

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

Plug the CANable in, then from inside your robot project:

```powershell
cd C:\path\to\YourRobotProject
C:\path\to\canable-bench\setup.ps1
```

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
| `-Controller` | Also hand the gamepad to the sim |
| `-SmokeTest` | Verify the rig, no GUI, no motion |
| `-NoGui` | Console only |
| `-SkipBuild` | Skip the Windows build; launch the jar already in `build\libs` |
| `-BusName can1` | Force an interface name instead of auto-detecting |
| `-RefreshNatives` | Re-extract the Linux JNI natives even if nothing changed |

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

---

## 5. The controller

A USB device belongs to one side at a time, so the pad has to be handed over.

```powershell
C:\path\to\canable-bench\controller.ps1 status     # who has it right now
C:\path\to\canable-bench\controller.ps1 wsl        # give it to the sim
C:\path\to\canable-bench\controller.ps1 windows    # give it back to Windows
```

`windows` fully restores it — Steam, games and the Xbox app see it again. The
script prompts for admin only for the bind/unbind step and verifies the result,
so you never need to open an admin terminal yourself.

Two things to know:

- **Xbox pads usually need an unplug/replug** the first time. Windows' Game
  Input service holds them, and the driver swap only takes effect on
  re-enumeration. The script tells you when this is the problem.
- **Start the sim after the controller is attached.** The GUI enumerates
  joysticks at startup, and WSL doesn't deliver hotplug events reliably, so a
  pad plugged in mid-session won't appear.

**If you toggle often, dedicate a controller to the bench.** Each direction
needs an admin prompt, so flipping a pad back and forth all day gets tiresome.
Leave one cheap controller permanently bound to WSL and keep your main one on
Windows — then `run-bench.ps1 -Controller` needs no elevation at all, because
the bind already happened. This is the least painful arrangement for a shared
workshop machine.

The other alternative is `DriverStationSim.setJoystickAxis` /
`setJoystickButton` to inject values in code — no USB forwarding, controller
stays on Windows. More plumbing, but nothing to hand over.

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
   `ss -ltnp` shows **no TCP 1740**. The only port the robot opens is 5810, for
   NetworkTables. Waiting for the next alpha does not help — alpha-7 drops this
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
| `frames in 2s: 0` / `nothing is talking on <bus>` | Device unpowered, mis-wired, or unterminated. Check the status LED first — dark means no power. The software half of the rig is fine when you see this; do not go looking at natives. |
| `the Windows build failed` | It is your project's own build. Fix it in the editor; the bench never sees code Gradle refused to compile. |
| `no shadow jar in build\libs` | Run `.\gradlew.bat shadowJar` once. `-SkipBuild` cannot launch a jar that was never built. |
| `cannot tell which one is yours` | Two `*-all.jar` files, usually after renaming the project folder. Delete `build\libs` and rebuild. |
| `build files changed since the natives were extracted` | Not an error. A vendordep or the GradleRIO version moved, so the Linux natives are being refreshed. Takes a few seconds. |
| `gradle could not extract the linux natives` | Usually no network on a first run, or a vendordep version that does not exist. Re-run; `-RefreshNatives` forces a retry. |
| `is NOT the pristine simulation build` | Something overwrote `/opt/bench/jni` with hardware libraries, which would make the ABI checks meaningless. `wsl -d Ubuntu-24.04 -- rm -rf /opt/bench/jni`, then re-run. |
| `no CAN adapter visible in WSL` | Adapter still owned by Windows. `usbipd list`, then `usbipd attach --wsl --busid <n>`. |
| `kernel changed underneath the bench` | WSL updated its kernel, so the modules no longer match. Re-run `setup.ps1`. |
| `Phoenix reported 'sim'` | Hardware natives didn't load. Re-run `setup.ps1`; check `JNI ABI parity` in the output. |
| `JNI ABI mismatch` | A Phoenix upgrade broke the drop-in assumption. **Stop and investigate** — do not work around it. |
| `could not copy natives into ...` | Ownership clash from something running as the wrong user. `wsl -d Ubuntu-24.04 -u root -- chown -R frc:frc /opt/bench`, then re-run. |
| `hardware native missing: ...PhoenixTools...` | The CTRE tools archive didn't extract. Re-run `setup.ps1`; the harness refuses to launch half-swapped rather than run on a mixed library set. |
| Controller not in the GUI | Attach it *before* launching, then restart the sim. `controller.ps1 status` shows who owns it. |
| `Device busy (exported)` | Unplug and replug the controller, then retry. |
| Motor won't move | The robot is disabled. Press **Enable** in the GUI. |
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
`gs_usb`, `xpad` and `joydev` against the running kernel.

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
