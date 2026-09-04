<#
.SYNOPSIS
  Builds canable-bench-setup.exe - the self-extracting installer.

.DESCRIPTION
  Packs the tracked contents of this repository into a ZIP, embeds it in a small
  .NET console application, and writes a single executable to dist\.

    .\tools\build-release.ps1                  build from HEAD
    .\tools\build-release.ps1 -Version v0.3.0  stamp a version into it
    .\tools\build-release.ps1 -Publish         also cut the GitHub release

  It compiles with the C# compiler that ships inside Windows
  (%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe), so building a release
  needs no SDK, no NuGet and no toolchain install - only a checkout and git.

  THE EXE IS NOT CODE-SIGNED. SmartScreen will show "Windows protected your PC"
  on a fresh download, and the user has to click "More info" -> "Run anyway".
  Signing needs a certificate this project does not have; the alternative was to
  ship no executable at all.
#>
[CmdletBinding()]
param(
  # Stamped into the exe and used as the release tag. Defaults to a dev build.
  [string]$Version = '',
  # Build from the working tree instead of HEAD. For testing an unpushed change.
  [switch]$Dirty,
  # Create the GitHub release and upload the exe. Needs `gh` and a clean tree.
  [switch]$Publish,
  # Overwrite an existing release of the same tag rather than refusing.
  [switch]$Force,
  # A directory holding bench.qcow2 and qemu.zip - the two assets the school
  # edition needs and neither git nor `git archive` can carry (about 850 MB
  # between them). Build them with vm/build-image.sh and vm/trim-qemu.sh, then
  # point at the directory they landed in.
  #
  # Without this the second installer is not built at all, and that is the right
  # default rather than an inconvenience: canable-bench-vm-setup.exe carries the
  # SHA-256 of both files and refuses to install anything that does not match, so
  # an exe built without them would be one that cannot verify what it downloads.
  [string]$VmAssets = '',
  # Build only the WSL installer, even with -VmAssets given.
  [switch]$SkipVm
)
$ErrorActionPreference = 'Stop'
$Repo = Split-Path -Parent $PSScriptRoot
# One name for the GitHub repository. It used to be spelled out at each of the
# three `gh` call sites, which is three chances for a fork to publish to the
# wrong place.
$Slug = 'JosephTLockwood/canable-bench'

function Say  ($m) { Write-Host "   $m" }
function Ok   ($m) { Write-Host "   [ok]   $m" -ForegroundColor Green }
function Warn ($m) { Write-Host "   [warn] $m" -ForegroundColor Yellow }
function Fail ($m) { Write-Host "   [FAIL] $m" -ForegroundColor Red; exit 1 }
function Head ($m) { Write-Host ""; Write-Host "== $m" -ForegroundColor Cyan }

Head "inputs"

if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Fail "git is not on PATH" }

$commit = (git -C $Repo rev-parse --short HEAD 2>$null)
if ($LASTEXITCODE -ne 0) { Fail "not a git repository: $Repo" }
$status = @(git -C $Repo status --porcelain | Where-Object { $_ -match '\S' })

if (-not $Version) {
  $Version = "v0.0.0-dev+$commit"
  Warn "no -Version given; stamping $Version"
}
Ok "version $Version"
Ok "commit  $commit"

if ($status.Count -gt 0) {
  if ($Dirty) {
    # git archive reads the index, not the working tree, so a dirty build has to
    # come from `git stash create` - otherwise -Dirty would silently ship HEAD
    # and the test would be of the wrong bits.
    Warn "$($status.Count) uncommitted change(s) - building from the working tree"
  } else {
    Warn "$($status.Count) uncommitted change(s); they will NOT be in the exe:"
    $status | Select-Object -First 10 | ForEach-Object { Say "  $_" }
    if ($Publish) { Fail "refusing to publish a release from a dirty tree. Commit first, or drop -Publish." }
  }
}

# --------------------------------------------------------------- payload ----
Head "payload"

$dist = Join-Path $Repo 'dist'
New-Item -ItemType Directory -Force -Path $dist | Out-Null
$zip = Join-Path $dist 'payload.zip'
Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue

# `git archive` and not Compress-Archive: it takes exactly the tracked files,
# with the .gitattributes line endings applied (LF in wsl/*.sh, CRLF in *.ps1).
# A CRLF shebang inside WSL is a "bad interpreter" failure, so this is not a
# cosmetic difference - Compress-Archive over the working tree would ship
# whatever happens to be on this disk.
$tree = 'HEAD'
if ($Dirty -and $status.Count -gt 0) {
  # The preference is lowered around this one call, and restored immediately.
  # `git stash create` writes informational lines to STDERR on a perfectly
  # successful run - "warning: in the working copy of 'x', LF will be replaced by
  # CRLF the next time Git touches it" is the usual one here, and .gitattributes
  # guarantees this repository produces it. Under $ErrorActionPreference='Stop',
  # PowerShell 5.1 wraps each of those in a NativeCommandError and promotes it to
  # a TERMINATING error, so a -Dirty build aborted on a warning about line endings
  # that the archive below then applies correctly anyway.
  $eapWas = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    # 2>$null and not 2>&1: the warnings are noise here, and merging them would
    # put them in $tree, which is then used as a tree-ish.
    $tree = (git -C $Repo stash create 2>$null)
  } finally {
    $ErrorActionPreference = $eapWas
  }
  if ($tree) {
    $tree = ($tree | Where-Object { $_ -match '^[0-9a-f]{7,40}$' } | Select-Object -First 1)
  }
  if ($tree) {
    $tree = $tree.Trim()
  } else {
    # `stash create` writes nothing when every change is to an UNTRACKED file,
    # and an untracked file is not in a git archive of any tree - so there is
    # genuinely nothing to build but HEAD. Say so rather than failing on a
    # difference that cannot be shipped either way.
    $tree = 'HEAD'
    Warn "the only changes are untracked files; git archive cannot include them. Building HEAD."
  }
}

# tools/ and .github/ build the release; they are not part of what gets
# installed on a bench machine, and dist/ would be self-referential.
#
# vm/ is mostly the opposite - start-vm.ps1 and can-relay.ps1 ARE the
# school-computer edition and have to ship - so it is excluded file by file
# rather than wholesale:
#
#   vm/prototype/    how the idea was proved. Absolute paths from the session
#                    that produced it, so shipping it means shipping scripts that
#                    cannot run.
#   vm/*.sh          build tools. build-image.sh needs KVM and 12 GB and
#                    trim-qemu.sh needs an extracted QEMU; neither belongs on a
#                    student's machine any more than tools/ does.
#
# This used to be a bare `:(exclude)vm`, written when the directory held nothing
# but the prototype, and it silently shipped a VM installer with no VM launcher
# in it - which failed on the student's first run with "this checkout has no VM
# edition in it". The payload check below now names both files for that reason.
git -C $Repo archive --format=zip --output="$zip" $tree `
    ':(exclude)tools' ':(exclude).github' ':(exclude)dist' `
    ':(exclude)vm/prototype' ':(exclude)vm/*.sh'
if ($LASTEXITCODE -ne 0) { Fail "git archive failed" }

Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [System.IO.Compression.ZipFile]::OpenRead($zip)
try {
  $entries = @($archive.Entries | Where-Object { $_.Name })
  $names   = $entries | ForEach-Object { $_.FullName }
} finally { $archive.Dispose() }

# BenchDS.java and TunerServer.java are on this list for the same reason the shell
# scripts are: both are compiled at LAUNCH, from source, so a payload missing one
# builds, installs and runs perfectly until somebody asks for that mode - and then
# fails on the bench rather than here.
foreach ($need in @('setup.ps1', 'run-bench.ps1', 'wsl/setup.sh', 'lib/Usb.ps1',
                    'lib/Backend.ps1', 'wsl/run-robot.sh', 'wsl/BenchDS.java',
                    'wsl/TunerServer.java', 'vm/start-vm.ps1', 'vm/can-relay.ps1')) {
  if ($names -notcontains $need) { Fail "payload is missing $need - check the archive excludes" }
}
# Nothing from vm/prototype, ever. It carries absolute paths from the session that
# produced it, so a student who found and ran one would get a confusing failure
# in a directory that has nothing to do with them.
$proto = @($names | Where-Object { $_ -like 'vm/prototype/*' })
if ($proto.Count -gt 0) { Fail "the payload contains $($proto.Count) file(s) from vm/prototype - fix the excludes" }
$modules = @($names | Where-Object { $_ -like 'prebuilt/*.ko' -or $_ -like 'prebuilt/*/*.ko' })
if ($modules.Count -eq 0) {
  # Not fatal: a bench with no prebuilt modules still works, it just costs the
  # next machine a 20-30 minute kernel build. Worth saying out loud though.
  Warn "no prebuilt kernel modules in the payload - every install will build them"
} else {
  Ok "$($modules.Count) prebuilt kernel module(s)"
}
Ok "$($entries.Count) files, $([math]::Round((Get-Item $zip).Length / 1KB)) KB"

# --------------------------------------------------------------- compile ----
Head "compile"

$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) {
  $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
}
if (-not (Test-Path -LiteralPath $csc)) {
  Fail "no C# compiler found under $env:WINDIR\Microsoft.NET. Is .NET Framework 4 present?"
}
Ok (Split-Path -Leaf $csc)

$src = Join-Path $PSScriptRoot 'BenchInstaller.cs'

# --- the school edition's two large assets ----------------------------------
# Hashed HERE, on this side, from the very files that will be uploaded. The
# alternative - trusting a .sha256 file that came along beside them - would make
# the check a formality: anything that could substitute the asset could
# substitute its checksum next to it. This way the hash in the exe and the bytes
# in the release are the same act.
$vmAssetFiles = @()
$imageSha = ''
$qemuSha = ''
$buildVm = $false
if ($VmAssets -and -not $SkipVm) {
  $VmAssets = (Resolve-Path -LiteralPath $VmAssets).Path
  $imageFile = Join-Path $VmAssets 'bench.qcow2'
  $qemuFile  = Join-Path $VmAssets 'qemu.zip'
  foreach ($need in @($imageFile, $qemuFile)) {
    if (-not (Test-Path -LiteralPath $need)) {
      Fail "-VmAssets $VmAssets has no $(Split-Path -Leaf $need).`n          Build them with:  sudo vm/build-image.sh  and  vm/trim-qemu.sh"
    }
  }
  Say "hashing the VM assets (about 850 MB, takes a moment)"
  $imageSha = (Get-FileHash -LiteralPath $imageFile -Algorithm SHA256).Hash.ToLower()
  $qemuSha  = (Get-FileHash -LiteralPath $qemuFile  -Algorithm SHA256).Hash.ToLower()
  Ok "bench.qcow2  $([math]::Round((Get-Item $imageFile).Length / 1MB)) MB  $imageSha"
  Ok "qemu.zip     $([math]::Round((Get-Item $qemuFile).Length / 1MB)) MB  $qemuSha"
  $vmAssetFiles = @($imageFile, $qemuFile)
  $buildVm = $true
} elseif ($SkipVm) {
  Say "-SkipVm: not building the school-computer installer"
} else {
  Warn "no -VmAssets, so canable-bench-vm-setup.exe is not being built."
  Say  "That edition embeds the SHA-256 of the guest image and QEMU, so it cannot"
  Say  "be built without them. See vm/build-image.sh and vm/trim-qemu.sh."
}

# The URLs the vm installer will fetch from. They point at the release this build
# is FOR, which is why the exe has to be rebuilt per version rather than reused:
# an installer stamped with last release's URL would download last release's
# image and then fail its own checksum.
$assetBase = "https://github.com/$Slug/releases/download/$Version"

function Build-Installer([string]$edition, [string]$outName) {
  <#
    One edition of the installer. Two exes come out of one .cs file, stamped
    differently - see the note on Edition in BenchInstaller.cs for why that is one
    file rather than two.
  #>
  $staged = Join-Path $dist ("BenchInstaller.$edition.cs")
  (Get-Content -LiteralPath $src -Raw).
    Replace('__VERSION__',   $Version).
    Replace('__COMMIT__',    $commit).
    Replace('__EDITION__',   $edition).
    Replace('__IMAGE_URL__', "$assetBase/bench.qcow2").
    Replace('__IMAGE_SHA__', $imageSha).
    Replace('__QEMU_URL__',  "$assetBase/qemu.zip").
    Replace('__QEMU_SHA__',  $qemuSha) | Set-Content -LiteralPath $staged -Encoding UTF8

  $out = Join-Path $dist $outName
  Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue

  # /resource: the ZIP becomes a manifest resource named payload.zip, which is the
  # name Installer.Extract asks for. Keep the two in step.
  & $csc /nologo /target:exe /platform:anycpu /optimize+ `
         "/out:$out" `
         "/resource:$zip,payload.zip" `
         /reference:System.dll `
         /reference:System.Net.dll `
         /reference:System.IO.Compression.dll `
         /reference:System.IO.Compression.FileSystem.dll `
         /reference:System.Windows.Forms.dll `
         "$staged"
  if ($LASTEXITCODE -ne 0) { Fail "compile failed for the $edition edition" }
  Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue
  Ok "$out ($([math]::Round((Get-Item $out).Length / 1KB)) KB)"
  return $out
}

$exe = Build-Installer 'wsl' 'canable-bench-setup.exe'
$vmExe = $null
if ($buildVm) { $vmExe = Build-Installer 'vm' 'canable-bench-vm-setup.exe' }

# ------------------------------------------------------------ smoke test ----
Head "smoke test"

# --version proves the assembly loads, the stamp took, and (because the resource
# is embedded in the same file) that the exe is not truncated. Cheap, and it has
# caught a bad /resource path before now.
foreach ($candidate in @($exe, $vmExe) | Where-Object { $_ }) {
  $reported = (& $candidate --version 2>&1 | Out-String).Trim()
  if ($LASTEXITCODE -ne 0) { Fail "$(Split-Path -Leaf $candidate) did not run: $reported" }
  if ($reported -notmatch [regex]::Escape($Version)) { Fail "version stamp did not take in $(Split-Path -Leaf $candidate): $reported" }
  Ok "$(Split-Path -Leaf $candidate): $reported"
}
# The vm edition's --help is the one place its stamped identity is visible without
# running an install, and it is worth checking the stamp actually took: an exe
# built from an unsubstituted template would carry the literal "__EDITION__" and
# behave as the WSL edition, which on a machine with no WSL fails several minutes
# later with a message about a missing distribution.
if ($vmExe) {
  $help = (& $vmExe --help 2>&1 | Out-String)
  if ($help -notmatch 'no WSL, no Hyper-V') { Fail "canable-bench-vm-setup.exe was not stamped as the vm edition" }
  if ($help -match '__') { Fail "canable-bench-vm-setup.exe has an unsubstituted __TEMPLATE__ in it" }
  Ok "vm edition stamped, asset checksums embedded"
}

# Unpack into a scratch directory and confirm the bench really came out whole.
$probe = Join-Path ([System.IO.Path]::GetTempPath()) ("canable-bench-probe-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
  & $exe --extract-only --dir $probe | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "--extract-only failed" }
  foreach ($need in @('setup.ps1', 'run-bench.ps1', 'wsl\setup.sh', 'lib\Usb.ps1',
                      'lib\Backend.ps1', 'wsl\run-robot.sh', 'wsl\BenchDS.java',
                      'wsl\TunerServer.java', 'vm\start-vm.ps1', 'vm\can-relay.ps1')) {
    if (-not (Test-Path -LiteralPath (Join-Path $probe $need))) { Fail "extracted bench is missing $need" }
  }
  # The one thing a Windows ZIP round-trip is most likely to have broken.
  $shebang = [System.IO.File]::ReadAllBytes((Join-Path $probe 'wsl\setup.sh'))[0..40]
  if ($shebang -contains 13) { Fail "wsl\setup.sh came out with CRLF line endings - it will not run in WSL" }
  Ok "extracted cleanly, shell scripts are LF"
} finally {
  Remove-Item -LiteralPath $probe -Recurse -Force -ErrorAction SilentlyContinue
}

Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue

# ----------------------------------------------------------- release notes --
# Written on every build, not just a publish, so that CI can hand the same file
# to `gh release create --notes-file` instead of keeping a second copy of this
# text in the workflow.
$notes = Join-Path $dist 'release-notes.md'
$vmNotes = if ($vmExe) { @"

### On a computer you are not an administrator on

Download **canable-bench-vm-setup.exe** instead. It needs no WSL, no Hyper-V and
no administrator: the bench runs inside a Linux guest under QEMU in software
emulation, and the CANable stays a COM port on Windows. Enable, the OpMode list
and the gamepads open in your browser.

It downloads two more files from this release the first time it runs -
``bench.qcow2`` (the guest, about 800 MB) and ``qemu.zip`` (about 40 MB) - and
checks both against a SHA-256 built into the exe. For a room with no internet,
put those two on a memory stick and pass ``--assets D:\``.

Expect it to be slower: about a minute to boot the guest, and the first run on a
new project spends several more minutes fetching that project's Linux libraries.
Later runs skip both.

It needs an **slcan-firmware** CANable (``16d0:117e``), which Windows shows as a
COM port. A candleLight/gs_usb adapter cannot work without a driver, and a driver
needs the administrator this edition exists to do without.

None of the prerequisites below apply to this edition - no WSL, no reboot, no
elevation. It needs 64-bit Windows 10 or 11, about 2 GB of disk, and a robot
project that builds.
"@ } else { '' }
@"
Download **canable-bench-setup.exe** below and run it. It unpacks the bench to
``%USERPROFILE%\canable-bench`` and runs the one-time setup against your robot
project - picking one with a file dialog if you did not start from inside it.
$vmNotes

The executable is **not code-signed**, so Windows will show *"Windows protected
your PC"*. Click **More info** then **Run anyway**. If you would rather not,
clone the repository and run ``setup.ps1`` instead; it does exactly the same work.

### Before you run canable-bench-setup.exe

- Windows 10/11 with virtualization enabled in BIOS
- WSL2 installed: ``wsl --install`` in an admin PowerShell, then reboot
- WPILib installed, and a robot project that builds

### What it does

- unpacks the bench, kernel modules included
- installs Ubuntu 24.04, usbipd-win, ``can-utils`` and JDK 25
- downloads the CTRE and WPILib Linux natives your vendordeps pin
- adds the CAN commands to WPILib's VS Code
- writes ``run-bench.cmd``, so every session after this is a double-click

Full instructions, wiring and troubleshooting: [SETUP.md](https://github.com/JosephTLockwood/canable-bench/blob/main/SETUP.md)

Built from ``$commit``.
"@ | Set-Content -LiteralPath $notes -Encoding UTF8
Ok "release notes -> $notes"

# ----------------------------------------------------------------- ship -----
if (-not $Publish) {
  Write-Host ""
  Write-Host "########################################################" -ForegroundColor Green
  Write-Host "#  built $exe"                                            -ForegroundColor Green
  if ($vmExe) {
    Write-Host "#        $vmExe"                                        -ForegroundColor Green
    Write-Host "#  and will upload bench.qcow2 and qemu.zip with them"   -ForegroundColor Green
  }
  Write-Host "#  publish it with:"                                      -ForegroundColor Green
  $pub = "#     .\tools\build-release.ps1 -Version $Version -Publish"
  if ($VmAssets) { $pub += " -VmAssets `"$VmAssets`"" }
  Write-Host $pub                                                       -ForegroundColor Green
  Write-Host "########################################################" -ForegroundColor Green
  exit 0
}

Head "publish"
if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { Fail "gh is not on PATH - install the GitHub CLI, or upload $exe by hand" }
if ($Version -match 'dev') { Fail "refusing to publish '$Version'. Pass a real -Version, e.g. -Version v0.3.0" }

# Order matters, and it is the one thing in this section worth getting right. The
# vm installer downloads bench.qcow2 and qemu.zip from THIS release, so those two
# have to be uploaded before anybody can run the exe that wants them - and the exe
# is what people see first. Uploading everything in one `gh` call makes the whole
# release appear at once instead of leaving a window in which the installer is
# downloadable and the thing it needs is not.
$upload = @($exe)
if ($vmExe) { $upload += $vmExe }
$upload += $vmAssetFiles

gh release view $Version --repo $Slug 2>$null | Out-Null
if ($LASTEXITCODE -eq 0) {
  if (-not $Force) { Fail "release $Version already exists. Re-run with -Force to replace its assets." }
  Warn "replacing the assets on the existing $Version release"
  gh release upload $Version @upload --clobber --repo $Slug
  if ($LASTEXITCODE -ne 0) { Fail "upload failed" }
} else {
  gh release create $Version @upload --repo $Slug `
     --title "canable-bench $Version" --notes-file $notes
  if ($LASTEXITCODE -ne 0) { Fail "release create failed" }
}
Ok "published $Version"
if (-not $vmExe) {
  Warn "this release has no school-computer installer. Anyone following the"
  Warn "'School computers' section of SETUP.md will find nothing to download."
}
gh release view $Version --repo $Slug --json url --jq .url
