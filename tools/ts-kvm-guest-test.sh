#!/bin/sh
# ts-kvm-guest-test: boot a busybox-initramfs Linux guest under qemu -accel kvm -cpu host -smp 4 on
# the TS-932PX (slot with CONFIG_KVM, entered at EL2), three times, and print the guest's uptime at
# init and the wall time. Run in a throwaway container on the box (logbook 5c, 2026-12-11):
#   docker run --rm --device /dev/kvm -v <dir>:/t debian:trixie sh /t/ts-kvm-guest-test.sh
# Pulls qemu-system-arm, Debian's cloud arm64 kernel and busybox-static (~250 MB, apt capped at
# 25 MB/s). -nic none: Debian's qemu lacks the virtio NIC option ROM without ipxe-qemu.
set -e
export DEBIAN_FRONTEND=noninteractive
echo 'Acquire::http::Dl-Limit "25000";' > /etc/apt/apt.conf.d/90limit
apt-get -qq update
apt-get -qq install -y --no-install-recommends qemu-system-arm linux-image-cloud-arm64 busybox-static cpio >/dev/null
qemu-system-aarch64 --version | head -1
K=$(ls /boot/vmlinuz-* | head -1); echo kernel $K
mkdir -p /ir/bin /ir/proc /ir/sys /ir/dev
cp /bin/busybox /ir/bin/; for a in sh cat grep nproc poweroff mount echo sleep; do ln -sf busybox /ir/bin/$a; done
cat > /ir/init <<'I'
#!/bin/sh
mount -t proc p /proc; mount -t sysfs s /sys; mount -t devtmpfs d /dev
echo "GUEST-UP uptime=$(cut -d' ' -f1 /proc/uptime) nproc=$(nproc) cpus=$(grep -c ^processor /proc/cpuinfo) el=$(grep -m1 'CPU part' /proc/cpuinfo)"
grep -m1 -i 'hypervisor\|psci' /proc/cmdline >/dev/null 2>&1 || true
poweroff -f
I
chmod +x /ir/init
(cd /ir && find . | cpio -o -H newc 2>/dev/null | gzip) > /ir.cpio.gz
for i in 1 2 3; do
  t0=$(date +%s.%N)
  timeout 120 qemu-system-aarch64 -M virt,gic-version=3 -accel kvm -cpu host -smp 4 -m 512 \
    -nographic -no-reboot -nic none -kernel $K -initrd /ir.cpio.gz \
    -append "console=ttyAMA0 panic=-1 loglevel=4" > /run$i.log 2>&1 || echo "qemu rc=$?"
  t1=$(date +%s.%N)
  echo "run $i wall=$(echo "$t1 - $t0" | awk '{print $1-$3}')s $(grep -a GUEST-UP /run$i.log)"
  grep -aiE 'psci|smp: Brought|GICv3|arch_timer|kvm|Booting Linux' /run$i.log | head -8 | sed 's/^/   /'
done
