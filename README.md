# canable-bench

Run a WPILib robot project against **real** CTRE hardware over a cheap CANable
adapter — with the WPILib Simulation GUI, a game controller, and Phoenix
Tuner X — instead of a CANivore.

This is a standalone tool. It lives outside your robot code and works on any
WPILib project; by default it operates on the directory you are standing in.

```powershell
cd C:\path\to\YourRobotProject
C:\path\to\canable-bench\setup.ps1        # once per computer
C:\path\to\canable-bench\run-bench.ps1    # every session
```

Then pick an OpMode in the GUI, press **Enable**, and your code drives the real
device. Point Tuner X at `127.0.0.1` while it runs.

**New computer? Read [SETUP.md](SETUP.md)** — wiring, prerequisites,
troubleshooting, and what the harness is doing under the hood.

## Commands

Every command takes `-Project <path>` to work on a project other than the current
directory.

| Command | Purpose |
|---|---|
| `setup.ps1` | One-time machine setup. Idempotent. |
| `run-bench.ps1` | Build on Windows, then run against hardware. |
| `run-bench.ps1 -SmokeTest` | Verify the rig. No GUI, no motion. |
| `run-bench.ps1 -Controller` | Also hand the gamepad to the sim. |
| `run-bench.ps1 -SkipBuild` | Relaunch the jar you already built. |
| `run-bench.ps1 -RefreshNatives` | Re-extract the Linux JNI natives. |
| `controller.ps1 status\|wsl\|windows` | Move the controller between Windows and the sim. |

## Layout

```
setup.ps1          one-time setup (Windows entry point)
run-bench.ps1      per-session launcher (Windows entry point)
controller.ps1     controller handoff, self-elevating
SETUP.md           full instructions for a new computer
lib/
  Usb.ps1          shared helpers: usbipd JSON, elevation, the WSL keepalive
wsl/
  setup.sh         packages, kernel modules, CTRE hardware natives
  bench-up.sh      reinstalls modules, brings up the bus, reports what answered
  stage.sh         installs the Windows-built jar; refreshes Linux natives
  run-robot.sh     overlays hardware natives and launches the jar
prebuilt/<kernel>/ stripped kernel modules, so most machines skip the build
reference/
  BenchAuto.java   example @Autonomous that drives a mechanism on real hardware
```

Inside WSL, `/opt/bench` holds:

```
modules/   kernel modules WSL is missing, reinstalled on every boot
hwnative/  CTRE's linuxx86-64 HARDWARE natives, at your vendordep's version
deps/      a source-less Gradle project. Only job: extract the Linux natives.
jni/       those natives, pristine. Nothing but stage.sh ever writes here.
hwlib/     what java.library.path points at: jni/ plus the hardware overlay
run/       robot.jar, copied from your Windows build
```

## Four things that make this work

1. **Your code is never copied into Linux.** You build on Windows the way you
   always do; only `build/libs/*-all.jar` crosses over. The shadow jar contains
   no native code at all, so it runs unchanged on either side — a Windows-built
   and a WSL-built jar are byte-for-byte identical, entry by entry.
2. **A real CAN interface.** WSL's kernel has the SocketCAN stack but no
   interface drivers and no joystick support, so `slcan`, `xpad` and `joydev`
   are built against the running kernel — and reinstalled on every boot, because
   WSL rebuilds `/lib/modules` as a fresh overlay each time. The interface is
   **named after whatever bus string your code already uses**, so your source is
   never rewritten and nobody needs to know a bus name.
3. **CTRE's hardware natives, not GradleRIO's `_Sim` ones.** The sim natives
   route every device to a simulator while reporting `StatusCode.OK` for a bus
   that cannot exist. The hardware builds ship in the same vendordep and are
   ABI-identical; `run-robot.sh` re-verifies that parity — for both Phoenix6 and
   PhoenixTools — on every launch.
4. **An enabled DriverStation.** Reads work while disabled. Motor output does
   not.

## Before you rely on this

Not a supported CTRE configuration, and **not suitable for tuning closed-loop
gains** — slcan is materially slower than a CANivore and the timing was never
characterised. Good for verifying wiring and device IDs, exercising command and
OpMode logic, and Tuner X work. Details in [SETUP.md](SETUP.md#limits).

A CANivore costs about $100 and is the supported, plug-in-and-go answer. This
rig trades money for complexity — it is the free fallback or the second station,
not necessarily the primary path for a student-facing workshop.
