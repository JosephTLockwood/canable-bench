# QEMU bench-in-a-box: prototype notes (2026-09-03)

> The prototype's own scripts have been deleted - `vm/start-vm.ps1`,
> `vm/can-relay.ps1` and `vm/build-image.sh` are the shipping versions of all
> three, and keeping an early draft of each beside them was only ever going to
> mislead someone. This file stays because the comments in those scripts cite
> its measurements by name, and because the numbers below are the reason the
> bench is shaped the way it is.

Goal: run the CANable bench on a Windows PC with **no WSL, no Hyper-V, no admin**,
by shipping a Linux guest inside QEMU running in pure software emulation (TCG).

Result: **it works.** The real robot jar, with CTRE's Linux hardware natives, ran
inside the emulated guest and talked to a Talon FX through the CANable.

## Measured on the dev machine (Ryzen 7 5800H, 16 GB, QEMU 11.1, 4 vCPU, 3 GB)

| What | Native (WSL) | Emulated guest | Ratio |
|---|---|---|---|
| Python 3M-iteration loop | 0.11 s | 4.13 s | 37x |
| `java -version` cold / warm | 0.11 / 0.03 s | 1.46 / 0.44 s | 13x |
| JIT-compiled 1e8 loop | 0.03 s | 0.52 s | 17x |
| Compile + run a source file | 0.71 s | 11.2 s | 16x |

| Milestone | Time |
|---|---|
| QEMU start to SSH open | 39-61 s |
| `run-robot.sh` staging + robot startup | ~10-15 s |
| `apt install linux-modules-extra` inside the guest | 177 s |

Robot run, 75 s, disabled, no GUI, over slcan at 1 Mbit:

| Metric | Value |
|---|---|
| CAN frames received / sent | 18,207 / 3,463 |
| Errors, drops, missed | 0 |
| Loop-overrun warnings | none |
| Java CPU inside guest, steady state | ~30% of one vCPU |
| QEMU CPU on the host, bus armed | ~80% of one host core |
| Phoenix diagnostics on 127.0.0.1:1250 from Windows | HTTP 200 (Tuner X path) |

## Findings that shape the design

1. **`-chardev serial,path=COM5` hangs QEMU on Windows.** The main loop blocks
   before the guest boots (also reproduced live via monitor `chardev-add`). The
   fix is a TCP socket chardev on a virtio console plus `can-relay.ps1`, a
   PowerShell relay using `System.IO.Ports.SerialPort` (in-box .NET, no install).
2. **Mask `serial-getty@hvc0.service`** in the guest. systemd starts a login
   getty on the virtio console, which would write to the CANable.
3. **The Ubuntu cloud kernel lacks slcan/vcan** in its base module package;
   `linux-modules-extra-<kernel>` supplies them. Bake it into the image.
4. **slcan-firmware CANables only.** They are a COM port on Windows' in-box
   `usbser` driver, so no driver and no admin. candleLight/gs_usb adapters
   would need USB passthrough, which needs a driver.
5. The Windows QEMU build also reports `whpx`, which would be near-native
   speed, but it needs the Windows Hypervisor Platform feature (admin). TCG is
   the assumption; WHPX is a free upgrade where it happens to be enabled.

## Files

- `build-image.sh` — run as root inside WSL. Turns the Ubuntu 24.04 cloud image
  into `bench.qcow2` under KVM (WSL exposes `/dev/kvm`) using cloud-init, and
  pulls `/opt/bench` in over HTTP. ~1 min.
- `pass2.sh` — second cloud-init pass: SSH key, mask the hvc0 getty, disable
  cloud-init for later boots, compress the image. (Fold both into one pass, and
  add `linux-modules-extra`, before this is real.)
- `start-vm.ps1` — launches QEMU headless with the port forwards.
- `can-relay.ps1` — bridges COMx to the VM's CAN console socket.
- `guest-bench.sh`, `guest-robot.sh` — the measurements above, run over ssh.

Image: `/opt/vmbuild/bench.qcow2` inside WSL (2.0 GB raw; 1.4 GB compressed,
mostly apt caches and the JDK; a purpose-built image should be well under 1 GB).

## Not yet done

- Headless enable/OpMode server (BenchDS) and its Windows window. The Java sim
  bindings needed (`setEnabled`, `setOpMode`, `getOpModeOptions`, joystick axes,
  buttons, POVs) all exist in the 2027 alpha's `libwpiHaljni.so`.
- Guest daemon for jar upload and launch, so students need nothing but PowerShell.
- `run-bench.ps1` backend abstraction (wsl | vm).
- **The policy test on a real school PC**: can a student account run a
  downloaded `qemu-system-x86_64.exe` and open the CANable's COM port? Only the
  team can run this, and it decides whether any of the above is worth building.
