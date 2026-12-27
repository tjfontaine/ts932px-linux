#!/bin/sh
# Runs inside the VM (chrooted into the image). zt.mod=stock|kcapi zt.phase=<name> on the cmdline.
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
P=/payload
for a in $(cat /proc/cmdline); do case $a in zt.mod=*) MOD=${a#*=} ;; zt.phase=*) PHASE=${a#*=} ;; esac; done
LOG=$P/results/$PHASE.log; mkdir -p $P/results
main() {
echo "=== phase $PHASE module $MOD $(date -u +%FT%TZ) kernel $(uname -r)"
KR=$(uname -r)
rm -rf /lib/modules/$KR; cp -a $P/modules/lib/modules/$KR /lib/modules/
mkdir -p /lib/modules/$KR/extra; cp $P/zfs-$MOD/*.ko /lib/modules/$KR/extra/
depmod -a
modprobe zfs || { echo "FATAL: modprobe zfs"; dmesg | tail -20; return 1; }
echo "zfs module: $(cat /sys/module/zfs/version 2>/dev/null) srcversion $(cat /sys/module/zfs/srcversion)"
echo "icp_gcm_impl: $(cat /sys/module/zfs/parameters/icp_gcm_impl 2>/dev/null) icp_aes_impl: $(cat /sys/module/zfs/parameters/icp_aes_impl 2>/dev/null)"
if grep -q ' zio_crypt_aead_create' /proc/kallsyms; then echo "backend: kernel crypto API (zio_crypt_aead_create present)"; else echo "backend: ICP"; fi
# data disks: model ZDATA
DISKS=; for b in /sys/block/sd*; do case $(cat $b/device/model) in ZDATA*) DISKS="$DISKS /dev/${b##*/}1" ;; esac; done
echo "data disks:$DISKS"
. $P/lib.sh
phase_$PHASE
echo "=== end phase $PHASE rc=$? $(date -u +%FT%TZ)"
}
main 2>&1 | tee -a $LOG > /dev/console
sync
# a "crash" phase leaves the pool imported and powers off without syncing
if [ -f /run/crash ]; then poweroff -n -f; fi
zpool export -a 2>/dev/null; sync; poweroff -f
