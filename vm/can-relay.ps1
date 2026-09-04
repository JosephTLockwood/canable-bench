<#
.SYNOPSIS
  Carries the CANable's bytes between its Windows COM port and the bench VM.

.DESCRIPTION
  The adapter never leaves Windows. It stays a COM port on the in-box usbser
  driver - no driver to install, no device to hand over, no administrator - and
  this script copies bytes between that port and a TCP socket QEMU is serving,
  which the guest sees as a virtio console at /dev/hvc0. slcand inside the guest
  does not care what kind of character device it is handed, so the whole of
  SocketCAN works over it unchanged.

  It uses System.IO.Ports.SerialPort, which is part of the .NET Framework that
  ships with Windows. Nothing has to be installed for this to run.

  WHY NOT JUST POINT QEMU AT THE COM PORT

  Because it does not work. QEMU's `-chardev serial,path=COMx` blocks QEMU's main
  loop on Windows: the guest never boots and the process has to be killed.
  Reproduced with QEMU 11.1 and a CDC-ACM CANable, and again live by adding the
  chardev through the monitor of an already-running VM. The socket is the way
  round it, and this script is the price of the detour.

  WHAT HAPPENS IF THIS DIES

  The bus goes quiet, and quiet is the safe direction. CTRE actuators switch
  their output off when the enable frame stops arriving - within about 100 ms -
  so a relay that crashes, a CANable that is unplugged, or a closed terminal all
  stop a motor without anything having to notice and react. That is a property of
  the devices, not of this script, which is exactly why it can be relied on.

.EXAMPLE
  vm\can-relay.ps1
  vm\can-relay.ps1 -Com COM5 -Port 9900
#>
[CmdletBinding()]
param(
  # 'auto' finds the CANable by its USB VID:PID. Name a port to override.
  [string]$Com = 'auto',
  # The socket QEMU is serving for the guest's CAN console. Must match
  # start-vm.ps1's -CanPort.
  [int]$Port = 9900,
  # How long to keep trying to reach that socket. The VM may still be booting,
  # or may not have been started yet.
  [int]$ConnectSeconds = 120,
  # How often to print the byte counters. 0 turns them off.
  [int]$ReportSeconds = 15,
  # Reconnect to the socket when the far end drops, instead of exiting. Off by
  # default: a VM that closed this console is a VM that is going away, and a relay
  # that silently attached itself to the NEXT one would be a bus wired to
  # something nobody meant. The launcher owns this process's lifetime.
  [switch]$Reconnect
)
$ErrorActionPreference = 'Stop'

function Say  ($m) { Write-Host "   $m" }
function Ok   ($m) { Write-Host "   [ok]   $m" -ForegroundColor Green }
function Warn ($m) { Write-Host "   [warn] $m" -ForegroundColor Yellow }
function Fail ($m) { Write-Host "   [FAIL] $m" -ForegroundColor Red; exit 1 }

# --------------------------------------------------------------- find it ----

function Find-CanablePort {
  <#
    The team's CANable is USB 16d0:117e, an slcan-firmware adapter that Windows
    presents through the in-box usbser driver as a COM port.

    Only slcan firmware can work here. A candleLight/gs_usb adapter is a raw USB
    device with no serial interface at all, so there is nothing for this script to
    open and reaching it would need USB passthrough - which needs a driver, which
    needs an administrator, which is the whole thing this edition exists to avoid.

    Win32_PnPEntity is readable by a standard user; nothing here needs elevation.
  #>
  $found = @()
  try {
    $devices = Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction Stop |
      Where-Object { $_.PNPDeviceID -like 'USB\VID_16D0&PID_117E*' -and $_.Name -match '\(COM(\d+)\)' }
    foreach ($d in $devices) {
      if ($d.Name -match '\((COM\d+)\)') { $found += $Matches[1] }
    }
  } catch {
    Warn "could not query USB devices ($($_.Exception.Message)); falling back to any COM port"
  }
  return $found
}

if ($Com -eq 'auto') {
  $candidates = @(Find-CanablePort)
  if ($candidates.Count -eq 1) {
    $Com = $candidates[0]
    Ok "found the CANable on $Com (USB 16d0:117e)"
  } elseif ($candidates.Count -gt 1) {
    # Two adapters is two buses, and this relay carries one. Guessing would
    # attach the bench to whichever Windows happened to enumerate first.
    Fail ("more than one CANable is plugged in: " + ($candidates -join ', ') + "`n" +
          "          One relay carries one bus. Unplug the one you do not want, or`n" +
          "          name the port:  vm\can-relay.ps1 -Com " + $candidates[0])
  } else {
    $all = @([System.IO.Ports.SerialPort]::GetPortNames())
    $seen = if ($all.Count) { $all -join ', ' } else { '(none)' }
    # Checked first on a developer machine, because the symptom is identical to
    # "unplugged" and the cause is not obvious: if anything on this machine has
    # ever handed the adapter to WSL with usbipd, Windows has no COM port for it
    # at all until it is handed back. The bench itself never does this - it is a
    # leftover from the WSL backend this edition replaced, or from someone using
    # the adapter under Linux for something else. A school PC has no usbipd and
    # cannot reach this branch.
    $lent = ''
    if (Get-Command usbipd -ErrorAction SilentlyContinue) {
      $eapWas = $ErrorActionPreference
      $ErrorActionPreference = 'Continue'
      try { $usb = usbipd list 2>&1 } finally { $ErrorActionPreference = $eapWas }
      foreach ($line in @($usb)) {
        if ("$line" -match '^\s*(\S+)\s+16d0:117e\s+.*Attached') {
          $lent = $Matches[1]
        }
      }
    }
    if ($lent) {
      Fail ("the CANable is attached to WSL, so Windows cannot see it.`n" +
            "          Something claimed it with usbipd, and the bench needs it back as a`n" +
            "          COM port. Hand it over:`n`n" +
            "            usbipd detach --busid $lent`n`n" +
            "          Then run the bench again. (No administrator needed for a detach.)")
    }
    Fail ("no CANable found.`n" +
          "          Looking for USB 16d0:117e, an slcan-firmware adapter, which Windows`n" +
          "          shows as a COM port. Serial ports present: $seen`n`n" +
          "          If it is plugged in and not listed, it is probably a candleLight`n" +
          "          (gs_usb) adapter. Those cannot work without a driver and an`n" +
          "          administrator, which is what this edition exists to avoid.")
  }
}

# ---------------------------------------------------------------- the pump --

function Start-Relay ([string]$comPort, [int]$tcpPort) {
  $sp = $null; $tcp = $null
  try {
    # 115200 is nominal and ignored: the CANable is a CDC-ACM device, so the line
    # settings describe a UART that does not exist. The CAN bitrate is set by
    # slcand inside the guest with the -s code, over this same stream.
    $sp = New-Object System.IO.Ports.SerialPort $comPort, 115200, 'None', 8, 'One'
    $sp.ReadTimeout = -1
    $sp.WriteTimeout = 2000
    # DTR asserted: some CANable firmwares hold their output until the host looks
    # like it is really there.
    $sp.DtrEnable = $true
    $sp.ReadBufferSize = 65536
    $sp.WriteBufferSize = 65536
    try {
      $sp.Open()
    } catch {
      Fail ("cannot open ${comPort}: $($_.Exception.Message)`n" +
            "          Something else has the port - Tuner X, a serial terminal, or an`n" +
            "          earlier relay that did not exit. Close it and try again.")
    }
    Ok "$comPort open"

    # QEMU is the server here and this connects in. The VM may still be booting,
    # so this waits rather than failing on the first refused connection.
    #
    # ONE RELAY PER VM, FOR THE WHOLE LIFE OF THE VM. QEMU's socket chardev keeps
    # exactly one connection and never releases a dead one, so a relay that is
    # killed and replaced leaves QEMU's end in CloseWait, refusing the
    # replacement, with the CAN path silently dead until the VM itself restarts.
    # lib\Benchd.ps1 therefore adopts a running relay instead of starting a
    # second, and stops one only when the VM stops. See the chardev note in
    # start-vm.ps1 for why the roles are not simply swapped.
    $tcp = New-Object System.Net.Sockets.TcpClient
    $tcp.NoDelay = $true
    $deadline = (Get-Date).AddSeconds($ConnectSeconds)
    $connected = $false
    while ((Get-Date) -lt $deadline) {
      try { $tcp.Connect('127.0.0.1', $tcpPort); $connected = $true; break }
      catch {
        Start-Sleep -Milliseconds 500
        $tcp.Dispose()
        $tcp = New-Object System.Net.Sockets.TcpClient
        $tcp.NoDelay = $true
      }
    }
    if (-not $connected) {
      Fail ("nothing is listening on 127.0.0.1:$tcpPort after $ConnectSeconds s.`n" +
            "          That socket is QEMU's, so the VM is not running or was started`n" +
            "          with a different -CanPort. Start it:  vm\start-vm.ps1")
    }
    Ok "connected to the VM's CAN console on 127.0.0.1:$tcpPort"
    Write-Host ""
    Say "relaying $comPort <-> 127.0.0.1:$tcpPort. Ctrl-C stops it, and the bus"
    Say "goes quiet within about 100 ms of that - which disarms every CTRE device."
    Write-Host ""

    $net = $tcp.GetStream()
    $ser = $sp.BaseStream

    # Two half-duplex pumps, each with one read outstanding, waited on together.
    # Deliberately not Stream.CopyToAsync (which the prototype used): that gives
    # no way to count bytes or notice a stall, and on a bench the first question
    # anybody asks is "is anything coming back from the adapter at all?"
    $toGuest = New-Object byte[] 4096
    $toAdapter = New-Object byte[] 4096
    $rxTask = $ser.ReadAsync($toGuest, 0, $toGuest.Length)
    $txTask = $net.ReadAsync($toAdapter, 0, $toAdapter.Length)
    $rxBytes = 0L; $txBytes = 0L
    $lastReport = Get-Date
    $lastRx = 0L
    $reason = 'stopped'

    while ($true) {
      $tasks = [System.Threading.Tasks.Task[]]@($rxTask, $txTask)
      $which = [System.Threading.Tasks.Task]::WaitAny($tasks, 500)

      if ($which -eq 0) {
        $n = $rxTask.Result
        if ($n -le 0) { $reason = "the CANable closed the port"; break }
        $net.Write($toGuest, 0, $n)
        $net.Flush()
        $rxBytes += $n
        $rxTask = $ser.ReadAsync($toGuest, 0, $toGuest.Length)
      } elseif ($which -eq 1) {
        $n = $txTask.Result
        if ($n -le 0) { $reason = "the VM closed the CAN console"; break }
        $ser.Write($toAdapter, 0, $n)
        $ser.Flush()
        $txBytes += $n
        $txTask = $net.ReadAsync($toAdapter, 0, $toAdapter.Length)
      }
      # -1 is the 500 ms timeout: nothing moved, which is normal on a bus with
      # nothing on it and before slcand has opened the link.

      if ($ReportSeconds -gt 0 -and ((Get-Date) - $lastReport).TotalSeconds -ge $ReportSeconds) {
        $rate = [math]::Round(($rxBytes - $lastRx) / $ReportSeconds)
        Say ("relay  adapter->guest {0:N0} B ({1:N0} B/s)   guest->adapter {2:N0} B" -f $rxBytes, $rate, $txBytes)
        $lastReport = Get-Date
        $lastRx = $rxBytes
      }
    }
    Warn $reason
    Say ("carried {0:N0} bytes from the adapter and {1:N0} to it" -f $rxBytes, $txBytes)
    return $reason
  } catch [System.Management.Automation.PipelineStoppedException] {
    # Ctrl-C. Not an error: it is how a session is meant to end.
    Say "stopped"
    return 'interrupted'
  } catch {
    # An unwrapped AggregateException from a faulted read is the usual shape of
    # "the CANable was unplugged", and its own message says nothing useful.
    $inner = $_.Exception
    while ($inner.InnerException) { $inner = $inner.InnerException }
    Warn "relay stopped: $($inner.Message)"
    return 'faulted'
  } finally {
    if ($tcp) { try { $tcp.Close() } catch { } }
    if ($sp -and $sp.IsOpen) { try { $sp.Close() } catch { } }
  }
}

do {
  $why = Start-Relay $Com $Port
  if ($Reconnect -and $why -ne 'interrupted') {
    Warn "-Reconnect: trying again in 3 s"
    Start-Sleep -Seconds 3
  }
} while ($Reconnect -and $why -ne 'interrupted')
