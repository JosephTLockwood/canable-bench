#!/bin/bash
# Builds the guest image the school-computer edition runs: a Linux that can drive
# a CANable, with no WSL, no Hyper-V and no administrator on the machine it lands on.
#
#   sudo vm/build-image.sh [--out DIR] [--size 8G] [--fresh]
#
# Run it as root inside WSL, where /dev/kvm exists. This is a BUILD tool - it is
# not shipped, it is not run on a student's machine, and the thing it produces
# (one .qcow2 file) is published as a release asset because it is far too large
# for git.
#
# WHY IT BUILDS UNDER KVM AND RUNS UNDER TCG
#
# The whole point of this edition is that the guest runs in pure software
# emulation on a locked PC, because hardware virtualisation needs a Windows
# feature that needs administrator. Building it that way would be absurd - the
# prototype measured `apt install linux-modules-extra` at 177 seconds emulated -
# and it is also unnecessary: the image is just a filesystem. WSL exposes
# /dev/kvm, so the build boots at native speed here and the result is byte for
# byte the image that will crawl along under TCG on the other side.
#
# ONE PASS, NOT TWO
#
# The prototype needed two cloud-init boots because it learned what it needed
# between them. Everything is known now, so this is one boot: install, configure,
# verify, power off. A second pass would double the slowest part of the build and
# leave a window in which a half-configured image exists and looks finished.
#
# WHAT IS DELIBERATELY NOT IN THE IMAGE
#
#   * The team's robot.jar. It is a student's code, it changes every session, and
#     an image is a thing that gets published. It arrives over benchd instead.
#   * The extracted WPILib Linux natives. They depend on the project's own
#     dependency versions, and baking one project's set in would make the image
#     silently wrong for any other. See "the natives problem" in SETUP.md.
#   * Any /mnt/c. There is no host filesystem in this guest and there is not
#     meant to be: everything crosses on one TCP port, which is the only thing
#     that gets out of a VM without a driver.
set -u

# ------------------------------------------------------------------ options --
OUT="/opt/vmbuild/out"
SIZE="8G"
FRESH=0
# The Ubuntu release the prototype was measured on. Pinned rather than "latest"
# because the kernel version decides which linux-modules-extra package carries
# slcan, and a silent jump to a release whose cloud kernel ships them differently
# would surface as "the CAN interface will not come up" on a student's machine.
RELEASE="noble"
IMAGE="${RELEASE}-server-cloudimg-amd64.img"
BASEURL="https://cloud-images.ubuntu.com/${RELEASE}/current"
# The port the guest fetches its payload from, on the host side of QEMU's slirp
# NAT. Nothing outside this machine can reach it, and it lives for about a minute.
HTTP_PORT=8099

while [ $# -gt 0 ]; do
  case "$1" in
    --out)   OUT="${2:?--out needs a directory}"; shift 2 ;;
    --size)  SIZE="${2:?--size needs a size}"; shift 2 ;;
    --fresh) FRESH=1; shift ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

B=/opt/vmbuild
DL="$B/dl"
SEED="$B/seed"
WWW="$B/www"
WORK="$B/work.qcow2"
CONSOLE="$B/build-console.log"

ok()   { echo "   [ok]   $*"; }
info() { echo "   $*"; }
warn() { echo "   [warn] $*"; }
step() { echo ""; echo "== $*"; }
die()  { echo "" >&2; echo "   [FAIL] $*" >&2; exit 1; }

# ------------------------------------------------------------------ preflight --
step "preflight"
[ "$(id -u)" = "0" ] || die "run this as root: sudo vm/build-image.sh"

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(dirname "$HERE")"
[ -d "$REPO/wsl" ] || die "cannot find the bench scripts at $REPO/wsl
          This must run from inside a canable-bench checkout."

for t in qemu-system-x86_64 qemu-img cloud-localds curl python3 ssh-keygen tar; do
  command -v "$t" >/dev/null 2>&1 || die "$t is missing.
          Install the build tools:
            apt-get install -y qemu-system-x86 qemu-utils cloud-image-utils openssh-client"
done
# KVM is not optional here, and the failure mode without it is not "slower" - it
# is a build that takes over an hour and usually gets abandoned halfway.
[ -w /dev/kvm ] || die "no writable /dev/kvm.
          This build needs hardware virtualisation; only the RESULT runs without
          it. Inside WSL /dev/kvm normally exists - check 'ls -l /dev/kvm' and
          that this is WSL2 rather than WSL1."
ok "root, KVM, and the tools are here"

FREE_MB=$(df -Pm "$B" 2>/dev/null | awk 'NR==2{print $4}')
[ "${FREE_MB:-0}" -gt 12000 ] || die "only ${FREE_MB:-0} MB free under $B.
          The build needs about 12 GB: the base image, an 8 GB working disk, and
          the compressed output."
ok "${FREE_MB} MB free"

mkdir -p "$DL" "$SEED" "$WWW" "$OUT" || die "cannot create the build directories"

# ------------------------------------------------------------- the base image --
step "base image: $IMAGE"
if [ "$FRESH" = "1" ]; then rm -f "$DL/$IMAGE" "$DL/SHA256SUMS"; fi
if [ ! -s "$DL/$IMAGE" ]; then
  info "downloading (about 600 MB, once)"
  curl -fL --progress-bar -o "$DL/$IMAGE.part" "$BASEURL/$IMAGE" \
    || die "could not download $BASEURL/$IMAGE"
  mv -f "$DL/$IMAGE.part" "$DL/$IMAGE"
fi
# Checked against Ubuntu's own published sums rather than trusted. This file
# becomes every school PC's operating system; "it downloaded without an error" is
# not the same statement as "it is the image Canonical published".
curl -fsSL -o "$DL/SHA256SUMS" "$BASEURL/SHA256SUMS" \
  || warn "could not fetch SHA256SUMS - continuing WITHOUT verifying the base image"
if [ -s "$DL/SHA256SUMS" ]; then
  WANT="$(awk -v f="*$IMAGE" '$2 == f {print $1}' "$DL/SHA256SUMS")"
  [ -n "$WANT" ] || die "SHA256SUMS does not mention $IMAGE - has the release moved on?"
  HAVE="$(sha256sum "$DL/$IMAGE" | cut -d' ' -f1)"
  [ "$WANT" = "$HAVE" ] || die "the base image does not match Ubuntu's published SHA-256.
          published: $WANT
          on disk  : $HAVE
          Delete $DL/$IMAGE and run again with --fresh."
  ok "SHA-256 matches Ubuntu's published sum"
fi

# ------------------------------------------------------------------- the key --
step "guest SSH key"
# Fresh every build, never reused, and never committed. It is a convenience for
# looking inside a guest that is misbehaving; benchd is the actual control
# channel and needs no key at all.
#
# It is worth being plain about what this key is worth, because it does ship: it
# opens a shell in a throwaway VM that holds no data, on a private NAT that
# exists inside one QEMU process, reachable only from that one PC's 127.0.0.1.
# It is not a credential for anything else and must never be reused as one.
rm -f "$OUT/bench_key" "$OUT/bench_key.pub"
ssh-keygen -t ed25519 -N '' -C "canable-bench guest $(date +%Y-%m-%d)" \
  -f "$OUT/bench_key" >/dev/null || die "ssh-keygen failed"
chmod 600 "$OUT/bench_key"
PUBKEY="$(cat "$OUT/bench_key.pub")"
ok "$(ssh-keygen -lf "$OUT/bench_key.pub" | awk '{print $2}')"

# ---------------------------------------------------------------- the payload --
step "payload"
# Built from the CHECKOUT, not from /opt/bench. An image built out of whatever
# happened to be installed on the build machine is not reproducible, and the one
# thing worse than an image nobody can rebuild is one that differs from the
# repository in a way nobody can see.
PAY="$B/payload"
rm -rf "$PAY"; mkdir -p "$PAY/opt/bench" "$PAY/etc/systemd/system" "$PAY/etc/modules-load.d"
cp "$REPO"/wsl/*.sh "$REPO"/wsl/*.py "$REPO"/wsl/*.java "$PAY/opt/bench/" \
  || die "could not copy the bench scripts out of $REPO/wsl"
sed -i 's/\r$//' "$PAY"/opt/bench/*.sh "$PAY"/opt/bench/*.py "$PAY"/opt/bench/*.java
chmod +x "$PAY"/opt/bench/*.sh "$PAY"/opt/bench/benchd.py
for need in bench-up.sh stage.sh run-robot.sh setup.sh benchd.py BenchDS.java TunerServer.java; do
  [ -s "$PAY/opt/bench/$need" ] || die "the payload is missing $need"
done
echo frc > "$PAY/opt/bench/BENCH_USER"

# The modules the bench needs, loaded at boot rather than by bench-up.sh. In WSL
# they have to be installed and coaxed in every session because the kernel is
# Microsoft's and changes underneath us; here the kernel is ours and ships them,
# so this is one line instead of a hundred.
cat > "$PAY/etc/modules-load.d/bench-can.conf" <<'EOF'
can
can_raw
slcan
vcan
EOF

cat > "$PAY/etc/systemd/system/benchd.service" <<'EOF'
[Unit]
Description=canable-bench guest daemon
Documentation=https://github.com/joelockwood/canable-bench
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /opt/bench/benchd.py --port 5808 --bind 0.0.0.0
Restart=always
RestartSec=2
# Root, because bench-up.sh configures a network interface and setup.sh writes
# under /opt/bench. It drops to the bench user with sudo for staging and for the
# robot itself, exactly as run-bench.ps1 does on the WSL backend.
User=root
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

tar -C "$PAY" -cf "$WWW/payload.tar" . || die "could not build the payload tar"
ok "$(tar -tf "$WWW/payload.tar" | wc -l) entries, $(du -h "$WWW/payload.tar" | cut -f1)"

# ------------------------------------------------------------------ the disk --
step "working disk"
rm -f "$WORK"
cp -f "$DL/$IMAGE" "$WORK" || die "could not copy the base image"
qemu-img resize -q "$WORK" "$SIZE" || die "qemu-img resize failed"
ok "$SIZE, from $IMAGE"

# ------------------------------------------------------------------ the seed --
step "cloud-init seed"
cat > "$SEED/user-data" <<UD
#cloud-config
hostname: bench
users:
  - name: frc
    lock_passwd: false
    plain_text_passwd: frc
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    groups: [dialout, sudo]
    ssh_authorized_keys:
      - $PUBKEY
ssh_pwauth: false
package_update: true
packages:
  - can-utils
  - python3
  - kmod
  - unzip
  - rsync
  - iproute2
  - curl
  - gawk
  - binutils
  - psmisc
  - openjdk-25-jdk-headless
write_files:
  # apt, told to give up on a stalled mirror instead of waiting for ever.
  #
  # Not a hypothetical. One build of this image sat for fourteen minutes on a
  # single 113 MB download from archive.ubuntu.com with no progress and no error,
  # and was eventually killed by the outer `timeout` - which reports "the builder
  # VM exited 124" and says nothing about a mirror. Thirty seconds of silence is
  # generous for a mirror that is working, and five retries covers the case where
  # one of Canonical's rotation is having a bad afternoon.
  #
  # write_files runs in cloud-init's init stage, before packages are installed in
  # the config stage, so this is in place for the very first apt call.
  - path: /etc/apt/apt.conf.d/99-bench-retries
    content: |
      Acquire::Retries "5";
      Acquire::http::Timeout "30";
      Acquire::https::Timeout "30";
      Acquire::http::Dl-Limit "0";
  # Boot is on the critical path of every single session: a student waits through
  # it before anything happens, and under emulation it was 39-61 seconds in the
  # prototype. Nothing below is cosmetic.
  - path: /etc/default/grub.d/99-bench.cfg
    content: |
      GRUB_TIMEOUT=0
      GRUB_TIMEOUT_STYLE=hidden
      GRUB_CMDLINE_LINUX_DEFAULT="console=ttyS0,115200 quiet"
  - path: /etc/systemd/system.conf.d/99-bench.conf
    content: |
      [Manager]
      DefaultTimeoutStartSec=20s
      DefaultTimeoutStopSec=10s
runcmd:
  # The payload comes over HTTP from the build host, which slirp presents to the
  # guest as 10.0.2.2. A 9p or virtiofs mount would be tidier and is not worth a
  # dependency on the host kernel's filesystem passthrough for a one-minute build.
  - [ sh, -c, "curl -fsS --retry 5 --retry-delay 2 -o /tmp/payload.tar http://10.0.2.2:${HTTP_PORT}/payload.tar" ]
  - [ tar, -C, /, -xf, /tmp/payload.tar ]
  - [ rm, -f, /tmp/payload.tar ]
  # An explicit list, NOT a {a,b,c} brace expansion. cloud-init runs these with
  # /bin/sh, which on Ubuntu is dash, and dash does not do brace expansion - it
  # would create one directory with a literal brace in its name and leave every
  # real one missing. That cost a debugging cycle: bench-up.sh's first act is to
  # check for /opt/bench/modules, so the whole image came out looking fine and
  # then refused every session with "run setup first".
  #
  # An EMPTY modules directory is the right state here, not an oversight.
  # bench-up.sh treats it as "this kernel ships its own CAN drivers, nothing to
  # install", which is exactly true of this guest: linux-modules-extra above
  # supplies slcan and vcan. The WSL backend has to build them because the kernel
  # there is Microsoft's; here the kernel is ours.
  - [ sh, -c, "mkdir -p /opt/bench/modules /opt/bench/hwlib /opt/bench/hwnative /opt/bench/deps /opt/bench/jni /opt/bench/run /opt/bench/project /opt/bench/incoming && chown -R frc:frc /opt/bench" ]
  - [ sh, -c, "readlink -f /usr/bin/javac | sed 's|/bin/javac||' > /opt/bench/JAVA_HOME" ]
  - [ sh, -c, "echo JAVA_HOME=\$(cat /opt/bench/JAVA_HOME); \$(cat /opt/bench/JAVA_HOME)/bin/java -version" ]

  # slcan and vcan are NOT in the Ubuntu cloud kernel's base module package.
  # linux-modules-extra is where they live, and without it the CAN interface
  # cannot come up at all - which is the single finding that most shapes this
  # image. The kernel version is only knowable from inside, hence \$(uname -r).
  - [ sh, -c, "DEBIAN_FRONTEND=noninteractive apt-get install -y linux-modules-extra-\$(uname -r)" ]
  - [ sh, -c, "depmod -a && modprobe slcan && modprobe vcan && modprobe can_raw && echo BENCH_CAN_MODULES_OK" ]

  # systemd starts a login getty on every console it finds, and one of this
  # guest's consoles is the CANable. A getty there would type its login banner
  # straight into the CAN adapter.
  - [ systemctl, mask, "serial-getty@hvc0.service" ]
  - [ systemctl, enable, benchd.service ]

  # Trim. snapd is ~100 MB and does nothing here; the documentation, manual pages
  # and translations are another ~150 MB of an image that has to be downloaded by
  # every school PC that runs this.
  - [ sh, -c, "systemctl disable --now unattended-upgrades apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service 2>/dev/null || true" ]
  - [ sh, -c, "DEBIAN_FRONTEND=noninteractive apt-get -y purge snapd 2>/dev/null || true" ]
  - [ sh, -c, "DEBIAN_FRONTEND=noninteractive apt-get -y --purge autoremove || true" ]
  - [ sh, -c, "apt-get clean && rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb" ]
  - [ sh, -c, "rm -rf /usr/share/doc/* /usr/share/man/* /usr/share/info/* /var/log/journal/* /var/lib/snapd" ]
  - [ sh, -c, "find /usr/share/locale -mindepth 1 -maxdepth 1 -type d ! -name 'en*' ! -name 'C*' -exec rm -rf {} + 2>/dev/null || true" ]

  # cloud-init has done its one job. Leaving it enabled costs several seconds of
  # every future boot looking for a datasource that is not there.
  - [ touch, /etc/cloud/cloud-init.disabled ]
  - [ sh, -c, "cloud-init clean --logs 2>/dev/null || true" ]

  # Free space written back as zeros so 'qemu-img convert -c' can drop it. The
  # drive is attached with detect-zeroes=unmap, so these writes are punched out
  # as they arrive and the working image does not actually grow.
  - [ sh, -c, "dd if=/dev/zero of=/ZEROFILL bs=4M status=none || true; sync; rm -f /ZEROFILL; sync" ]
  - [ sh, -c, "fstrim -av || true" ]

  # The last line the console gets. The build reads it back as the difference
  # between "the guest powered off" and "the guest finished".
  - [ sh, -c, "test -x /opt/bench/run-robot.sh && test -s /opt/bench/BenchDS.java && test -s /opt/bench/benchd.py && test -d /opt/bench/modules && test -d /opt/bench/incoming && echo BENCH_IMAGE_READY || echo BENCH_IMAGE_INCOMPLETE" ]
power_state:
  mode: poweroff
  condition: true
  timeout: 30
UD
printf 'instance-id: bench-%s\nlocal-hostname: bench\n' "$(date +%s)" > "$SEED/meta-data"
cloud-localds "$B/seed.iso" "$SEED/user-data" "$SEED/meta-data" \
  || die "cloud-localds failed - is cloud-image-utils installed?"
ok "seed.iso written"

# ---------------------------------------------------------------- the build --
step "booting the builder (KVM)"
# One HTTP server, for about a minute, on loopback. slirp presents the host to
# the guest as 10.0.2.2 and connects out of the host's own stack, so binding
# 127.0.0.1 is enough and nothing on the network can see this.
( cd "$WWW" && setsid python3 -m http.server "$HTTP_PORT" --bind 127.0.0.1 >/dev/null 2>&1 & )
HTTP_STARTED=1
cleanup() {
  [ "${HTTP_STARTED:-0}" = "1" ] && pkill -f "http.server $HTTP_PORT" 2>/dev/null
  return 0
}
trap cleanup EXIT
sleep 1
curl -fsS -o /dev/null "http://127.0.0.1:$HTTP_PORT/payload.tar" \
  || die "the payload server did not come up on 127.0.0.1:$HTTP_PORT"

rm -f "$CONSOLE"
START=$(date +%s)
# A note on how long this takes, because it varies enormously and it is worth
# knowing which part to blame. Four minutes of work, and the rest is
# archive.ubuntu.com. Measured across several runs of this exact script:
#
#   fetching packages inside the guest   7.8 MB/s   (slirp is fine)
#   the same file, from WSL              33 MB/s
#   one bad afternoon, one 89 MB file    minutes, with QEMU at 9% CPU
#
# So slirp costs about a factor of four and is not the problem; a mirror in
# Canonical's rotation having a bad afternoon is. The apt retry settings in the
# seed above are the lever for that - they turn a stalled mirror into a retry -
# and they are why this now finishes rather than being killed by the timeout.
#
# It is NOT worth reaching for a QEMU network buffer knob. `sndbuf` belonged to
# the legacy -net syntax and QEMU 11's -netdev user rejects it outright, as it
# does tcp-buffer-size and host-mtu. Expect eight minutes; be unsurprised by
# twenty.
# 45 minutes. The build is four minutes of work and the rest is Canonical's
# archive, which on a bad afternoon delivers a 113 MB package at a crawl - so this
# bound exists to stop a wedged build rather than to police a slow one, and it is
# deliberately far larger than any healthy run needs. The apt retry settings in
# the seed above are what turn a stalled mirror into a retry instead of a hang.
timeout 2700 qemu-system-x86_64 \
  -accel kvm -cpu host -m 3G -smp "$(nproc)" \
  -drive "file=$WORK,if=virtio,format=qcow2,discard=unmap,detect-zeroes=unmap" \
  -drive "file=$B/seed.iso,media=cdrom,if=virtio,format=raw" \
  -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
  -display none -serial "file:$CONSOLE" -no-reboot
RC=$?
ELAPSED=$(( $(date +%s) - START ))
cleanup
[ "$RC" = "0" ] || die "the builder VM exited $RC after ${ELAPSED}s.
          The console log is at $CONSOLE - the last 40 lines usually say why."
ok "guest finished and powered off after ${ELAPSED}s"

# --------------------------------------------------------------- did it work --
step "checking what the guest reported"
# Read back from the console rather than assumed from the exit code. A guest that
# powers off cleanly having failed halfway through its runcmd list exits 0 too,
# and an image that is 90% built is the worst thing this script could publish.
tr -d '\r' < "$CONSOLE" > "$CONSOLE.clean"
grep -aq BENCH_IMAGE_READY "$CONSOLE.clean" \
  || die "the guest never printed BENCH_IMAGE_READY.
          $(grep -aE 'BENCH_IMAGE_INCOMPLETE|Failed|error|E: ' "$CONSOLE.clean" | tail -8)
          Full console: $CONSOLE"
grep -aq BENCH_CAN_MODULES_OK "$CONSOLE.clean" \
  || die "slcan/vcan did not load in the guest.
          linux-modules-extra is what supplies them; check the apt output in
          $CONSOLE. An image without them cannot bring a CAN interface up at all."
JAVA_LINE="$(grep -am1 'openjdk version' "$CONSOLE.clean" | tr -s ' ')"
[ -n "$JAVA_LINE" ] || die "no JDK reported in the guest - openjdk-25-jdk-headless did not install"
ok "BENCH_IMAGE_READY, CAN modules loaded"
ok "guest JDK:$JAVA_LINE"

# ------------------------------------------------------------------ compress --
step "compressing"
RAW_MB=$(( $(stat -c %s "$WORK") / 1024 / 1024 ))
rm -f "$OUT/bench.qcow2"
qemu-img convert -c -O qcow2 "$WORK" "$OUT/bench.qcow2" \
  || die "qemu-img convert failed"
OUT_MB=$(( $(stat -c %s "$OUT/bench.qcow2") / 1024 / 1024 ))
SHA="$(sha256sum "$OUT/bench.qcow2" | cut -d' ' -f1)"
echo "$SHA  bench.qcow2" > "$OUT/bench.qcow2.sha256"
ok "${RAW_MB} MB working -> ${OUT_MB} MB compressed"

# The target is not arbitrary: this file is downloaded once per school PC, often
# over a school connection, and the difference between 800 MB and 1.5 GB is the
# difference between a lunchtime and an afternoon.
if [ "$OUT_MB" -gt 1024 ]; then
  warn "the image is ${OUT_MB} MB, over the 1 GB target."
  warn "Look at what grew: 'qemu-img convert' does not shrink what is really there."
fi

step "done"
echo "   image      $OUT/bench.qcow2   (${OUT_MB} MB)"
echo "   sha256     $SHA"
echo "   ssh key    $OUT/bench_key     (never commit this)"
echo ""
echo "   Try it:"
echo "     vm/start-vm.ps1                      (from Windows, with qemu beside it)"
echo "     curl http://127.0.0.1:5808/health    (once the guest is up)"
echo ""
