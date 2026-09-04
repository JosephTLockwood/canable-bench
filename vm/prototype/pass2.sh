set -u
SW=/mnt/c/Users/joeoj/AppData/Local/Temp/claude/C--Users-joeoj-Downloads-canable-bench/ed3be3da-d27c-48ad-ab2f-3e6f8933b842/scratchpad
B=/opt/vmbuild; cd $B
cat > $B/seed/user-data <<'UD'
#cloud-config
users:
  - name: frc
    ssh_authorized_keys:
      - ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPHwEse9pO2rYJ0WmcV61rcGz7t6IGB191wabbFqC7k9 bench
runcmd:
  - systemctl mask serial-getty@hvc0.service
  - test -f /var/lib/bench-image-ready && echo BENCH_PAYLOAD_OK || echo BENCH_PAYLOAD_MISSING
  - ls /opt/bench
  - touch /etc/cloud/cloud-init.disabled
power_state:
  mode: poweroff
  condition: true
UD
printf 'instance-id: bench-2\nlocal-hostname: bench\n' > $B/seed/meta-data
cloud-localds $B/seed.iso $B/seed/user-data $B/seed/meta-data
START=$(date +%s)
timeout 300 qemu-system-x86_64 -accel kvm -cpu host -m 2G -smp 4   -drive file=$B/bench.qcow2,if=virtio,format=qcow2   -drive file=$B/seed.iso,media=cdrom,if=virtio,format=raw   -netdev user,id=n0 -device virtio-net-pci,netdev=n0   -display none -serial file:$B/build2.log -no-reboot
echo "pass2 exit $? after $(( $(date +%s) - START )) s"
grep -aE 'BENCH_PAYLOAD|hwnative|Cloud-init.*finished' $B/build2.log | tr -d '\r' | tail -5
echo "== compress + copy"
qemu-img convert -c -O qcow2 $B/bench.qcow2 "$SW/bench.qcow2" && ls -la "$SW/bench.qcow2" && du -h $B/bench.qcow2
