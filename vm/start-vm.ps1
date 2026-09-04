<#
.SYNOPSIS
  Starts, stops and reports on the bench VM: a Linux guest under QEMU, with no
  WSL, no Hyper-V and no administrator.

.DESCRIPTION
  This is where the bench actually runs. Everything Linux-side - bringing up
  SocketCAN, staging natives, compiling and running the robot program - happens
  inside this guest, reached over a handful of forwarded TCP ports.

  Nothing this script does needs a privilege a student does not have. QEMU is a
  plain user-mode executable; the guest runs in pure software emulation, so no
  hypervisor feature has to be turned on; and the CANable stays plugged into
  Windows, where it is a COM port on the in-box usbser driver, so there is no
  driver to install and no device to hand over.

  The VM is meant to STAY RUNNING between sessions. Booting it takes 40-60
  seconds under emulation, and everything expensive that a session builds - the
  extracted Linux natives, the CTRE hardware natives, the staged library set -
  lives on its disk. Starting the bench twice in a lesson should cost one boot.

    vm\start-vm.ps1              start it, or report that it is already up
    vm\start-vm.ps1 -Status      what is running, and on which ports
    vm\start-vm.ps1 -Stop        shut the guest down cleanly
    vm\start-vm.ps1 -Reset       throw the guest's disk away and start again

.NOTES
  The disk is an overlay. vm\bench.qcow2 is the published image and is never
  written to; vm\disk.qcow2 is the copy-on-write file the guest actually changes.
  That is what makes -Reset cost a second rather than an 800 MB download, and it
  means the published image's SHA-256 stays checkable for the life of the install.
#>
[CmdletBinding()]
param(
  # Where QEMU lives. Defaults to vm\qemu, which is what the installer unpacks.
  [string]$QemuDir = '',
  # The published, read-only guest image, and the writable overlay over it.
  [string]$Image = '',
  [string]$Disk = '',
  # 4 vCPU and 3 GB matches what the prototype was measured on: the robot used
  # about 30% of one vCPU steady-state and QEMU about 80% of one host core.
  [int]$Smp = 4,
  [string]$Mem = '3G',
  # 'auto' asks for WHPX first and falls back to TCG. WHPX is near-native but
  # needs the Windows Hypervisor Platform feature, which needs an administrator -
  # so it is a free upgrade where somebody has already enabled it and never
  # something to rely on. 'tcg' forces the emulator that always works.
  [ValidateSet('auto', 'tcg', 'whpx')]
  [string]$Accel = 'auto',
  # The CPU the guest is told it has, and NOT 'max'.
  #
  # `-cpu max` means "every feature the accelerator claims to support", and under
  # TCG those claims have holes. The JVM reads CPUID, believes it, and the JIT
  # emits an instruction the emulator does not really implement - which surfaced
  # here as SIGILL inside C1-compiled java.net.URI.match, taking the Gradle daemon
  # with it and failing a session with "gradle could not extract the linux
  # natives". Intermittent, which is worse than broken: several runs before it had
  # done exactly the same work without complaint.
  #
  # Nehalem is real silicon that TCG models faithfully, and it carries SSE4.2 and
  # POPCNT so the JVM still gets its common intrinsics. Override only with a
  # reason and a measurement.
  [string]$Cpu = 'Nehalem',
  # Host ports, all bound to 127.0.0.1. Every one of these is an unauthenticated
  # door into the guest; loopback is the whole of what protects them.
  [int]$CanPort = 9900,
  [int]$SshPort = 2222,
  [int]$BenchdPort = 5808,
  [int]$WebDSPort = 5809,
  [int]$TunerPort = 1250,
  [int]$NtPort = 5810,
  # A QEMU monitor on 127.0.0.1:4444. Off by default: it can do anything to the
  # VM, including reading its memory, and nothing in normal use needs it.
  [switch]$Monitor,
  [int]$MonitorPort = 4444,
  [switch]$Stop,
  [switch]$Status,
  [switch]$Reset,
  # How long to wait for benchd to answer before giving up on the boot.
  [int]$WaitSeconds = 180,
  # Start it and return without waiting for the guest to come up.
  [switch]$NoWait
)
$ErrorActionPreference = 'Stop'
$Vm = $PSScriptRoot

function Say  ($m) { Write-Host "   $m" }
function Ok   ($m) { Write-Host "   [ok]   $m" -ForegroundColor Green }
function Warn ($m) { Write-Host "   [warn] $m" -ForegroundColor Yellow }
function Fail ($m) { Write-Host "   [FAIL] $m" -ForegroundColor Red; exit 1 }
function Head ($m) { Write-Host ""; Write-Host "== $m" -ForegroundColor Cyan }

if (-not $QemuDir) { $QemuDir = Join-Path $Vm 'qemu' }
if (-not $Image)   { $Image   = Join-Path $Vm 'bench.qcow2' }
if (-not $Disk)    { $Disk    = Join-Path $Vm 'disk.qcow2' }
$StateFile = Join-Path $Vm 'vm-state.json'
$ConsoleLog = Join-Path $Vm 'vm-console.log'
$Qemu = Join-Path $QemuDir 'qemu-system-x86_64.exe'
$QemuImg = Join-Path $QemuDir 'qemu-img.exe'

# ------------------------------------------------------------------ state ----

function Get-VmState {
  <#
    What is running, as far as this script can tell. Two independent facts,
    because either alone lies: a state file whose pid is gone describes a VM that
    crashed, and a benchd that answers with no state file is a VM somebody else
    started. Both are reported rather than reconciled.
  #>
  $state = $null
  if (Test-Path -LiteralPath $StateFile) {
    try { $state = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json } catch { $state = $null }
  }
  $proc = $null
  if ($state -and $state.pid) {
    # -ErrorAction SilentlyContinue, and then check the NAME. A pid is reused the
    # moment the process behind it dies, so "there is a process with that number"
    # is not the same claim as "our VM is still running", and acting on the
    # weaker one would eventually have this script kill something unrelated.
    $p = Get-Process -Id $state.pid -ErrorAction SilentlyContinue
    if ($p -and $p.ProcessName -like 'qemu-system*') { $proc = $p }
  }
  $port = if ($state -and $state.benchd) { [int]$state.benchd } else { $BenchdPort }
  $health = $null
  try {
    $health = (Invoke-WebRequest -Uri "http://127.0.0.1:$port/health" -UseBasicParsing -TimeoutSec 2).Content.Trim()
  } catch { $health = $null }
  return [pscustomobject]@{
    State   = $state
    Process = $proc
    Health  = $health
    Port    = $port
  }
}

function Show-Status ($vm) {
  if ($vm.Process) {
    $up = [int]((Get-Date) - $vm.Process.StartTime).TotalSeconds
    Ok "QEMU running (pid $($vm.Process.Id), up $up s, $([math]::Round($vm.Process.WorkingSet64/1MB)) MB)"
  } elseif ($vm.State) {
    Warn "a VM was started (pid $($vm.State.pid)) but that process is gone"
  } else {
    Say "no VM started from here"
  }
  if ($vm.Health) { Ok "guest answering: $($vm.Health)" }
  elseif ($vm.Process) { Warn "QEMU is up but the guest is not answering on $($vm.Port) yet" }
  if ($vm.State) {
    Say "ports  benchd $($vm.State.benchd)  driver station $($vm.State.webds)  Tuner X $($vm.State.tuner)  ssh $($vm.State.ssh)"
    Say "CAN console  127.0.0.1:$($vm.State.can)   (can-relay.ps1 connects here)"
  }
  Say "console log  $ConsoleLog"
}

# ------------------------------------------------------------------- stop ----

function Stop-Vm ($vm) {
  if (-not $vm.Process -and -not $vm.Health) {
    Say "nothing to stop"
    Remove-Item -LiteralPath $StateFile -ErrorAction SilentlyContinue
    return
  }
  # Ask the guest to shut itself down first. It is the only route that ends a
  # bench session tidily - benchd signals the whole process group, so a JVM
  # holding a CAN bus armed is stopped by something that knows it is there,
  # rather than by the power going off underneath it. Killing QEMU also disarms
  # the bus, since the relay dies and the enable lease lapses within 100 ms, but
  # it does it by amputation.
  if ($vm.Health) {
    try {
      Invoke-WebRequest -Uri "http://127.0.0.1:$($vm.Port)/shutdown" -Method Post `
        -UseBasicParsing -TimeoutSec 10 | Out-Null
      Say "asked the guest to shut down"
    } catch {
      Warn "the guest did not accept a shutdown request: $($_.Exception.Message)"
    }
  }
  if ($vm.Process) {
    for ($i = 0; $i -lt 40; $i++) {
      if ($vm.Process.HasExited) { break }
      Start-Sleep -Milliseconds 500
      $vm.Process.Refresh()
    }
    if (-not $vm.Process.HasExited) {
      Warn "the guest did not power off in 20 s - stopping QEMU"
      Stop-Process -Id $vm.Process.Id -Force -ErrorAction SilentlyContinue
    }
  }

  # The relay goes with the VM, and only with the VM. It is not part of a session:
  # QEMU's socket chardev keeps one connection and never releases a dead one, so a
  # relay restarted under a live guest can never be accepted again (see the
  # chardev note below). Here the socket it was talking to is going away too, so
  # this is the one safe moment - and it matters, because until it exits the relay
  # holds the CANable's COM port open, so nothing else on the machine can use
  # the adapter either.
  $stopped = 0
  foreach ($p in @(Get-Process powershell -ErrorAction SilentlyContinue)) {
    if ($p.Id -eq $PID) { continue }
    $cl = ''
    try { $cl = (Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -ErrorAction Stop).CommandLine } catch { }
    if ($cl -match 'can-relay\.ps1') {
      Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
      $stopped++
    }
  }
  if ($stopped -gt 0) { Say "CAN relay stopped ($stopped process(es)); the COM port is free again" }

  Remove-Item -LiteralPath $StateFile -ErrorAction SilentlyContinue
  Ok "stopped"
}

# ---------------------------------------------------------------- dispatch ---

$vm = Get-VmState

if ($Status) {
  Head "bench VM"
  Show-Status $vm
  exit 0
}

if ($Stop) {
  Head "stopping the bench VM"
  Stop-Vm $vm
  exit 0
}

if ($Reset) {
  Head "resetting the guest disk"
  if ($vm.Process -or $vm.Health) { Stop-Vm $vm }
  if (Test-Path -LiteralPath $Disk) {
    Remove-Item -LiteralPath $Disk -Force
    Ok "overlay deleted - the guest will start from the published image again"
  } else {
    Say "no overlay to delete"
  }
  Say "everything the guest had cached is gone: the Linux natives will be"
  Say "extracted again on the next run, which is the slow one."
  # Re-read, because $vm above describes the machine BEFORE Stop-Vm ran. A
  # System.Diagnostics.Process object outlives the process it names, so the
  # "already running, reusing it" check below happily matched a corpse and
  # skipped the launch entirely - leaving a reset that reported success and
  # started nothing. The 0 MB working set in its own status line was the only
  # sign. Anything that ends a VM has to re-read the state, not reason about it.
  $vm = Get-VmState
}

if ($vm.Process -and $vm.Health) {
  Head "bench VM"
  Ok "already running - reusing it (boot is 40-60 s under emulation, so this is the point)"
  Show-Status $vm
  exit 0
}
if ($vm.Process -and -not $vm.Health) {
  Head "bench VM"
  Warn "QEMU is running (pid $($vm.Process.Id)) but the guest is not answering."
  Warn "It may still be booting. Wait a minute and try again, or watch it:"
  Say  "  Guest > Status in CANable Bench, or  vm\start-vm.ps1 -Status"
  Say  "  Get-Content '$ConsoleLog' -Tail 20"
  Say  "If it is wedged:  Guest > Shut down the guest, or  vm\start-vm.ps1 -Stop"
  exit 1
}
if ($vm.Health -and -not $vm.Process) {
  Head "bench VM"
  Warn "something is already answering on 127.0.0.1:$($vm.Port): $($vm.Health)"
  Warn "That is not a VM this script started. Stop it, or use different ports."
  exit 1
}

# ----------------------------------------------------------------- checks ----
Head "starting the bench VM"

if (-not (Test-Path -LiteralPath $Qemu)) {
  Fail "no QEMU at $Qemu`n          The VM edition ships QEMU beside this script. Run the installer,`n          or pass -QemuDir <path to a qemu build>."
}
if (-not (Test-Path -LiteralPath $Image)) {
  Fail "no guest image at $Image`n          It is published as a release asset rather than kept in git - it is`n          far too large. Run the installer, or download bench.qcow2 into vm\."
}

# The overlay. The published image is never written to, so its SHA-256 stays
# checkable for the life of the install and -Reset costs a second rather than a
# download.
if (-not (Test-Path -LiteralPath $Disk)) {
  if (-not (Test-Path -LiteralPath $QemuImg)) {
    Fail "no qemu-img at $QemuImg`n          It is needed once, to create the writable overlay over the guest image."
  }
  Say "creating the writable overlay (the published image stays untouched)"
  & $QemuImg create -f qcow2 -F qcow2 -b $Image $Disk | Out-Null
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $Disk)) {
    Fail "qemu-img could not create the overlay at $Disk"
  }
  Ok "overlay created"
}

# Every forward is a door with no lock on it, so say which doors are open and
# refuse to open one that is already occupied - a hostfwd onto a taken port makes
# QEMU exit immediately with a message most people will not see, because it is
# started windowless.
$ports = @{
  'benchd'         = $BenchdPort
  'driver station' = $WebDSPort
  'Tuner X'        = $TunerPort
  'NetworkTables'  = $NtPort
  'ssh'            = $SshPort
}
# The CAN port is deliberately NOT in that list. QEMU connects OUT to it rather
# than listening on it - see the chardev below - so the thing that binds it is
# can-relay.ps1, and testing it here would either report the relay as a conflict
# or, worse, race it.
if ($Monitor) { $ports['QEMU monitor'] = $MonitorPort }
$taken = @()
foreach ($name in $ports.Keys) {
  $p = $ports[$name]
  $listener = $null
  try {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $p)
    $listener.Start()
  } catch {
    $taken += "$name ($p)"
  } finally {
    if ($listener) { try { $listener.Stop() } catch { } }
  }
}
if ($taken.Count -gt 0) {
  Fail ("these ports are already in use on 127.0.0.1: " + ($taken -join ', ') + "`n" +
        "          Something else has them - another bench, a leftover QEMU, or an`n" +
        "          unrelated program. Close it, or start with different ports.")
}

# ------------------------------------------------------------------ launch ---
# NOT $args: that is PowerShell's automatic variable for the arguments a script
# or function was called with, and assigning to it inside a script is at best
# confusing and at worst a silent overwrite of something the runtime owns.
$qemuArgs = @()
switch ($Accel) {
  'tcg'  { $qemuArgs += @('-accel', 'tcg,thread=multi') }
  'whpx' { $qemuArgs += @('-accel', 'whpx,kernel-irqchip=off') }
  default {
    # QEMU tries these in order and falls through when one is unavailable, so
    # this is "near-native if somebody has already enabled the Windows
    # Hypervisor Platform, and the emulator otherwise" with no detection to get
    # wrong.
    $qemuArgs += @('-accel', 'whpx,kernel-irqchip=off', '-accel', 'tcg,thread=multi')
  }
}
$qemuArgs += @(
  '-cpu', $Cpu,
  '-smp', "$Smp",
  '-m', $Mem,
  '-drive', "file=$Disk,if=virtio,format=qcow2,discard=unmap",
  # Every port is pinned to 127.0.0.1 rather than left to bind the wildcard.
  # There is no authentication behind any of them: benchd writes files and starts
  # processes on request, and the driver station's Enable is a POST with no
  # credential.
  # slirp - QEMU's user-mode NAT - is what gives this guest a network at all
  # without a driver, a bridge or an administrator, and it costs about a factor of
  # four: measured at 7.8 MB/s inside the guest against 33 MB/s for the same file
  # on the host. That is worth knowing because a first run pulls about 350 MB into
  # the guest (Gradle, the WPILib natives and CTRE's), but it is not worth trying
  # to tune - `sndbuf` was a legacy -net option and QEMU 11's -netdev user rejects
  # it, as it does tcp-buffer-size and host-mtu. The real answer is not to
  # download into the guest at all, which is what benchd's /natives endpoint is
  # for; see "the natives problem" in SETUP.md.
  '-netdev', ("user,id=n0" +
              ",hostfwd=tcp:127.0.0.1:${SshPort}-:22" +
              ",hostfwd=tcp:127.0.0.1:${BenchdPort}-:5808" +
              ",hostfwd=tcp:127.0.0.1:${WebDSPort}-:5809" +
              ",hostfwd=tcp:127.0.0.1:${TunerPort}-:1250" +
              ",hostfwd=tcp:127.0.0.1:${NtPort}-:5810"),
  '-device', 'virtio-net-pci,netdev=n0',
  # The CAN adapter's road into the guest.
  #
  # DO NOT replace this with `-chardev serial,path=COMx`. That form blocks QEMU's
  # main loop on Windows - the guest never boots, and the process has to be
  # killed. Reproduced with QEMU 11.1 and a CDC-ACM CANable, and again live
  # through the monitor's chardev-add. A TCP socket is the way round it, and
  # can-relay.ps1 is what carries the bytes between the COM port and this socket.
  #
  # QEMU is the server and can-relay.ps1 connects in. That has one sharp
  # consequence, and the whole relay lifetime rule below exists because of it:
  #
  #   QEMU's socket chardev holds exactly ONE connection and never lets go of a
  #   dead one. Kill the relay and QEMU's end sits in CloseWait for ever; a
  #   replacement relay's connect() succeeds into the backlog and is never
  #   accepted; and the CAN path is silently dead until the whole VM restarts.
  #   Measured exactly that - `Get-NetTCPConnection -LocalPort 9900` showing
  #   Listen plus a CloseWait to a process that no longer existed, while the bench
  #   reported "bus is SILENT" and the adapter would not answer a version query.
  #
  # So THE RELAY LIVES AS LONG AS THE VM DOES. Nothing restarts it between
  # sessions: lib\Benchd.ps1 adopts a running one, and only -Stop here takes it
  # down, because by then the socket it was talking to is going away too.
  #
  # Inverting it - QEMU as a client with reconnect-ms, the relay listening - would
  # have made a relay restart survivable and was tried. It does not work on this
  # build: a virtconsole on a client chardev with nothing listening yet makes QEMU
  # exit at once, with nothing on stderr and nothing in the console log. Bisected
  # against every other argument to be sure it was that one. (Do not be misled by
  # a probe against Ubuntu's QEMU either: it takes `reconnect=1` and rejects
  # `reconnect-ms`, and this Windows build does exactly the reverse.)
  '-chardev', "socket,id=can,host=127.0.0.1,port=$CanPort,server=on,wait=off",
  '-device', 'virtio-serial-pci',
  '-device', 'virtconsole,chardev=can',
  # Entropy. Without it the guest's first boot can sit for a minute waiting for
  # the pool to fill before sshd and anything using SecureRandom will start, and
  # under emulation that is a minute nobody can account for.
  '-device', 'virtio-rng-pci',
  '-display', 'none',
  '-vga', 'none',
  '-rtc', 'base=utc',
  '-serial', "file:$ConsoleLog",
  '-name', 'canable-bench'
)
if ($Monitor) {
  $qemuArgs += @('-monitor', "tcp:127.0.0.1:$MonitorPort,server,nowait")
  Warn "-Monitor: QEMU's monitor is open on 127.0.0.1:$MonitorPort and can do anything to this VM"
}

Remove-Item -LiteralPath $ConsoleLog -ErrorAction SilentlyContinue
$stdout = Join-Path $Vm 'vm-stdout.log'
$stderr = Join-Path $Vm 'vm-stderr.log'
$proc = Start-Process -FilePath $Qemu -ArgumentList $qemuArgs -PassThru -WindowStyle Hidden `
          -RedirectStandardOutput $stdout -RedirectStandardError $stderr

Start-Sleep -Milliseconds 800
if ($proc.HasExited) {
  # Read the reason properly, and this care is earned. QEMU is started windowless,
  # so a bad option is reported into a file nobody is looking at - and the first
  # version of this block managed to print "QEMU exited immediately (code )" with
  # no reason at all, because the redirect file had not been flushed and released
  # by the time it was read. A launcher that cannot say why the VM would not start
  # is worse than no message.
  $why = ''
  for ($i = 0; $i -lt 10 -and -not $why; $i++) {
    Start-Sleep -Milliseconds 200
    if (Test-Path -LiteralPath $stderr) {
      try { $why = (Get-Content -LiteralPath $stderr -Raw -ErrorAction Stop).Trim() } catch { }
    }
  }
  $code = ''
  try { $code = "$($proc.ExitCode)" } catch { }
  if (-not $code) { $code = 'unknown' }
  if (-not $why) {
    $why = "nothing on stderr. Look at $stderr and $ConsoleLog yourself; a QEMU that`n" +
           "          refuses an option says so there and nowhere else."
  }
  Fail "QEMU exited immediately (code $code).`n          $why"
}

@{
  pid     = $proc.Id
  started = (Get-Date).ToString('o')
  benchd  = $BenchdPort
  webds   = $WebDSPort
  tuner   = $TunerPort
  nt      = $NtPort
  ssh     = $SshPort
  can     = $CanPort
  accel   = $Accel
  disk    = $Disk
} | ConvertTo-Json | Set-Content -LiteralPath $StateFile -Encoding UTF8

Ok "QEMU started (pid $($proc.Id))"
Say "CAN console  127.0.0.1:$CanPort   - start can-relay.ps1 against it"
Say "console log  $ConsoleLog"

if ($NoWait) { exit 0 }

# ------------------------------------------------------------------- wait ----

function Test-GuestPanic {
  <#
    Did the guest kernel panic on the way up?

    Worth checking rather than waiting out the full timeout, because the
    commonest one here is not a real fault: emulating a CPU in software makes the
    guest's timer calibration flaky, and it fails as

      Kernel panic - not syncing: IO-APIC + timer doesn't work!

    perhaps one boot in ten, on a host that is otherwise busy. It is not
    deterministic and it is not the image - the same image boots either side of
    it - so the right response is to try again, not to read the panic.
  #>
  if (-not (Test-Path -LiteralPath $ConsoleLog)) { return $null }
  try {
    $text = Get-Content -LiteralPath $ConsoleLog -Raw -ErrorAction Stop
  } catch { return $null }
  if ($text -match 'Kernel panic - not syncing: ([^\r\n]*)') { return $Matches[1].Trim() }
  return $null
}

# One retry, and one only. A boot that panics costs forty seconds to redo and the
# panic above is a coin flip; a boot that panics TWICE is telling you something
# about the image or the machine, and quietly retrying for ever would hide it.
$attempt = 1
while ($true) {
  Say "waiting for the guest (40-60 s under emulation is normal)"
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $dots = 0
  $panic = $null
  $up = $false
  while ($sw.Elapsed.TotalSeconds -lt $WaitSeconds) {
    if ($proc.HasExited) {
      Write-Host ""
      $why = ''
      if (Test-Path -LiteralPath $stderr) { $why = (Get-Content -LiteralPath $stderr -Raw).Trim() }
      Fail "QEMU stopped while the guest was booting (code $($proc.ExitCode)).`n          $why`n          Console: $ConsoleLog"
    }
    try {
      $h = (Invoke-WebRequest -Uri "http://127.0.0.1:$BenchdPort/health" -UseBasicParsing -TimeoutSec 2).Content.Trim()
      Write-Host ""
      Ok "guest up in $([math]::Round($sw.Elapsed.TotalSeconds, 1)) s - $h"
      $up = $true
      break
    } catch {
      $panic = Test-GuestPanic
      if ($panic) { Write-Host ""; break }
      Write-Host -NoNewline '.'
      if ((++$dots % 60) -eq 0) { Write-Host "" }
      Start-Sleep -Seconds 1
    }
  }
  if ($up) { exit 0 }

  if ($panic -and $attempt -eq 1) {
    Warn "the guest kernel panicked while booting:"
    Say  "  $panic"
    Say  "That is usually the emulated timer, not the image - it happens perhaps"
    Say  "one boot in ten on a busy machine. Trying once more."
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    Remove-Item -LiteralPath $ConsoleLog -ErrorAction SilentlyContinue
    $proc = Start-Process -FilePath $Qemu -ArgumentList $qemuArgs -PassThru -WindowStyle Hidden `
              -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    @{
      pid = $proc.Id; started = (Get-Date).ToString('o'); benchd = $BenchdPort
      webds = $WebDSPort; tuner = $TunerPort; nt = $NtPort; ssh = $SshPort
      can = $CanPort; accel = $Accel; disk = $Disk
    } | ConvertTo-Json | Set-Content -LiteralPath $StateFile -Encoding UTF8
    Ok "QEMU restarted (pid $($proc.Id))"
    $attempt++
    continue
  }

  if ($panic) {
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $StateFile -ErrorAction SilentlyContinue
    Fail "the guest kernel panicked twice while booting:`n" +
         "          $panic`n`n" +
         "          Twice is not the coin flip the emulated timer usually is. Try:`n" +
         "            Guest > Reset the guest disk    (in CANable Bench)`n" +
         "            vm\start-vm.ps1 -Reset          throw the guest disk away`n" +
         "            vm\start-vm.ps1 -Smp 2          fewer vCPUs to emulate`n" +
         "          Full console: $ConsoleLog"
  }

  Warn "the guest has not answered on 127.0.0.1:$BenchdPort after $WaitSeconds s."
  Warn "QEMU is still running (pid $($proc.Id)); it may just be slow. The last of"
  Warn "the guest console is usually the fastest way to tell:"
  Say  "  Get-Content '$ConsoleLog' -Tail 30"
  exit 1
}
