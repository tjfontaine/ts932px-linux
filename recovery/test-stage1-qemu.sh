#!/usr/bin/env bash
# test-stage1-qemu.sh <stage1-out-dir> [workdir]: check a stage-1 build off the box.
#
# Part A, the real image (static): recovery/uimage-check.py (U-Boot's bootm checks + board limits),
#   the shim's parameter block, and its first instructions: the SP805 is armed before anything else.
# Part B, qemu: the same builder with qemu addresses (virt RAM from 0x40000000: load 0x48000000,
#   QTS entered at 0x40080000, ramoops at 0x50000000 with the counter 64 B before its end and the
#   keeper at 0x501ffc00), the qemu test kernel as stage-1's kernel, and the box's real QTS 4.2 Image
#   as the bundled QTS. qemu's -kernel does what U-Boot does with a gzip uImage (gunzip to the load
#   address, jump with x0 = its own DT, the stand-in for QNAP's, with a decoy command line that turns
#   on 4.2's pl011 earlycon). The guest's RAM is a shared file, and recovery/sp805-emu.py plays an
#   SP805 (500 MHz, 17 s from the last reload to the reset, as on the box) on the page at 0x50300000:
#   the shim arms it, stage-1's kernel drives it through sp805-wdt (an "arm,sp805" node in the test
#   DT), the keeper reloads it, and its second expiry resets the VM. QTS 4.2 can't reach userspace
#   under qemu (it stops in its own early boot), which makes it the hang case; the emulator's
#   --pet-file stands in for a healthy QTS's qwatchdogd. Builds: KEEP_SECS=60, keeper tried from
#   core 1 (-smp 2), PSCI by hvc (EL1) or smc (EL2, virtualization=on).
#   B1 counter + rescue (v2, 2026-12-12; v1 booted QTS here): ts-boot:/stage1-test-hang=3; starts
#      1, 2, 3 stop petting and the SP805 resets the VM; the 4th start takes the shim's rescue path
#      (breadcrumb path=rescue, counter 3/path 2); the rescue settles (counter 0, visit 1) and, with
#      nobody logged in, restarts into stage-1 (test timers: settle 20 s, retry 60 s); the whole
#      cycle again (visit 2), and a third time, after which the rescue stays (no reset for 90 s).
#   B2 normal path at EL2 (virtualization=on): the shim runs at EL2, stage-1 clears the counter just
#      before the jump, counts it on ts-boot and kexecs slot b (kexec_file here: the qemu kernel has
#      no kexec_load). The slot's boot after the kexec is not checked in qemu (see B2 below).
#   B3 ts-boot:/qts-once and a healthy QTS: removed, counter set to 3, restart, QTS's kernel boots
#      with the keeper; 25 s later the stand-in qwatchdogd starts reloading the SP805; the keeper
#      hands over; no reset for 2 minutes (past KEEP_SECS); the stand-in stops; the SP805 resets.
#   B4 ts-boot:/stage1-jumps at 3 without boot-ok: recovery mode (v1: QTS).
#   B5 no spare core (-smp 1): the shim stops the SP805 and still boots QTS.
#   B6 ts-boot:/rescue-once: removed, the rescue comes up disk-free with key-only SSH (over the
#      forwarded port); a logged-in session holds the retry.
#   B7 the v3 build (no QTS Image): ts-boot:/qts-once is removed and ignored, slot b is kexec'd;
#      v3's rescue-once works the same.
# qemu is stopped through its monitor ("quit"); `pkill -x qemu-system-aar` only as a last resort.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
export PATH=$PATH:/usr/sbin:/sbin
S1=$(cd "${1:?stage-1 out dir}" && pwd)
W=${2:-/var/tmp/qnap-m2/s1-qemu}; mkdir -p "$W"; W=$(cd "$W" && pwd)
QK=${QEMU_KERNEL:-/var/tmp/qnap-m1/build-qemu/arch/arm64/boot/Image}
PORT=${PORT:-2233}
O="-p $PORT -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5"
pass=0; fail=0
ok()  { echo "PASS: $*"; pass=$((pass + 1)); }
bad() { echo "FAIL: $*"; fail=$((fail + 1)); }

echo "== A: the real image in $S1"
python3 "$HERE/uimage-check.py" "$S1/stage1.uImage" "$S1/payload.bin" | sed 's/^/  /' && ok "uimage-check (bootm rules, 32 MB slot, 64 MB payload)" || bad "uimage-check"
python3 - "$S1/payload.bin" <<'EOF' && ok "shim: parameter block v2, rescue overlay, QTS Image (v2) or none (v3), kernel, entry sequence arms the SP805 first" || bad "shim static checks"
import gzip, struct, sys, zlib
p = open(sys.argv[1], 'rb').read()
assert p[56:60] == b'ARM\x64' and p[0x40:0x44] == b'TSS1' and struct.unpack_from('<I', p, 0x44)[0] == 2
o_dtb, o_ird, ird_len, ist, ien, o_ker, o_qts, qlen, qdest, rsz = struct.unpack_from('<10Q', p, 0x48)
assert struct.unpack_from('>I', p, o_dtb)[0] == 0xd00dfeed
assert p[o_ird:o_ird + 2] == b'\x1f\x8b'
assert rsz > ird_len, 'rescue overlay'
o_rov = (o_ird + ird_len + 0xfff) & ~0xfff
assert p[o_ird + ird_len:o_rov] == bytes(o_rov - o_ird - ird_len), 'NUL padding before the overlay'
d = zlib.decompressobj(31); ov = d.decompress(p[o_rov:o_ird + rsz]); assert d.eof and not d.unused_data.strip(b'\0')
assert b'etc/ts-rescue' in ov, 'overlay holds /etc/ts-rescue'
if qlen:
    assert p[o_qts + 56:o_qts + 60] == b'ARM\x64' and qdest == 0x4080000
    print(f'  v2: QTS Image {qlen} B at 0x{o_qts:x}; rescue overlay {o_ird + rsz - o_rov} B')
else:
    assert o_qts == 0 and qdest == 0
    print(f'  v3: no QTS Image; rescue overlay {o_ird + rsz - o_rov} B')
assert o_ker % 0x200000 == 0 and p[o_ker + 56:o_ker + 60] == b'ARM\x64'
# entry: b start; start: ldr x9,=WDT; ldr w10,=KEY; str w10,[x9,#0xc00]; str wzr,[x9,#8];
# mov w10,#-1; str w10,[x9]; mov w10,#1; str w10,[x9,#0xc]; mov w10,#3; str w10,[x9,#8];
# str wzr,[x9,#0xc00]; dsb sy
b0, = struct.unpack_from('<I', p, 0); start = (b0 & 0x3ffffff) * 4
ins = struct.unpack_from('<12I', p, start)
def lit(i, sz):
    off = ((ins[i] >> 5) & 0x7ffff) * 4
    return struct.unpack_from('<Q' if sz == 8 else '<I', p, start + 4 * i + off)[0]
assert ins[0] & 0xff00001f == 0x58000009 and lit(0, 8) == 0xfd88c000, 'ldr x9, =0xfd88c000'
assert ins[1] & 0xff00001f == 0x1800000a and lit(1, 4) == 0x1acce551, 'ldr w10, =unlock key'
assert ins[2:] == (0xb90c012a, 0xb900093f, 0x1280000a, 0xb900012a, 0x5280002a, 0xb9000d2a,
                   0x5280006a, 0xb900092a, 0xb90c013f, 0xd5033f9f), 'SP805 arming sequence'
print(f'  entry at 0x{start:x}: SP805 armed by instructions 2-13 of the image')
EOF

echo "== B: qemu"
QC="-cpu cortex-a57 -m 2G -display none"
RAMF=/dev/shm/s1q-ram-$$; WOFF=0x10300000    # SP805 page: 0x50300000 - 0x40000000
mkdtb() {  # $1 = machine opts, $2 = out
  qemu-system-aarch64 -M "$1,dumpdtb=$W/base.dtb" $QC -smp 2 -device virtio-scsi-pci \
    -netdev user,id=n0 -device virtio-net-pci,netdev=n0,romfile= >/dev/null 2>&1
  dtc -q -I dtb -O dts "$W/base.dtb" | python3 -c '
import sys
s = sys.stdin.read().replace("model = \"linux,dummy-virt\";", "model = \"TS932PX-STAGE1-QEMU\";", 1)
node = """
	reserved-memory {
		#address-cells = <0x02>;
		#size-cells = <0x02>;
		ranges;
		ramoops@50000000 {
			compatible = "ramoops";
			reg = <0x00 0x50000000 0x00 0x200000>;
			no-map;
			record-size = <0x1000>;
			console-size = <0x100000>;
			ftrace-size = <0x1000>;
			pmsg-size = <0x1000>;
			ecc-size = <0x00>;
		};
	};
	sp805clk {
		compatible = "fixed-clock";
		#clock-cells = <0x00>;
		clock-frequency = <500000000>;
		phandle = <0x7777>;
	};
	watchdog@50300000 {
		compatible = "arm,sp805", "arm,primecell";
		reg = <0x00 0x50300000 0x00 0x1000>;
		clocks = <0x7777 0x7777>;
		clock-names = "wdog_clk", "apb_pclk";
	};
"""
# the SP805 page is cut out of RAM (not reserved-memory: AMBA cannot claim a reserved range)
m = "reg = <0x00 0x40000000 0x00 0x80000000>;"
assert s.count(m) == 1, "memory node"
s = s.replace(m, "reg = <0x00 0x40000000 0x00 0x10300000 0x00 0x50301000 0x00 0x6fcff000>;")
i = s.index("\tchosen {")
print(s[:i] + node + s[i:])' | dtc -q -I dts -O dtb -o "$2" -
}
mkdtb virt,gic-version=3 "$W/virt-el1.dtb"
mkdtb virt,gic-version=3,virtualization=on "$W/virt-el2.dtb"
QCL="console=ttyAMA0 printk.time=1 watchdog.open_timeout=600 rdinit=/init ts.recovery=1 ts.stage1=1 ts.s1cnt=0x501fffc0 ts.s1wdt=0x50300000 ts.rescue_settle=20 ts.rescue_retry=60"
grep -q 0x7777 <(dtc -q -I dtb -O dts "$W/base.dtb" | grep phandle) && { echo "phandle 0x7777 taken" >&2; exit 1; }
for v in el1 el2 el1-v3; do
  psci=hvc; [ $v = el2 ] && psci=smc
  qts=${QTS_UIMAGE:-/var/tmp/qnap-m2/qts-own-uImage}; [ $v = el1-v3 ] && qts=none
  KERNEL=$QK DTB=$W/virt-${v%-v3}.dtb MODULES_DIR= CMDLINE="$QCL" LOAD=0x48000000 QTS_DEST=0x40080000 \
    CNT_ADDR=0x501fffc0 WDT_BASE=0x50300000 PMSG_ZONE=0x501ff000 KEEPER_ADDR=0x501ffc00 KEEP_SECS=60 \
    KEEPER_CPU_FIRST=1 PSCI=$psci QTS_UIMAGE=$qts MACS_FILE= "$HERE/build-stage1.sh" "$W/q-$v" > "$W/q-$v.log" 2>&1 ||
    { tail -20 "$W/q-$v.log"; exit 1; }
done
INITRD=$W/q-el1/initramfs-work/initramfs.cpio.gz

# test disks: GPT, one partition "ts-boot" (ext4) holding slot.env and b/ (qemu kernel, its DT,
# the same initramfs in normal mode staying in the initramfs, a cmdline)
mkdisk() {  # $1 = name, then files to add as name=content
  local d=$W/disk-$1 r=$W/tsb-$1; rm -rf "$r"; mkdir -p "$r/b"
  printf 'SEQ=1\nGOOD=b\nTRIAL=\nTRIES=0\nBAD=\nA_VERSION=\nB_VERSION=qemu-slot-b\n' > "$r/slot.env"
  cp "$QK" "$r/b/Image"; cp "$W/virt-el2.dtb" "$r/b/ts932px.dtb"; cp "$INITRD" "$r/b/initramfs.cpio.gz"
  echo "console=ttyAMA0 printk.time=1 watchdog.open_timeout=600 rdinit=/init ts.slot=initramfs" > "$r/b/cmdline"
  shift; for kv in "$@"; do printf '%s\n' "${kv#*=}" > "$r/${kv%%=*}"; done
  truncate -s 0 "$d.img"; truncate -s 128M "$d.img"
  sgdisk -o -n 1:2048:+96M -c 1:ts-boot "$d.img" >/dev/null && sgdisk -p "$d.img" | grep -q ts-boot
  mkfs.ext4 -q -F -d "$r" "$d.part" 96M
  dd if="$d.part" of="$d.img" bs=1M seek=1 conv=notrunc status=none; rm -f "$d.part"
}
mkdisk hang stage1-test-hang=3
mkdisk ok
mkdisk qts qts-once=1
mkdisk jumps "stage1-jumps=3 0123456789abcdef b"
mkdisk rescue rescue-once=1
mkdisk qts3 qts-once=1
tsb_cat() { debugfs -R "cat /$2" "$W/disk-$1.img?offset=1048576" 2>/dev/null; }

QPID=; EPID=
mon() { python3 -c "
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect('$W/mon.sock'); s.settimeout(2)
s.sendall(sys.argv[1].encode() + b'\\n'); time.sleep(0.5); out = b''
try:
    while True:
        d = s.recv(65536)
        if not d: break
        out += d
except Exception: pass
print(out.decode(errors='replace'))" "$1"; }
qstop() {
  [ -n "$EPID" ] && { kill "$EPID" 2>/dev/null; wait "$EPID" 2>/dev/null; EPID=; }
  [ -n "$QPID" ] || { rm -f "$RAMF"; return 0; }
  mon quit >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$QPID" 2>/dev/null || break; sleep 1; done
  if kill -0 "$QPID" 2>/dev/null; then echo "qemu did not quit; pkill -x qemu-system-aar"; pkill -x qemu-system-aar || true; fi
  QPID=; rm -f "$RAMF" "$W/pet"
}
trap qstop EXIT
qstart() {  # $1 = el1|el2|el1-v3, $2 = disk, $3 = run name, $4 = cores [2]
  local m=virt,gic-version=3; [ "$1" = el2 ] && m=$m,virtualization=on
  rm -f "$W/serial-$3.txt" "$W/mon.sock" "$W/sp805-$3.log" "$W/pet" "$RAMF"
  setsid qemu-system-aarch64 -M $m,memory-backend=ram0 $QC -smp "${4:-2}" -S \
    -object memory-backend-file,id=ram0,size=2G,mem-path="$RAMF",share=on \
    -kernel "$W/q-$1/stage1.uImage" \
    -append "QNAP-DECOY earlycon=pl011,0x9000000 console=ttyAMA0 root=/dev/ram" \
    -device virtio-scsi-pci -drive if=none,id=d0,format=raw,file="$W/disk-$2.img" -device scsi-hd,drive=d0 \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22 -device virtio-net-pci,netdev=n0,romfile= \
    -serial file:"$W/serial-$3.txt" -monitor unix:"$W/mon.sock",server,nowait \
    > "$W/qemu-$3.log" 2>&1 < /dev/null &
  QPID=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -S "$W/mon.sock" ] && break; sleep 1; done
  python3 "$HERE/sp805-emu.py" --ram "$RAMF" --offset $WOFF --monitor "$W/mon.sock" \
    --log "$W/sp805-$3.log" --pet-file "$W/pet" & EPID=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do grep -q start "$W/sp805-$3.log" 2>/dev/null && break; sleep 1; done
  mon cont >/dev/null
}
waitfor() {  # $1 = run, $2 = regex, $3 = seconds, [$4 = occurrence]
  local t=0
  while [ $t -lt "$3" ]; do
    [ "$(grep -acE "$2" "$W/serial-$1.txt" 2>/dev/null)" -ge "${4:-1}" ] && return 0
    kill -0 "$QPID" 2>/dev/null || return 1
    sleep 3; t=$((t + 3))
  done
  return 1
}
xp() { mon "xp /$2wx $1" | grep -aE '^[0-9a-f]+:' | tr -d '\r'; }
counter() { xp 0x501fffc0 5 | sed 's/^[0-9a-f]*: *//' | tr '\n' ' '; }
# the keeper's record (magic state mpidr reloads streak seen secs), read from the RAM file
keeper() { python3 -c "
import struct; f = open('$RAMF', 'rb'); f.seek(0x101ffc00)
print(' '.join('%d' % v if i else '0x%08x' % v for i, v in enumerate(struct.unpack('<7I', f.read(28)))))"; }
crumbs() { grep -ac 'stage1: shim breadcrumb' "$W/serial-$1.txt"; }

RUN=${RUN:-B1 B2 B3 B4 B5 B6 B7}   # a subset, e.g. RUN="B3 B5"
want() { case " $RUN " in *" $1 "*) return 0 ;; esac; return 1; }
if pgrep -x qemu-system-aar >/dev/null; then echo "another qemu is running: not starting" >&2; exit 1; fi

if want B1; then
echo "-- B1: three hanging starts, then the rescue; settle, retry, twice more; the 3rd visit stays"
qstart el1 hang b1
waitfor b1 'TEST: stage1-test-hang=3, count 1' 120 && ok "B1 start 1: count 1, stage-1 stops petting" || bad "B1 start 1"
grep -q '^ *[0-9.]* CONTROL 0 -> 3 (LOAD 0xffffffff)' "$W/sp805-b1.log" && [ "$(xp 0x50300c00 1 | awk '{print $2}')" != 0x1acce551 ] &&
  ok "B1 shim armed the watchdog (LOAD 0xffffffff, INTEN|RESEN, relocked); stage-1's sp805-wdt reloads it" || bad "B1 watchdog arming ($(head -3 "$W/sp805-b1.log" | tr '\n' ' '))"
waitfor b1 'TEST: stage1-test-hang=3, count 2' 150 && ok "B1 SP805 reset; start 2: count 2 (counter kept in RAM)" || bad "B1 start 2"
waitfor b1 'TEST: stage1-test-hang=3, count 3' 150 && ok "B1 start 3: count 3" || bad "B1 start 3"
for v in 1 2 3; do
  if waitfor b1 'rescue: counter 3 2 ' 150 $v; then
    ok "B1 visit $v: the shim took the rescue path (counter: count 3, path 2)"
    c=$(python3 -c "
f = open('$RAMF', 'rb'); f.seek(0x101ff00c); print(f.read(400).split(b'\\n')[0].decode(errors='replace'))")
    echo "$c" | grep -q 'path=rescue ' && ok "B1 visit $v breadcrumb path=rescue" || bad "B1 visit $v breadcrumb: $c"
    grep -aq 'rescue: rescue s1v2-.*disk-free' "$W/serial-b1.txt" && ok "B1 visit $v overlay marker seen, disk-free" || bad "B1 rescue marker"
    grep -a 'Trying to unpack\|Unpacking initramfs\|initramfs' "$W/serial-b1.txt" | grep -ai 'error\|invalid\|junk' && bad "B1 initramfs unpack error"
  else bad "B1 visit $v: no rescue"; tail -8 "$W/serial-b1.txt"; break; fi
  if [ $v -lt 3 ]; then
    waitfor b1 "rescue: visit $v; counter cleared \(0 2 " 60 && ok "B1 visit $v: settled (counter 0, visit $v)" || bad "B1 visit $v settle"
    waitfor b1 'rescue: 60 s with nobody logged in: restarting' 90 $v && ok "B1 visit $v: retry with nobody logged in" || bad "B1 visit $v retry"
    waitfor b1 'TEST: stage1-test-hang=3, count 3' 300 $((v + 1)) && ok "B1 after visit $v: stage-1 again, three hangs (count 1..3)" || bad "B1 after visit $v"
  else
    waitfor b1 'rescue: visit 3 in a row: staying here' 60 && ok "B1 visit 3: stays (counter cleared)" || bad "B1 visit 3 stay"
    n=$(grep -c 'second expiry: RESET' "$W/sp805-b1.log" || true)
    sleep 90
    [ "$(grep -c 'second expiry: RESET' "$W/sp805-b1.log")" = "$n" ] && ! grep -aq 'rescue: 60 s with nobody' <(grep -a 'rescue:' "$W/serial-b1.txt" | tail -2) &&
      ok "B1 visit 3: no restart and no reset in 90 s (PID 1 holds the SP805)" || bad "B1 visit 3 restarted"
  fi
done
grep -a 'rescue:' "$W/serial-b1.txt" | sed 's/^/  /' | cut -c1-160 | tail -12
qstop
fi

if want B2; then
echo "-- B2: normal path at EL2: counter cleared, slot b kexec'd"
qstart el2 ok b2
if waitfor b2 'stage1: kexec -e into slot b' 150; then
  ok "B2 stage-1 kexecs slot b"
  grep -a 'stage1:' "$W/serial-b2.txt" | sed 's/^/  /' | cut -c1-200
  grep -aq 'stage1: counter cleared (0 0 1)' "$W/serial-b2.txt" && ok "B2 counter cleared by stage-1 (count 0, 1 start)" || bad "B2 counter not cleared"
  grep -aq 'stage1: shim breadcrumb: stage1-shim .* el=0000000000000008 .*count=0000000000000001.*path=stage1' "$W/serial-b2.txt" &&
    ok "B2 shim ran at EL2, count 1, stage-1 path" || bad "B2 breadcrumb"
  # The slot kernel itself is not checked here: under qemu (TCG, cortex-a57) a plain kexec_file of
  # this qemu kernel into itself oopses in arch_timer init ("Undefined instruction"), reproduced
  # without stage-1 or the shim (2026-12-10). The box test (kexec_load, real hardware) covers it.
  n=$(grep -a -m1 'stage1: slot b' "$W/serial-b2.txt" | sed -n 's/.*nonce \([0-9a-f]*\).*/\1/p')
  sleep 5
  qstop
  j=$(tsb_cat ok stage1-jumps); echo "  ts-boot:/stage1-jumps: $j"
  [ "$j" = "1 $n b" ] && ok "B2 jump counted on ts-boot before the kexec" || bad "B2 jumps file"
else bad "B2 no kexec"; tail -20 "$W/serial-b2.txt"; qstop; fi
fi

if want B3; then
echo "-- B3: ts-boot:/qts-once and a healthy QTS (stand-in qwatchdogd)"
qstart el1 qts b3
if waitfor b3 'Linux version 4\.2\.8' 180; then
  ok "B3 qts-once: stage-1 restarted into the shim's QTS path"
  grep -aq 'stage1: ts-boot:/qts-once: booting QTS through the shim' "$W/serial-b3.txt" && ok "B3 stage-1 logged the qts-once restart" || bad "B3 log"
  n=$(grep -c 'second expiry: RESET' "$W/sp805-b3.log" || true)
  sleep 25; touch "$W/pet"; echo "  stand-in qwatchdogd on, 25 s after the QTS banner (the keeper alone kept it alive so far)"
  sleep 20; k=$(keeper); echo "  keeper: $k"
  echo "$k" | grep -qE '^0x5045454b 2 [0-9]+ [0-9]+ [3-9] [3-9] [0-9]+$' && ok "B3 keeper saw the other reloads and handed over (state 2)" || bad "B3 keeper $k"
  sleep 75
  [ "$(grep -c 'second expiry: RESET' "$W/sp805-b3.log")" = "$n" ] && [ "$(crumbs b3)" = 1 ] &&
    ok "B3 no reset in the 2 min after the QTS banner (past the keeper's 60 s limit): QTS keeps the watchdog" || bad "B3 unexpected reset"
  rm -f "$W/pet"; echo "  stand-in qwatchdogd off"
  sleep 25
  [ "$(grep -c 'second expiry: RESET' "$W/sp805-b3.log")" -gt "$n" ] && ok "B3 a QTS that stops reloading is reset by the SP805" || bad "B3 no reset after the stand-in stopped"
else bad "B3 qts-once"; tail -5 "$W/serial-b3.txt"; fi
qstop
[ -z "$(tsb_cat qts qts-once)" ] && ok "B3 qts-once removed (one boot only)" || bad "B3 qts-once still there"
fi

if want B4; then
echo "-- B4: three unhealthy jumps on record"
qstart el1 jumps b4
waitfor b4 'stage1: counter cleared' 180 && grep -aq 'stage1: 3 jumps in a row without a healthy system: recovery mode' "$W/serial-b4.txt" &&
  ! grep -aq 'Linux version 4\.2\.8' "$W/serial-b4.txt" &&
  ok "B4 jump counter at 3 without boot-ok: recovery mode, no QTS" || { bad "B4"; tail -5 "$W/serial-b4.txt"; }
qstop
fi

if want B5; then
echo "-- B5: no spare core for the keeper (-smp 1)"
mkdisk qts1 qts-once=1
qstart el1 qts1 b5 1
if waitfor b5 'Linux version 4\.2\.8' 180; then
  ok "B5 QTS boots without a keeper"
  sleep 3; c=$(python3 -c "
f = open('$RAMF', 'rb'); f.seek(0x101ff00c); print(f.read(400).split(b'\\n')[0].decode(errors='replace'))")
  echo "  breadcrumb: $c"
  echo "$c" | grep -q 'path=qts.*keeper=ffffffffffffffff' && grep -q 'CONTROL 3 -> 0' "$W/sp805-b5.log" &&
    ok "B5 no core: keeper=ffffffffffffffff and the watchdog stopped" || bad "B5 $(tail -2 "$W/sp805-b5.log" | tr '\n' ' ')"
else bad "B5 no QTS"; tail -5 "$W/serial-b5.txt"; fi
qstop
fi

rescue_ssh() {  # $1 = run: SSH into the rescue, check it is the rescue and disk-free, hold a session
  local t=0
  while [ $t -lt 90 ]; do
    ssh $O root@127.0.0.1 'cat /etc/ts-rescue; grep -c . /proc/modules 2>/dev/null || echo 0' > "$W/ssh-$1.txt" 2>/dev/null && break
    sleep 5; t=$((t + 5))
  done
  grep -q '^rescue s1v' "$W/ssh-$1.txt"
}

if want B6; then
echo "-- B6: ts-boot:/rescue-once"
qstart el1 rescue b6
if waitfor b6 'rescue: counter 3 2 ' 180; then
  grep -aq 'stage1: ts-boot:/rescue-once: restarting into the rescue' "$W/serial-b6.txt" && ok "B6 stage-1 took rescue-once and restarted" || bad "B6 log"
  rescue_ssh b6 && ok "B6 key-only SSH into the rescue ($(head -1 "$W/ssh-b6.txt"))" || bad "B6 ssh"
  # hold a session past the retry time: the retry must wait
  ( ssh $O root@127.0.0.1 'sleep 100' >/dev/null 2>&1 ) & sp=$!
  waitfor b6 'rescue: someone is logged in' 60 && ok "B6 a logged-in session holds the retry" || bad "B6 login not seen"
  sleep 50; grep -aq 'rescue: 60 s with nobody logged in' "$W/serial-b6.txt" && bad "B6 restarted with a session open" || ok "B6 no restart while logged in"
  kill $sp 2>/dev/null; wait $sp 2>/dev/null || true
else bad "B6 no rescue"; tail -8 "$W/serial-b6.txt"; fi
qstop
[ -z "$(tsb_cat rescue rescue-once)" ] && ok "B6 rescue-once removed (one boot only)" || bad "B6 rescue-once still there"
fi

if want B7; then
echo "-- B7: v3 (no QTS): qts-once ignored; rescue-once"
qstart el1-v3 qts3 b7
if waitfor b7 'stage1: kexec -e into slot b' 150; then
  grep -aq 'stage1: ts-boot:/qts-once: no QTS in this stage-1 (v3): ignored' "$W/serial-b7.txt" && ! grep -aq 'Linux version 4\.2\.8' "$W/serial-b7.txt" &&
    ok "B7 v3 ignores qts-once and kexecs slot b" || bad "B7 qts-once"
else bad "B7 no kexec"; tail -8 "$W/serial-b7.txt"; fi
qstop
[ -z "$(tsb_cat qts3 qts-once)" ] && ok "B7 qts-once removed" || bad "B7 qts-once still there"
mkdisk rescue3 rescue-once=1
qstart el1-v3 rescue3 b7r
waitfor b7r 'rescue: counter 3 2 ' 180 && grep -aq 'rescue: rescue s1v3-' "$W/serial-b7r.txt" && ok "B7 v3 rescue-once reaches the rescue" || { bad "B7 v3 rescue"; tail -8 "$W/serial-b7r.txt"; }
qstop
fi

echo "== $pass passed, $fail failed"
[ $fail = 0 ]
