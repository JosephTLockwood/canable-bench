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
  [switch]$Force
)
$ErrorActionPreference = 'Stop'
$Repo = Split-Path -Parent $PSScriptRoot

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
  $tree = (git -C $Repo stash create)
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
# vm/ is excluded for a different reason: it is not finished. Right now it holds
# only the prototype that proved the QEMU bench works, complete with absolute
# paths from the session that produced it, and shipping that to a student bench
# would be shipping scripts that cannot run. When the school-computer edition has
# its own installer this needs a rule of its own rather than a wider net here.
git -C $Repo archive --format=zip --output="$zip" $tree `
    ':(exclude)tools' ':(exclude).github' ':(exclude)dist' ':(exclude)vm'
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
                    'wsl/run-robot.sh', 'wsl/BenchDS.java', 'wsl/TunerServer.java')) {
  if ($names -notcontains $need) { Fail "payload is missing $need - check the archive excludes" }
}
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

$src    = Join-Path $PSScriptRoot 'BenchInstaller.cs'
$staged = Join-Path $dist 'BenchInstaller.stamped.cs'
(Get-Content -LiteralPath $src -Raw).
  Replace('__VERSION__', $Version).
  Replace('__COMMIT__',  $commit) | Set-Content -LiteralPath $staged -Encoding UTF8

$exe = Join-Path $dist 'canable-bench-setup.exe'
Remove-Item -LiteralPath $exe -Force -ErrorAction SilentlyContinue

# /resource: the ZIP becomes a manifest resource named payload.zip, which is the
# name Installer.Extract asks for. Keep the two in step.
& $csc /nologo /target:exe /platform:anycpu /optimize+ `
       "/out:$exe" `
       "/resource:$zip,payload.zip" `
       /reference:System.dll `
       /reference:System.IO.Compression.dll `
       /reference:System.IO.Compression.FileSystem.dll `
       /reference:System.Windows.Forms.dll `
       "$staged"
if ($LASTEXITCODE -ne 0) { Fail "compile failed" }
Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue

$size = [math]::Round((Get-Item $exe).Length / 1KB)
Ok "$exe ($size KB)"

# ------------------------------------------------------------ smoke test ----
Head "smoke test"

# --version proves the assembly loads, the stamp took, and (because the resource
# is embedded in the same file) that the exe is not truncated. Cheap, and it has
# caught a bad /resource path before now.
$reported = (& $exe --version 2>&1 | Out-String).Trim()
if ($LASTEXITCODE -ne 0) { Fail "the built exe did not run: $reported" }
if ($reported -notmatch [regex]::Escape($Version)) { Fail "version stamp did not take: $reported" }
Ok $reported

# Unpack into a scratch directory and confirm the bench really came out whole.
$probe = Join-Path ([System.IO.Path]::GetTempPath()) ("canable-bench-probe-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
  & $exe --extract-only --dir $probe | Out-Null
  if ($LASTEXITCODE -ne 0) { Fail "--extract-only failed" }
  foreach ($need in @('setup.ps1', 'run-bench.ps1', 'wsl\setup.sh', 'lib\Usb.ps1',
                      'wsl\run-robot.sh', 'wsl\BenchDS.java', 'wsl\TunerServer.java')) {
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
@"
Download **canable-bench-setup.exe** below and run it. It unpacks the bench to
``%USERPROFILE%\canable-bench`` and runs the one-time setup against your robot
project - picking one with a file dialog if you did not start from inside it.

The executable is **not code-signed**, so Windows will show *"Windows protected
your PC"*. Click **More info** then **Run anyway**. If you would rather not,
clone the repository and run ``setup.ps1`` instead; it does exactly the same work.

### Before you run it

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
  Write-Host "#  publish it with:"                                      -ForegroundColor Green
  Write-Host "#     .\tools\build-release.ps1 -Version $Version -Publish" -ForegroundColor Green
  Write-Host "########################################################" -ForegroundColor Green
  exit 0
}

Head "publish"
if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { Fail "gh is not on PATH - install the GitHub CLI, or upload $exe by hand" }
if ($Version -match 'dev') { Fail "refusing to publish '$Version'. Pass a real -Version, e.g. -Version v0.3.0" }

gh release view $Version --repo JosephTLockwood/canable-bench 2>$null | Out-Null
if ($LASTEXITCODE -eq 0) {
  if (-not $Force) { Fail "release $Version already exists. Re-run with -Force to replace its assets." }
  Warn "replacing the asset on the existing $Version release"
  gh release upload $Version $exe --clobber --repo JosephTLockwood/canable-bench
  if ($LASTEXITCODE -ne 0) { Fail "upload failed" }
} else {
  gh release create $Version $exe --repo JosephTLockwood/canable-bench `
     --title "canable-bench $Version" --notes-file $notes
  if ($LASTEXITCODE -ne 0) { Fail "release create failed" }
}
Ok "published $Version"
gh release view $Version --repo JosephTLockwood/canable-bench --json url --jq .url
