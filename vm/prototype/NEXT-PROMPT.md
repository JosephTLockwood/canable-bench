# Prompt for the next session: build the school-usable canable-bench

Paste everything below the line into a fresh Claude Code session started in
`C:\Users\joeoj\Downloads\canable-bench`.

---

Build the school-computer edition of canable-bench: a Windows-only download that
runs the CANable bench with **no WSL, no Hyper-V, no administrator**, so students
on locked school PCs can run their robot code against real CTRE hardware. Work in
this order, and get each phase working against real hardware before the next.

## What is already established (do not re-derive)

- Phoenix's Windows library talks only to a CANivore. The CAN transport must be
  Linux SocketCAN, so the robot JVM must run in Linux. Verified with `nm` on the
  natives: Phoenix imports no WPILib HAL CAN symbols on any platform, so a HAL
  sim CAN bridge cannot carry Phoenix traffic. SETUP.md "Why this needs Linux".
- A QEMU prototype in **pure software emulation (TCG)** on Windows works. It ran
  the real robot jar with CTRE's hardware natives against a Talon FX through the
  CANable. Numbers and reproduction are in `vm/prototype/NOTES.md`:
  boot-to-SSH 39-61 s, JIT Java ~15x slower than native, robot startup 10-15 s,
  18k CAN frames in 75 s with zero errors and no loop overruns, ~30% of one vCPU
  for the robot, ~80% of one host core for QEMU. Tuner X reaches Phoenix
  diagnostics on 127.0.0.1:1250 through a port forward.
- **QEMU's Windows `-chardev serial,path=COMx` hangs QEMU's main loop.** Use a
  TCP socket chardev on a `virtio-serial-pci` + `virtconsole` (guest `/dev/hvc0`)
  and bridge the COM port with `vm/prototype/can-relay.ps1` (.NET SerialPort,
  in-box, no install). Mask `serial-getty@hvc0.service` in the guest.
- The Ubuntu 24.04 cloud kernel needs `linux-modules-extra-$(uname -r)` for
  slcan and vcan. Only slcan-firmware CANables work (COM port on the in-box
  usbser driver). The team's CANable is slcan firmware, USB 16d0:117e.
- The Simulation GUI cannot run in a headless VM, and `halsim_ds_socket` is a
  stub in the 2027 alpha (SETUP.md "Why there is no Driver Station shortcut").
  The replacement is a headless Driver Station written directly to the HAL sim
  API. The Java bindings exist in this alpha's `libwpiHaljni.so`, package
  `org.wpilib.hardware.hal.simulation.DriverStationDataJNI`: setEnabled,
  setEStop, setDsAttached, setOpMode, getOpModeOptions,
  registerOpModeOptionsCallback, setJoystickAxes/Buttons/POVs, notifyNewData.
  `wsl/TunerServer.java` already writes the control word this way and documents
  (measured) why `Unmanaged.feedEnable()` alone does not enable a Talon.
- The existing Linux scripts (`wsl/*.sh`) are the Linux half and mostly carry
  over. `run-robot.sh` launches TunerServer.java in source-file mode with the
  student's jar on the classpath; reuse that pattern.
- Prototype artifacts: `vm/prototype/` (uncommitted; commit it first). Guest
  image `/opt/vmbuild/bench.qcow2` inside WSL (2 GB raw, 1.4 GB compressed,
  built under KVM: WSL exposes `/dev/kvm`). Trimmed QEMU at `/opt/vmbuild/qemu`
  in WSL, and the 104-DLL import closure (127 MB) listed in
  `/opt/vmbuild/qemu-needed.txt`. QEMU installer:
  `https://qemu.weilnetz.de/w64/qemu-w64-setup-20260811.exe` (extract with 7z).
  Guest SSH key pair `bench_key` lives in the session scratchpad; generate a
  fresh one in the image build rather than reusing it.

## Phase 1: web Driver Station (build this first, on the WSL bench)

Write `wsl/BenchDS.java`, launched exactly like TunerServer.java: source-file
mode, student's shadow jar on the classpath, JDK only, no third-party jars. It:

- Initialises the HAL, starts a small HTTP server (`com.sun.net.httpserver` is
  in the JDK) on a port that run-bench.ps1 forwards, then reflectively calls the
  jar's real `Main-Class` main. Serves one self-contained HTML page.
- Page: Enable, Disable, E-stop, OpMode dropdown filled from the OpMode options
  callback, live log tail, status (bus, enabled, loop time). Commands go
  browser -> JVM by POST; state goes JVM -> browser by server-sent events. A
  minimal RFC 6455 WebSocket is acceptable instead if simpler.
- Enable is held by a heartbeat from the page. If the heartbeat stops or the
  connection drops, disable immediately and neutralise all joysticks. Ctrl-C
  disables. Mirror the safety language in padd.py and TunerServer.java.
- Gamepads via the browser Gamepad API at 50 Hz, mapped to XInput-style axes,
  buttons and POV, into DriverStationSim, then notifyNewData. Index N stays
  slot N (see padd.py "INDEX N IS XINPUT SLOT N"). This retires padd.py,
  uinput, joydev and pad-bridge.ps1 for this mode.
- Write the DS control word and OpMode the way TunerServer.java does, and feed
  the unmanaged enable as well.

Add a `-WebDS` switch (or make it the default when the GUI is unavailable) in
`run-bench.ps1` and `run-robot.sh` that loads no halsim_gui and launches
BenchDS instead of `-jar`. Test on this machine with the WSL bench and the
Talon FX: enable from the browser, select an OpMode, drive with a pad, confirm
`talon.getRobotEnable()` goes Enabled, confirm disconnect disables. Update
SETUP.md's Driver Station section with what was built and measured.

## Phase 2: guest image and guest daemon

One-pass `vm/build-image.sh` run as root in WSL under KVM (see
`vm/prototype/build-image.sh` and `pass2.sh`): Ubuntu 24.04 cloud image,
openjdk-25-jdk-headless, can-utils, linux-modules-extra, mask the hvc0 getty,
fresh SSH key, bench scripts, `apt clean`, disable cloud-init after first boot,
`fstrim`, then `qemu-img convert -c`. Target well under 1 GB. Do not bake the
team's robot.jar into the image.

`wsl/benchd.py`: a small HTTP daemon in the guest on a forwarded port. Accepts
the jar and the files stage.sh fingerprints (build.gradle, settings.gradle,
gradle.properties, vendordeps/, gradle/wrapper/, .wpilib/), runs bench-up.sh,
stage.sh and run-robot.sh, streams the log, reports bus status. PowerShell 5.1
must be able to drive it with nothing installed. Decide how Linux natives are
refreshed when the project's versions change: v1 may keep Gradle in the guest;
say what it costs under emulation.

## Phase 3: Windows launcher

Refactor `run-bench.ps1` so every `wsl.exe -d ... bash -c` call goes through one
helper with two backends, `wsl` and `vm`. The vm backend starts QEMU headless
(`vm/prototype/start-vm.ps1`: TCG, `-smp 4 -m 3G`, socket-backed CAN console,
hostfwd for ssh/benchd, 1250, 5810, and the web DS port), starts can-relay.ps1,
waits for the guest, pushes the project through benchd, and opens the web DS in
the default browser. Keep the VM running between sessions. `-TunerOnly` and
`-SmokeTest` must work in both backends. Do not use PowerShell's automatic
`$args` variable for argument arrays.

## Phase 4: packaging and release

A second installer, `canable-bench-vm-setup.exe`, built the same way as
`tools/BenchInstaller.cs` + `tools/build-release.ps1`. QEMU (127 MB trimmed) and
the guest image cannot live in git or in `git archive`; publish them as release
assets and have the installer or first run download them with a SHA-256 check.
`gh` is authenticated; CI is `.github/workflows/release.yml` on `v*` tags. Add a
"School computers (no WSL)" section to README.md and SETUP.md, including the
diagnosis of AppLocker vs SmartScreen vs endpoint-protection blocks and the
fallback (a team-owned Linux bench box serving the same web DS).

## Rules

- Never commit binaries, the guest image, or the team's robot jar.
- Test against real hardware before declaring a phase done; report numbers.
- Every mode that arms a bus must disable on disconnect, Ctrl-C and timeout.
- Commit per phase with clear messages. Do not push or tag without asking.
