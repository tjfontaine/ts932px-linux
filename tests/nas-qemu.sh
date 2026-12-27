#!/usr/bin/env bash
# qemu rig for the NAS role (milestone 2), off the box: the qemu test kernel boots a built image
# (root.erofs) through a minimal initramfs (no A/B slot logic: that has its own rig, run-qemu-ab.sh),
# with a ts-state disk and five sparse 4 TB "HDDs" plus a 1 TB "SSD" on an emulated AHCI controller,
# partitioned like QTS leaves them (partitions 1, 2, 4, 5 = QTS md members, 3 = the freed data
# partition). libata sees real ATA IDENTIFY data, so /dev/disk/by-id names, rotational flags and
# smartctl behave as on the box.
#
#   nas-qemu.sh disks <dir>                      sparse disks (+ a fake md superblock on hdd5 p3)
#   nas-qemu.sh boot <dir> <qemu-Image> <image-dir>   start qemu in the background (pid in <dir>/qemu.pid)
#     <qemu-Image>: a qemu kernel built from the SAME .config as the image's modules plus tests/qemu.config
#     (a stale build-qemu fails every insmod: "struct module size" mismatch). See the plan doc.
#   nas-qemu.sh stop <dir>                       stop this rig's qemu (by pid; never pkill)
# SSH: ssh -p $SSH_PORT root@127.0.0.1 (default 2242; the image's authorized key). Also forwarded:
# SMB 445 -> $SMB_PORT (4452), node_exporter 9100 -> $NE_PORT (19119).
set -euo pipefail
export PATH=$PATH:/usr/sbin:/sbin
HERE=$(cd "$(dirname "$0")" && pwd)
SSH_PORT=${SSH_PORT:-2242}; SMB_PORT=${SMB_PORT:-4452}; NE_PORT=${NE_PORT:-19119}
HDD_SECTORS=7814037168      # 4 TB
SSD_SECTORS=1953525168      # 1 TB (Crucial BX500)

# qts_layout <file> <sectors>: QTS's GPT on a data disk (sizes as measured on the box's SSD; the
# data partition 3 fills the middle). All partitions are named "primary", as QTS names them.
qts_layout() {
  local f=$1 n=$2 p5e p5s p4e p4s
  p5e=$((n - 21169)); p5s=$((p5e - 15663367)); p4e=$((p5s - 8)); p4s=$((p4e - 1077736))
  rm -f "$f"; truncate -s $((n * 512)) "$f"
  sgdisk -o "$f" >/dev/null
  sgdisk -a 8 -n 1:40:1060289 -n 2:1060296:2120579 -n 3:2120584:$((p4s - 9)) -n 4:$p4s:$p4e -n 5:$p5s:$p5e \
    -c 1:primary -c 2:primary -c 3:primary -c 4:primary -c 5:primary "$f" >/dev/null
  # Recognisable bytes at the start and end of the QTS partitions, so a test can prove they are untouched.
  for p in 1 2 4 5; do
    local s e
    s=$(sgdisk -i $p "$f" | sed -n 's/^First sector: \([0-9]*\).*/\1/p'); e=$(sgdisk -i $p "$f" | sed -n 's/^Last sector: \([0-9]*\).*/\1/p')
    printf 'QTS-PART-%s-HEAD' $p | dd of="$f" bs=512 seek=$s conv=notrunc status=none
    printf 'QTS-PART-%s-TAIL' $p | dd of="$f" bs=512 seek=$e conv=notrunc status=none
  done
}

# fake_md <file> <partition>: an md v1.2 superblock (valid checksum) at 4 KiB into the partition, as an
# old QTS RAID member would carry, so ts-zpool-create's --clear-md path can be tested.
fake_md() {
  local s; s=$(sgdisk -i "$2" "$1" | sed -n 's/^First sector: \([0-9]*\).*/\1/p')
  python3 -I - "$1" $((s * 512 + 4096)) <<'EOF'
import struct, sys, os
f, off = sys.argv[1], int(sys.argv[2])
sb = bytearray(1024)
struct.pack_into("<IIII", sb, 0, 0xa92b4efc, 1, 0, 0)          # magic, major 1, feature map, pad
sb[16:32] = os.urandom(16)                                    # set uuid
sb[32:64] = b"qts:1".ljust(32, b"\0")                         # set name
struct.pack_into("<Q", sb, 64, 0)                              # ctime
struct.pack_into("<iI", sb, 72, 6, 64)                         # level 6, layout
struct.pack_into("<Q", sb, 80, 1 << 30)                        # size
struct.pack_into("<II", sb, 88, 128, 5)                        # chunk, raid_disks
struct.pack_into("<Q", sb, 128, 2048)                          # data_offset
struct.pack_into("<Q", sb, 136, 1 << 30)                       # data_size
struct.pack_into("<Q", sb, 144, 8)                             # super_offset (sectors) = 4 KiB
struct.pack_into("<I", sb, 160, 4)                             # dev_number
max_dev = 5
struct.pack_into("<I", sb, 220, max_dev)                       # max_dev
for i in range(max_dev):
    struct.pack_into("<H", sb, 256 + 2 * i, i)
size = 256 + 2 * max_dev
struct.pack_into("<I", sb, 216, 0)
csum = sum(struct.unpack_from("<I", sb, i)[0] for i in range(0, size - 3, 4))
if size % 4 == 2:
    csum += struct.unpack_from("<H", sb, size - 2)[0]
csum = (csum & 0xffffffff) + (csum >> 32)
struct.pack_into("<I", sb, 216, csum & 0xffffffff)
with open(f, "r+b") as fh:
    fh.seek(off); fh.write(sb)
EOF
}

case ${1:-} in
disks)
  D=${2:?dir}; mkdir -p "$D"
  for i in 1 2 3 4 5; do qts_layout "$D/hdd$i.img" $HDD_SECTORS; done
  qts_layout "$D/ssd.img" $SSD_SECTORS
  fake_md "$D/hdd5.img" 3
  # ts-state: a GPT disk with one partition named ts-state (ext4), as on the box's SSD.
  rm -f "$D/state.img"; truncate -s 2G "$D/state.img"
  sgdisk -o -n 1:2048:0 -c 1:ts-state "$D/state.img" >/dev/null
  rm -f "$D/state.part"; truncate -s $(( (4194270 - 2048 + 1) * 512 )) "$D/state.part"
  mkfs.ext4 -q -F -L ts-state "$D/state.part"
  dd if="$D/state.part" of="$D/state.img" bs=1M seek=1 conv=notrunc,sparse status=none; rm -f "$D/state.part"
  ls -ls "$D"
  ;;
boot)
  D=${2:?dir}; KI=${3:?qemu kernel Image}; I=${4:?image dir}
  # Minimal initramfs: the image's static busybox; mounts the erofs (disk model ROOTIMG) under a
  # tmpfs overlay, ts-state (GPT name ts-state) at /run/ts/state, and switch_roots into ts-init.
  IR=$D/initramfs; rm -rf "$IR"; mkdir -p "$IR"/{bin,dev,proc,sys,new}
  fsck.erofs --extract="$IR/x" "$I/root.erofs" >/dev/null 2>&1 || true
  cp "$IR/x/usr/bin/busybox" "$IR/bin/busybox"; rm -rf "$IR/x"
  cat > "$IR/init" <<'EOF'
#!/bin/busybox sh
/bin/busybox --install -s /bin
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev
echo "nas-qemu init: waiting for disks" > /dev/kmsg
root=; state=
for i in $(seq 1 50); do
  for b in /sys/block/sd*; do
    [ -e "$b/device/model" ] || continue
    case $(cat $b/device/model) in ROOTIMG*) root=/dev/${b##*/} ;; esac
    for u in $b/sd*/uevent; do grep -qx PARTNAME=ts-state "$u" 2>/dev/null && state=/dev/$(sed -n 's/^DEVNAME=//p' "$u"); done
  done
  [ -n "$root" ] && [ -n "$state" ] && break; sleep 0.2
done
mkdir -p /ro /rw; mount -t erofs -o ro "$root" /ro || { echo "no root image" > /dev/kmsg; sleep 5; reboot -f; }
mount -t tmpfs -o mode=0755 tmpfs /rw; mkdir -p /rw/u /rw/w
mount -t overlay overlay -o lowerdir=/ro,upperdir=/rw/u,workdir=/rw/w /new
mount -t tmpfs -o mode=0755 tmpfs /new/run
mkdir -p /new/run/ts/state; mount -t ext4 "$state" /new/run/ts/state
echo q > /new/run/ts-slot
echo 360000 > /new/run/ts/deadline          # no auto-return in the rig
for m in dev proc sys; do mount --move /$m /new/$m; done
exec switch_root /new /usr/sbin/ts-init
EOF
  chmod 0755 "$IR/init"
  (cd "$IR" && find . | cpio -o -H newc --quiet | gzip -1) > "$D/initramfs.cpio.gz"
  A=(-device ich9-ahci,id=ahci)
  for i in 1 2 3 4 5; do
    A+=(-drive "if=none,id=h$i,format=raw,file=$D/hdd$i.img" -device "ide-hd,drive=h$i,bus=ahci.$((i - 1)),model=WDC WD40EFRX-68N32N0,serial=WD-TESTDISK000$i,rotation_rate=5400")
  done
  A+=(-drive "if=none,id=s1,format=raw,file=$D/ssd.img" -device "ide-hd,drive=s1,bus=ahci.5,model=CT1000BX500SSD1,serial=TESTSSD0001,rotation_rate=1")
  rm -f "$D/serial.txt"
  setsid qemu-system-aarch64 -M virt,gic-version=3 -cpu cortex-a57 -smp 4 -m 2G -display none \
    -kernel "$KI" -initrd "$D/initramfs.cpio.gz" \
    -append "console=ttyAMA0 printk.time=1 panic=10 oops=panic watchdog.open_timeout=600 rdinit=/init" \
    -device virtio-scsi-pci,id=vs \
    -drive if=none,id=r0,format=raw,readonly=on,file="$I/root.erofs" -device scsi-hd,drive=r0,bus=vs.0,vendor=QEMU,product=ROOTIMG \
    -drive if=none,id=st,format=raw,file="$D/state.img" -device scsi-hd,drive=st,bus=vs.0,vendor=QEMU,product=STATE \
    "${A[@]}" \
    -device i6300esb -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22,hostfwd=tcp:127.0.0.1:$SMB_PORT-:445,hostfwd=tcp:127.0.0.1:$NE_PORT-:9100 \
    -device virtio-net-pci,netdev=n0,romfile= \
    -serial file:"$D/serial.txt" -no-reboot > "$D/qemu.log" 2>&1 < /dev/null &
  echo $! > "$D/qemu.pid"; echo "qemu pid $! (ssh -p $SSH_PORT root@127.0.0.1)"
  ;;
stop)
  D=${2:?dir}; p=$(cat "$D/qemu.pid" 2>/dev/null) || exit 0
  [ "$(cat /proc/$p/comm 2>/dev/null)" = qemu-system-aar ] && kill "$p" && echo "stopped qemu $p" || echo "not running"
  ;;
*) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2 ;;
esac
