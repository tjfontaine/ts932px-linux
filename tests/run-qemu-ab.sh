#!/usr/bin/env bash
# One "boot" of the A/B system in qemu: the qemu test kernel + an image's initramfs, the disk from
# mk-qemu-disk.sh on virtio-scsi with the SSD's model string, i6300esb watchdog, SSH on
# 127.0.0.1:2222. -no-reboot: a restart ends qemu (stands for "back in QTS").
#   ./run-qemu-ab.sh <kernel-workdir> <stage-dir> <disk> [extra cmdline]     (runs in the background)
set -euo pipefail
K=${1:?}; S=${2:?}; DISK=${3:?}; X=${4:-}
W=$(dirname "$DISK")
rm -f "$W/serial.txt"
setsid qemu-system-aarch64 -M virt,gic-version=3 -cpu cortex-a57 -smp 4 -m 2G -display none \
  -kernel "$K/build-qemu/arch/arm64/boot/Image" -initrd "$S/initramfs.cpio.gz" \
  -append "console=ttyAMA0 printk.time=1 panic=10 oops=panic watchdog.open_timeout=600 rdinit=/init ${HEALTH-ts.health=ssh} $X" \
  -device virtio-scsi-pci -drive if=none,id=d0,format=raw,file="$DISK" \
  -device scsi-hd,drive=d0,vendor=ATA,product=CT1000BX500SSD1 \
  -device i6300esb -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22 -device virtio-net-pci,netdev=n0,romfile= \
  -serial file:"$W/serial.txt" -no-reboot > "$W/qemu.log" 2>&1 < /dev/null &
echo "qemu pid $!"
