set -u
SW=/mnt/c/Users/joeoj/AppData/Local/Temp/claude/C--Users-joeoj-Downloads-canable-bench/ed3be3da-d27c-48ad-ab2f-3e6f8933b842/scratchpad
B=/opt/vmbuild; mkdir -p $B/www $B/seed; cd $B
echo "== payload tar"
tar -C / -cf $B/www/payload.tar --exclude=opt/bench/hwlib --exclude=opt/bench/modules --exclude='opt/bench/*.log*' opt/bench && ls -la $B/www/payload.tar
echo "== disk"
cp -f "$SW/dl/noble-server-cloudimg-amd64.img" $B/bench.qcow2 && qemu-img resize -q $B/bench.qcow2 8G && qemu-img info $B/bench.qcow2 | head -4
echo "== seed"
cat > $B/seed/user-data <<'UD'
#cloud-config
hostname: bench
users:
  - name: frc
    plain_text_passwd: frc
    lock_passwd: false
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    groups: [dialout, sudo, input]
ssh_pwauth: true
package_update: true
packages: [can-utils, python3, kmod, unzip, rsync, iproute2, curl, gawk, binutils, psmisc, openjdk-25-jdk-headless]
write_files:
  - path: /etc/modules-load.d/bench-can.conf
    content: |
      can
      can_raw
      slcan
      vcan
runcmd:
  - curl -fsSL http://10.0.2.2:8000/payload.tar -o /tmp/payload.tar
  - tar -C / -xf /tmp/payload.tar && rm -f /tmp/payload.tar
  - chown -R frc:frc /opt/bench
  - echo /usr/lib/jvm/java-25-openjdk-amd64 > /opt/bench/JAVA_HOME
  - java -version
  - systemctl disable --now snapd.service snapd.socket snapd.seeded.service unattended-upgrades apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
  - touch /var/lib/bench-image-ready
power_state:
  mode: poweroff
  condition: true
UD
printf 'instance-id: bench-1\nlocal-hostname: bench\n' > $B/seed/meta-data
cloud-localds $B/seed.iso $B/seed/user-data $B/seed/meta-data && ls -la $B/seed.iso
echo "== http server"
( cd $B/www && setsid python3 -m http.server 8000 --bind 0.0.0.0 >/dev/null 2>&1 & ) ; sleep 1
echo "== boot under KVM"
START=$(date +%s)
timeout 900 qemu-system-x86_64 -accel kvm -cpu host -m 3G -smp 4 \
  -drive file=$B/bench.qcow2,if=virtio,format=qcow2 \
  -drive file=$B/seed.iso,media=cdrom,if=virtio,format=raw \
  -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
  -display none -serial file:$B/build.log -no-reboot
RC=$?
echo "qemu exit $RC after $(( $(date +%s) - START )) s"
pkill -f 'http.server 8000' 2>/dev/null
echo "== tail of console"
grep -aE 'Cloud-init|payload|openjdk version|bench-image-ready|Failed|error|reached target Power' $B/build.log | tail -25
