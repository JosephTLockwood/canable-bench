<#
.SYNOPSIS
  Adds "CAN Simulate Robot Code" to WPILib's VS Code.

.DESCRIPTION
  Puts a small extension into WPILib's VS Code so the bench can be run from the
  Command Palette:

    Ctrl+Shift+P  ->  WPILib: CAN Simulate Robot Code

  The installer runs this for you, and CANable Bench runs it again from
  Tools > Add the CAN commands to VS Code - which is what to do after a WPILib
  upgrade. From a terminal:

    C:\path\to\canable-bench\install-vscode.ps1

  Safe to re-run - it replaces whatever it installed last time. Exit codes are
  part of the contract with the two programs that call it: 0 done, 1 failed,
  2 VS Code is running, 3 no WPILib VS Code found.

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
$Source     = Join-Path $Bench 'vscode-ext'

Head "VS Code integration"

if (-not (Test-Path -LiteralPath $Source)) {
  Fail "no vscode-ext folder at $Source - the bench checkout is incomplete."
}

# The version comes from the extension's own package.json, never from a copy of
# it kept here. A hardcoded one drifts silently at the next bump, and then the
# folder name and the manifest entry both claim a version that the package.json
# inside that very folder contradicts. VS Code resolves that disagreement by
# ignoring the extension, which looks exactly like the install not having run.
$ExtVersion = (ConvertFrom-Json -InputObject (
                 Get-Content -LiteralPath (Join-Path $Source 'package.json') -Raw -Encoding UTF8)).version
if (-not $ExtVersion) { Fail "vscode-ext\package.json has no version field." }
$ExtFolder  = "$ExtId-$ExtVersion"
# Exit codes, because the installer and the app call this and act on them:
#   0  installed (or uninstalled)
#   1  something went wrong
#   2  VS Code is running - close it and try again
#   3  no WPILib VS Code found under -WpilibRoot
if (-not (Test-Path -LiteralPath $WpilibRoot)) {
  Warn "no WPILib installation found at $WpilibRoot"
  Say  "Nothing to do. The bench still runs from CANable Bench, or run-bench.ps1 in a terminal."
  exit 3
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
  exit 3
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
if (@(Get-Process -Name 'Code' -ErrorAction SilentlyContinue).Count -gt 0) {
  Warn "VS Code is running. Close it completely, then run this again."
  Say  ""
  Say  "Nothing has been changed."
  Say  ""
  Say  "This refuses to work on a live editor rather than half-working. Installing"
  Say  "means removing whatever version is there before writing the new one, and"
  Say  "the extension list cannot be edited underneath a running VS Code - it owns"
  Say  "that file and rewrites it from memory. Doing only the first half would"
  Say  "leave the list pointing at a folder that no longer exists, which is a worse"
  Say  "state than the one you started in."
  exit 2
}

function Read-JsonEntries([string]$text) {
  <#
    Parse a JSON array into a PowerShell array you can actually count.

    Windows PowerShell 5.1's ConvertFrom-Json writes an array to the pipeline
    WITHOUT enumerating it, so `@(ConvertFrom-Json ...)` is a ONE-element array
    holding the entire list, whatever the real entry count is. -InputObject does
    not change that; nothing about how the call is written does. Only iterating
    the result does. (PowerShell 6+ enumerates instead, and grew -NoEnumerate to
    opt back out, so the foreach below is the one spelling correct on both.)

    Getting this wrong does not throw. It silently treats the whole existing
    extension list as a single entry, and the rewrite then nests it one level
    deeper: a valid JSON document and a worthless manifest.

    Callers wrap this in @(...), so it returns the items UNROLLED - a plain
    `return $out`, not `return ,$out`. The comma form preserves the array as a
    single pipeline object, which puts back exactly the one-element-array bug
    this function exists to remove.
  #>
  $parsed = ConvertFrom-Json -InputObject $text
  $out = @()
  foreach ($item in $parsed) { $out += $item }
  return $out
}

function Remove-StaleExtensionFolders([string]$extDir, [string]$keepFolder) {
  # Delete every version of ours except the one the manifest now points at, so an
  # upgrade cannot leave two folders both claiming the same commands. Only ever
  # called AFTER a manifest write has been verified on disk - see the note in the
  # install loop for why that order is not negotiable.
  Get-ChildItem -LiteralPath $extDir -Directory -Filter "$ExtId-*" -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -ne $keepFolder } |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
}

function Clear-ObsoleteMarks([string]$extDir) {
  <#
    VS Code keeps a .obsolete map of extension folders it has decided to ignore
    and delete when it next gets the chance. A folder named in there is skipped
    even when it exists AND is correctly registered in extensions.json - so
    reinstalling a version that was previously marked obsolete gets you an
    extension that never loads and no message saying why.

    Only our own keys are removed. Everything else in that file is some other
    extension's pending removal and none of our business.
  #>
  $obs = Join-Path $extDir '.obsolete'
  if (-not (Test-Path -LiteralPath $obs)) { return }
  try {
    $raw = Get-Content -LiteralPath $obs -Raw -Encoding UTF8
    if (-not $raw -or -not $raw.Trim()) { return }
    $map     = ConvertFrom-Json -InputObject $raw
    $keep    = [ordered]@{}
    $dropped = 0
    foreach ($prop in $map.PSObject.Properties) {
      if ($prop.Name -like "$ExtId-*") { $dropped++ } else { $keep[$prop.Name] = $prop.Value }
    }
    if ($dropped -eq 0) { return }
    if ($keep.Count -eq 0) {
      Remove-Item -LiteralPath $obs -Force
    } else {
      [IO.File]::WriteAllText($obs, (ConvertTo-Json -InputObject $keep -Depth 5 -Compress),
                              (New-Object Text.UTF8Encoding($false)))
    }
  } catch {
    Warn "could not clear .obsolete in $extDir"
    Warn "  $($_.Exception.Message)"
  }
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
    $entries = @(Read-JsonEntries $raw)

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
    $check = @(Read-JsonEntries (Get-Content -LiteralPath $manifest -Raw -Encoding UTF8))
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

  # ORDER MATTERS HERE, and it is the opposite of the obvious one.
  #
  # This used to delete our old folders first, before touching the manifest. When
  # the manifest update then failed and restored the file, the restored file
  # still listed the version whose folder had just been deleted - an entry
  # pointing at nothing. VS Code does not skip those quietly; it can take out
  # extension loading for the entire install. That is how a run whose every
  # message said "restored it unchanged" ended with Git and every other
  # extension gone.
  #
  # So: write the new folder, register it, and only once the manifest is verified
  # on disk delete the versions it no longer mentions. Every failure in between
  # leaves the OLD folder and the OLD entry agreeing with each other - a working
  # editor running a stale extension, which is the one outcome here that is never
  # worse than having done nothing.
  if ($Uninstall) {
    if (Update-ExtensionsManifest $extDir $ExtFolder $true) {
      Remove-StaleExtensionFolders $extDir $null
      Ok "removed from WPILib $year"
    } else {
      Warn "could not update the extension list for WPILib $year - left as it was"
      Say  "  Close VS Code completely and run this again."
    }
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

  # Undo any standing "ignore this folder" mark before registering it, or the
  # registration is honoured and the extension still never loads.
  Clear-ObsoleteMarks $extDir

  $reg = Update-ExtensionsManifest $extDir $ExtFolder $false
  if ($reg) {
    Remove-StaleExtensionFolders $extDir $ExtFolder
    Ok "installed and registered in WPILib $year"
  } else {
    Warn "files copied into WPILib $year, but the manifest was not updated"
    Warn "whatever version was registered before is still registered and still"
    Warn "on disk, so the editor is no worse off. Close VS Code completely and"
    Warn "run this again."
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
Say "    WPILib: CAN Simulate Robot Code                        run on real hardware"
Say "    WPILib: CAN Bench: Tuner X only (no robot code...)      Tuner X, bus armed"
Say "    WPILib: CAN Bench: Verify the rig (no driver station...)  the smoke test"
Say ""
Say "Each opens CANable Bench and starts that run; its Stop button is the clean stop."
