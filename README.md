# canable-bench

Run a WPILib robot project against **real** CTRE hardware over a cheap CANable
adapter — with Enable, an OpMode picker, a live log and up to four game
controllers in your browser, and Phoenix Tuner X alongside — instead of a
CANivore.

It runs on a **locked-down school computer**: no WSL, no Hyper-V, no driver, no
service, nothing installed, and **no administrator at any point**. The Linux side
of the bench lives in a small guest running under QEMU in pure software
emulation, and the CANable stays a COM port on Windows' own in-box driver.

This is a standalone tool. It lives outside your robot code, works on any WPILib
project, and by default operates on the directory you are standing in.

## Getting it

Download **`canable-bench-setup.exe`** from
[Releases](https://github.com/JosephTLockwood/canable-bench/releases) and run it.
A window asks where to install (`%USERPROFILE%\canable-bench`), which robot
project you are on, and whether to put **CANable Bench** on the desktop and Start
menu and add the CAN commands to WPILib's VS Code. It fetches the guest the bench
runs in, and that is the install.

Every session after that is the **CANable Bench** window: pick the project once,
press **Run robot code**, and the log streams into the window while Enable and
the OpMode list open in your browser. **Stop** is the clean stop. The Guest menu
shows, shuts down or resets the Linux guest, and the Tools menu re-adds the VS
Code commands after a WPILib upgrade. There is no terminal anywhere in that
flow, and nothing a student runs is a `.cmd` or a `.ps1`.

The installer is not code-signed, so Windows will show *"Windows protected your
PC"* — **More info** → **Run anyway**. If the machine refuses it outright instead,
that is a policy block rather than SmartScreen, and [SETUP.md](SETUP.md) has how
to tell an AppLocker block from antivirus and what to do about each.

From a clone, the same bench runs from a terminal — the window is a front end
for these scripts, not a replacement for them:

```powershell
cd C:\path\to\YourRobotProject
C:\path\to\canable-bench\run-bench.ps1
```

There is no setup step. The first run boots the guest and stages your project;
later runs reuse both.

Then pick an OpMode on the page it opens, press **Enable**, and your code drives
the real device. Point Tuner X at `127.0.0.1` while it runs.

Or skip the robot entirely — the CANivore-on-a-desk workflow:

```powershell
C:\path\to\canable-bench\run-bench.ps1 -TunerOnly
```

No build, no driver station, no code of yours running: just the bus, Phoenix's
diagnostics server, and the actuator enable held by the bench, so **Tuner X's
Control tab drives a device with no Enable to press anywhere**. It arms the bus
for 30 minutes and then stops on its own.

**Read [SETUP.md](SETUP.md)** for wiring, prerequisites, troubleshooting, the
numbers, and what the harness is doing under the hood.

## What you need

- 64-bit Windows 10 or 11, and about 2 GB of free disk
- WPILib installed, and a robot project that builds
- an **slcan-firmware** CANable (`16d0:117e`), which Windows shows as a COM port

A candleLight/gs_usb adapter cannot work here: it is a raw USB device with no
serial interface, so reaching it needs a driver, and a driver needs the
administrator this bench exists to do without.

## Commands

In the **CANable Bench** window:

| Button or menu | Purpose |
|---|---|
| **Run robot code** | Build on Windows, then run against hardware with the browser driver station. |
| **Tuner X only** | Tuner X and nothing else: no robot code, bus armed. Asks before arming. |
| **Verify the rig** | The smoke test. No driver station, no motion. |
| **Stop** | The clean stop: the JVM runs its shutdown hooks and Phoenix commands neutral. |
| Advanced options | Bus name, allow a bus mismatch, skip the build, re-extract natives, how long Tuner X stays armed. |
| Guest ▸ Status / Shut down / Reset | The Linux guest. It stays running between sessions on purpose. |
| Tools ▸ Add the CAN commands to VS Code | Re-run after a WPILib upgrade. Also: desktop shortcut, open the bench folder. |

The window runs these scripts hidden, and they take the same options from a
terminal. `run-bench.ps1` takes `-Project <path>` to work on a project other than
the current directory.

| Command | Purpose |
|---|---|
| `run-bench.ps1` | Build on Windows, then run against hardware with the browser driver station. |
| `run-bench.ps1 -TunerOnly` | Tuner X and nothing else: no robot code, bus armed. |
| `run-bench.ps1 -SmokeTest` | Verify the rig. No driver station, no motion. |
| `run-bench.ps1 -SkipBuild` | Relaunch the jar you already built. |
| `run-bench.ps1 -RefreshNatives` | Re-extract the Linux JNI natives. |
| `run-bench.ps1 -ArmMinutes 60` | How long `-TunerOnly` holds the bus armed. |
| `vm\start-vm.ps1 -Status` | Is the guest up, and on which ports. |
| `vm\start-vm.ps1 -Stop` | Shut the guest down. It otherwise stays running. |
| `install-vscode.ps1` | Add the CAN commands to WPILib's VS Code. Re-run after a WPILib upgrade. |
| `canable-bench-setup.exe --unattended` | Install with no window, for a room of machines. `--help` lists the switches. |

The guest is meant to **stay running between sessions**: booting it costs about a
minute under emulation, and everything expensive a session builds lives on its
disk. Starting the bench twice in a lesson should cost one boot.

## Layout

```
canable-bench.exe  the window students use. Not in git: built into the installer
                   by tools/build-release.ps1, and unpacked beside the scripts
run-bench.ps1      the launcher. The window runs it hidden; a terminal runs it as is
install-vscode.ps1 puts the CAN commands into WPILib's VS Code
vscode-ext/        the VS Code extension those commands come from. They open the app
SETUP.md           full instructions for a new computer
lib/
  Benchd.ps1       every call into the guest, over HTTP. Nothing else talks to it
vm/
  start-vm.ps1     start/stop/status/reset the guest. TCG by default, no admin
  can-relay.ps1    COM port <-> the guest's CAN console, both ways
  build-image.sh   builds bench.qcow2 under KVM. A BUILD tool, not shipped
  trim-qemu.sh     cuts a 1.2 GB QEMU down to the 123 MB this bench runs
  prototype/       NOTES.md: how the idea was proved, and the emulation numbers
  qemu/            not in git: 123 MB of DLLs, a release asset
  bench.qcow2      not in git: 802 MB guest image, a release asset
guest/             everything that runs inside the guest
  benchd.py        the daemon: the whole bench over one TCP port, because a QEMU
                   guest has no shell for Windows to reach into
  bench-up.sh      brings up the CAN interface and reports what answered
  natives.sh       fetches CTRE's linuxx86-64 HARDWARE natives, once per version
  stage.sh         installs the Windows-built jar; refreshes Linux natives
  run-robot.sh     overlays hardware natives and launches one of three modes
  BenchDS.java     MODE=webds: a driver station with no window. Runs your jar in
                   its own JVM, serves Enable/OpMode/log/pads to a browser
  TunerServer.java MODE=tuner: diagnostics server + the enable, no robot code.
                   Compiled at launch, straight from source
reference/
  BenchAuto.java   optional @Autonomous that MOVES a real arm - 3 V for 0.6 s
                   on Enable. Nothing loads it; you copy it in. See SETUP.md.
tools/             builds the two exes. Not shipped inside them.
  BenchApp.cs          the CANable Bench window: three buttons, Stop, the log
  BenchInstaller.cs    the installer window; unpacks the bench and the app
  BenchCommon.cs       shared by both: settings, shortcuts, the flat look
  make-icon.ps1        draws the icon at build time
  build-release.ps1    compiles both, packs the repo into the installer, cuts the release
  check-webds-page.js  asserts BenchDS.java's gamepad mapping against a stub DOM.
                       Optional; needs node, which nothing else here does
```

Inside the guest, `/opt/bench` holds:

```
hwnative/  CTRE's linuxx86-64 HARDWARE natives, at your vendordep's version
deps/      a source-less Gradle project. Only job: extract the Linux natives.
jni/       those natives, pristine. Nothing but stage.sh ever writes here.
hwlib/     what java.library.path points at: jni/ plus the hardware overlay
run/       robot.jar, copied from your Windows build
```

## Cutting a release

CI cannot cut one. The installer carries the SHA-256 of a **802 MB** guest image
and a **42 MB** trimmed QEMU, and the image is built by booting a VM under KVM,
which a GitHub runner does not offer. Build the two assets once on a machine with
`/dev/kvm`:

```bash
sudo vm/build-image.sh                            # -> out/bench.qcow2
vm/trim-qemu.sh --from /path/to/extracted-qemu    # -> out/qemu.zip
```

then build and publish from a Windows checkout:

```powershell
.\tools\build-release.ps1 -Version v0.4.0 -VmAssets <dir>            # dist\canable-bench-setup.exe
.\tools\build-release.ps1 -Version v0.4.0 -VmAssets <dir> -Publish   # and push it to Releases
```

`-VmAssets` is required, and that is deliberate: an exe built without it is an
exe that cannot verify what it downloads. `-CheckOnly` builds one with placeholder
checksums to prove the C# still compiles and the payload is still whole, then
deletes it — that is what [CI runs](.github/workflows/checks.yml).

There is no toolchain to install: both exes compile with the C# compiler that
ships inside Windows, the icon is drawn with System.Drawing, and the payload comes
from `git archive` so the shell scripts keep the LF endings `.gitattributes` gives
them. The app is compiled first and added to that payload, so one installer
carries everything.

## Four things that make this work

1. **Your code is never copied into Linux.** You build on Windows the way you
   always do; only `build/libs/*-all.jar` crosses over. The shadow jar contains
   no native code at all, so it runs unchanged on either side — a Windows-built
   and a Linux-built jar are byte-for-byte identical, entry by entry.
2. **A real CAN interface.** The guest has the whole SocketCAN stack and the
   `slcan` driver, installed once when the image was built. The CANable is not
   handed to the guest at all: it stays a COM port on Windows, and a relay pumps
   bytes between that port and a serial console inside the guest. The interface
   there is **named after whatever bus string your code already uses**, so your
   source is never rewritten and nobody needs to know a bus name.
3. **CTRE's hardware natives, not GradleRIO's `_Sim` ones.** The sim natives
   route every device to a simulator while reporting `StatusCode.OK` for a bus
   that cannot exist. The hardware builds ship in the same vendordep and are
   ABI-identical; `run-robot.sh` re-verifies that parity — for both Phoenix6 and
   PhoenixTools — on every launch.
4. **A live enable signal.** CTRE actuators switch their output off unless
   something keeps feeding them one, so reads work while disabled and motor
   output does not. What the devices actually key on is the **HAL DriverStation
   control word** — the thing the Simulation GUI's Enable button writes, and the
   thing there is no window for here. `BenchDS.java` writes that word directly
   from a browser click, and `TunerServer.java` writes it with no page and no
   button at all, which is why Tuner X can drive a device there with no Enable in
   sight.

   `Unmanaged.feedEnable()` alone is **not** enough, however much it looks like
   it should be — measured on this bench, it leaves `getEnableState() == true`
   while the Talon still reports `robotEnable = Disabled` and refuses to move.
   [SETUP.md](SETUP.md#tuner-x-with-no-robot-code) has the numbers.

## What it costs you

Measured against a Talon FX on a Ryzen 7 5800H: **52 s** to boot the guest,
**57 s** for a whole session once warm, a **21.8 ms** driver-station tick against
a 20 ms target, and **28,660** CAN frames in one session with zero errors. The
enable bit flipping on the wire, and the arm's Talon answering only while
enabled, look the same emulated as native.

The **first** run on a new project costs about twelve minutes, almost all of it
Gradle extracting that project's Linux libraries on an emulated CPU. Later runs
skip it, and the guest stays up, so a lesson pays it once.

## Before you rely on this

Not a supported CTRE configuration, and **not suitable for tuning closed-loop
gains** — slcan is materially slower than a CANivore, emulation adds its own
jitter on top, and the timing was never characterised. Good for verifying wiring
and device IDs, exercising command and OpMode logic, and Tuner X work. Details in
[SETUP.md](SETUP.md#limits).

A CANivore costs $300 and is the supported, plug-in-and-go answer. This rig
trades money for complexity — it is the free fallback or the second station, not
necessarily the primary path for a student-facing workshop.
