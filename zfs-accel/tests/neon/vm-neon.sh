#!/usr/bin/env bash
# vm-neon.sh <phase> [timeout-s]: boot the ZTS rootfs image directly (root=/dev/sda) with six data disks.
set -euo pipefail
export PATH=$PATH:/usr/sbin:/sbin
W=/var/tmp/zfs-accel/neon; PH=$1; TO=${2:-14400}
for i in 1 2 3 4 5 6; do rm -f $W/d$i.img; truncate -s 2G $W/d$i.img; sgdisk -o -n 1:2048:0 -t 1:bf01 $W/d$i.img >/dev/null; done
A=(-device virtio-scsi-pci,id=vs -drive if=none,id=r0,format=raw,cache=unsafe,file=$W/zts-root.img -device scsi-hd,drive=r0,bus=vs.0,scsi-id=0,lun=0)
for i in 1 2 3 4 5 6; do
  A+=(-drive if=none,id=d$i,format=raw,cache=unsafe,file=$W/d$i.img -device scsi-hd,drive=d$i,bus=vs.0,scsi-id=$i,lun=0)
done
echo "== boot $PH $(date +%T)"; t0=$(date +%s)
timeout $TO qemu-system-aarch64 -M virt,gic-version=3 -cpu cortex-a57 -smp 4 -m 2G -display none -nic none \
  -kernel $W/kbuild/arch/arm64/boot/Image \
  -append "console=ttyAMA0 panic=-1 root=/dev/sda rw rootfstype=ext4 init=/neon/neon-init nt.phase=$PH" \
  "${A[@]}" -serial file:$W/serial-$PH.txt -no-reboot > $W/qemu-$PH.log 2>&1 || echo "qemu rc=$?"
echo "== exit after $(( $(date +%s) - t0 ))s"
e2fsck -fy $W/zts-root.img >/dev/null 2>&1 || true
debugfs -R "cat /neon/$PH.log" $W/zts-root.img 2>/dev/null > $W/$PH.log; wc -l $W/$PH.log
