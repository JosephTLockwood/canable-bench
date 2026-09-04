# Bridges the CANable's COM port to the QEMU virtconsole socket, both directions.
# QEMU side: -chardev socket,id=can,host=127.0.0.1,port=9900,server=on,wait=off
#            -device virtio-serial-pci -device virtconsole,chardev=can   (guest: /dev/hvc0)
param([string]$Com = 'COM5', [int]$Port = 9900)
$ErrorActionPreference = 'Stop'
$sp = New-Object System.IO.Ports.SerialPort $Com, 115200, 'None', 8, 'One'
$sp.ReadTimeout = -1; $sp.WriteTimeout = 2000; $sp.DtrEnable = $true; $sp.ReadBufferSize = 65536; $sp.WriteBufferSize = 65536
$sp.Open()
$tcp = New-Object System.Net.Sockets.TcpClient
$tcp.NoDelay = $true
$tcp.Connect('127.0.0.1', $Port)
$net = $tcp.GetStream()
$ser = $sp.BaseStream
Write-Host "relay: $Com <-> 127.0.0.1:$Port up at $(Get-Date -Format HH:mm:ss)"
$a = $ser.CopyToAsync($net, 4096)   # CAN adapter -> guest
$b = $net.CopyToAsync($ser, 4096)   # guest -> CAN adapter
[System.Threading.Tasks.Task]::WaitAny(@($a, $b)) | Out-Null
Write-Host "relay: a side closed (serial->net faulted: $($a.IsFaulted), net->serial faulted: $($b.IsFaulted))"
if ($a.IsFaulted) { Write-Host $a.Exception.InnerException.Message }
if ($b.IsFaulted) { Write-Host $b.Exception.InnerException.Message }
try { $tcp.Close() } catch {}
try { $sp.Close() } catch {}
