#!/bin/bash
# Cuts a Windows QEMU build down to the two programs this bench runs and the
# files they actually load.
#
#   vm/trim-qemu.sh --from <extracted qemu dir> [--out DIR]
#
# Run it in WSL, where objdump can read PE headers. This is a BUILD tool: what it
# produces is published as a release asset, because 127 MB of DLLs has no business
# in a git repository.
#
# WHY TRIM AT ALL
#
# The upstream Windows build is about 1.2 GB, and almost none of it is for us. It
# carries emulators for thirty-odd architectures, a GTK user interface, SDL,
# OpenGL, Vulkan, a SPICE server, image and audio codecs - and this bench runs one
# architecture, headless, with no display and no sound. Every megabyte here is one
# a school PC downloads over a school connection before a student can do anything.
#
# The trim is not a guess about what looks unnecessary. It walks the DLL import
# graph from the two executables that are actually run and keeps exactly its
# closure; anything the emulator loads at runtime rather than by import (BIOS
# images, option ROMs) is named explicitly below, because an import walk cannot
# see those and a missing one is a VM that will not boot.
set -u

FROM=""
OUT="/opt/vmbuild/out/qemu"

while [ $# -gt 0 ]; do
  case "$1" in
    --from) FROM="${2:?--from needs a directory}"; shift 2 ;;
    --out)  OUT="${2:?--out needs a directory}"; shift 2 ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

ok()   { echo "   [ok]   $*"; }
info() { echo "   $*"; }
warn() { echo "   [warn] $*"; }
step() { echo ""; echo "== $*"; }
die()  { echo "" >&2; echo "   [FAIL] $*" >&2; exit 1; }

[ -n "$FROM" ] || die "say where the extracted QEMU is:  vm/trim-qemu.sh --from /opt/vmbuild/qemu

          Get one from the Windows installer, which is a self-extracting archive:
            curl -fLO https://qemu.weilnetz.de/w64/qemu-w64-setup-20260811.exe
            7z x -o/opt/vmbuild/qemu qemu-w64-setup-20260811.exe"
[ -d "$FROM" ] || die "no such directory: $FROM"
command -v objdump >/dev/null 2>&1 || die "objdump is missing: apt-get install -y binutils"

# The two programs the bench runs, and nothing else. qemu-img is here for one job
# - creating the copy-on-write overlay over the published image, once - and it is
# worth its few megabytes because without it a corrupted guest disk means
# downloading the whole image again instead of deleting one file.
KEEP_EXE="qemu-system-x86_64.exe qemu-img.exe"

step "walking the import graph"
for e in $KEEP_EXE; do
  [ -f "$FROM/$e" ] || die "$FROM/$e is missing - is that really an extracted QEMU?"
done

# Breadth-first over DLL imports. Names are matched case-insensitively against
# what is really in the directory, because PE import tables and Windows
# filesystems disagree about case and a literal match silently drops libraries.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ls -1 "$FROM" > "$WORK/present"
: > "$WORK/seen"
for e in $KEEP_EXE; do echo "$e" >> "$WORK/queue"; done

while [ -s "$WORK/queue" ]; do
  item="$(head -1 "$WORK/queue")"
  sed -i 1d "$WORK/queue"
  lower="$(echo "$item" | tr 'A-Z' 'a-z')"
  grep -qxF "$lower" "$WORK/seen" 2>/dev/null && continue
  echo "$lower" >> "$WORK/seen"
  # The real filename as it exists on disk, whatever case the import used.
  real="$(grep -ixF "$item" "$WORK/present" | head -1)"
  [ -n "$real" ] || continue   # a system DLL (kernel32, ws2_32...) - Windows has it
  objdump -p "$FROM/$real" 2>/dev/null | awk '/DLL Name:/ {print $3}' >> "$WORK/queue"
done

# Drop the entries that are not files here: those are Windows' own DLLs, which
# every machine already has and none of which may be redistributed anyway.
: > "$WORK/keep"
while read -r name; do
  real="$(grep -ixF "$name" "$WORK/present" | head -1)"
  [ -n "$real" ] && echo "$real" >> "$WORK/keep"
done < "$WORK/seen"
sort -u -o "$WORK/keep" "$WORK/keep"
ok "$(wc -l < "$WORK/keep") files in the closure"

step "copying"
rm -rf "$OUT"
mkdir -p "$OUT/share" || die "cannot create $OUT"
while read -r f; do
  cp -f "$FROM/$f" "$OUT/" || die "could not copy $f"
done < "$WORK/keep"

# Firmware and option ROMs, which the import walk above cannot see: QEMU opens
# these by name at runtime. Getting this list wrong is a guest that stops at the
# BIOS with nothing on the console to say why, so each entry says what needs it.
#
#   bios-256k.bin      the SeaBIOS the machine boots
#   vgabios-stdvga.bin loaded even under -vga none on some builds; a few hundred kB
#   kvmvapic.bin       the paravirtualised APIC the default machine type wires up
#   linuxboot_dma.bin  the option ROM used for -kernel style boots
#   efi-virtio.rom     virtio-net's boot ROM; the NIC is created with one attached
#   pvh.bin            used by some direct-boot paths
FIRMWARE="bios-256k.bin vgabios-stdvga.bin kvmvapic.bin linuxboot_dma.bin linuxboot.bin efi-virtio.rom pvh.bin"
SHARE_SRC="$FROM/share"
[ -d "$SHARE_SRC" ] || die "no share/ directory in $FROM"
missing=""
for f in $FIRMWARE; do
  if [ -f "$SHARE_SRC/$f" ]; then
    cp -f "$SHARE_SRC/$f" "$OUT/share/"
  else
    missing="$missing $f"
  fi
done
[ -z "$missing" ] || warn "not found in share/ (may be fine on this build):$missing"

# The licences travel with the binaries. QEMU is GPL-2.0 and redistributing it
# without them is not an oversight anybody should have to discover later.
for f in COPYING COPYING.LIB VERSION README.rst; do
  [ -f "$FROM/$f" ] && cp -f "$FROM/$f" "$OUT/"
done

step "result"
SIZE_MB=$(( $(du -sb "$OUT" | cut -f1) / 1024 / 1024 ))
FILES=$(find "$OUT" -type f | wc -l)

# A ZIP, not a tar.gz, and the reason is entirely about the other end. The
# installer that unpacks this is a single .NET Framework executable built with the
# compiler that ships in Windows, and System.IO.Compression.ZipFile is in that
# framework while tar is not - so a tarball would mean hand-writing a tar reader
# inside the installer, or shipping a second tool to unpack the tool. Deflate on
# already-compressed DLLs costs a few megabytes over gzip and buys a format both
# ends already speak.
#
# Written with python3's zipfile rather than the `zip` command, which is not
# installed on a default Ubuntu and would be one more thing to require of anyone
# rebuilding this.
ZIP="$(dirname "$OUT")/$(basename "$OUT").zip"
rm -f "$ZIP"
python3 - "$OUT" "$ZIP" <<'PY' || die "could not pack the trimmed tree"
import os, sys, zipfile
src, dst = sys.argv[1], sys.argv[2]
root = os.path.basename(src)
with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
    for base, _dirs, files in os.walk(src):
        for name in files:
            full = os.path.join(base, name)
            # Stored with the tree's own name at the top, so unpacking it beside
            # start-vm.ps1 produces vm\qemu\qemu-system-x86_64.exe with no
            # guessing about strip-components on either side.
            z.write(full, os.path.join(root, os.path.relpath(full, src)))
PY
ZIP_MB=$(( $(stat -c %s "$ZIP") / 1024 / 1024 ))
SHA="$(sha256sum "$ZIP" | cut -d' ' -f1)"
echo "$SHA  $(basename "$ZIP")" > "$ZIP.sha256"
ok "$FILES files, ${SIZE_MB} MB unpacked, ${ZIP_MB} MB packed"
echo "   tree    $OUT"
echo "   archive $ZIP"
echo "   sha256  $SHA"
echo ""
echo "   From Windows, put the tree at vm\\qemu beside start-vm.ps1."
