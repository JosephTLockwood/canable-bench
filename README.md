# canable-bench

Run a WPILib robot project against **real** CTRE hardware over a cheap CANable
adapter — with the WPILib Simulation GUI, up to four game controllers, and
Phoenix Tuner X — instead of a CANivore.

This is a standalone tool. It lives outside your robot code and works on any
WPILib project; by default it operates on the directory you are standing in.

New computer? Download **`canable-bench-setup.exe`** from
[Releases](https://github.com/JosephTLockwood/canable-bench/releases) and run it.
It unpacks the bench and does the one-time setup. It is not code-signed, so
Windows will show *"Windows protected your PC"* — **More info** → **Run anyway**.

From a clone it is the same two commands it always was:

```powershell
cd C:\path\to\YourRobotProject
C:\path\to\canable-bench\setup.ps1        # once per computer
C:\path\to\canable-bench\run-bench.ps1    # every session
```

Then pick an OpMode in the GUI, press **Enable**, and your code drives the real
device. Point Tuner X at `127.0.0.1` while it runs.

Or skip the robot entirely — the CANivore-on-a-desk workflow:

```powershell
C:\path\to\canable-bench\run-bench.ps1 -TunerOnly
```

No build, no GUI, no code of yours running: just the bus, Phoenix's diagnostics
server, and the actuator enable held by the bench, so **Tuner X's Control tab
drives a device with no Enable to press anywhere**. It arms the bus for 30
minutes and then stops on its own.

**New computer? Read [SETUP.md](SETUP.md)** — wiring, prerequisites,
troubleshooting, and what the harness is doing under the hood.

## School computers (no WSL, no admin)

Everything above needs WSL2, and WSL2 needs an administrator and a reboot. On a
school computer a student has neither. Download
**`canable-bench-vm-setup.exe`** instead: it runs the same bench inside a Linux
guest under QEMU, in **pure software emulation** — no WSL, no Hyper-V, no driver,
no service, nothing installed, and no elevation at any point.

The CANable stays a COM port on Windows, so there is nothing to hand over and no
driver to install. There is no window to open either, so Enable, the OpMode list,
the live log and the gamepads are served to your browser instead.

```powershell
%USERPROFILE%\canable-bench\run-bench.cmd
```

Measured against a Talon FX: 52 s to boot the guest, 57 s for a whole session
once warm, a 21.8 ms driver-station tick against a 20 ms target, and 28,660 CAN
frames in a session with zero errors. The enable bit flipping on the wire, and
the arm's Talon answering only while enabled, are the same on the emulated guest
as on WSL. The first run on a new project costs about twelve minutes, almost all
of it extracting that project's Linux libraries; later runs skip it.

The two large pieces — a **802 MB** guest image and a **42 MB** trimmed QEMU — are
release assets rather than repository contents, fetched once and checked against a
SHA-256 built into the installer. For a room with no internet, put them on a
memory stick and pass `--assets D:\`.

Full detail, including how to tell an AppLocker block from SmartScreen from
antivirus, and the fallback if the machine refuses all of it:
[SETUP.md §8](SETUP.md#8-school-computers-no-wsl-no-hyper-v-no-administrator).

## Commands

`setup.ps1` and `run-bench.ps1` take `-Project <path>` to work on a project other
than the current directory.

| Command | Purpose |
|---|---|
| `setup.ps1` | One-time machine setup. Idempotent. |
| `run-bench.ps1` | Build on Windows, then run against hardware. |
| `run-bench.ps1 -TunerOnly` | Tuner X and nothing else: no robot code, no Enable. |
| `run-bench.ps1 -WebDS` | Your code, with Enable, OpMode and gamepads in a browser. No GUI. |
| `run-bench.ps1 -SmokeTest` | Verify the rig. No GUI, no motion. |
| `run-bench.ps1 -NoController` | Skip the gamepads. They are streamed in by default. |
| `run-bench.ps1 -Pads 4` | Reserve four joysticks for pads plugged in later. |
| `run-bench.ps1 -SkipBuild` | Relaunch the jar you already built. |
| `run-bench.ps1 -RefreshNatives` | Re-extract the Linux JNI natives. |
| `install-vscode.ps1` | Add the CAN commands to WPILib's VS Code. Re-run after a WPILib upgrade. |

## Layout

```
setup.ps1          one-time setup (Windows entry point)
run-bench.ps1      per-session launcher (Windows entry point)
install-vscode.ps1 puts the CAN commands into WPILib's VS Code
pad-bridge.ps1     reads up to four Xbox pads with XInput, streams them into WSL
vscode-ext/        the VS Code extension those commands come from
SETUP.md           full instructions for a new computer
lib/
  Usb.ps1          shared helpers: usbipd JSON, elevation, the WSL keepalive
  Backend.ps1      the two ways this reaches Linux - wsl and vm - behind one set
                   of verbs. Nothing else runs a shell in Linux directly
vm/                the school-computer edition: a Linux guest under QEMU
  start-vm.ps1     start/stop/status/reset the guest. TCG by default, no admin
  can-relay.ps1    COM port <-> the guest's CAN console, both ways
  build-image.sh   builds bench.qcow2 in WSL under KVM. A BUILD tool
  trim-qemu.sh     cuts a 1.2 GB QEMU down to the 123 MB this bench runs
  prototype/       how the whole idea was proved. Numbers in NOTES.md
  qemu/            not in git: 123 MB of DLLs, a release asset
  bench.qcow2      not in git: 802 MB guest image, a release asset
wsl/
  setup.sh         packages, kernel modules, CTRE hardware natives
  bench-up.sh      reinstalls modules, brings up the bus, reports what answered
  stage.sh         installs the Windows-built jar; refreshes Linux natives
  benchd.py        the guest daemon: the whole bench over one TCP port, because
                   a QEMU guest has no shell for Windows to reach into
  run-robot.sh     overlays hardware natives and launches the jar - or, with
                   TUNER=1 or WEBDS=1, one of the two .java files below instead
  TunerServer.java -TunerOnly: diagnostics server + the enable, no robot code.
                   Compiled at launch, straight from source
  BenchDS.java     -WebDS: a driver station with no window. Runs your jar in its
                   own JVM and serves Enable, OpMode, log and pads to a browser
  padd.py          virtual gamepads: uinput devices fed by pad-bridge.ps1
                   (not used by -WebDS, which reads pads in the browser)
prebuilt/<kernel>/ stripped kernel modules, so most machines skip the build
reference/
  BenchAuto.java   optional @Autonomous that MOVES a real arm - 3 V for 0.6 s
                   on Enable. Nothing loads it; you copy it in. See SETUP.md.
tools/             builds the release exe. Not shipped inside it.
  BenchInstaller.cs  the self-extracting installer
  build-release.ps1  packs the repo into it and cuts the GitHub release
  check-webds-page.js  asserts BenchDS.java's gamepad mapping against a stub DOM.
                   Optional; needs node, which nothing else here does
```

## Cutting a release

`git tag v0.3.1 && git push origin v0.3.1` — CI builds the exe and attaches it.
By hand, on any Windows machine with a checkout:

```powershell
.\tools\build-release.ps1 -Version v0.3.1            # dist\canable-bench-setup.exe
.\tools\build-release.ps1 -Version v0.3.1 -Publish   # and push it to Releases
```

There is no toolchain to install: it compiles with the C# compiler that ships
inside Windows, and takes the payload from `git archive` so the shell scripts
keep the LF endings `.gitattributes` gives them.

The **school-computer** installer needs the two large assets, which CI cannot
build — the guest image is made by booting a VM under KVM and is 800 MB. Build
them once on a machine with `/dev/kvm`, then publish everything together:

```bash
sudo vm/build-image.sh                       # -> out/bench.qcow2
vm/trim-qemu.sh --from /path/to/extracted-qemu   # -> out/qemu.zip
```

```powershell
.\tools\build-release.ps1 -Version v0.3.1 -Publish -VmAssets \\wsl$\Ubuntu-24.04\opt\vmbuild\out
```

`-VmAssets` is what makes `canable-bench-vm-setup.exe` exist at all: the exe
carries the SHA-256 of both files and refuses to install anything that does not
match, so an exe built without them would be one that cannot verify what it
downloads. Without it the build says so and produces only the WSL installer.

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
2. **A real CAN interface.** A 6.18 WSL kernel has `slcan` and `joydev` already;
   a 6.6 one has the SocketCAN stack but no interface drivers and no joystick
   support, so the bench supplies them and reinstalls them on every boot, because
   WSL rebuilds `/lib/modules` as a fresh overlay each time. The interface is
   **named after whatever bus string your code already uses**, so your source is
   never rewritten and nobody needs to know a bus name.
3. **CTRE's hardware natives, not GradleRIO's `_Sim` ones.** The sim natives
   route every device to a simulator while reporting `StatusCode.OK` for a bus
   that cannot exist. The hardware builds ship in the same vendordep and are
   ABI-identical; `run-robot.sh` re-verifies that parity — for both Phoenix6 and
   PhoenixTools — on every launch.
4. **A live enable signal.** CTRE actuators switch their output off unless
   something keeps feeding them one, so reads work while disabled and motor
   output does not. What the devices actually key on is the **HAL
   DriverStation control word** — the thing `libhalsim_gui`'s Enable button
   writes, and the reason `-NoGui` can never enable anything. `-TunerOnly`
   writes that same word directly, with no GUI and no button, which is why
   Tuner X can drive a device there with no Enable in sight.

   `Unmanaged.feedEnable()` alone is **not** enough, however much it looks like
   it should be — measured on this bench, it leaves `getEnableState() == true`
   while the Talon still reports `robotEnable = Disabled` and refuses to move.
   [SETUP.md §6](SETUP.md#tuner-x-with-no-robot-code) has the numbers.

## Before you rely on this

Not a supported CTRE configuration, and **not suitable for tuning closed-loop
gains** — slcan is materially slower than a CANivore and the timing was never
characterised. Good for verifying wiring and device IDs, exercising command and
OpMode logic, and Tuner X work. Details in [SETUP.md](SETUP.md#limits).

A CANivore costs $300 and is the supported, plug-in-and-go answer. This
rig trades money for complexity — it is the free fallback or the second station,
not necessarily the primary path for a student-facing workshop.

## Run `wsl --update` first

The bench needs `slcan`, `vcan`, `gs_usb` and `joydev`, and **Microsoft's 6.18
WSL kernel ships all four** (`CONFIG_CAN_SLCAN=m`, `CONFIG_CAN_VCAN=m`,
`CONFIG_CAN_GS_USB=m`, `CONFIG_INPUT_JOYDEV=m`, `CONFIG_CAN_RX_OFFLOAD=y`).
Every 6.6 kernel has them off.

So on WSL 2.7.9 or later there is no kernel build, no `prebuilt/` lookup, and no
kernel version to keep anything in step with — setup reads `/proc/config.gz`,
sees the drivers are there, and stages nothing. `gs_usb` adapters also only work
properly on 6.18. **Update before you set a machine up** and the whole
version-matching question disappears.

## The prebuilt kernel modules

For the 6.6 kernels that need them. `prebuilt/<kernel>/*.ko` are compiled from
Microsoft's WSL2 kernel, which is **GPL-2.0**, and committed so a second machine
on the same kernel skips a 20–30 minute build. On a kernel with neither the
drivers nor a prebuilt set, setup **stops and tells you to update** rather than
starting that build; `BENCH_BUILD_MODULES=1` overrides it.

The corresponding source is the `linux-msft-wsl-<version>` tag of
[microsoft/WSL2-Linux-Kernel](https://github.com/microsoft/WSL2-Linux-Kernel) —
the same tag `wsl/setup.sh` clones when it has to build them itself. Everything
in `prebuilt/` can therefore be reproduced from publicly available source, with
the config `setup.sh` applies (`CONFIG_CAN_SLCAN`, `CONFIG_CAN_VCAN`,
`CONFIG_CAN_GS_USB`, `CONFIG_CAN_DEV`, `CONFIG_CAN_RX_OFFLOAD`,
`CONFIG_INPUT_JOYDEV`, `CONFIG_INPUT_EVDEV`).
