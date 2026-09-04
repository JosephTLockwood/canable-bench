#!/bin/bash
# One-time WSL setup for the CANable bench. Run as root.
#   setup.sh                 full setup
#   setup.sh --natives-only  just refresh the CTRE hardware natives
#
# Idempotent: safe to re-run.
set -u

# Two separate paths, because the bench is its own project and lives outside the
# robot code:
#   PROJECT_WIN - the student's robot project (vendordeps live here)
#   BENCH_WIN   - this harness (prebuilt kernel modules and wsl/*.sh live here)
# Neither has a default. There used to be one pointing at the machine this was
# written on, which on anyone else's computer meant setup failed naming a
# stranger's home directory - or, worse on a shared image, silently found a
# different checkout. Both callers always pass them.
PROJECT_WIN="${PROJECT_WIN:-}"
BENCH_WIN="${BENCH_WIN:-}"
[ -n "$PROJECT_WIN" ] || { echo "   [FAIL] PROJECT_WIN is not set. Run setup.ps1 rather than this script directly." >&2; exit 1; }
# BENCH_WIN is required for a FULL setup and not for --natives-only, and the
# difference is not a relaxation: fetch_natives reads a version out of
# $PROJECT_WIN's vendordep and downloads two zips from CTRE, and never touches
# $BENCH_WIN at all. Demanding it anyway made the natives refresh impossible in
# the QEMU guest, where there is no canable-bench checkout to point at - the wsl/
# scripts are baked into the image at /opt/bench and there is no /mnt/c for a
# source tree to live on. A gate that guards nothing on the path it is blocking
# is not caution, it is a false requirement.
NATIVES_ONLY=0
[ "${1:-}" = "--natives-only" ] && NATIVES_ONLY=1
if [ "$NATIVES_ONLY" = "0" ]; then
  [ -n "$BENCH_WIN" ] || { echo "   [FAIL] BENCH_WIN is not set. Run setup.ps1 rather than this script directly." >&2; exit 1; }
fi
BENCH=/opt/bench
BENCH_USER="${BENCH_USER:-frc}"
K="$(uname -r)"
KVER="${K%-microsoft-standard-WSL2}"

ok()   { echo "   [ok]   $*"; }
info() { echo "   $*"; }
warn() { echo "   [warn] $*"; }
die()  { echo "   [FAIL] $*" >&2; exit 1; }
step() { echo ""; echo "== $*"; }

[ "$(id -u)" = "0" ] || die "must run as root (wsl -u root)"
[ -d "$PROJECT_WIN/vendordeps" ] || die "no vendordeps/ at $PROJECT_WIN - is that a WPILib project?"
[ "$NATIVES_ONLY" = "1" ] || [ -d "$BENCH_WIN/wsl" ] || die "canable-bench not found at $BENCH_WIN"

# ---------------------------------------------------------------- natives ---
fetch_natives() {
  local vdj pver maven vdn vdlist f v
  # There must be exactly ONE Phoenix6 vendordep. This used to be `ls ... | head -1`,
  # which took the alphabetically first of however many were there, and alphabetical
  # order is not version order: '-' sorts before '.', so Phoenix6-26.50.0-alpha-1.json
  # beats Phoenix6-26.50.0.json, and Phoenix6-25.4.0.json beats both. `ls` collation
  # is locale-dependent besides, so it is not even a stable rule to reason about.
  #
  # Of the two places that resolve this glob, THIS is the one that must not guess.
  # It chooses which version to download from CTRE and then writes
  # $BENCH/hwnative/VERSION, the exact string run-robot.sh's drift gate compares
  # against. That gate globs the same filenames through the same collation, so a
  # wrong pick here does not trip it: the gate agrees with the mistake and reports a
  # clean pass on natives that do not match the jar. Nor is this an install-time-only
  # path - run-bench.ps1 runs `setup.sh --natives-only` on every single launch. So it
  # stops, exactly as the gate stops, and as run-bench.ps1 stops on two shadow jars.
  vdn=0; vdj=""; vdlist=""
  for f in "$PROJECT_WIN"/vendordeps/Phoenix6-*.json; do
    # nullglob is not set, and turning it on would change every other glob in this
    # script, so a pattern matching nothing arrives as the literal pattern text.
    # The -r test drops that, and counts only files we can really read.
    [ -r "$f" ] || continue
    vdn=$((vdn + 1)); vdj="$f"
    v="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$f" 2>/dev/null)"
    vdlist="$vdlist
            $(basename "$f")   version ${v:-UNREADABLE}   $(date -r "$f" '+%Y-%m-%d %H:%M' 2>/dev/null)"
  done
  if [ "$vdn" -gt 1 ]; then
    die "more than one Phoenix6 vendordep in $PROJECT_WIN/vendordeps:$vdlist
          Choosing between these by filename would decide on a coin flip which
          natives get downloaded AND what goes into $BENCH/hwnative/VERSION, which
          is the only thing run-robot.sh's drift gate has to compare against - so
          the wrong choice would be confirmed downstream rather than caught.
          Delete the stale one from your project's vendordeps/ and run again."
  fi
  [ -n "$vdj" ] || die "no Phoenix6 vendordep found in $PROJECT_WIN/vendordeps"
  pver="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$vdj")" \
    || die "could not read version from $(basename "$vdj")"
  maven="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["mavenUrls"][0].rstrip("/"))' "$vdj")"
  info "Phoenix version $pver"

  # Validate BOTH halves. A VERSION file next to only one of them would let
  # run-robot.sh overlay a hardware Phoenix6 onto a simulation PhoenixTools.
  # BENCH_FORCE_NATIVES makes -RefreshNatives mean what it says. Without it the
  # switch refreshed only the WPILib side while these CTRE libraries stayed cached
  # on a version STRING - so a re-published alpha (which is how alphas work) left
  # you with hardware .so files that no longer matched the jar, and no way to say so.
  if [ "${BENCH_FORCE_NATIVES:-0}" != "1" ] \
     && [ "$(cat $BENCH/hwnative/VERSION 2>/dev/null)" = "$pver" ] \
     && [ -r "$BENCH/hwnative/api-cpp/linux/x86-64/shared/libCTRE_Phoenix6.so" ] \
     && [ -r "$BENCH/hwnative/tools/linux/x86-64/shared/libCTRE_PhoenixTools.so" ]; then
    ok "hardware natives already present for $pver"
    return 0
  fi

  info "fetching linuxx86-64 hardware natives from CTRE maven"
  rm -rf "$BENCH/hwnative"; mkdir -p "$BENCH/hwnative"
  cd "$BENCH/hwnative" || die "cannot cd"
  for a in api-cpp tools; do
    curl -fsSL -o "$a.zip" "$maven/com/ctre/phoenix6/$a/$pver/$a-$pver-linuxx86-64.zip" \
      || die "download failed: $a $pver (network? proxy? version exists?)"
    unzip -oq "$a.zip" -d "$a" || die "unzip failed: $a"
    rm -f "$a.zip"
  done
  # VERSION is written only once BOTH libraries are confirmed on disk - it is
  # the marker run-robot.sh trusts, so it must never claim a partial fetch.
  [ -r "$BENCH/hwnative/api-cpp/linux/x86-64/shared/libCTRE_Phoenix6.so" ] \
    || die "libCTRE_Phoenix6.so missing after extract (archive layout changed?)"
  [ -r "$BENCH/hwnative/tools/linux/x86-64/shared/libCTRE_PhoenixTools.so" ] \
    || die "libCTRE_PhoenixTools.so missing after extract (archive layout changed?)"
  echo "$pver" > "$BENCH/hwnative/VERSION"
  ok "hardware natives staged for $pver"
}

if [ "${1:-}" = "--natives-only" ]; then
  mkdir -p "$BENCH"
  fetch_natives
  chown -R "$BENCH_USER":"$BENCH_USER" "$BENCH" 2>/dev/null
  exit 0
fi

echo "########################################################"
echo "#  CANable bench setup"
echo "#  kernel $K"
echo "########################################################"

# --------------------------------------------------------------- packages ---
step "installing packages"
export DEBIAN_FRONTEND=noninteractive
# Distinguish "no network / proxy" from "package missing" - otherwise a failed
# index refresh surfaces later as a confusing "apt install failed".
apt-get update -qq >/dev/null 2>&1 \
  || die "apt-get update failed - no network, or a proxy is blocking the Ubuntu archive"
# gawk explicitly: bench-up.sh decodes CAN arbitration IDs with strtonum()/and(),
# which are GNU extensions. Ubuntu's default awk is mawk and would fail silently.
# psmisc is not optional even though it is usually present: bench-up.sh's slcand
# retry calls `fuser -k` on the tty, and on an image without it that retry silently
# kills nothing and the second slcand attempt fails for the same reason as the first.
PKGS="can-utils rsync unzip curl kmod python3 joystick gawk binutils psmisc"
apt-get install -y -qq $PKGS >/dev/null 2>&1 || die "apt install failed: $PKGS"
ok "$PKGS"

have_jdk25() {
  [ -x /opt/jdk25/bin/javac ] && return 0
  command -v javac >/dev/null 2>&1 && javac --version 2>/dev/null | grep -q '^javac 25' && return 0
  return 1
}
if ! have_jdk25; then
  info "installing JDK 25"
  if apt-get install -y -qq openjdk-25-jdk-headless >/dev/null 2>&1; then
    ok "openjdk-25 (apt)"
  else
    warn "apt has no openjdk-25; falling back to Temurin download"
    curl -fsSL -o /tmp/jdk25.tar.gz \
      "https://api.adoptium.net/v3/binary/latest/25/ga/linux/x64/jdk/hotspot/normal/eclipse" \
      || die "Temurin download failed"
    mkdir -p /opt/jdk25 || die "cannot create /opt/jdk25"
    tar xzf /tmp/jdk25.tar.gz -C /opt/jdk25 --strip-components=1 || die "Temurin extract failed"
    rm -f /tmp/jdk25.tar.gz
    ok "Temurin 25 -> /opt/jdk25"
  fi
else
  ok "JDK 25 already present"
fi

# ------------------------------------------------------------ bench layout ---
step "creating bench layout"
# deps = a source-less Gradle project, used only to extract the Linux JNI natives
# jni  = those natives, pristine; run = the jar built on Windows.
# (stage3 was the old full copy of the student's repo. stage.sh removes it.)
mkdir -p "$BENCH"/{modules,hwlib,hwnative,deps,jni,run}
if ! id "$BENCH_USER" >/dev/null 2>&1; then
  # No -u 1000. Anyone who installed Ubuntu-24.04 the normal way already has a user
  # at 1000, and pinning it there made setup die outright ("UID 1000 is not unique")
  # on exactly the machines most likely to exist. Nothing here needs a specific uid:
  # /mnt/c is readable by any user, and the device groups are granted explicitly
  # below.
  useradd -m -s /bin/bash "$BENCH_USER" || die "useradd failed for '$BENCH_USER'"
  ok "created user $BENCH_USER"
else
  ok "user $BENCH_USER exists"
fi
usermod -aG input,dialout,plugdev,video "$BENCH_USER"

JH=/opt/jdk25
if [ ! -x "$JH/bin/javac" ]; then
  JC="$(command -v javac 2>/dev/null)"
  # Without this guard an empty javac path collapses to "." through readlink and
  # two dirnames, and setup would report success with JAVA_HOME=. - the real
  # failure then surfaces much later as a confusing Gradle error.
  [ -n "$JC" ] || die "no JDK on PATH and /opt/jdk25 is not usable - JDK install failed above"
  JH="$(dirname "$(dirname "$(readlink -f "$JC")")")"
fi
[ -x "$JH/bin/javac" ] || die "resolved JAVA_HOME '$JH' has no bin/javac"
echo "$JH" > "$BENCH/JAVA_HOME"
ok "JAVA_HOME = $JH"

# bench-up.sh reads this to repair ownership drift on every bring-up.
echo "$BENCH_USER" > "$BENCH/BENCH_USER"

if ! grep -q "^default=$BENCH_USER" /etc/wsl.conf 2>/dev/null; then
  # Do NOT clobber the whole file. It is shared configuration - [boot] systemd=true,
  # [automount] options, [network] hostname - and overwriting it wholesale silently
  # undoes whatever else the machine relied on.
  if [ -s /etc/wsl.conf ]; then
    cp -f /etc/wsl.conf "/etc/wsl.conf.bench-backup" 2>/dev/null
    if grep -q '^\[user\]' /etc/wsl.conf; then
      # Replace an existing default= inside the [user] section, or add one to it.
      if grep -q '^default=' /etc/wsl.conf; then
        sed -i "s/^default=.*/default=$BENCH_USER/" /etc/wsl.conf \
          || die "could not update the default user in /etc/wsl.conf"
      else
        sed -i "0,/^\[user\]/s//[user]\ndefault=$BENCH_USER/" /etc/wsl.conf \
          || die "could not add a default user to /etc/wsl.conf"
      fi
    else
      printf '\n[user]\ndefault=%s\n' "$BENCH_USER" >> /etc/wsl.conf \
        || die "could not append to /etc/wsl.conf"
    fi
    ok "set $BENCH_USER as default WSL user (previous file kept at /etc/wsl.conf.bench-backup)"
  else
    printf '[user]\ndefault=%s\n' "$BENCH_USER" > /etc/wsl.conf \
      || die "could not write /etc/wsl.conf"
    ok "set $BENCH_USER as default WSL user (takes effect after 'wsl --shutdown')"
  fi
else
  ok "default WSL user already $BENCH_USER"
fi

# ---------------------------------------------------------------- modules ---
step "kernel modules for $K"
PREBUILT="$BENCH_WIN/prebuilt/$K"
# xpad is gone: it only ever existed to drive a physical pad forwarded over
# usbipd, and the gamepads no longer cross the USB boundary. joydev stays, but
# not for the sim's sake - GLFW reads /dev/input/event*, never js*, so evdev is
# what libhalsim_gui actually needs. joydev is what creates the js* nodes that
# jstest and bench-up.sh's device listing use to confirm a pad's shape by hand.
#
# vxcan is gone too, and its absence is load-bearing rather than tidy-up. It was
# never modprobed and no interface was ever made from it - but it is the ONE
# module in this list that Microsoft's 6.18 kernel config does not enable, so
# keeping it would have forced a 30-minute kernel build on the exact kernels
# that otherwise need nothing at all.
NEEDED="slcan vcan gs_usb joydev"

# Which kernel config symbol supplies each of them.
sym_for() {
  case "$1" in
    slcan)  echo CONFIG_CAN_SLCAN   ;;
    vcan)   echo CONFIG_CAN_VCAN    ;;
    gs_usb) echo CONFIG_CAN_GS_USB  ;;
    joydev) echo CONFIG_INPUT_JOYDEV;;
    *)      echo ""                 ;;
  esac
}

kernel_ships_them() {
  # Ask the RUNNING KERNEL'S OWN CONFIG, not /lib/modules. /lib/modules is an
  # overlay that bench-up.sh copies our modules into on every bring-up, so on a
  # machine that has run the bench once, looking for the files on disk finds our
  # own work and reports a false "the kernel already has it". /proc/config.gz is
  # baked into the kernel image and cannot be contaminated that way.
  #
  # This is the whole reason a modern WSL needs no build: Microsoft turned
  # CONFIG_CAN_SLCAN, CONFIG_CAN_VCAN, CONFIG_CAN_GS_USB and CONFIG_INPUT_JOYDEV
  # on in the 6.18 kernel (with CONFIG_CAN_RX_OFFLOAD, which is what gs_usb
  # actually needs to load). Every 6.6 kernel has them off.
  local m sym
  [ -r /proc/config.gz ] || return 1
  for m in $NEEDED; do
    sym="$(sym_for "$m")"
    [ -n "$sym" ] || return 1
    zcat /proc/config.gz 2>/dev/null | grep -qE "^$sym=(m|y)\$" || return 1
  done
  return 0
}

stage_from_prebuilt() {
  [ -d "$PREBUILT" ] || return 1
  local missing=0
  for m in $NEEDED; do [ -r "$PREBUILT/$m.ko" ] || missing=1; done
  [ "$missing" = "0" ] || return 1
  # vermagic must match this kernel exactly or insmod refuses.
  local vm
  vm="$(modinfo -F vermagic "$PREBUILT/slcan.ko" 2>/dev/null | awk '{print $1}')"
  [ "$vm" = "$K" ] || { warn "prebuilt vermagic '$vm' != running '$K'"; return 1; }
  cp -f "$PREBUILT"/*.ko "$BENCH/modules/"
  return 0
}

build_from_source() {
  local tag="linux-msft-wsl-$KVER" src=/usr/src/wsl-kernel
  warn "no matching prebuilt modules - building from source (~20-30 min, ~12 GB)"
  apt-get install -y -qq build-essential flex bison libssl-dev libelf-dev bc dwarves cpio git \
    >/dev/null 2>&1 || die "apt install of build toolchain failed"
  if [ ! -d "$src" ]; then
    git clone --depth 1 --branch "$tag" \
      https://github.com/microsoft/WSL2-Linux-Kernel.git "$src" \
      || die "clone of $tag failed - does that tag exist for kernel $KVER?"
    # Removing .git stops scripts/setlocalversion appending '+', which would
    # break vermagic and make every module refuse to load.
    rm -rf "$src/.git"
  fi
  cd "$src" || die "cannot cd $src"
  zcat /proc/config.gz > .config || die "no /proc/config.gz"
  # CONFIG_CAN_RX_OFFLOAD is not decoration. gs_usb.ko calls can_rx_offload_*,
  # and those symbols live in can-dev.ko - which on a 6.6 WSL kernel is
  # Microsoft's, built with the option OFF. Building gs_usb against a can-dev we
  # do not also ship produces a module that compiles, installs, and then fails
  # at load with eight "Unknown symbol can_rx_offload_*" lines in dmesg. So
  # can-dev is built and staged alongside it, and bench-up.sh loads ours first.
  scripts/config --module CONFIG_CAN_SLCAN --module CONFIG_CAN_VCAN \
                 --module CONFIG_CAN_GS_USB --module CONFIG_CAN_DEV \
                 --enable CONFIG_CAN_RX_OFFLOAD \
                 --module CONFIG_INPUT_JOYDEV --module CONFIG_INPUT_EVDEV
  make olddefconfig >/dev/null 2>&1
  [ "$(make kernelrelease 2>/dev/null | tail -1)" = "$K" ] \
    || die "kernelrelease mismatch - refusing to build modules that will not load"
  make -j"$(nproc)" >/dev/null 2>&1 || die "kernel build failed (see $src)"
  for p in drivers/net/can/slcan/slcan.ko drivers/net/can/vcan.ko \
           drivers/net/can/dev/can-dev.ko \
           drivers/net/can/usb/gs_usb.ko drivers/input/joydev.ko; do
    [ -f "$p" ] && cp -f "$p" "$BENCH/modules/"
  done
  strip --strip-debug "$BENCH/modules"/*.ko 2>/dev/null
  mkdir -p "$PREBUILT" && cp -f "$BENCH/modules"/*.ko "$PREBUILT/" 2>/dev/null \
    && ok "cached stripped modules into $BENCH_WIN/prebuilt/$K"
  info "kernel tree left at $src (12 GB) - safe to delete once modules are cached"
}

if kernel_ships_them; then
  # Nothing to stage, and nothing to keep in step with a kernel update either.
  # Leave the store EMPTY rather than filling it: bench-up.sh treats an empty
  # store as "use the kernel's own", and an empty directory cannot go stale the
  # way a copied .ko does when WSL bumps its kernel underneath us.
  rm -f "$BENCH/modules"/*.ko 2>/dev/null
  ok "this kernel already has $NEEDED - nothing to build, nothing to install"
elif stage_from_prebuilt; then
  ok "used prebuilt modules from repo (no kernel build needed)"
  for m in $NEEDED; do
    [ -r "$BENCH/modules/$m.ko" ] || die "missing module after staging: $m.ko"
  done
  ok "staged: $NEEDED"
else
  warn "this kernel ($K) has no CAN or joystick drivers and no prebuilt set here."
  warn "Building them takes 20-30 minutes and ~12 GB. Before you do that:"
  warn ""
  warn "    wsl --update       (from Windows, then: wsl --shutdown)"
  warn ""
  warn "WSL 2.7.9 and later run a 6.18 kernel that ships all of these already,"
  warn "which makes this build - and the prebuilt folder - unnecessary. Setting"
  warn "BENCH_BUILD_MODULES=1 skips this notice and builds anyway."
  if [ "${BENCH_BUILD_MODULES:-0}" != "1" ]; then
    die "stopping rather than spending 30 minutes on something an update removes.
          Update WSL and re-run, or re-run with BENCH_BUILD_MODULES=1 to build."
  fi
  build_from_source
  for m in $NEEDED; do
    [ -r "$BENCH/modules/$m.ko" ] || die "missing module after staging: $m.ko"
  done
  ok "staged: $NEEDED"
fi

# ---------------------------------------------------------------- natives ---
step "CTRE hardware natives"
fetch_natives

# ----------------------------------------------------------------- finish ---
step "permissions"
# sync-build.sh was retired when the harness stopped copying source into WSL.
# An old copy left behind still runs, and would resurrect the hidden source tree.
rm -f "$BENCH/sync-build.sh"
cp -f "$BENCH_WIN/wsl/"*.sh "$BENCH_WIN/wsl/"*.py "$BENCH/"
sed -i 's/\r$//' "$BENCH"/*.sh "$BENCH"/*.py
chmod +x "$BENCH"/*.sh
chown -R "$BENCH_USER":"$BENCH_USER" "$BENCH"
ok "bench owned by $BENCH_USER"

echo ""
echo "########################################################"
echo "#  setup complete"
echo "#    modules   $BENCH/modules"
echo "#    natives   $(cat $BENCH/hwnative/VERSION 2>/dev/null)"
echo "#    java      $JH"
echo "########################################################"
