#!/usr/bin/env bash
# test-qemu.sh <recovery-set-dir> [workdir] [image-dir]: check a recovery set off the box.
#
# Part A, the real set (static): uImage header and data CRCs, legacy/arm64/kernel/gzip, load/entry,
#   size limits; the gunzipped payload is the builder's payload.bin; the shim's parameters, our DTB
#   (bootargs with ts.recovery=1, initrd placeholders) and the kernel Image sit where they say.
# Part B, qemu (same builder, a qemu variant: the qemu test kernel, a virt DT as "our" DT, load
#   0x48000000 because virt RAM starts at 0x40000000). qemu's -kernel loads the gzip uImage as U-Boot
#   would (header, gunzip to the load address, jump to the entry with x0 = qemu's own DT: the stand-in
#   for QNAP's SPI DT, with a decoy command line). Checks over SSH: our DT and command line are in use
#   (not the decoy), the shim's breadcrumb, the initrd range, recovery mode, watchdog held.
#   B2 also checks the link-local fallback (a second NIC with a link and no DHCP server).
#   With an A/B disk (copy of /var/tmp/qnap-m1/qemu/disk.img, laid out like the SSD):
#     B1 it tries the slots first (switch_root into the good slot);
#     B2 with ts.slot=initramfs it stays in the initramfs, and tools/ts-reinstall rewrites slot B
#        from the build host and puts it on trial;
#     B3 the next boot runs the trial slot B.
# qemu is stopped through its monitor ("quit"); `pkill -x qemu-system-aar` only as a last resort
# (never pkill -f). SSH on 127.0.0.1:${PORT:-2232}.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
Q=$(cd "$HERE/.." && pwd)
export PATH=$PATH:/usr/sbin:/sbin
SET=$(cd "${1:?recovery set dir}" && pwd)
W=${2:-/var/tmp/qnap-recovery/qemu}; mkdir -p "$W"; W=$(cd "$W" && pwd)
IMGDIR=${3:-$(ls -d /var/tmp/qnap-m1/images/*/ 2>/dev/null | sort | tail -1)}
QK=${QEMU_KERNEL:-/var/tmp/qnap-m1/build-qemu/arch/arm64/boot/Image}
SRCDISK=${SRCDISK:-/var/tmp/qnap-m1/qemu/disk.img}
PORT=${PORT:-2232}
O="-p $PORT -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5"
pass=0; fail=0
ok()  { echo "PASS: $*"; pass=$((pass + 1)); }
bad() { echo "FAIL: $*"; fail=$((fail + 1)); }
chk() { local what=$1; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }

echo "== A: the real set in $SET"
python3 - "$SET" <<'EOF' && ok "uImage header/CRCs/limits, payload layout" || bad "uImage static checks"
import gzip, struct, sys, zlib
S = sys.argv[1]
u = open(f'{S}/uImage', 'rb').read()
magic, hcrc, t, size, load, ep, dcrc, os_, arch, typ, comp = struct.unpack('>IIIIIIIBBBB', u[:32])
h = bytearray(u[:64]); h[4:8] = bytes(4)
assert magic == 0x27051956, 'uImage magic'
assert zlib.crc32(bytes(h)) == hcrc, 'header CRC'
assert zlib.crc32(u[64:64 + size]) == dcrc, 'data CRC'
assert (os_, arch, typ, comp) == (5, 22, 2, 1), f'os/arch/type/comp {os_},{arch},{typ},{comp}: want linux/arm64/kernel/gzip'
assert load == ep == 0x4000000, f'load/entry 0x{load:x}/0x{ep:x}'
assert len(u) <= 32 << 20, 'uImage over 32 MB'
p = gzip.decompress(u[64:64 + size])
assert len(p) <= 64 << 20 and load + len(p) <= 0x8000000, 'payload over the bootm limit'
try:
    assert p == open(f'{S}/payload.bin', 'rb').read(), 'payload differs from payload.bin'
except FileNotFoundError:
    pass
assert p[56:60] == b'ARM\x64' and p[0x40:0x44] == b'TSRC', 'shim header'
o_dtb, o_ird, ird_len, ist, ien, o_ker = struct.unpack_from('<QQQQQQ', p, 0x48)
assert struct.unpack_from('>I', p, o_dtb)[0] == 0xd00dfeed, 'DTB magic'
assert p[o_ird:o_ird + 2] == b'\x1f\x8b', 'initramfs is not gzip'
assert o_ker % 0x200000 == 0 and p[o_ker + 56:o_ker + 60] == b'ARM\x64', 'kernel Image'
assert p[o_dtb + ist:o_dtb + ist + 8] == bytes(8) and p[o_dtb + ien:o_dtb + ien + 8] == bytes(8), 'initrd placeholders'
isz, = struct.unpack_from('<Q', p, 16); kisz, = struct.unpack_from('<Q', p, o_ker + 16)
assert isz == o_ker + kisz, 'shim image_size'
assert load + isz <= 0xb000000, 'kernel reaches ramoops'
open('/dev/stdout', 'w').write(f'  payload {len(p)} B, dtb@0x{o_dtb:x} initramfs@0x{o_ird:x} ({ird_len} B) kernel@0x{o_ker:x}, ends 0x{load + isz:x}\n')
EOF
python3 -c "
import struct,sys
p=open('$SET/payload.bin','rb').read(); o=struct.unpack_from('<Q',p,0x48)[0]; n=struct.unpack_from('>I',p,o+4)[0]
open('$W/real.dtb','wb').write(p[o:o+n])"
chk "real DT bootargs carry ts.recovery=1" sh -c "fdtget -t s '$W/real.dtb' /chosen bootargs | grep -qw ts.recovery=1"
chk "real DT is the TS-932PX DT" sh -c "fdtget -t s '$W/real.dtb' / model | grep -q 'TS-932PX'"
for f in rootfs2.ubi:rootfs2 nasconfig.ubi:config; do
  chk "${f%%:*} is valid UBI (volume ${f#*:})" python3 -I "$HERE/ubi-check.py" "$SET/${f%%:*}" "${f#*:}" 131072 2048
done
(cd "$SET" && sha256sum -c --quiet SHA256SUMS) && ok "SHA256SUMS" || bad "SHA256SUMS"

echo "== B: qemu"
# "our" DT for qemu: qemu's virt DT + ramoops (for the breadcrumb) + a marker model
qemu_common="-M virt,gic-version=3 -cpu cortex-a57 -smp 4 -m 2G -display none"
qemu-system-aarch64 ${qemu_common/virt,/virt,dumpdtb=$W/virt-base.dtb,} -device virtio-scsi-pci \
  -device i6300esb -netdev user,id=n0 -device virtio-net-pci,netdev=n0,romfile= >/dev/null 2>&1
dtc -q -I dtb -O dts "$W/virt-base.dtb" | python3 -c '
import sys
s = sys.stdin.read()
s = s.replace("model = \"linux,dummy-virt\";", "model = \"TS932PX-RECOVERY-QEMU\";", 1)
node = """
	reserved-memory {
		#address-cells = <0x02>;
		#size-cells = <0x02>;
		ranges;
		ramoops@50000000 {
			compatible = "ramoops";
			reg = <0x00 0x50000000 0x00 0x200000>;
			record-size = <0x1000>;
			console-size = <0x100000>;
			ftrace-size = <0x1000>;
			pmsg-size = <0x1000>;
			ecc-size = <0x00>;
		};
	};
"""
i = s.index("\tchosen {")
print(s[:i] + node + s[i:])' | dtc -q -I dts -O dtb -o "$W/virt-recovery.dtb" -
echo "console=ttyAMA0 printk.time=1 panic=10 oops=panic watchdog.open_timeout=600 rdinit=/init" > "$W/cmdline"
build_variant() {  # $1 = out dir, $2 = extra cmdline
  KERNEL=$QK DTB=$W/virt-recovery.dtb CMDLINE_FILE=$W/cmdline MODULES_FROM=none LOAD=0x48000000 \
    PMSG_ZONE=0x501ff000 CMDLINE_EXTRA="$2" "$HERE/build-recovery.sh" "$1" > "$1.log" 2>&1 ||
    { cat "$1.log"; exit 1; }
}
build_variant "$W/set-q" "ts.recovery=1"
build_variant "$W/set-q-initramfs" "ts.recovery=1 ts.slot=initramfs"

QPID=
qstop() {
  [ -n "$QPID" ] || return 0
  { echo quit | timeout 5 socat - UNIX-CONNECT:"$W/mon.sock" >/dev/null 2>&1 ||
    echo quit | timeout 5 python3 -c "import socket,sys; s=socket.socket(socket.AF_UNIX); s.connect('$W/mon.sock'); s.sendall(b'quit\n')" ; } 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$QPID" 2>/dev/null || break; sleep 1; done
  if kill -0 "$QPID" 2>/dev/null; then echo "qemu did not quit; pkill -x qemu-system-aar"; pkill -x qemu-system-aar || true; fi
  QPID=
}
trap qstop EXIT
qboot() {  # $1 = uImage, $2 = name; with the test disk
  rm -f "$W/serial-$2.txt" "$W/mon.sock"
  setsid qemu-system-aarch64 $qemu_common \
    -kernel "$1" -append "QNAP-DECOY root=/dev/ram mtdparts=decoy" \
    -device virtio-scsi-pci -drive if=none,id=d0,format=raw,file="$W/disk.img" \
    -device scsi-hd,drive=d0,vendor=ATA,product=CT1000BX500SSD1 \
    -device i6300esb -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22 -device virtio-net-pci,netdev=n0,romfile= \
    -netdev socket,id=n1,listen=127.0.0.1:$((PORT + 100)) -device virtio-net-pci,netdev=n1,romfile= \
    -serial file:"$W/serial-$2.txt" -monitor unix:"$W/mon.sock",server,nowait -no-reboot \
    > "$W/qemu-$2.log" 2>&1 < /dev/null &
  QPID=$!
  for i in $(seq 1 60); do
    sleep 3
    ssh $O root@127.0.0.1 true 2>/dev/null && { echo "  $2: SSH up after ~$((i * 3)) s"; return 0; }
    kill -0 $QPID 2>/dev/null || { echo "  $2: qemu exited"; tail -5 "$W/qemu-$2.log"; return 1; }
  done
  echo "  $2: no SSH after 180 s"; tail -20 "$W/serial-$2.txt"; return 1
}
R() {  # ssh with retries: the image's own dropbear takes over a few seconds after switch_root
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    ssh $O root@127.0.0.1 "$@" && return 0
    [ $? = 255 ] || return 1
    sleep 3
  done
  return 1
}

if pgrep -x qemu-system-aar >/dev/null; then echo "another qemu is running: not starting (its SSH port may clash)" >&2; exit 1; fi
cp --sparse=always "$SRCDISK" "$W/disk.img"

echo "-- B1: recovery uImage, A/B disk: tries the slots first"
if qboot "$W/set-q/uImage" b1; then
  ok "B1 boots from the uImage; SSH (key only) up"
  for _ in $(seq 1 20); do R 'test -s /run/ts-slot' && break; sleep 3; done; sleep 5
  R 'cat /proc/device-tree/model' | grep -q TS932PX-RECOVERY-QEMU && ok "B1 our DT in use (model)" || bad "B1 our DT not in use"
  c=$(R 'cat /proc/cmdline' || true); echo "  cmdline: $c"
  case $c in *QNAP-DECOY*) bad "B1 decoy command line in use" ;; *ts.recovery=1*) ok "B1 our bootargs in use" ;; *) bad "B1 cmdline" ;; esac
  bc=$(R 'cat /sys/fs/pstore/pmsg-ramoops-0 2>/dev/null; grep -h recovery-shim /run/pstore.txt 2>/dev/null' | grep -m1 recovery-shim || true)
  echo "  breadcrumb: $bc"
  x0=$(echo "$bc" | sed -n 's/.* x0=\([0-9a-f]*\).*/\1/p'); dt=$(echo "$bc" | sed -n 's/.* dtb=\([0-9a-f]*\).*/\1/p')
  [ -n "$x0" ] && [ -n "$dt" ] && [ "$x0" != "$dt" ] && ok "B1 shim swapped x0 (0x$x0) for our DTB (0x$dt)" || bad "B1 shim breadcrumb"
  ird=$(R 'od -An -tx1 /proc/device-tree/chosen/linux,initrd-start' | tr -d ' \n' || true)
  echo "$bc" | grep -q "initrd=0*${ird#0*}" && ok "B1 initrd-start 0x$ird set by the shim" || bad "B1 initrd-start $ird"
  R 'cat /run/ts-slot 2>/dev/null' | grep -qE '^[ab]$' && ok "B1 switched into slot $(R 'cat /run/ts-slot')" || bad "B1 did not switch into a slot"
  R 'grep -h -e "recovery mode" -e "slot:" -e watchdog /run/boot.log' | sed 's/^/  log: /'
  R 'grep -q "recovery mode" /run/boot.log' && ok "B1 initramfs ran in recovery mode" || bad "B1 recovery mode"
  R 'readlink /proc/1/fd/3' | grep -q watchdog && ok "B1 PID 1 holds the watchdog" || bad "B1 watchdog"
  if R 'grep -q ts.recovery /sbin/ts-init'; then
    R 'touch /run/keep'; sleep 7
    R 'grep -q "deadline extended" /run/boot.log' && bad "B1 keep re-armed the auto-return" || ok "B1 /run/keep does not re-arm an auto-return"
  else
    echo "SKIP: B1 /run/keep check: this slot's image predates the ts-init recovery guard"
  fi
  R 'ts-slot show /run/ts/boot/slot.env 2>/dev/null || ts-boot-record show 2>/dev/null' | sed 's/^/  record: /' || true
fi
qstop

echo "-- B2: ts.slot=initramfs; tools/ts-reinstall slot b from the build host"
if qboot "$W/set-q-initramfs/uImage" b2; then
  ok "B2 boots; SSH up in the initramfs"
  [ -z "$(R 'cat /run/ts-slot 2>/dev/null')" ] && ok "B2 stayed in the initramfs" || bad "B2 switched to a slot"
  # second NIC: link up (virtio), no DHCP server behind it; the link-local fallback runs every 45 s
  sleep 95
  ll=$(R 'ip -4 -o addr' | awk '/169\.254\.100\.100/ {print $2}' || true)
  [ "$ll" = eth1 ] && ok "B2 link-local 169.254.100.100/16 on eth1 (no lease), none on eth0 (DHCP)" || bad "B2 link-local on '$ll'"
  R 'ls /sbin/ts-reinstall' >/dev/null && ok "B2 ts-reinstall present" || bad "B2 ts-reinstall missing"
  if NAS=127.0.0.1 PORT=$PORT "$Q/tools/ts-reinstall" "$IMGDIR" b 2 > "$W/reinstall.log" 2>&1; then
    ok "B2 ts-reinstall wrote slot b ($(basename "$IMGDIR"))"
  else
    # slot b may be the good one on this disk: then the guard must have refused; retry slot a
    if grep -q "is the good slot" "$W/reinstall.log"; then
      ok "B2 ts-reinstall refused the good slot b without FORCE"
      NAS=127.0.0.1 PORT=$PORT "$Q/tools/ts-reinstall" "$IMGDIR" a 2 >> "$W/reinstall.log" 2>&1 &&
        ok "B2 ts-reinstall wrote slot a" || bad "B2 ts-reinstall slot a"
    else bad "B2 ts-reinstall"; fi
  fi
  sed 's/^/  /' "$W/reinstall.log"
fi
qstop
TRIAL=$(sed -n 's/^TRIAL=//p' "$W/reinstall.log" | tail -1)

echo "-- B3: next boot runs the trial slot ${TRIAL:-?}"
if qboot "$W/set-q/uImage" b3; then
  for _ in $(seq 1 20); do R 'test -s /run/ts-slot' && break; sleep 3; done
  s=$(R 'cat /run/ts-slot 2>/dev/null' || true)
  [ -n "$TRIAL" ] && [ "$s" = "$TRIAL" ] && R 'test -e /run/ts-trial' && ok "B3 booted trial slot $s" || bad "B3 booted slot '${s}', trial was '${TRIAL}'"
fi
qstop
echo "== $pass passed, $fail failed"
[ $fail = 0 ]
