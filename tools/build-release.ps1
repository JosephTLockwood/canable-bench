<#
.SYNOPSIS
  Builds canable-bench-setup.exe - the installer - and canable-bench.exe, the app
  it installs.

.DESCRIPTION
  Packs the tracked contents of this repository into a ZIP, adds the compiled app
  to it, embeds that in a small .NET installer, and writes both executables to
  dist\.

    .\tools\build-release.ps1                  build from HEAD
    .\tools\build-release.ps1 -Version v0.4.0  stamp a version into it
    .\tools\build-release.ps1 -Publish         also cut the GitHub release

  It compiles with the C# compiler that ships inside Windows
  (%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe), so building a release
  needs no SDK, no NuGet and no toolchain install - only a checkout and git. The
  icon is drawn by tools\make-icon.ps1 at build time for the same reason.

  THE EXES ARE NOT CODE-SIGNED. SmartScreen will show "Windows protected your PC"
  on a fresh download of the installer, and the user has to click "More info" ->
  "Run anyway". Signing needs a certificate this project does not have; the
  alternative was to ship no executable at all. The app the installer unpacks
  carries no mark-of-the-web, so it opens without that dialog.
#>
[CmdletBinding()]
param(
  # Stamped into both exes and used as the release tag. Defaults to a dev build.
  [string]$Version = '',
  # Build from the working tree instead of HEAD. For testing an unpushed change.
  [switch]$Dirty,
  # Create the GitHub release and upload the exe. Needs `gh` and a clean tree.
  [switch]$Publish,
  # Overwrite an existing release of the same tag rather than refusing.
  [switch]$Force,
  # A directory holding bench.qcow2 and qemu.zip - the two things the bench needs
  # that neither git nor `git archive` can carry (about 850 MB between them).
  # Build them with vm/build-image.sh and vm/trim-qemu.sh, then point at the
  # directory they landed in.
  #
  # REQUIRED for a real release, and the build refuses without it rather than
  # producing something that looks finished. The exe carries the SHA-256 of both
  # files and will not install anything that does not match, so an exe built
  # without them is an exe that cannot verify what it downloads.
  #
  # -CheckOnly builds without them, with placeholder checksums, purely to prove
  # the C# still compiles and the payload is still whole. What it produces is
  # deliberately unusable and is deleted at the end. CI runs that.
  [string]$VmAssets = '',
  [switch]$CheckOnly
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
# with the .gitattributes line endings applied (LF in guest/*.sh, CRLF in *.ps1).
# A CRLF shebang in the guest is a "bad interpreter" failure, so this is not a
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

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Get-ZipNames([string]$path) {
  $archive = [System.IO.Compression.ZipFile]::OpenRead($path)
  try { return @($archive.Entries | Where-Object { $_.Name } | ForEach-Object { $_.FullName }) }
  finally { $archive.Dispose() }
}
$names = Get-ZipNames $zip

# BenchDS.java and TunerServer.java are on this list for the same reason the shell
# scripts are: both are compiled at LAUNCH, from source, so a payload missing one
# builds, installs and runs perfectly until somebody asks for that mode - and then
# fails on the bench rather than here. install-vscode.ps1 and vscode-ext/ are what
# the installer's "add the CAN commands to VS Code" step runs.
foreach ($need in @('run-bench.ps1', 'install-vscode.ps1', 'lib/Benchd.ps1', 'guest/bench-up.sh',
                    'guest/stage.sh', 'guest/natives.sh', 'guest/benchd.py',
                    'guest/run-robot.sh', 'guest/BenchDS.java', 'guest/TunerServer.java',
                    'vm/start-vm.ps1', 'vm/can-relay.ps1',
                    'vscode-ext/extension.js', 'vscode-ext/package.json')) {
  if ($names -notcontains $need) { Fail "payload is missing $need - check the archive excludes" }
}
# Nothing from vm/prototype, ever. It carries absolute paths from the session that
# produced it, so a student who found and ran one would get a confusing failure
# in a directory that has nothing to do with them.
$proto = @($names | Where-Object { $_ -like 'vm/prototype/*' })
if ($proto.Count -gt 0) { Fail "the payload contains $($proto.Count) file(s) from vm/prototype - fix the excludes" }
Ok "$($names.Count) tracked files, $([math]::Round((Get-Item $zip).Length / 1KB)) KB"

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

# --- the school edition's two large assets ----------------------------------
# Hashed HERE, on this side, from the very files that will be uploaded. The
# alternative - trusting a .sha256 file that came along beside them - would make
# the check a formality: anything that could substitute the asset could
# substitute its checksum next to it. This way the hash in the exe and the bytes
# in the release are the same act.
$vmAssetFiles = @()
$imageSha = ''
$qemuSha = ''
if ($VmAssets) {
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
} elseif ($CheckOnly) {
  # Placeholders that cannot match anything. The exe built from them compiles,
  # stamps and extracts, and refuses to install - which is exactly what a
  # compile check should produce.
  Warn "-CheckOnly: stamping placeholder checksums. The installer will NOT be usable."
  $imageSha = ('0' * 64)
  $qemuSha  = ('0' * 64)
} else {
  Fail "no -VmAssets. The installer embeds the SHA-256 of the guest image and of
          QEMU, so it cannot be built without them - an exe that cannot verify
          what it downloads is worse than no exe.

          Build the two assets once, on a machine with /dev/kvm:
            sudo vm/build-image.sh
            vm/trim-qemu.sh --from <extracted qemu>
          then point at the directory they landed in:
            .\tools\build-release.ps1 -Version $Version -VmAssets <dir>

          To check only that this still compiles:  -CheckOnly"
}

# The URLs the installer will fetch from. They point at the release this build
# is FOR, which is why the exe has to be rebuilt per version rather than reused:
# an installer stamped with last release's URL would download last release's
# image and then fail its own checksum.
$assetBase = "https://github.com/$Slug/releases/download/$Version"

# The icon, drawn fresh. Both exes carry it, and the desktop shortcut shows it.
$icon = Join-Path $dist 'canable.ico'
& (Join-Path $PSScriptRoot 'make-icon.ps1') -Out $icon
if (-not (Test-Path -LiteralPath $icon)) { Fail "make-icon.ps1 produced no icon" }

function Stamp-Source([string]$name) {
  # Every __PLACEHOLDER__ replaced, into a staged copy beside dist\, so the
  # tracked source never carries a version.
  $src = Join-Path $PSScriptRoot $name
  $staged = Join-Path $dist ($name -replace '\.cs$', '.stamped.cs')
  (Get-Content -LiteralPath $src -Raw).
    Replace('__VERSION__',   $Version).
    Replace('__COMMIT__',    $commit).
    Replace('__IMAGE_URL__', "$assetBase/bench.qcow2").
    Replace('__IMAGE_SHA__', $imageSha).
    Replace('__QEMU_URL__',  "$assetBase/qemu.zip").
    Replace('__QEMU_SHA__',  $qemuSha) | Set-Content -LiteralPath $staged -Encoding UTF8
  return $staged
}

$common = Stamp-Source 'BenchCommon.cs'

function Compile([string]$outName, [string[]]$sources, [string[]]$references, [string]$resource) {
  $out = Join-Path $dist $outName
  Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
  # /target:winexe for both: a double-click opens a window and no console. Their
  # --version and --help borrow the parent's console when run from one.
  $cscArgs = @('/nologo', '/target:winexe', '/platform:anycpu', '/optimize+',
               "/out:$out", "/win32icon:$icon")
  if ($resource) {
    # /resource: the ZIP becomes a manifest resource named payload.zip, which is
    # the name Installer.Extract asks for. Keep the two in step.
    $cscArgs += "/resource:$resource,payload.zip"
  }
  foreach ($r in $references) { $cscArgs += "/reference:$r" }
  $cscArgs += $sources
  & $csc @cscArgs
  if ($LASTEXITCODE -ne 0) { Fail "compile of $outName failed" }
  Ok "$out ($([math]::Round((Get-Item $out).Length / 1KB)) KB)"
  return $out
}

# 1. The app. It goes INTO the payload, so it is built first.
$appSrc = Stamp-Source 'BenchApp.cs'
$app = Compile 'canable-bench.exe' @($common, $appSrc) `
         @('System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll', 'System.Management.dll') $null

$archive = [System.IO.Compression.ZipFile]::Open($zip, [System.IO.Compression.ZipArchiveMode]::Update)
try {
  [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $app, 'canable-bench.exe',
      [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
} finally { $archive.Dispose() }
Ok "canable-bench.exe added to the payload ($([math]::Round((Get-Item $zip).Length / 1KB)) KB)"

# 2. The installer, carrying the payload.
$installerSrc = Stamp-Source 'BenchInstaller.cs'
$exe = Compile 'canable-bench-setup.exe' @($common, $installerSrc) `
         @('System.dll', 'System.Core.dll', 'System.Net.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll',
           'System.IO.Compression.dll', 'System.IO.Compression.FileSystem.dll') $zip

Remove-Item -LiteralPath $common, $appSrc, $installerSrc -Force -ErrorAction SilentlyContinue

# ------------------------------------------------------------ smoke test ----
Head "smoke test"

# --version proves each assembly loads, the stamp took, and (because the resource
# is embedded in the same file) that the installer is not truncated. Piped, so
# PowerShell waits for a windowed exe and captures what it writes.
foreach ($built in @($app, $exe)) {
  $reported = (& $built --version | Out-String).Trim()
  if ($LASTEXITCODE -ne 0) { Fail "$(Split-Path -Leaf $built) did not run: $reported" }
  if ($reported -notmatch [regex]::Escape($Version)) { Fail "version stamp did not take in $(Split-Path -Leaf $built): $reported" }
  Ok "$(Split-Path -Leaf $built): $reported"
}
# --help is the one place the stamped text is visible without running an install,
# so it is worth checking every placeholder really got substituted. An exe built
# from an unsubstituted template compiles and runs perfectly well, and then fails
# an install several minutes in with a message about a checksum.
$help = (& $exe --help | Out-String)
if ($help -match '__[A-Z_]+__') { Fail "the installer has an unsubstituted __TEMPLATE__ in it" }
if ($help -notmatch 'no Hyper-V, no administrator') { Fail "the installer's help text is not the one this build expects" }
Ok "help text stamped, asset checksums embedded"

# Unpack into a scratch directory and confirm the bench really came out whole.
$probe = Join-Path ([System.IO.Path]::GetTempPath()) ("canable-bench-probe-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
  & $exe --extract-only --dir $probe | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "--extract-only failed" }
  foreach ($need in @('run-bench.ps1', 'install-vscode.ps1', 'canable-bench.exe', 'lib\Benchd.ps1',
                      'guest\bench-up.sh', 'guest\natives.sh', 'guest\benchd.py', 'guest\run-robot.sh',
                      'guest\BenchDS.java', 'guest\TunerServer.java',
                      'vm\start-vm.ps1', 'vm\can-relay.ps1', 'vscode-ext\extension.js')) {
    if (-not (Test-Path -LiteralPath (Join-Path $probe $need))) { Fail "extracted bench is missing $need" }
  }
  # The one thing a Windows ZIP round-trip is most likely to have broken.
  $shebang = [System.IO.File]::ReadAllBytes((Join-Path $probe 'guest\bench-up.sh'))[0..40]
  if ($shebang -contains 13) { Fail "guest\bench-up.sh came out with CRLF line endings - the guest will not run it" }
  # And the app that came out of the payload runs.
  $inner = (& (Join-Path $probe 'canable-bench.exe') --version | Out-String).Trim()
  if ($inner -notmatch [regex]::Escape($Version)) { Fail "the canable-bench.exe inside the payload did not run: $inner" }
  Ok "extracted cleanly, shell scripts are LF, the unpacked app runs"
} finally {
  Remove-Item -LiteralPath $probe -Recurse -Force -ErrorAction SilentlyContinue
}

Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue

# ----------------------------------------------------------- release notes --
# Written on every build, not just a publish, so that CI can hand the same file
# to `gh release create --notes-file` instead of keeping a second copy of this
# text in the workflow.
$notes = Join-Path $dist 'release-notes.md'
@"
Download **canable-bench-setup.exe** below and run it. A window asks where to
install (``%USERPROFILE%\canable-bench`` by default), which robot project you are
on, and whether to put **CANable Bench** on your desktop and Start menu and add
the CAN commands to WPILib's VS Code. It fetches the Linux guest, and you are
done: open CANable Bench, plug the CANable in, press **Run robot code**.

**Nothing is installed system-wide and nothing is elevated.** No WSL, no Hyper-V,
no driver, no service, no administrator at any point - which is the whole reason
this exists. The bench runs inside a Linux guest under QEMU in pure software
emulation, and the CANable stays a COM port on Windows' own in-box driver. Enable,
the OpMode list, the live log and the gamepads open in your browser; the app has
the Stop button and manages the guest. No terminal.

The installer is **not code-signed**, so Windows will show *"Windows protected
your PC"*. Click **More info** then **Run anyway**. If your machine refuses it
outright instead, that is a policy block rather than SmartScreen - SETUP.md has
how to tell an AppLocker block from antivirus, and what to do about each.

### Before you run it

- 64-bit Windows 10 or 11
- about 2 GB of free disk
- WPILib installed, and a robot project that builds
- an **slcan-firmware** CANable (``16d0:117e``), which Windows shows as a COM
  port. A candleLight/gs_usb adapter cannot work here: it is a raw USB device
  with no serial interface, so reaching it needs a driver, and a driver needs the
  administrator this edition does without.

### What it downloads, once

- ``bench.qcow2`` - the Linux guest, about 800 MB
- ``qemu.zip`` - a trimmed QEMU, about 40 MB

Both are checked against a SHA-256 built into the exe, so a truncated or
substituted download stops rather than becoming a guest that behaves oddly. For a
room with no internet, put the two files on a memory stick and tick the offline
option in the installer (or pass ``--assets D:\`` to ``--unattended``).

### What to expect

About a minute to boot the guest, and roughly a minute per session after that.
The **first** run on a new project spends about ten more minutes extracting that
project's Linux libraries on an emulated CPU; later runs skip it, and the guest is
left running between sessions so a lesson pays it once.

Full instructions, wiring, measurements and troubleshooting: [SETUP.md](https://github.com/JosephTLockwood/canable-bench/blob/main/SETUP.md)

Built from ``$commit``.
"@ | Set-Content -LiteralPath $notes -Encoding UTF8
Ok "release notes -> $notes"

# ----------------------------------------------------------------- ship -----
if ($CheckOnly) {
  # Deleted, not left lying about. It compiles, it runs, it prints a version, and
  # it will refuse to install anything because its checksums are sixty-four
  # zeroes - so the one thing it must never do is get mistaken for a release and
  # handed to somebody. The app is kept: it has no checksums in it and is what
  # a developer runs against a checkout.
  Remove-Item -LiteralPath $exe -Force -ErrorAction SilentlyContinue
  Write-Host ""
  Write-Host "########################################################" -ForegroundColor Green
  Write-Host "#  -CheckOnly: both compile, the payload is whole, and the"  -ForegroundColor Green
  Write-Host "#  installer has been deleted because it cannot verify a"    -ForegroundColor Green
  Write-Host "#  download. dist\canable-bench.exe is kept."                 -ForegroundColor Green
  Write-Host "#"                                                       -ForegroundColor Green
  Write-Host "#  For a real one, build the guest first (needs /dev/kvm):" -ForegroundColor Green
  Write-Host "#     sudo vm/build-image.sh"                            -ForegroundColor Green
  Write-Host "#     vm/trim-qemu.sh --from <extracted qemu>"           -ForegroundColor Green
  Write-Host "#     .\tools\build-release.ps1 -Version vX.Y.Z -VmAssets <dir>" -ForegroundColor Green
  Write-Host "########################################################" -ForegroundColor Green
  exit 0
}

if (-not $Publish) {
  Write-Host ""
  Write-Host "########################################################" -ForegroundColor Green
  Write-Host "#  built $exe"                                            -ForegroundColor Green
  Write-Host "#  and   $app"                                            -ForegroundColor Green
  if ($vmAssetFiles.Count) {
    Write-Host "#  and will upload bench.qcow2 and qemu.zip with it"     -ForegroundColor Green
  }
  Write-Host "#  publish it with:"                                      -ForegroundColor Green
  $pub = "#     .\tools\build-release.ps1 -Version $Version -Publish"
  if ($VmAssets) { $pub += " -VmAssets `"$VmAssets`"" }
  Write-Host $pub                                                       -ForegroundColor Green
  Write-Host "########################################################" -ForegroundColor Green
  exit 0
}

Head "publish"
# gh.exe by name, and then by full path. PowerShell resolves a bare `gh` to ANY
# file called gh on the PATH before it tries gh.exe, and a stray zero-byte
# C:\Windows\System32\gh - a mistyped redirect, most likely - made it fail with
# "Cannot run a document in the middle of a pipeline" on a machine where the
# GitHub CLI was installed and working from every other shell.
$ghCmd = Get-Command gh.exe -ErrorAction SilentlyContinue
if (-not $ghCmd) { Fail "gh.exe is not on PATH - install the GitHub CLI, or upload $exe by hand" }
$gh = $ghCmd.Source

# The same trap the -Dirty block documents for `git stash create`, and it bit
# here too: under $ErrorActionPreference='Stop', PowerShell 5.1 turns anything a
# native command writes to STDERR into a TERMINATING error. `gh release view` on
# a version that does not exist yet says "release not found" on stderr - the
# expected answer for every new release - and the script died on it. Every gh
# call below is checked by $LASTEXITCODE, which is the right test for a native
# command, so the preference is lowered for the rest of this section.
$ErrorActionPreference = 'Continue'
if ($Version -match 'dev') { Fail "refusing to publish '$Version'. Pass a real -Version, e.g. -Version v0.4.0" }
if ($CheckOnly) { Fail "-CheckOnly builds an exe with placeholder checksums. It cannot be published." }

# Order matters, and it is the one thing in this section worth getting right. The
# installer downloads bench.qcow2 and qemu.zip from THIS release, so those two
# have to be uploaded before anybody can run the exe that wants them - and the exe
# is what people see first. Uploading everything in one `gh` call makes the whole
# release appear at once instead of leaving a window in which the installer is
# downloadable and the thing it needs is not. The app is inside the installer
# and is not uploaded on its own.
$upload = @($exe) + $vmAssetFiles

& $gh release view $Version --repo $Slug 2>$null | Out-Null
if ($LASTEXITCODE -eq 0) {
  if (-not $Force) { Fail "release $Version already exists. Re-run with -Force to replace its assets." }
  Warn "replacing the assets on the existing $Version release"
  & $gh release upload $Version @upload --clobber --repo $Slug
  if ($LASTEXITCODE -ne 0) { Fail "upload failed" }
} else {
  & $gh release create $Version @upload --repo $Slug `
     --title "canable-bench $Version" --notes-file $notes
  if ($LASTEXITCODE -ne 0) { Fail "release create failed" }
}
Ok "published $Version"
& $gh release view $Version --repo $Slug --json url --jq .url
