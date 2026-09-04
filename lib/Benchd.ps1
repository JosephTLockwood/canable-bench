# Talking to the bench, which lives inside a QEMU guest and answers on one port.
#
# WHY THIS FILE EXISTS
#
# The bench used to run in WSL, and the launcher reached it the obvious way:
# `wsl.exe -d Ubuntu-24.04 -- bash -c "..."`. That is a door with a shell behind
# it, and every step of a session went through it - copying files, bringing the
# bus up, staging natives, launching the robot, reading a log back.
#
# There is no such door now. The guest has a NAT'd network with six forwarded
# ports and nothing else: no shared filesystem, no shell to reach into, and on
# the machines this edition exists for, no administrator to install one. So every
# step is an HTTP request to guest/benchd.py, and this file is the client for it.
#
# There was briefly a version of this with two implementations of everything -
# one running a shell in WSL, one speaking HTTP - behind nine backend-agnostic
# verbs. That abstraction is gone with the backend it existed for, and what is
# left is smaller and says what it means: these are not "verbs", they are the
# requests benchd answers.
#
# WHAT IS DELIBERATELY NOT HERE
#
# Anything shaped like Invoke-BenchShell. benchd exposes fixed endpoints on
# purpose: giving the guest a remote shell would be a much larger attack surface
# and a licence to stop thinking about what each step actually needs.

# NOT $script:Bench, and the name matters. This file is DOT-SOURCED, so its
# script scope IS the launcher's script scope - and run-bench.ps1 keeps the
# bench's install directory in $Bench. Sharing the name meant the dot-source
# itself silently overwrote that path with $null, and the first thing to touch
# it afterwards failed with "Cannot bind argument to parameter 'Path' because
# it is an empty string" - a message about Join-Path, forty lines from the
# assignment that caused it. Anything this file puts in its own scope has to be
# prefixed, which is what BenchProjectFiles and BenchProjectDirs already do.
$script:Benchd = $null

# ---------------------------------------------------------------- plumbing ---

function Invoke-BenchHttp {
  <#
    One request to benchd, with the one retry a keep-alive connection makes
    necessary.

    .NET reuses idle connections from its own pool, and when the far end has
    closed one in the meantime the next request fails before a single byte is
    sent - "A connection that was expected to be kept alive was closed by the
    server". Nothing reached the guest, so retrying is safe rather than merely
    convenient, and without it a session dies at a random step with a message
    about the transport instead of about anything real.

    An HTTP status is never retried: benchd says 400 or 409 on purpose, and the
    caller wants to see it.
  #>
  param(
    [string]$Path,
    [string]$Method = 'Get',
    [string]$InFile = '',
    [int]$TimeoutSec = 120
  )
  $uri = "http://127.0.0.1:$($script:Benchd.Port)$Path"
  for ($try = 1; $try -le 3; $try++) {
    try {
      if ($InFile) {
        return Invoke-WebRequest -Uri $uri -Method $Method -InFile $InFile `
                 -ContentType 'application/octet-stream' -UseBasicParsing -TimeoutSec $TimeoutSec
      }
      return Invoke-WebRequest -Uri $uri -Method $Method -UseBasicParsing -TimeoutSec $TimeoutSec
    } catch [System.Net.WebException] {
      $ex = $_.Exception
      if ($ex.Response) {
        $code = [int]$ex.Response.StatusCode
        $body = ''
        try {
          $reader = New-Object System.IO.StreamReader($ex.Response.GetResponseStream())
          $body = $reader.ReadToEnd().Trim()
          $reader.Close()
        } catch { }
        throw "the bench refused $Method $Path (HTTP $code): $body"
      }
      $reusable = ($ex.Status -eq [System.Net.WebExceptionStatus]::KeepAliveFailure -or
                   $ex.Status -eq [System.Net.WebExceptionStatus]::ConnectionClosed)
      if (-not $reusable -or $try -eq 3) {
        throw "cannot reach the bench on 127.0.0.1:$($script:Benchd.Port)$Path - $($ex.Message)"
      }
      Start-Sleep -Milliseconds 250
    }
  }
}

function Get-BenchStatus {
  return (Invoke-BenchHttp -Path '/status' -TimeoutSec 30).Content | ConvertFrom-Json
}

function Write-BenchStream {
  <#
    Stream a running session's output to this console, and return how it ended.

    The log is fetched by byte offset rather than held open as a streaming
    response, and that is deliberate: a long-lived HTTP response through a slirp
    port forward is one more thing that can half-die, and a half-dead stream looks
    exactly like a silent robot. A poll cannot half-die - it either returns bytes
    or it does not.
  #>
  param([int]$PollMs = 400, [int]$MaxSeconds = 0)
  $from = 0
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($true) {
    $r = Invoke-BenchHttp -Path "/log?from=$from" -TimeoutSec 60
    $from = [int]$r.Headers['X-Bench-Next']
    if ($r.Content.Length -gt 0) { Write-Host -NoNewline $r.Content }
    if ($r.Headers['X-Bench-Running'] -ne '1') {
      # Drain before returning. Each response carries at most 256 kB, so a session
      # that printed more than that since the last poll - a Gradle extraction, a
      # robot that logged hard on its way out - would have its last words dropped.
      # The smoke test's end stamp is the very last line in the log, so "some of
      # the tail is missing" and "the robot never finished" would look identical.
      while ($true) {
        $more = Invoke-BenchHttp -Path "/log?from=$from" -TimeoutSec 60
        if ($more.Content.Length -eq 0) { break }
        Write-Host -NoNewline $more.Content
        $from = [int]$more.Headers['X-Bench-Next']
      }
      $code = $r.Headers['X-Bench-Exit']
      return [pscustomobject]@{ Exit = $(if ($code) { [int]$code } else { 0 }); TimedOut = $false }
    }
    if ($MaxSeconds -gt 0 -and $sw.Elapsed.TotalSeconds -gt $MaxSeconds) {
      return [pscustomobject]@{ Exit = -1; TimedOut = $true }
    }
    Start-Sleep -Milliseconds $PollMs
  }
}

function Get-BenchLogText {
  <# The whole of the last session's output, as one string, for the caller to read. #>
  return (Invoke-BenchHttp -Path '/log?from=0' -TimeoutSec 60).Content
}

# ----------------------------------------------------------- bringing it up ---

function Get-BenchRelayProcess {
  <#
    A running can-relay.ps1, if there is one.

    Found by command line rather than tracked, because it deliberately outlives
    the session that started it - see Initialize-Bench.
  #>
  param([int]$CanPort)
  foreach ($p in @(Get-Process powershell -ErrorAction SilentlyContinue)) {
    if ($p.Id -eq $PID) { continue }
    $cl = ''
    try { $cl = (Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -ErrorAction Stop).CommandLine } catch { }
    if ($cl -match 'can-relay\.ps1' -and $cl -match "-Port\s+$CanPort\b") { return $p }
  }
  return $null
}

function Test-BenchCanPathStuck {
  <#
    Has QEMU's CAN console been left holding a dead relay's connection?

    That is the one state this design cannot recover from in place: QEMU's socket
    chardev keeps exactly one connection and never releases a dead one, so the
    socket accepts nobody new, the guest's slcand reads silence, and every layer
    above reports a bus with nothing on it. Naming it is the difference between
    "restart the VM" and an afternoon spent checking 12 V and termination on
    hardware that was never at fault.

    A CloseWait on the CAN port with no relay process running is the signature.
  #>
  param([int]$CanPort)
  try {
    $conns = @(Get-NetTCPConnection -LocalPort $CanPort -ErrorAction Stop)
  } catch {
    # Not on every Windows this might meet, and a check that cannot run must not
    # fail a session. The consequence is only a less specific message later.
    return $false
  }
  if (@($conns | Where-Object { $_.State -eq 'CloseWait' }).Count -eq 0) { return $false }
  return ($null -eq (Get-BenchRelayProcess -CanPort $CanPort))
}

function Initialize-Bench {
  <#
    Start the guest and the CAN relay, and check the guest speaks a protocol this
    launcher knows.

    Both outlive the session, on purpose and for different reasons:

      the guest, because booting it costs about a minute under emulation and it
      holds the extracted natives, the staged library set and a warm page cache -
      so two runs in a lesson should cost one boot;

      the relay, because QEMU's socket chardev keeps exactly one connection and
      never releases a dead one. A relay stopped at the end of a session and
      started again next time would find QEMU's end in CloseWait, never be
      accepted, and leave the CAN path silently dead until the VM itself was
      restarted. That was measured, and it presented as "bus is SILENT" with
      healthy hardware.

    So `vm\start-vm.ps1 -Stop` is the only thing that ends either, and it ends
    both together in the right order.
  #>
  param(
    [string]$BenchDir,
    [int]$Port = 5808,
    [int]$WebDSPort = 5809,
    [int]$CanPort = 9900,
    [string]$Accel = 'auto',
    [switch]$NoRelay
  )
  $vmDir = Join-Path $BenchDir 'vm'
  $starter = Join-Path $vmDir 'start-vm.ps1'
  if (-not (Test-Path -LiteralPath $starter)) {
    throw "no vm\start-vm.ps1 at $vmDir - this bench is missing its guest launcher."
  }
  $script:Benchd = [pscustomobject]@{
    Dir       = $vmDir
    Port      = $Port
    WebDSPort = $WebDSPort
    CanPort   = $CanPort
  }

  # Starting is idempotent: an already-running guest is reused, which is the whole
  # reason it is left up between sessions.
  & $starter -BenchdPort $Port -WebDSPort $WebDSPort -CanPort $CanPort -Accel $Accel
  if ($LASTEXITCODE -ne 0) { throw "the guest did not come up - see above" }

  $health = (Invoke-BenchHttp -Path '/health' -TimeoutSec 20).Content.Trim()
  if ($health -notmatch '^benchd (\d+) ok$') {
    throw "the guest answered '$health', which is not something this launcher knows.`n" +
          "          The image is probably older or newer than this checkout."
  }
  $protocol = [int]$Matches[1]
  if ($protocol -ne 1) {
    throw "the guest speaks benchd protocol $protocol and this launcher speaks 1.`n" +
          "          Rebuild the image so the two match:  sudo vm/build-image.sh"
  }

  if ($NoRelay) { return }

  # The CANable never leaves Windows. This is what carries its bytes into the
  # guest, and without it the guest has a CAN console with nothing on the other
  # end - bench-up.sh would open it, slcand would attach, and no frame would ever
  # arrive.
  $existing = Get-BenchRelayProcess -CanPort $CanPort
  if ($existing) {
    Write-Host "   [ok]   CAN relay already running (pid $($existing.Id)) - reusing it" -ForegroundColor Green
    return
  }
  if (Test-BenchCanPathStuck -CanPort $CanPort) {
    throw "the guest's CAN console is holding a dead relay's connection.`n" +
          "          QEMU keeps one connection on that socket and will not accept a new`n" +
          "          relay, so the bus would come up and stay silent however good the`n" +
          "          wiring is. Nothing can repair it from out here.`n`n" +
          "          Restart the guest - about a minute, and it loses nothing:`n" +
          "            Guest > Shut down the guest   (in CANable Bench)`n" +
          "            vm\start-vm.ps1 -Stop         (from a terminal)`n" +
          "          then run the bench again."
  }
  # Hidden, with its output in a file. It used to run in a minimised console
  # window, which was the one terminal a student could still see - and could
  # close, which would have taken the CAN path down with it (and, because QEMU
  # never releases a dead relay's connection, kept it down until the guest was
  # restarted). There is nothing to read in that window during normal use; what
  # it prints is byte counters, and vm\relay.log has them.
  $relayScript = Join-Path $vmDir 'can-relay.ps1'
  $relayLog = Join-Path $vmDir 'relay.log'
  $relayErr = Join-Path $vmDir 'relay-stderr.log'
  $relayArgs = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $relayScript + '" -Port ' + $CanPort
  try {
    $relay = Start-Process -FilePath 'powershell.exe' -ArgumentList $relayArgs `
               -PassThru -WindowStyle Hidden `
               -RedirectStandardOutput $relayLog -RedirectStandardError $relayErr
  } catch {
    throw "could not start the CAN relay: $($_.Exception.Message)"
  }
  # A moment to fail loudly, rather than discovering an empty bus later. The
  # relay's own message - no CANable found, the port is busy - is in its log,
  # so read that back rather than sending anyone to run it by hand.
  Start-Sleep -Seconds 2
  if ($relay.HasExited) {
    $why = ''
    try { $why = ((Get-Content -LiteralPath $relayLog -Raw -ErrorAction Stop) -split "`n" |
                  Where-Object { $_ -match '\S' } | Select-Object -Last 6) -join "`n          " } catch { }
    if (-not $why) { $why = "nothing in $relayLog" }
    throw "the CAN relay stopped immediately:`n          $why"
  }
  Write-Host "   [ok]   CAN relay started (pid $($relay.Id)); its log is $relayLog" -ForegroundColor Green
}

# --------------------------------------------------------------- the project ---

# Exactly the files stage.sh reads, plus gradlew, plus the deploy directory.
#
# stage.sh FINGERPRINTS the first five and re-extracts the Linux natives when any
# byte of them changes, so this list is not "some useful files" - it is the input
# to a cache key, and a file missing here would make the fingerprint describe
# something other than the project.
#
# src/main/deploy is here for a different reason: the robot runs with its working
# directory set to the pushed tree, so Filesystem.getDeployDirectory() resolves as
# it does in a desktop simulation. There is no host mount in the guest, so those
# files have to travel or a project that reads one would find nothing.
$script:BenchProjectFiles = @('build.gradle', 'settings.gradle', 'gradle.properties', 'gradlew')
$script:BenchProjectDirs = @('vendordeps', 'gradle', '.wpilib', 'src\main\deploy')

function Push-BenchProject {
  <#
    The declaring files, and not the jar.

    Split from the jar on purpose, because they are needed at different moments.
    These have to be over there BEFORE the bus comes up, since the CTRE native
    refresh reads the Phoenix version out of vendordeps/ - while the jar does not
    exist yet at that point, because the Windows build has not run.
  #>
  param([string]$Project)
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  # Cleared first, and this matters as much as the push. stage.sh mirrors
  # vendordeps/ with `rsync --delete` so a vendordep the student removed stops
  # steering the build - and the same has to be true one level up, or a file
  # deleted from the project would live on in the guest and keep resolving natives
  # for a library the code no longer uses.
  Invoke-BenchHttp -Path '/clean-project' -Method Post -TimeoutSec 60 | Out-Null

  $count = 0
  $bytes = 0
  foreach ($name in $script:BenchProjectFiles) {
    $path = Join-Path $Project $name
    if (-not (Test-Path -LiteralPath $path)) { continue }
    Invoke-BenchHttp -Path "/file?p=$name" -Method Post -InFile $path -TimeoutSec 120 | Out-Null
    $count++; $bytes += (Get-Item -LiteralPath $path).Length
  }
  foreach ($dir in $script:BenchProjectDirs) {
    $full = Join-Path $Project $dir
    if (-not (Test-Path -LiteralPath $full)) { continue }
    foreach ($item in Get-ChildItem -LiteralPath $full -Recurse -File -ErrorAction SilentlyContinue) {
      $rel = $item.FullName.Substring($Project.Length).TrimStart('\').Replace('\', '/')
      Invoke-BenchHttp -Path "/file?p=$rel" -Method Post -InFile $item.FullName -TimeoutSec 120 | Out-Null
      $count++; $bytes += $item.Length
    }
  }
  return [pscustomobject]@{
    Files   = $count
    Bytes   = $bytes
    Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
  }
}

function Push-BenchJar {
  param([string]$Jar)
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  Invoke-BenchHttp -Path '/jar' -Method Post -InFile $Jar -TimeoutSec 900 | Out-Null
  return [pscustomobject]@{
    Bytes   = (Get-Item -LiteralPath $Jar).Length
    Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
  }
}

# ------------------------------------------------------------- the phases -----

function Invoke-BenchPhase {
  <#
    One phase of a session - 'up' or 'stage' - streamed to this console and waited
    out. Each does exactly its own work; benchd refuses a launch if the phase
    before it has not happened.

    runid goes on every call, even the ones that do not touch the bus. It costs
    nothing and it means no phase can leave a bus report stamped with an id the
    launcher will not recognise - which is exactly what happened when each phase
    generated one of its own, and it failed a healthy bench with "the bus report
    was written by a different run".
  #>
  param(
    [ValidateSet('up', 'stage')] [string]$Phase,
    [string]$Bus,
    [string]$RunId,
    [switch]$ForceNatives
  )
  $force = if ($ForceNatives) { '1' } else { '0' }
  Invoke-BenchHttp -Path "/run?mode=$Phase&bus=$Bus&runid=$RunId&force=$force" `
    -Method Post -TimeoutSec 60 | Out-Null
  return ((Write-BenchStream).Exit -eq 0)
}

function Get-BenchBusReport {
  <#
    What bench-up.sh saw answering on the wire, as @{frames;bus;run;devices}.

    Empty when there is no report, and the caller must treat that as "we did not
    check" rather than as "nothing answered" - the two look identical on screen
    and only one of them is a reason to look at the wiring.
  #>
  $report = @{}
  $status = Get-BenchStatus
  if ($status.busReport) {
    foreach ($p in $status.busReport.PSObject.Properties) { $report[$p.Name] = "$($p.Value)".Trim() }
  }
  return $report
}

function Invoke-BenchLaunch {
  <#
    Run the robot, or the Tuner X server, and block until it stops.

    The JVM is behind a socket, so Ctrl-C here reaches only the poll loop - which
    is why the caller's `finally` has to ask benchd to end the session. benchd
    signals the whole process group, exactly as a Ctrl-C in a terminal would have.
    Under both of them sits the 100 ms Phoenix enable lease, which needs no
    software of ours to run at all.
  #>
  param(
    [ValidateSet('webds', 'tuner')] [string]$Mode,
    [string]$Bus,
    [string]$RunId,
    [int]$WebDSPort = 5809,
    [int]$ArmMinutes = 30
  )
  $query = "/run?mode=$Mode&bus=$Bus&port=$WebDSPort&arm=$ArmMinutes&runid=$RunId"
  Invoke-BenchHttp -Path $query -Method Post -TimeoutSec 60 | Out-Null
  return (Write-BenchStream).Exit
}

function Invoke-BenchSmoke {
  <#
    The rig check: no driver station of any kind, so nothing can enable the robot
    and nothing can move, bounded in time.

    run-robot.sh leaves two lines in the log - "robot launch at <uptime>" and
    "robot ended at <uptime>" - and the caller subtracts them to answer "did the
    robot stay up?". /proc/uptime and never `date`: a duration must be measured on
    a monotonic clock, and inside a VM CLOCK_REALTIME is a thing the host is
    resyncing underneath the measurement.

    Returns $false when the run never started. That is a different thing from a
    failed run and must never be reported as one - the log still holds the LAST
    session's numbers.
  #>
  param([string]$Bus, [string]$RunId, [int]$RunSeconds, [int]$Backstop)
  Invoke-BenchHttp -Path "/run?mode=smoke&bus=$Bus&seconds=$RunSeconds&runid=$RunId" `
    -Method Post -TimeoutSec 60 | Out-Null
  # MaxSeconds is the backstop: it bounds a staging step that wedges, and is not
  # the liveness window - that is applied around java alone, inside the guest.
  $result = Write-BenchStream -MaxSeconds $Backstop
  if ($result.TimedOut) {
    Stop-BenchSession
    return $false
  }
  return $true
}

function Stop-BenchSession {
  <# End whatever is running, without touching the guest or the relay. #>
  if (-not $script:Benchd) { return }
  try { Invoke-BenchHttp -Path '/stop' -Method Post -TimeoutSec 30 | Out-Null } catch { }
}
