# Prototype launcher: the bench VM under pure software emulation (TCG) on Windows.
# No WSL, no Hyper-V, no admin. Pair with can-relay.ps1 for the CANable.
#
# Layout expected next to this script:
#   qemu\qemu-system-x86_64.exe (+ its DLLs, share\)   trimmed x86-64-only QEMU
#   bench.qcow2                                         the guest image
#
# DO NOT use `-chardev serial,path=COMx` on Windows: it blocks QEMU's main loop
# before the guest even boots (observed with QEMU 11.1 and a CDC-ACM CANable).
# The CAN console is a TCP socket instead; can-relay.ps1 bridges the COM port to it.
param(
  [int]$Smp = 4,
  [string]$Mem = '3G',
  [int]$CanPort = 9900
)
$S = $PSScriptRoot
$q = Join-Path $S 'qemu\qemu-system-x86_64.exe'
$img = Join-Path $S 'bench.qcow2'
$log = Join-Path $S 'vm-console.log'
$qemuArgs = @(
  '-accel', 'tcg,thread=multi',
  '-cpu', 'max',
  '-smp', "$Smp",
  '-m', $Mem,
  '-drive', "file=$img,if=virtio,format=qcow2",
  # 2222 ssh, 1250 Phoenix diagnostics (Tuner X), 5810 NetworkTables, 9877 pads
  '-netdev', 'user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22,hostfwd=tcp:127.0.0.1:1250-:1250,hostfwd=tcp:127.0.0.1:5810-:5810,hostfwd=tcp:127.0.0.1:9877-:9877',
  '-device', 'virtio-net-pci,netdev=n0',
  # CAN console: guest /dev/hvc0 <-> host TCP 127.0.0.1:$CanPort (can-relay.ps1 connects here)
  '-chardev', "socket,id=can,host=127.0.0.1,port=$CanPort,server=on,wait=off",
  '-device', 'virtio-serial-pci',
  '-device', 'virtconsole,chardev=can',
  '-display', 'none',
  '-serial', "file:$log",
  '-monitor', 'tcp:127.0.0.1:4444,server,nowait',
  '-name', 'canable-bench'
)
Remove-Item $log -ErrorAction SilentlyContinue
$p = Start-Process -FilePath $q -ArgumentList $qemuArgs -PassThru -WindowStyle Hidden `
       -RedirectStandardError (Join-Path $S 'vm-stderr.log') -RedirectStandardOutput (Join-Path $S 'vm-stdout.log')
"qemu pid $($p.Id) started $(Get-Date -Format HH:mm:ss)"
"ssh:  ssh -i bench_key -p 2222 frc@127.0.0.1      (boot to ssh takes 40-60 s under TCG)"
"CAN:  .\can-relay.ps1 -Com COM5 -Port $CanPort"
