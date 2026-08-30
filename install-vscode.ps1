<#
.SYNOPSIS
  Adds "CAN Simulate Robot Code" to WPILib's VS Code.

.DESCRIPTION
  Puts a small extension into WPILib's VS Code so the bench can be run from the
  Command Palette instead of a terminal:

    Ctrl+Shift+P  ->  WPILib: CAN Simulate Robot Code

  setup.ps1 calls this. Run it again yourself after a WPILib upgrade:

    C:\path\to\canable-bench\install-vscode.ps1

  Safe to re-run - it replaces whatever it installed last time.

  WHY IT HAS TO BE RE-RUN AFTER A WPILIB UPGRADE

  WPILib ships VS Code in PORTABLE mode, so extensions live inside the WPILib
  install itself - C:\Users\Public\wpilib\<year>\vscode\data\extensions - rather
  than in your user profile. A new WPILib year is a new, empty extensions folder.
  That is the price of this being installable at all without a marketplace
  publish, and it is why this is its own script rather than buried in setup.

  It touches WPILib's VS Code and nothing else, by request. If you use another
  editor, run the bench from a terminal as before; nothing about run-bench.ps1
  changes.
#>
[CmdletBinding()]
param(
  # Where to look for WPILib installs. Only overridden for testing.
  [string]$WpilibRoot = 'C:\Users\Public\wpilib',
  # Remove the extension instead of installing it.
  [switch]$Uninstall
)
$ErrorActionPreference = 'Stop'
$Bench = $PSScriptRoot

function Say  ($m) { Write-Host "   $m" }
function Ok   ($m) { Write-Host "   [ok]   $m" -ForegroundColor Green }
function Warn ($m) { Write-Host "   [warn] $m" -ForegroundColor Yellow }
function Fail ($m) { Write-Host "   [FAIL] $m" -ForegroundColor Red; exit 1 }
function Head ($m) { Write-Host ""; Write-Host "== $m" -ForegroundColor Cyan }

$ExtId      = 'canable-bench.canable-bench'
$ExtVersion = '0.1.0'
$ExtFolder  = "$ExtId-$ExtVersion"
$Source     = Join-Path $Bench 'vscode-ext'

Head "VS Code integration"

if (-not (Test-Path -LiteralPath $Source)) {
  Fail "no vscode-ext folder at $Source - the bench checkout is incomplete."
}
if (-not (Test-Path -LiteralPath $WpilibRoot)) {
  Warn "no WPILib installation found at $WpilibRoot"
  Say  "Nothing to do. Run the bench from a terminal:  $Bench\run-bench.ps1"
  exit 0
}

# One extensions directory per installed WPILib year. Install into all of them:
# a student may open any year's VS Code, and an extension that is only in the one
# you happened to have open last is worse than none, because it looks broken.
$extDirs = @(Get-ChildItem -LiteralPath $WpilibRoot -Directory -ErrorAction SilentlyContinue |
             ForEach-Object { Join-Path $_.FullName 'vscode\data\extensions' } |
             Where-Object { Test-Path -LiteralPath $_ })
if ($extDirs.Count -eq 0) {
  Warn "found $WpilibRoot but no <year>\vscode\data\extensions inside it"
  Say  "Is this a WPILib install with its own VS Code? Nothing to do."
  exit 0
}

# A running VS Code owns extensions.json and rewrites it whenever it feels like
# it. Editing the file underneath a live editor is a straight race: reads come
# back half-written, and a write of ours can be discarded a second later. So we
# do NOT touch the manifest while VS Code is up - the files still get copied,
# which is the part that matters, and the registration is left for a re-run.
#
# This used to be only a warning, and the result was a run full of alarming
# "could not update ... restored it unchanged" messages that made a working
# install look broken. The guard did protect the file every time; it just should
# never have been asked to.
$vscodeRunning = (@(Get-Process -Name 'Code' -ErrorAction SilentlyContinue).Count -gt 0)
if ($vscodeRunning) {
  Warn "VS Code is running, so the extension list will not be edited."
  Say  "The extension files will still be installed. To finish:"
  Say  "    1. close VS Code completely"
  Say  "    2. run this script again"
  Say  ""
  Say  "In practice VS Code often picks a new extension folder up on its own and"
  Say  "records it for you, so check the Command Palette first - you may be done."
  Say  ""
}

function Update-ExtensionsManifest([string]$extDir, [string]$folderName, [bool]$remove) {
  <#
    Add or remove our entry in extensions.json.

    VS Code keeps this file as its record of what is installed. Dropping a folder
    in is usually enough on its own - it rescans - but on the versions that trust
    the manifest, an unregistered folder is simply ignored, and the symptom is a
    command that never appears with nothing anywhere saying why.

    Everything here is done against a BACKUP and validated before it is kept.
    This file is load-bearing for the editor: a malformed one can stop every
    extension loading, so the failure mode of being clever here is somebody's IDE,
    not ours.
  #>
  $manifest = Join-Path $extDir 'extensions.json'
  if (-not (Test-Path -LiteralPath $manifest)) {
    # No manifest at all means this VS Code scans the directory, which is the
    # case we do not need to do anything about.
    return $true
  }
  $backup = "$manifest.canable-backup"
  try {
    Copy-Item -LiteralPath $manifest -Destination $backup -Force
    $raw = Get-Content -LiteralPath $manifest -Raw -Encoding UTF8
    # -InputObject, NOT a pipeline. PowerShell 5.1's ConvertFrom-Json emits an
    # array WITHOUT enumerating it, so `@($raw | ConvertFrom-Json)` yields one
    # element - the whole array as a single object - and every entry downstream
    # is then silently wrong. The count check at the end of this function caught
    # exactly that during development, which is the reason it is there.
    $entries = @(ConvertFrom-Json -InputObject $raw)

    # Drop any entry of ours, whatever version, so this is idempotent and so an
    # upgrade cannot leave two.
    $kept = @($entries | Where-Object { $_.identifier.id -ne $ExtId })

    if (-not $remove) {
      $full = Join-Path $extDir $folderName
      # VS Code's URI shape, copied field for field from a real entry. `path` is
      # /c:/... and `external` is percent-encoded; getting either wrong makes the
      # entry parse but point nowhere.
      $fwd = $full -replace '\\', '/'
      $loc = [pscustomobject]@{
        '$mid'   = 1
        fsPath   = $full
        '_sep'   = 1
        external = 'file:///' + ($fwd -replace '^([A-Za-z]):', '$1%3A')
        path     = '/' + $fwd
        scheme   = 'file'
      }
      $entry = [pscustomobject]@{
        identifier       = [pscustomobject]@{ id = $ExtId }
        version          = $ExtVersion
        location         = $loc
        relativeLocation = $folderName
        metadata         = [pscustomobject]@{
          installedTimestamp   = [int64](([datetime]::UtcNow - [datetime]'1970-01-01').TotalMilliseconds)
          pinned               = $true
          source               = 'vsix'
          updated              = $false
          private              = $false
          isPreReleaseVersion  = $false
          hasPreReleaseVersion = $false
        }
      }
      $kept = @($kept) + @($entry)
    }

    # -Depth is not optional. PowerShell 5.1 defaults to 2 and would render the
    # nested location object as the literal string "System.Object", which is a
    # perfectly valid JSON string and a completely broken manifest.
    $json = ConvertTo-Json -InputObject @($kept) -Depth 12
    # No BOM: written by .NET rather than Out-File, which would add one.
    [IO.File]::WriteAllText($manifest, $json, (New-Object Text.UTF8Encoding($false)))

    # Prove it still parses, and still holds everything it held before, before
    # letting the backup go.
    $check = @(ConvertFrom-Json -InputObject (Get-Content -LiteralPath $manifest -Raw -Encoding UTF8))
    $expected = $kept.Count
    if ($check.Count -ne $expected) { throw "re-read gave $($check.Count) entries, expected $expected" }
    Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
    return $true
  } catch {
    if (Test-Path -LiteralPath $backup) {
      Copy-Item -LiteralPath $backup -Destination $manifest -Force
      Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
    }
    Warn "could not update $manifest - restored it unchanged"
    Warn "  $($_.Exception.Message)"
    return $false
  }
}

$installed = 0
foreach ($extDir in $extDirs) {
  # <root>\<year>\vscode\data\extensions -> <year>. Four levels up, not three;
  # three lands on "vscode" and every install reports the same name.
  $year = Split-Path (Split-Path (Split-Path (Split-Path $extDir -Parent) -Parent) -Parent) -Leaf
  $target = Join-Path $extDir $ExtFolder

  # Clear out every version of ours first, so an upgrade cannot leave two folders
  # both claiming the same commands.
  Get-ChildItem -LiteralPath $extDir -Directory -Filter "$ExtId-*" -ErrorAction SilentlyContinue |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }

  if ($Uninstall) {
    if (-not $vscodeRunning) { [void](Update-ExtensionsManifest $extDir $ExtFolder $true) }
    Ok "removed from WPILib $year"
    continue
  }

  try {
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $Source 'package.json')  -Destination $target -Force
    Copy-Item -LiteralPath (Join-Path $Source 'extension.js')  -Destination $target -Force
    # Where the bench is, recorded at install time. The extension reads this
    # unless canableBench.path overrides it - which is what makes the extension
    # work without the student ever typing a path.
    [IO.File]::WriteAllText((Join-Path $target 'bench-path.txt'), $Bench,
                            (New-Object Text.UTF8Encoding($false)))
  } catch {
    Warn "could not write into $extDir"
    Warn "  $($_.Exception.Message)"
    continue
  }

  if ($vscodeRunning) {
    Ok "files installed into WPILib $year (extension list left alone)"
  } else {
    $reg = Update-ExtensionsManifest $extDir $ExtFolder $false
    if ($reg) {
      Ok "installed and registered in WPILib $year"
    } else {
      Warn "files copied into WPILib $year, but the manifest was not updated"
      Warn "VS Code may still find it by scanning; if the command does not appear,"
      Warn "that is why."
    }
  }
  $installed++
}

Write-Host ""
if ($Uninstall) {
  Ok "uninstalled. Restart VS Code."
  exit 0
}
if ($installed -eq 0) {
  Fail "nothing was installed - see the messages above."
}
Ok "restart VS Code, then: Ctrl+Shift+P"
Say ""
Say "    WPILib: CAN Simulate Robot Code                    run against real hardware"
Say "    WPILib: CAN Simulate Robot Code (with controller)  ...and stream your pad in"
Say "    WPILib: CAN Bench: Verify the rig (no GUI, no motion)"
Say ""
Say "Ctrl-C in that terminal is the clean way to stop the robot."
