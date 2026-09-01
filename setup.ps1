<#
.SYNOPSIS
  One-time setup of the CANable hardware bench on a new Windows computer.

.DESCRIPTION
  Run this ONCE per machine. Afterwards use run-bench.ps1 for every session.

    cd C:\path\to\YourRobotProject
    C:\path\to\canable-bench\setup.ps1

  or point it explicitly:

    C:\path\to\canable-bench\setup.ps1 -Project C:\path\to\YourRobotProject

  It installs WSL2 + Ubuntu, usbipd-win, the Linux toolchain, the kernel modules
  WSL is missing (SocketCAN and joystick support), CTRE's Linux hardware natives
  and WPILib's Linux JNI natives. You will see a few UAC prompts; those are the
  steps that genuinely need administrator.

  A robot project is needed because the natives are pinned to the versions THAT
  project declares. Setting up against one project does not tie the bench to it:
  run-bench.ps1 re-checks the Phoenix version and the dependency fingerprint on
  every session and refreshes whatever moved.

  Safe to re-run - every step is idempotent.
#>
[CmdletBinding()]
param(
  # The robot project whose dependency versions the natives are pinned to.
  # Defaults to the current directory.
  [string]$Project = '',
  [string]$Distro  = 'Ubuntu-24.04',
  [switch]$SkipUsbBind
)
$ErrorActionPreference = 'Stop'
$Bench = $PSScriptRoot
# Dot-sourced up here, not down in the USB section: Invoke-BenchElevated is needed
# by the winget install long before any USB work happens.
. (Join-Path $Bench 'lib\Usb.ps1')

function Say  ($m) { Write-Host "   $m" }
function Ok   ($m) { Write-Host "   [ok]   $m" -ForegroundColor Green }
function Warn ($m) { Write-Host "   [warn] $m" -ForegroundColor Yellow }
function Fail ($m) { Write-Host "   [FAIL] $m" -ForegroundColor Red; exit 1 }
function Head ($m) { Write-Host ""; Write-Host "== $m" -ForegroundColor Cyan }


if (-not $Project) { $Project = (Get-Location).Path }
# -LiteralPath: a directory containing [ or ] is a wildcard to every path cmdlet.
$resolved = Resolve-Path -LiteralPath $Project -ErrorAction SilentlyContinue
if (-not $resolved) { Fail "no such directory: $Project" }
$Project = $resolved.Path

$pathErr = Test-BenchPathUsable $Project 'robot project'
if ($pathErr) { Fail $pathErr }
$pathErr = Test-BenchPathUsable $Bench 'canable-bench directory'
if ($pathErr) { Fail $pathErr }

foreach ($needed in @('build.gradle', 'gradlew.bat', 'vendordeps')) {
  if (-not (Test-Path -LiteralPath (Join-Path $Project $needed))) {
    Fail "this does not look like a WPILib robot project - no $needed in:`n          $Project`n`n          cd into your robot project first, or pass -Project <path>."
  }
}

Write-Host ""
Write-Host "########################################################" -ForegroundColor Cyan
Write-Host "#  CANable bench - one-time setup"                        -ForegroundColor Cyan
Write-Host "#  bench:   $Bench"                                       -ForegroundColor Cyan
Write-Host "#  project: $Project"                                     -ForegroundColor Cyan
Write-Host "########################################################" -ForegroundColor Cyan

# ------------------------------------------------------------------- WSL2 ---
Head "WSL2"
if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
  Fail "WSL is not available. Install it (admin PowerShell: wsl --install), reboot, re-run this."
}

# `wsl --version` exists only in the modern, separately-shipped WSL. Windows 10
# and un-updated Windows 11 machines still carry the old in-box component, where
# it prints usage and exits non-zero - and that build has no `--no-launch`, so
# the install below would drop into an interactive first-run prompt asking for a
# UNIX username and hang there forever with no explanation. Ask now.
# (--version answers in UTF-16, hence the null strip, same as --list below.)
$wslVer = (& wsl.exe --version 2>&1 | Out-String) -replace "`0", ''
if ($LASTEXITCODE -ne 0 -or $wslVer -notmatch 'WSL version:\s*([\d\.]+)') {
  Fail @"
this machine has the old in-box WSL, which cannot install a distro
          non-interactively. Update it, reboot, and re-run this:

            wsl --update

          If that says WSL is not installed at all:  wsl --install
"@
}
Ok "WSL $($Matches[1])"

$installed = (wsl.exe --list --quiet) -replace "`0", '' -split "`r?`n" | ForEach-Object { $_.Trim() }
if ($installed -notcontains $Distro) {
  Say "installing $Distro (a few minutes)"
  wsl.exe --install $Distro --no-launch
  if ($LASTEXITCODE -ne 0) { Fail "distro install failed. Is virtualization enabled in BIOS?" }
  Ok "installed $Distro"
} else {
  Ok "$Distro already installed"
}

# Keep the distro alive; usbipd refuses to attach to a stopped distro.
if (-not (Assert-BenchKeepalive $Distro)) {
  Warn "could not start the WSL keepalive - USB attach may fail"
}
# .Trim() on a $null (which is what wsl.exe returns when the distro will not
# start) THROWS under $ErrorActionPreference='Stop', so a naive .Trim() here would
# replace the sentence explaining what went wrong with a .NET stack trace.
$kernel = @(wsl.exe -d $Distro -u root -- bash -c "uname -r") |
          Where-Object { $_ -match '\S' } | Select-Object -First 1
if (-not $kernel) {
  Fail "could not start $Distro (no answer to 'uname -r').`n          Try:  wsl -d $Distro -- true"
}
$kernel = $kernel.Trim()
Ok "kernel $kernel"

$prebuilt = Join-Path $Bench "prebuilt\$kernel"
if (Test-Path -LiteralPath $prebuilt) {
  Ok "prebuilt kernel modules available for this kernel (no build needed)"
} else {
  Warn "no prebuilt modules for $kernel"
  Warn "setup will build them from source: ~20-30 min and ~12 GB of disk."
  Warn "They get cached into $Bench\prebuilt afterwards, so this is a one-time"
  Warn "cost - commit them and the next machine skips the build entirely."
}

# ---------------------------------------------------------------- usbipd ----
Head "usbipd-win"
if (-not (Get-Command usbipd -ErrorAction SilentlyContinue)) {
  Say "installing usbipd-win via winget (admin prompt)"
  if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    Fail "winget unavailable. Install usbipd-win manually: https://github.com/dorssel/usbipd-win/releases"
  }
  $rc = Invoke-BenchElevated -FilePath 'winget' -ArgList @(
        'install', '--exact', '--id', 'dorssel.usbipd-win', '--accept-package-agreements', '--accept-source-agreements')
  if ($null -eq $rc) { Fail "the administrator prompt was declined. usbipd-win cannot be installed without it." }
  if ($rc -ne 0) { Fail "usbipd install failed (exit $rc)" }
  Warn "usbipd installed. CLOSE this window, open a new PowerShell, and re-run setup.ps1."
  exit 0
}
Ok "usbipd $((usbipd --version) -split '\+' | Select-Object -First 1)"

# ----------------------------------------------------------- linux setup ----
Head "Linux side (packages, modules, CTRE natives)"
Say "this is the long step; output follows"
Write-Host ""
$repoWsl      = ToWslPath $Project
$benchRootWsl = ToWslPath $Bench
$setupWsl     = ToWslPath (Join-Path $Bench 'wsl\setup.sh')
# PROJECT_WIN and BENCH_WIN are separate now that the bench is its own project:
# the vendordeps come from the robot project, the kernel modules and shell scripts
# from the bench. Conflating them is how the bench would end up reading a
# prebuilt/ directory that does not exist.
wsl.exe -d $Distro -u root -- bash -c "sed -i 's/\r`$//' '$setupWsl'; PROJECT_WIN='$repoWsl' BENCH_WIN='$benchRootWsl' bash '$setupWsl'"
if ($LASTEXITCODE -ne 0) { Fail "Linux setup failed - see output above" }

# ---------------------------------------------------------- linux natives ---
# A Windows build extracts .dll files and the shadow jar embeds no natives at
# all, so the Linux .so files have to come from a Gradle run on this side. Do it
# now, while you are already waiting on setup, rather than making the first
# run-bench.ps1 stall for a minute with no explanation.
#
# Explicitly as the bench user, NOT root: Gradle would otherwise leave a
# root-owned cache in /root/.gradle and a /opt/bench the session cannot write.
# The default-user change from setup.sh only takes effect after the shutdown
# below, so it cannot be relied on here.
Head "Linux JNI natives"
$benchUser = @(wsl.exe -d $Distro -u root -- bash -c "cat /opt/bench/BENCH_USER 2>/dev/null") |
             Where-Object { $_ -match '\S' } | Select-Object -First 1
if ($benchUser) { $benchUser = $benchUser.Trim() }
if (-not $benchUser) { $benchUser = 'frc' }
wsl.exe -d $Distro -u $benchUser -- bash -c "/opt/bench/stage.sh '$repoWsl' -"
if ($LASTEXITCODE -ne 0) { Fail "could not extract the Linux natives - see output above" }

# ------------------------------------------------------------- usb binding --
if (-not $SkipUsbBind) {
  Head "USB devices"
  $can = Get-BenchCanAdapter
  if ($can) {
    if ($can.State -eq 'NotShared') {
      $rc = Invoke-BenchElevated -FilePath 'usbipd' -ArgList @('bind', '--busid', $can.BusId)
      if ($null -eq $rc)  { Warn "the administrator prompt was declined - bind it later with: usbipd bind --busid $($can.BusId)" }
      elseif ($rc -eq 0)  { Ok "CAN adapter bound ($($can.Name))" }
      else                { Warn "usbipd bind failed (exit $rc)" }
    } else { Ok "CAN adapter already shared" }
  } else {
    Warn "no CANable found. Plug it in, then run: usbipd bind --busid <n>  (as admin)"
  }
  Say ""
  Say "A controller is optional and needs no setup at all: it stays on Windows"
  Say "and its state is streamed into the sim. Add -Controller when you run:"
  Say "  $Bench\run-bench.ps1 -Controller"
}

# ------------------------------------------------------------- VS Code ------
# Optional, and deliberately never fatal: the bench works perfectly from a
# terminal, and a machine with no WPILib VS Code is a normal machine. This only
# puts the same commands where a student is already looking. Invoked with & so
# that an `exit` inside it ends that script rather than this one.
& (Join-Path $Bench 'install-vscode.ps1')

# ------------------------------------------------------------------ finish --
# `wsl --shutdown` stops EVERY distro on the machine, not just this one - Docker
# Desktop's backend included. Say so rather than surprising someone mid-build.
Head "restarting WSL so the default user takes effect"
Warn "this stops every WSL distro on the machine, including Docker Desktop's"
wsl.exe --shutdown
Start-Sleep -Seconds 5
Ok "done"

Write-Host ""
Write-Host "########################################################" -ForegroundColor Green
Write-Host "#  setup complete"                                        -ForegroundColor Green
Write-Host "#"                                                        -ForegroundColor Green
Write-Host "#  Every session from now on, from your robot project:"   -ForegroundColor Green
Write-Host "#     $Bench\run-bench.ps1"                               -ForegroundColor Green
Write-Host "#"                                                        -ForegroundColor Green
Write-Host "#  Verify the rig without touching a motor:"              -ForegroundColor Green
Write-Host "#     $Bench\run-bench.ps1 -SmokeTest"                    -ForegroundColor Green
Write-Host "########################################################" -ForegroundColor Green
