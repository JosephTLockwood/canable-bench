# The two ways this bench reaches Linux, behind one set of verbs.
#
# WHY THIS FILE EXISTS
#
# run-bench.ps1 used to talk to Linux exactly one way: `wsl.exe -d Ubuntu-24.04 --
# bash -c "..."`. That is a door with a shell behind it, and every step of a
# session went through it - copying files, bringing the bus up, staging natives,
# launching the robot, reading a log back.
#
# The school-computer edition has no such door. The bench runs inside a QEMU guest
# on a machine with no WSL, no Hyper-V and no administrator, and the only thing
# that gets out of that guest is a TCP port. So the operations have to be named
# instead of the transport: "bring the bus up" rather than "run this bash".
#
# Naming them is the whole of what this file does. Each verb below has two
# implementations - one that runs a shell in WSL, one that speaks HTTP to benchd
# inside the VM - and run-bench.ps1 calls the verb without knowing which. The
# sequence a session goes through, and the order of the things it says on screen,
# is then identical on both, which is what makes a problem on one reproducible on
# the other.
#
# THE VERBS
#
#   Initialize-Bench      choose and start a backend, or fail with advice
#   Sync-BenchHarness     put this repo's Linux half where the bench will run it
#   Push-BenchProject     make the project and its jar reachable from the bench
#   Invoke-BenchBringUp   bring the CAN interface up and report on the wire
#   Get-BenchBusReport    what bench-up.sh saw answering, as a hashtable
#   Invoke-BenchStage     refresh the Linux natives and install the jar
#   Invoke-BenchLaunch    run the robot, the tuner server, or the smoke test
#   Get-BenchLogText      the session log, as one string, for the caller to read
#   Stop-BenchSession     end whatever is running, without stopping the backend
#
# WHAT IS DELIBERATELY NOT A VERB
#
# There is no Invoke-BenchShell. A generic "run this bash line" would have exactly
# one implementation - the WSL one - and the VM backend would have to grow a
# remote shell to satisfy it, which is both a much larger attack surface and a
# licence to stop thinking about what each step actually needs. Every verb here is
# something benchd already knows how to do.

$script:BenchBackend = ''
$script:BenchDistro = ''
$script:BenchRoot = ''
$script:BenchVm = $null

function Get-BenchBackendName { return $script:BenchBackend }

# ---------------------------------------------------------------- plumbing ---

function ConvertTo-BenchWslPath([string]$winPath) {
  <#
    C:\Users\x\y -> /mnt/c/Users/x/y. Only meaningful on the WSL backend; the VM
    has no view of the Windows filesystem at all, which is the point.
  #>
  $p = $winPath -replace '\\', '/'
  if ($p -match '^([A-Za-z]):(.*)$') {
    return '/mnt/' + $Matches[1].ToLower() + $Matches[2]
  }
  return $p
}

function Invoke-BenchHttp {
  <#
    One HTTP call to benchd, with the one retry that a keep-alive connection
    makes necessary.

    .NET reuses idle connections from its own pool, and when the far end has
    closed one in the meantime the next request fails before a single byte is
    sent - "A connection that was expected to be kept alive was closed by the
    server". Nothing reached the guest, so retrying is safe rather than merely
    convenient, and without it a session dies at a random step with a message
    about the transport instead of about anything real.
  #>
  param(
    [string]$Path,
    [string]$Method = 'Get',
    [string]$InFile = '',
    [int]$TimeoutSec = 120,
    [switch]$AllowFailure
  )
  $uri = "http://127.0.0.1:$($script:BenchVm.BenchdPort)$Path"
  for ($try = 1; $try -le 3; $try++) {
    try {
      if ($InFile) {
        return Invoke-WebRequest -Uri $uri -Method $Method -InFile $InFile `
                 -ContentType 'application/octet-stream' -UseBasicParsing -TimeoutSec $TimeoutSec
      }
      return Invoke-WebRequest -Uri $uri -Method $Method -UseBasicParsing -TimeoutSec $TimeoutSec
    } catch [System.Net.WebException] {
      $ex = $_.Exception
      # An HTTP status IS an answer - benchd says 400 or 409 on purpose and the
      # caller wants to see it - so it is never retried.
      if ($ex.Response) {
        if ($AllowFailure) { return $ex.Response }
        $code = [int]$ex.Response.StatusCode
        $body = ''
        try {
          $reader = New-Object System.IO.StreamReader($ex.Response.GetResponseStream())
          $body = $reader.ReadToEnd().Trim()
          $reader.Close()
        } catch { }
        throw "the bench VM refused $Method $Path (HTTP $code): $body"
      }
      $reusable = ($ex.Status -eq [System.Net.WebExceptionStatus]::KeepAliveFailure -or
                   $ex.Status -eq [System.Net.WebExceptionStatus]::ConnectionClosed)
      if (-not $reusable -or $try -eq 3) {
        throw "cannot reach the bench VM on 127.0.0.1:$($script:BenchVm.BenchdPort)$Path - $($ex.Message)"
      }
      Start-Sleep -Milliseconds 250
    }
  }
}

function Get-BenchVmStatus {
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
  param([int]$PollMs = 400, [scriptblock]$OnLine = $null, [int]$MaxSeconds = 0)
  $from = 0
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $tail = ''
  while ($true) {
    $r = Invoke-BenchHttp -Path "/log?from=$from" -TimeoutSec 60
    $from = [int]$r.Headers['X-Bench-Next']
    if ($r.Content.Length -gt 0) {
      # Write the raw bytes through rather than line by line, so the guest's own
      # formatting - which is the formatting the WSL backend prints directly -
      # arrives unchanged.
      Write-Host -NoNewline $r.Content
      if ($OnLine) {
        $tail += $r.Content
        foreach ($line in ($r.Content -split "`n")) { & $OnLine $line }
      }
    }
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

# ------------------------------------------------------------ Initialize ----

function Initialize-Bench {
  <#
    Pick a backend and make it usable.

    'auto' is not a preference, it is a fact about the machine: if wsl.exe can
    list the distro this bench was set up in, the WSL backend is there and is
    faster in every way that matters. If it cannot, the VM is the only route, and
    on a school PC it is the only route that was ever going to exist.
  #>
  param(
    [ValidateSet('auto', 'wsl', 'vm')] [string]$Backend = 'auto',
    [string]$Distro = 'Ubuntu-24.04',
    [string]$BenchDir,
    [int]$BenchdPort = 5808,
    [int]$WebDSPort = 5809,
    [int]$CanPort = 9900,
    [string]$Accel = 'auto',
    [switch]$NoRelay
  )
  $script:BenchDistro = $Distro
  $script:BenchRoot = $BenchDir

  $haveWsl = $false
  if (Get-Command wsl.exe -ErrorAction SilentlyContinue) {
    # -notcontains rather than "is the output non-empty": when the distro does not
    # exist wsl.exe prints its own error text, and that text is perfectly truthy.
    # `wsl -l -q` emits UTF-16 with NULs between the characters, so strip those
    # before comparing or nothing ever matches.
    $listed = @(wsl.exe -l -q 2>$null) | ForEach-Object { ($_ -replace "`0", '').Trim() }
    $haveWsl = $listed -contains $Distro
  }

  if ($Backend -eq 'auto') {
    $Backend = if ($haveWsl) { 'wsl' } else { 'vm' }
  }
  $script:BenchBackend = $Backend

  if ($Backend -eq 'wsl') {
    if (-not $haveWsl) {
      throw "-Backend wsl, but there is no '$Distro' distribution here.`n" +
            "          Check:  wsl -l -v`n" +
            "          Or run the VM edition instead:  -Backend vm"
    }
    return
  }

  # --- the VM backend ---------------------------------------------------------
  $vmDir = Join-Path $BenchDir 'vm'
  $starter = Join-Path $vmDir 'start-vm.ps1'
  if (-not (Test-Path -LiteralPath $starter)) {
    throw "no vm\start-vm.ps1 at $vmDir - this checkout has no VM edition in it."
  }
  $script:BenchVm = [pscustomobject]@{
    Dir        = $vmDir
    BenchdPort = $BenchdPort
    WebDSPort  = $WebDSPort
    CanPort    = $CanPort
    Relay        = $null
    RelayAdopted = $false
  }

  # Starting is idempotent: an already-running guest is reused, which is the whole
  # reason the VM is left up between sessions. Booting it costs 40 seconds under
  # emulation and everything expensive a session builds lives on its disk.
  & $starter -BenchdPort $BenchdPort -WebDSPort $WebDSPort -CanPort $CanPort -Accel $Accel
  if ($LASTEXITCODE -ne 0) { throw "the bench VM did not come up - see above" }

  $health = (Invoke-BenchHttp -Path '/health' -TimeoutSec 20).Content.Trim()
  if ($health -notmatch '^benchd (\d+) ok$') {
    throw "the guest answered '$health', which is not something this launcher knows.`n" +
          "          The image is probably older or newer than this checkout."
  }
  $protocol = [int]$Matches[1]
  if ($protocol -ne 1) {
    throw "the guest speaks benchd protocol $protocol and this launcher speaks 1.`n" +
          "          Update the guest image, or the bench, so the two match.`n" +
          "          Rebuild the image with:  sudo vm/build-image.sh"
  }

  if (-not $NoRelay) {
    # The CANable never leaves Windows. This is what carries its bytes into the
    # guest, and without it the guest has a CAN console with nothing on the other
    # end - bench-up.sh would open it, slcand would attach, and no frame would
    # ever arrive.
    $relayScript = Join-Path $vmDir 'can-relay.ps1'

    # Adopt one that is already running rather than starting a second. Only one
    # process can hold the COM port, so a duplicate does not merely waste a
    # process - it fails instantly on "access denied" and the launcher reports
    # "the relay stopped immediately", which is true and completely misleading.
    #
    # That happens easily: a session that ends through Fail() rather than through
    # the launch's own `finally` leaves its relay behind, and the next run then
    # cannot start one. Adopting it is also correct on its own terms - a live
    # relay implies a live connection to the socket, because one whose VM went
    # away would have seen its stream fault and exited.
    $existing = $null
    foreach ($p in @(Get-Process powershell -ErrorAction SilentlyContinue)) {
      if ($p.Id -eq $PID) { continue }
      $cl = ''
      try { $cl = (Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -ErrorAction Stop).CommandLine } catch { }
      if ($cl -match 'can-relay\.ps1' -and $cl -match "-Port\s+$CanPort\b") { $existing = $p; break }
    }
    if ($existing) {
      $script:BenchVm.Relay = $existing
      $script:BenchVm.RelayAdopted = $true
      Write-Host "   [ok]   CAN relay already running (pid $($existing.Id)) - reusing it" -ForegroundColor Green
    } elseif (Test-BenchCanPathStuck) {
      # The one unrecoverable state, named rather than left to look like dead
      # hardware. See Test-BenchCanPathStuck.
      throw "the VM's CAN console is holding a dead relay's connection.`n" +
            "          QEMU keeps one connection on that socket and will not accept a new`n" +
            "          relay, so the bus would come up and stay silent however good the`n" +
            "          wiring is. Nothing can repair it from out here.`n`n" +
            "          Restart the guest - it takes about 40 seconds and loses nothing:`n" +
            "            vm\start-vm.ps1 -Stop`n" +
            "          then run the bench again."
    } else {
      $relayArgs = '-NoProfile -ExecutionPolicy Bypass -File "' + $relayScript + '" -Port ' + $CanPort
      try {
        $script:BenchVm.Relay = Start-Process -FilePath 'powershell.exe' -ArgumentList $relayArgs `
                                  -PassThru -WindowStyle Minimized
      } catch {
        throw "could not start the CAN relay: $($_.Exception.Message)"
      }
      # Give it a moment to fail loudly rather than discovering an empty bus later.
      Start-Sleep -Seconds 2
      if ($script:BenchVm.Relay.HasExited) {
        throw "the CAN relay stopped immediately.`n" +
              "          Run it by hand to see why:  $relayScript"
      }
    }
  }
}

function Stop-BenchBackend {
  <#
    Deliberately stops NOTHING.

    Both halves of the VM backend outlive a session on purpose, and for different
    reasons:

      the guest, because booting it costs forty seconds under emulation and it
      holds the extracted natives, the staged library set and a warm page cache -
      so two runs in a lesson should cost one boot;

      the relay, because QEMU's socket chardev keeps exactly one connection and
      never releases a dead one. A relay stopped here and started again next
      session would find QEMU's end in CloseWait, never be accepted, and leave
      the CAN path silently dead until the VM itself was restarted. That was
      measured, and it presented as "bus is SILENT" with healthy hardware.

    So this exists to be called and do nothing, which is better than not existing:
    the launch's `finally` and Fail() both call it, and a later change that does
    need a teardown has an obvious place to put it. `vm\start-vm.ps1 -Stop` is
    what actually ends both, together, in the right order.
  #>
  return
}

function Test-BenchCanPathStuck {
  <#
    Has QEMU's CAN console been left holding a dead relay's connection?

    That is the one state this design cannot recover from in place: the socket
    accepts nobody new, the guest's slcand reads silence, and every layer above
    reports a bus with nothing on it. Naming it is the difference between "restart
    the VM" and an afternoon spent checking 12 V and termination on hardware that
    was never at fault.

    A CloseWait on the CAN port with no relay process running is the signature.
  #>
  if ($script:BenchBackend -ne 'vm' -or -not $script:BenchVm) { return $false }
  $port = $script:BenchVm.CanPort
  $stuck = $false
  try {
    $conns = @(Get-NetTCPConnection -LocalPort $port -ErrorAction Stop)
    $stuck = @($conns | Where-Object { $_.State -eq 'CloseWait' }).Count -gt 0
  } catch {
    # Get-NetTCPConnection is not on every Windows this might meet, and a check
    # that cannot run must not fail a session. The consequence is only a less
    # specific message further down.
    return $false
  }
  if (-not $stuck) { return $false }
  # A CloseWait alongside a LIVE relay is just the moment after a reconnect and
  # not a problem; it is the dead one that matters.
  $live = $false
  if ($script:BenchVm.Relay) {
    try { $live = -not $script:BenchVm.Relay.HasExited } catch { $live = $false }
  }
  return (-not $live)
}

# --------------------------------------------------------- Sync-BenchHarness -

function Sync-BenchHarness {
  <#
    Put this repository's Linux half where the bench will run it.

    On WSL that is a copy from /mnt/c on every launch, so an edit to wsl/*.sh is
    live on the next run with nothing to reinstall. In the VM they are baked into
    the image: there is no /mnt/c to copy from, and an image whose scripts could
    be replaced from outside would be an image whose contents nobody could state.
    Updating them there means rebuilding the image, which is the honest cost of
    not having a shared filesystem.
  #>
  param([string]$BenchDir)
  if ($script:BenchBackend -ne 'wsl') { return }
  $benchWsl = ConvertTo-BenchWslPath (Join-Path $BenchDir 'wsl')
  wsl.exe -d $script:BenchDistro -u root -- bash -c "rm -f /opt/bench/sync-build.sh && cp '$benchWsl'/*.sh '$benchWsl'/*.py '$benchWsl'/*.java /opt/bench/ && sed -i 's/\r`$//' /opt/bench/*.sh /opt/bench/*.py /opt/bench/*.java && chmod +x /opt/bench/*.sh"
  if ($LASTEXITCODE -ne 0) { throw "could not copy the bench scripts into $($script:BenchDistro)" }
}

function Test-BenchInstalled {
  <# Is there a bench on the other side at all? #>
  if ($script:BenchBackend -eq 'wsl') {
    return (@(wsl.exe -d $script:BenchDistro -u root -- bash -c "test -d /opt/bench && echo yes") -contains 'yes')
  }
  return $true   # the VM answering /health is the same statement
}

# --------------------------------------------------------- Push-BenchProject -

# Exactly the files stage.sh reads, plus gradlew, plus the deploy directory.
#
# stage.sh FINGERPRINTS the first five and re-extracts the Linux natives when any
# byte of them changes, so this list is not "some useful files" - it is the input
# to a cache key, and a file missing here would make the fingerprint describe
# something other than the project.
#
# src/main/deploy is here for a different reason: on the WSL backend the robot runs
# with its working directory set to the student's own repo, so
# Filesystem.getDeployDirectory() resolves as it does in a desktop simulation.
# There is no repo inside the guest, so those files have to travel or a project
# that reads one would fail on the VM and nowhere else.
$script:BenchProjectFiles = @('build.gradle', 'settings.gradle', 'gradle.properties', 'gradlew')
$script:BenchProjectDirs  = @('vendordeps', 'gradle', '.wpilib', 'src\main\deploy')

function Push-BenchProject {
  <#
    The declaring files, and not the jar.

    Split from the jar on purpose, because they are needed at different moments.
    These have to be over there BEFORE the bus comes up, since the CTRE native
    refresh reads the Phoenix version out of vendordeps/ - while the jar does not
    exist yet at that point, because the Windows build has not run. Pushing both
    together would mean either delaying the bring-up behind a Gradle build or
    fetching natives for a version nothing had declared.
  #>
  param([string]$Project)
  if ($script:BenchBackend -eq 'wsl') {
    # Nothing to do: the bench reads the project straight off /mnt/c, which is
    # why the WSL backend never copies a line of source anywhere.
    return [pscustomobject]@{ Files = 0; Bytes = 0; Seconds = 0 }
  }

  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  # Cleared first, and this matters as much as the push. stage.sh mirrors
  # vendordeps/ with `rsync --delete` so a vendordep the student removed stops
  # steering the build - and the same has to be true one level up, or a file
  # deleted from the project would live on in the guest and keep resolving
  # natives for a library the code no longer uses.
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
  <# The shadow jar, after the Windows build has produced it. #>
  param([string]$Jar)
  if ($script:BenchBackend -eq 'wsl') {
    return [pscustomobject]@{ Bytes = 0; Seconds = 0 }
  }
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  Invoke-BenchHttp -Path '/jar' -Method Post -InFile $Jar -TimeoutSec 900 | Out-Null
  return [pscustomobject]@{
    Bytes   = (Get-Item -LiteralPath $Jar).Length
    Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
  }
}

# -------------------------------------------------------- Invoke-BenchBringUp -

function Invoke-BenchBringUp {
  param(
    [string]$Bus,
    [string]$RunId,
    [int]$Pads = 0,
    [switch]$ForceNatives,
    [string]$Project,
    [string]$BenchDir
  )
  if ($script:BenchBackend -eq 'wsl') {
    $repoWsl = ConvertTo-BenchWslPath $Project
    $benchRootWsl = ConvertTo-BenchWslPath $BenchDir
    $force = if ($ForceNatives) { '1' } else { '0' }
    wsl.exe -d $script:BenchDistro -u root -- bash -c "BENCH_RUN_ID='$RunId' BENCH_PADS=$Pads /opt/bench/bench-up.sh '$Bus' && BENCH_FORCE_NATIVES=$force PROJECT_WIN='$repoWsl' BENCH_WIN='$benchRootWsl' /opt/bench/setup.sh --natives-only"
    return ($LASTEXITCODE -eq 0)
  }

  # The VM does the bring-up alone here, and the CTRE native refresh as part of
  # staging below. Same two steps, same order, one extra round trip - the split
  # is what lets the bus report be read and complained about before anything
  # expensive happens, exactly as on the WSL side.
  Invoke-BenchHttp -Path "/run?mode=up&bus=$Bus&runid=$RunId&pads=$Pads" -Method Post -TimeoutSec 60 | Out-Null
  $result = Write-BenchStream
  return ($result.Exit -eq 0)
}

function Get-BenchBusReport {
  <#
    What bench-up.sh saw answering on the wire, as @{frames;bus;run}.

    Empty when there is no report, and the caller must treat that as "we did not
    check" rather than as "nothing answered" - the two look identical on screen
    and only one of them is a reason to look at the wiring.
  #>
  $report = @{}
  if ($script:BenchBackend -eq 'wsl') {
    foreach ($line in @(wsl.exe -d $script:BenchDistro -- bash -c "cat /opt/bench/bus-report 2>/dev/null")) {
      # Matched with a regex rather than split, because wsl.exe can prepend
      # notices of its own to stdout and a stray CR would corrupt the value.
      if ($line -match '^([a-z]+)=(.*)$') { $report[$Matches[1]] = $Matches[2].Trim() }
    }
    return $report
  }
  $status = Get-BenchVmStatus
  if ($status.busReport) {
    foreach ($p in $status.busReport.PSObject.Properties) { $report[$p.Name] = "$($p.Value)".Trim() }
  }
  return $report
}

# ---------------------------------------------------------- Invoke-BenchStage -

function Invoke-BenchStage {
  param([string]$Project, [string]$Jar, [string]$Bus, [string]$RunId, [switch]$ForceNatives)
  $force = if ($ForceNatives) { '1' } else { '0' }
  if ($script:BenchBackend -eq 'wsl') {
    $repoWsl = ConvertTo-BenchWslPath $Project
    $jarWsl = ConvertTo-BenchWslPath $Jar
    # setup.sh --natives-only is part of the bring-up on this backend, so staging
    # here is stage.sh alone. On the VM it is both, because the bring-up there has
    # to happen before the project files can be read - see Invoke-BenchBringUp.
    wsl.exe -d $script:BenchDistro -- bash -c "BENCH_FORCE_NATIVES=$force /opt/bench/stage.sh '$repoWsl' '$jarWsl'"
    return ($LASTEXITCODE -eq 0)
  }
  # runid on every call, even the ones that do not touch the bus. It costs
  # nothing and it means no phase of a session can ever leave a bus report
  # stamped with an id the launcher will not recognise - which is exactly what
  # happened when each phase generated one of its own, and it failed a healthy
  # bench with "the bus report was written by a different run".
  Invoke-BenchHttp -Path "/run?mode=stage&force=$force&bus=$Bus&runid=$RunId" `
    -Method Post -TimeoutSec 60 | Out-Null
  $result = Write-BenchStream
  return ($result.Exit -eq 0)
}

# --------------------------------------------------------- Invoke-BenchLaunch -

function Invoke-BenchLaunch {
  <#
    Run something on the bench, and block until it stops.

    Mode is one of robot, webds, tuner, smoke. Returns the exit status.

    On WSL this is `exec java` at the end of a chain of shells, so Ctrl-C in this
    terminal reaches the JVM and the shutdown hook runs. In the VM the JVM is
    behind a socket and Ctrl-C reaches only this poll loop, so the caller's
    `finally` has to ask benchd to stop the session - which signals the whole
    process group, exactly as a Ctrl-C would have. Either way the enable dies with
    the process, and under both of them sits the 100 ms Phoenix lease that needs
    no software to run at all.
  #>
  param(
    [ValidateSet('robot', 'webds', 'tuner', 'smoke')] [string]$Mode,
    [string]$Bus,
    [string]$Cwd,
    [int]$WebDSPort = 5809,
    [int]$ArmMinutes = 30,
    [int]$RunSeconds = 0,
    [string]$RunId = '',
    [switch]$NoGui
  )
  if ($script:BenchBackend -eq 'wsl') {
    $cwdWsl = ConvertTo-BenchWslPath $Cwd
    $env0 = "BENCH_CWD='$cwdWsl'"
    if ($RunSeconds -gt 0) { $env0 += " BENCH_RUN_SECONDS=$RunSeconds" }
    switch ($Mode) {
      'tuner' { $cmd = "TUNER=1 BENCH_BUS='$Bus' BENCH_TUNER_MINUTES=$ArmMinutes $env0 /opt/bench/run-robot.sh" }
      'webds' { $cmd = "WEBDS=1 BENCH_BUS='$Bus' BENCH_WEBDS_PORT=$WebDSPort $env0 /opt/bench/run-robot.sh" }
      'smoke' { $cmd = "NOGUI=1 $env0 /opt/bench/run-robot.sh" }
      default {
        $flag = if ($NoGui) { '1' } else { '0' }
        $cmd = "NOGUI=$flag $env0 /opt/bench/run-robot.sh"
      }
    }
    wsl.exe -d $script:BenchDistro -- bash -c $cmd
    return $LASTEXITCODE
  }

  # The VM has no Simulation GUI to offer, so 'robot' means the driver station.
  # Not a silent substitution: run-bench.ps1 refuses a GUI launch on this backend
  # before it ever gets here, and says why.
  $vmMode = if ($Mode -eq 'robot') { 'webds' } else { $Mode }
  $query = "/run?mode=$vmMode&bus=$Bus&port=$WebDSPort&arm=$ArmMinutes&runid=$RunId"
  if ($RunSeconds -gt 0) { $query += "&seconds=$RunSeconds" }
  Invoke-BenchHttp -Path $query -Method Post -TimeoutSec 60 | Out-Null
  $result = Write-BenchStream
  return $result.Exit
}

function Invoke-BenchSmoke {
  <#
    The rig check: no GUI, no enable, nothing moves, bounded in time.

    Both backends end up running the same run-robot.sh with NOGUI=1 and
    BENCH_RUN_SECONDS, and both leave the same two lines in the log - "robot
    launch at <uptime>" printed by run-robot.sh, and "robot ended at <uptime>"
    printed after it returns. The caller subtracts them to answer "did the robot
    stay up?", and does that arithmetic once rather than twice.

    /proc/uptime on both sides, and never `date`: CLOCK_REALTIME is resynced
    against the host mid-run and steps BACKWARDS by whole seconds, so a 40 s run
    measured 35 and a 25 s run measured 22 - close enough to fail a healthy rig.

    Returns $true when the run was actually started. A false here means nothing
    ran and nothing was measured, which is a different thing from a failed run and
    must never be reported as one: the log still holds the LAST session's numbers.
  #>
  param(
    [string]$Bus, [string]$Cwd, [int]$RunSeconds, [int]$Backstop, [string]$Log,
    [string]$RunId = ''
  )
  if ($script:BenchBackend -eq 'wsl') {
    $cwdWsl = ConvertTo-BenchWslPath $Cwd
    # No $( ) anywhere in this string. A command substitution arrives EMPTIED when
    # a string is handed through `wsl.exe -- bash -c`, so the end stamp is two
    # plain commands - a printf and a cut - rather than one echo.
    $cmd = ("rm -f {0}; NOGUI=1 BENCH_RUN_SECONDS={1} BENCH_CWD='{2}' timeout {3} /opt/bench/run-robot.sh > {0} 2>&1; " +
            "printf 'robot ended at ' >> {0}; cut -d' ' -f1 /proc/uptime >> {0}; true") -f $Log, $RunSeconds, $cwdWsl, $Backstop
    wsl.exe -d $script:BenchDistro -- bash -c $cmd
    # The far side ends in `; true`, so a non-zero code here cannot have come from
    # the robot - it means the call itself never ran.
    return ($LASTEXITCODE -eq 0)
  }

  Invoke-BenchHttp -Path "/run?mode=smoke&bus=$Bus&seconds=$RunSeconds&runid=$RunId" `
    -Method Post -TimeoutSec 60 | Out-Null
  # Streamed rather than silent, because on an emulated guest this is a minute in
  # which a student otherwise sees nothing at all. MaxSeconds is the same backstop
  # `timeout` provides on the other backend: it bounds a staging step that wedges,
  # and is not the liveness window.
  $result = Write-BenchStream -MaxSeconds $Backstop
  if ($result.TimedOut) {
    Stop-BenchSession
    return $false
  }
  return $true
}

function Stop-BenchSession {
  if ($script:BenchBackend -ne 'vm' -or -not $script:BenchVm) { return }
  try { Invoke-BenchHttp -Path '/stop' -Method Post -TimeoutSec 30 | Out-Null } catch { }
}

function Get-BenchLogText {
  <#
    The whole of the last session's output, as one string.

    Both backends return the same thing so the caller can do its own reading -
    which is a real simplification, not just an abstraction. The smoke test used
    to run half a dozen separate `grep` calls inside WSL and then work around
    wsl.exe prepending notices to their output; now it matches on a string it
    already has.
  #>
  param([string]$WslLog = '/opt/bench/smoke.log')
  if ($script:BenchBackend -eq 'wsl') {
    $lines = @(wsl.exe -d $script:BenchDistro -- bash -c "cat '$WslLog' 2>/dev/null")
    return ($lines -join "`n")
  }
  $r = Invoke-BenchHttp -Path '/log?from=0' -TimeoutSec 60
  return $r.Content
}

function Get-BenchWebDSPort {
  if ($script:BenchBackend -eq 'vm' -and $script:BenchVm) { return $script:BenchVm.WebDSPort }
  return 0
}
