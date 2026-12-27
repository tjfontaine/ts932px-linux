#!/usr/bin/env bash
# vm.sh <mod> <phase> [timeout-seconds]: one qemu boot of the zfs-accel test VM (foreground).
set -euo pipefail
export PATH=$PATH:/usr/sbin:/sbin
W=/var/tmp/zfs-accel; V=$W/vm; mkdir -p $V
MOD=$1; PH=$2; TO=${3:-3600}; CPU=${CPU:-cortex-a57}
if [ ! -f $V/payload.img ]; then
  truncate -s 1G $V/payload.img; mkfs.ext4 -q -F -L payload -d $W/payload $V/payload.img
fi
for i in 1 2 3 4 5 6; do [ -f $V/d$i.img ] || { truncate -s 4G $V/d$i.img; sgdisk -o -n 1:2048:0 -t 1:bf01 $V/d$i.img >/dev/null; }; done
A=(-device virtio-scsi-pci,id=vs
   -drive if=none,id=r0,format=raw,readonly=on,file=$W/root.erofs -device scsi-hd,drive=r0,bus=vs.0,vendor=QEMU,product=ROOTIMG
   -drive if=none,id=p0,format=raw,file=$V/payload.img -device scsi-hd,drive=p0,bus=vs.0,vendor=QEMU,product=PAYLOAD)
for i in 1 2 3 4 5 6; do
  A+=(-drive if=none,id=d$i,format=raw,cache=unsafe,file=$V/d$i.img -device scsi-hd,drive=d$i,bus=vs.0,vendor=QEMU,product=ZDATA$i)
done
/usr/sbin/e2fsck -fy $V/payload.img >/dev/null 2>&1 || true
echo "== boot $MOD $PH cpu=$CPU $(date +%T)"
t0=$(date +%s)
timeout $TO qemu-system-aarch64 -M virt,gic-version=3 -cpu $CPU -smp 4 -m 3G -display none -nic none \
  -kernel $W/kbuild/arch/arm64/boot/Image -initrd $W/initramfs.cpio.gz \
  -append "console=ttyAMA0 panic=-1 rdinit=/init zt.mod=$MOD zt.phase=$PH" \
  "${A[@]}" -serial file:$V/serial-$PH.txt -no-reboot > $V/qemu-$PH.log 2>&1 || echo "qemu rc=$?"
echo "== exit after $(( $(date +%s) - t0 ))s"
/usr/sbin/e2fsck -fy $V/payload.img >/dev/null 2>&1 || true
debugfs -R "cat /results/$PH.log" $V/payload.img 2>/dev/null
