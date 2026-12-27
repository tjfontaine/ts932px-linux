#!/usr/bin/env bash
# build-stage1.sh: build the stage-1 uImage for NAND slot 1 (boot1_kernel) of the TS-932PX (M3).
# Builds files only; touches no device. Design: docs/hosts/qnap-linux-plan.md, "M3", section 3.
#
#   ./build-stage1.sh <out-dir>
#
# Output in <out-dir>:
#   stage1.uImage  legacy arm64 uImage, gzip, load/entry $LOAD (0x4000000). Payload:
#                  stage1-shim (watchdog, RAM boot counter, rescue path, QTS on request with a keeper
#                  core) | our DTB (stage-1 bootargs, initrd range filled in by the shim) | the
#                  initramfs in stage-1 mode, then (page aligned) the rescue overlay cpio.gz
#                  (/etc/ts-rescue) | [v2 only] QTS's own 4.2 Image (raw, from QTS's NAND slot) |
#                  the stage-1 kernel (2 MB aligned)
#   Versions (docs/hosts/qnap-linux-plan.md "Retiring QTS"): v2 = with QTS's Image, reachable only
#   through ts-boot:/qts-once; v3 = QTS_UIMAGE=none, no QTS at all (the button set's uImage).
#   payload.bin    the uncompressed payload (tests; the kexec test path starts this file)
#   SHA256SUMS, MANIFEST
#
# Environment (defaults in brackets):
#   K1=<dir> [/var/tmp/qnap-m2/stage1-out]  kernel/build-stage1.sh output (Image, ts932px.dtb, modules/)
#   QTS_UIMAGE=<file>|none [/var/tmp/qnap-m2/qts-own-uImage]  QTS's kernel uImage (cut from the mtd2 dump)
#   MACS_FILE=<file> []  "<pci-address> <mac>" lines built into the initramfs (/etc/ts932px/macs) so
#                  stage-1 and the rescue come up with QNAP's al_eth addresses (MAC fix b). Root-only
#                  on the build host (read with sudo), never in git; the out dir is made 0700.
#   SOURCE_DATE_EPOCH [HEAD's commit time]  version string, mkimage time, initramfs mtimes
#   KEXEC_BIN=<file> [/var/tmp/qnap-gpl/kt-plain/kexec]  static kexec-tools (plain syscalls)
#   KEYS=<authorized_keys> [~/.ssh/id_ed25519.pub]      baked into the initramfs, never in git
#   LOAD [0x4000000]  QTS_DEST [0x4080000]  CNT_ADDR [0xb1fffc0]  WDT_BASE [0xfd88c000]
#   PMSG_ZONE [0xb1ff000]  MAX_STARTS [3]
#   keeper (the QTS path's watchdog cover, stage1-shim.S): KEEPER_ADDR [0xb1ffc00]  KEEP_SECS [900]
#   KEEPER_CPU_FIRST [3]  PSCI [smc] (hvc: qemu without EL2)
#   KERNEL= DTB= MODULES_DIR= CMDLINE=   overrides (the qemu test uses these: qemu kernel, virt DT)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
Q=$(cd "$HERE/.." && pwd)
export PATH=$PATH:/usr/sbin:/sbin
OUT=${1:?out dir}
K1=${K1:-/var/tmp/qnap-m2/stage1-out}
QTS_UIMAGE=${QTS_UIMAGE:-/var/tmp/qnap-m2/qts-own-uImage}
KEXEC_BIN=${KEXEC_BIN:-/var/tmp/qnap-gpl/kt-plain/kexec}
KEYS=${KEYS:-$HOME/.ssh/id_ed25519.pub}
LOAD=${LOAD:-0x4000000}; QTS_DEST=${QTS_DEST:-0x4080000}
CNT_ADDR=${CNT_ADDR:-0xb1fffc0}; WDT_BASE=${WDT_BASE:-0xfd88c000}
PMSG_ZONE=${PMSG_ZONE:-0xb1ff000}; MAX_STARTS=${MAX_STARTS:-3}
KEEPER_ADDR=${KEEPER_ADDR:-0xb1ffc00}; KEEP_SECS=${KEEP_SECS:-900}; KEEPER_CPU_FIRST=${KEEPER_CPU_FIRST:-3}
PSCI=${PSCI:-smc}; case $PSCI in smc) PSCI_DEF= ;; hvc) PSCI_DEF=-DPSCI_HVC ;; *) echo "PSCI=smc|hvc" >&2; exit 1 ;; esac
[ $((KEEPER_ADDR)) -ge $((PMSG_ZONE + 0x400)) ] && [ $((KEEPER_ADDR + 0x3c0)) -le $((CNT_ADDR)) ] ||
  { echo "KEEPER_ADDR must sit between the breadcrumb and the counter in the pmsg zone" >&2; exit 1; }
KERNEL=${KERNEL:-$K1/Image}; DTB=${DTB:-$K1/ts932px.dtb}; MODULES_DIR=${MODULES_DIR-$K1/modules}
# Stage-1's own command line: no panic= (a panic waits for the SP805, which the counter counts),
# no crashkernel; ts.recovery=1 (no QTS to return to, link-local fallback) and ts.stage1=1.
CMDLINE=${CMDLINE:-console=ttyS0,115200 earlycon=uart8250,mmio32,0xfd883000 printk.time=1 ignore_loglevel oops=panic softlockup_panic=1 watchdog.open_timeout=120 pci=pcie_bus_peer2peer ahci_alpine.io_coherent=1 rdinit=/init ts.recovery=1 ts.stage1=1}
CC=${CROSS_COMPILE:-aarch64-linux-gnu-}
for t in ${CC}gcc mkimage fdtput cpio gzip python3; do command -v "$t" >/dev/null || { echo "missing $t" >&2; exit 1; }; done
for f in "$KERNEL" "$DTB" "$KEXEC_BIN" "$KEYS"; do [ -s "$f" ] || { echo "missing $f" >&2; exit 1; }; done
[ "$QTS_UIMAGE" = none ] || [ -s "$QTS_UIMAGE" ] || { echo "missing $QTS_UIMAGE" >&2; exit 1; }

umask 022; export LC_ALL=C TZ=UTC
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd); chmod 0700 "$OUT"
W=$OUT/work; rm -rf "$W"; mkdir -p "$W"
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git -C "$Q" log -1 --format=%ct)}
REV=$(git -C "$Q" rev-parse --short=8 HEAD 2>/dev/null || echo nogit)
[ -z "$(git -C "$Q" status --porcelain -- . 2>/dev/null)" ] || REV=$REV+
SV=v2; [ "$QTS_UIMAGE" = none ] && SV=v3
VER="s1$SV-$(date -u -d "@$SOURCE_DATE_EPOCH" +%Y%m%d.%H%M)-$REV"
if [ -n "${MACS_FILE:-}" ]; then
  sudo cat "$MACS_FILE" > "$W/macs" && chmod 0600 "$W/macs"
  awk '!/^#/ && NF { if ($1 !~ /^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$/ || $2 !~ /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/) bad = 1; n++ }
       END { exit (bad || n == 0) }' "$W/macs" || { echo "MACS_FILE: want '<pci-address> <mac>' lines" >&2; exit 1; }
fi

# 1. QTS's Image from its uImage (header and data CRC checked; must be an arm64 Image).
if [ "$QTS_UIMAGE" = none ]; then : > "$W/qts-Image"; else
python3 - "$QTS_UIMAGE" "$W/qts-Image" <<'EOF'
import gzip, struct, sys, zlib
u = open(sys.argv[1], 'rb').read()
magic, hcrc, t, size, load, ep, dcrc, os_, arch, typ, comp = struct.unpack('>IIIIIIIBBBB', u[:32])
h = bytearray(u[:64]); h[4:8] = bytes(4)
assert magic == 0x27051956 and zlib.crc32(bytes(h)) == hcrc and zlib.crc32(u[64:64 + size]) == dcrc, 'QTS uImage CRC'
assert comp == 1 and arch == 22, 'QTS uImage: want gzip arm64'
d = gzip.decompress(u[64:64 + size])
assert d[56:60] == b'ARM\x64', 'QTS kernel is not an arm64 Image'
to, isz, fl = struct.unpack_from('<QQQ', d, 8)
open(sys.argv[2], 'wb').write(d)
print(f'qts: {u[32:64].rstrip(bytes(1)).decode()}, load 0x{load:x}, Image {len(d)} B, text_offset 0x{to:x}, image_size 0x{isz:x}')
EOF
fi

# 2. Kernel (strip a kexec breadcrumb shim if present, as build-recovery.sh).
python3 - "$KERNEL" "$W/Image" <<'EOF'
import struct, sys
d = open(sys.argv[1], 'rb').read()
assert d[56:60] == b'ARM\x64'
if b'kexec-shim el=' in d[:0x1000] and d[0x200000 + 56:0x200000 + 60] == b'ARM\x64':
    d = d[0x200000:]
to, isz, fl = struct.unpack_from('<QQQ', d, 8)
assert to == 0 and fl & 8
open(sys.argv[2], 'wb').write(d)
print(f'kernel: {len(d)} B, image_size 0x{isz:x}')
EOF

# 3. Initramfs (stage-1 mode lives in initramfs/ts-stage1.sh; kexec-tools added).
IW=$OUT/initramfs-work; mkdir -p "$IW/dl"
for f in /var/tmp/qnap-initramfs/dl/*; do [ -e "$IW/dl/${f##*/}" ] || cp -a "$f" "$IW/dl/" 2>/dev/null || true; done
MACS_FILE=${MACS_FILE:+$W/macs} KEXEC_BIN=$KEXEC_BIN MODULES_DIR=$MODULES_DIR "$Q/initramfs/build.sh" "$IW" "$KEYS" > "$W/initramfs.log"
cp "$IW/initramfs.cpio.gz" "$W/initramfs.cpio.gz"
rm -rf "$IW/root"   # holds the built-in MACs in clear; the cpio stays in the 0700 out dir
lst=$(zcat "$W/initramfs.cpio.gz" | cpio -t --quiet 2>/dev/null)
for f in init sbin/kexec lib/ts-stage1.sh sbin/ts-slot bin/busybox sbin/ts-reinstall; do
  echo "$lst" | grep -qx "$f" || { echo "initramfs lacks $f" >&2; exit 1; }
done
[ -z "${MACS_FILE:-}" ] || echo "$lst" | grep -qx etc/ts932px/macs || { echo "initramfs lacks etc/ts932px/macs" >&2; exit 1; }
# 3b. The rescue overlay: one marker file. The shim's rescue path passes the initramfs plus this
#     archive as one initrd; the kernel unpacks both (and skips the NUL padding between them).
RO=$W/rescue-root; mkdir -p "$RO/etc"; echo "rescue $VER" > "$RO/etc/ts-rescue"
find "$RO" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
(cd "$RO" && find . -print0 | LC_ALL=C sort -z | cpio --null -o -H newc --owner=0:0 --reproducible --quiet) |
  gzip -9n > "$W/rescue.cpio.gz"

# 4. DTB: stage-1 bootargs, initrd placeholders, version.
cp "$DTB" "$W/our.dtb"
fdtput -c "$W/our.dtb" /chosen 2>/dev/null || true
fdtput -t s "$W/our.dtb" /chosen bootargs "$CMDLINE"
fdtput -t x "$W/our.dtb" /chosen linux,initrd-start 0 0
fdtput -t x "$W/our.dtb" /chosen linux,initrd-end 0 0
fdtput -t s "$W/our.dtb" /chosen ts932px,stage1 "$VER"
# Stage-1 offers qts-once only when this property says a QTS Image is bundled (v2).
[ "$QTS_UIMAGE" = none ] || fdtput -t s "$W/our.dtb" /chosen ts932px,qts "bundled"

# 5. Shim.
${CC}gcc -nostdlib -DPMSG_ZONE="$PMSG_ZONE" -DCNT_ADDR="$CNT_ADDR" -DWDT_BASE="$WDT_BASE" \
  -DMAX_STARTS="$MAX_STARTS" -DKEEPER_ADDR="$KEEPER_ADDR" -DKEEP_SECS="$KEEP_SECS" \
  -DKEEPER_CPU_FIRST="$KEEPER_CPU_FIRST" $PSCI_DEF -c -o "$W/shim.o" "$HERE/stage1-shim.S"
${CC}ld -Ttext=0 -e 0 -o "$W/shim.elf" "$W/shim.o"
${CC}objcopy -O binary "$W/shim.elf" "$W/shim.bin"
${CC}objdump -d "$W/shim.elf" > "$W/shim.dis"
ksz=$(( $(${CC}nm "$W/shim.elf" | awk '$3=="keeper_end"{print "0x"$1}') - $(${CC}nm "$W/shim.elf" | awk '$3=="keeper_start"{print "0x"$1}') ))
[ $ksz -gt 0 ] && [ $ksz -le $((0x3c0)) ] || { echo "keeper is $ksz B (max 0x3c0)" >&2; exit 1; }

# 6. Payload; parameters patched; limits checked.
python3 - "$W" "$LOAD" "$QTS_DEST" "$VER" <<'EOF'
import struct, sys
W, load, qdest, ver = sys.argv[1], int(sys.argv[2], 0), int(sys.argv[3], 0), sys.argv[4]
shim = open(f'{W}/shim.bin', 'rb').read()
dtb = open(f'{W}/our.dtb', 'rb').read()
ird = open(f'{W}/initramfs.cpio.gz', 'rb').read()
rov = open(f'{W}/rescue.cpio.gz', 'rb').read()
qts = open(f'{W}/qts-Image', 'rb').read()
img = open(f'{W}/Image', 'rb').read()
al = lambda x, a: (x + a - 1) // a * a
assert shim[56:60] == b'ARM\x64' and shim[0x40:0x44] == b'TSS1' and len(shim) <= 0x1000
assert struct.unpack_from('<I', shim, 0x44)[0] == 2, 'shim parameter block v2'

def prop_value_offset(fdt, path, name):
    magic, tot, ostruct, ostrings = struct.unpack_from('>IIII', fdt, 0)
    assert magic == 0xd00dfeed
    p, stack = ostruct, []
    while True:
        tok, = struct.unpack_from('>I', fdt, p); p += 4
        if tok == 1:
            e = fdt.index(b'\0', p); stack.append(fdt[p:e].decode()); p = al(e + 1, 4)
        elif tok == 2:
            stack.pop()
        elif tok == 3:
            ln, no = struct.unpack_from('>II', fdt, p); p += 8
            nm = fdt[ostrings + no:fdt.index(b'\0', ostrings + no)].decode()
            if '/' + '/'.join(s for s in stack if s) == path and nm == name:
                assert ln == 8; return p
            p = al(p + ln, 4)
        elif tok == 9:
            raise KeyError(name)

ist = prop_value_offset(dtb, '/chosen', 'linux,initrd-start')
ien = prop_value_offset(dtb, '/chosen', 'linux,initrd-end')
o_dtb = 0x1000
o_ird = al(o_dtb + len(dtb), 0x1000)
o_rov = al(o_ird + len(ird), 0x1000)
o_qts = al(o_rov + len(rov), 0x1000)
o_ker = al(o_qts + len(qts), 0x200000)
_, k_isz, _ = struct.unpack_from('<QQQ', img, 8)
q_to = q_isz = 0
if qts:
    q_to, q_isz, _ = struct.unpack_from('<QQQ', qts, 8)
buf = bytearray(shim) + bytes(o_dtb - len(shim)) + dtb
buf += bytes(o_ird - len(buf)) + ird
buf += bytes(o_rov - len(buf)) + rov
buf += bytes(o_qts - len(buf)) + qts
buf += bytes(o_ker - len(buf)) + img
struct.pack_into('<Q', buf, 16, o_ker + k_isz)
struct.pack_into('<10Q', buf, 0x48, o_dtb, o_ird, len(ird), ist, ien, o_ker,
                 o_qts if qts else 0, len(qts), qdest if qts else 0, o_rov + len(rov) - o_ird)
idb = ver.encode()[:31]
buf[0x98:0x98 + 32] = idb + bytes(32 - len(idb))
open(f'{W}/payload.bin', 'wb').write(buf)
end = load + o_ker + k_isz
shim_end = load + len(shim)
# U-Boot: payload gunzipped at load, compressed copy at 0x8000000, CONFIG_SYS_BOOTM_LEN 64 MB;
# QNAP's DT ($fdtaddr 0x3b1b010) below load; ramoops at 0xb000000.
assert len(buf) <= 0x4000000, 'payload over 64 MB (bootm limit)'
if load == 0x4000000:
    assert load + len(buf) <= 0x8000000, 'payload would overlap the compressed copy at 0x8000000'
    assert end <= 0xb000000, 'kernel image_size reaches ramoops'
    if qts:
        assert qdest >= shim_end, 'QTS move would overwrite the shim'
        assert qdest < load + o_qts, 'QTS move must go downwards (forward copy) natively'
        assert qdest + max(len(qts), q_isz) <= 0xb000000, 'QTS image reaches ramoops'
        assert qdest == 0x4000000 + q_to, 'QTS destination is not U-Boot\'s 2 MB base + text_offset'
with open(f'{W}/layout.txt', 'w') as f:
    print(f'load 0x{load:x}: shim ({len(shim)} B), dtb 0x{o_dtb:x} ({len(dtb)} B), initramfs 0x{o_ird:x} ({len(ird)} B), '
          f'rescue overlay 0x{o_rov:x} ({len(rov)} B), '
          + (f'qts 0x{o_qts:x} ({len(qts)} B, image_size 0x{q_isz:x}, enters at 0x{qdest:x}), ' if qts else 'qts none, ') +
          f'kernel 0x{o_ker:x} ({len(img)} B, image_size 0x{k_isz:x}); payload {len(buf)} B; kernel ends 0x{end:x}', file=f)
EOF
cat "$W/layout.txt"

# 7. uImage.
gzip -9n -c "$W/payload.bin" > "$W/payload.gz"
mkimage -A arm64 -O linux -T kernel -C gzip -a "$LOAD" -e "$LOAD" -n "${VER:0:31}" -d "$W/payload.gz" "$OUT/stage1.uImage" > "$W/mkimage.txt"
cp "$W/payload.bin" "$OUT/payload.bin"
usz=$(stat -c %s "$OUT/stage1.uImage")
[ "$usz" -le $((32 * 1024 * 1024)) ] || { echo "stage1.uImage is $usz B: over the 32 MB slot" >&2; exit 1; }
python3 "$HERE/uimage-check.py" "$OUT/stage1.uImage" "$OUT/payload.bin" > "$W/check.txt"

(cd "$OUT" && sha256sum stage1.uImage payload.bin > SHA256SUMS)
{ echo "version: $VER"
  echo "kernel: $KERNEL ($(sha256sum < "$W/Image" | cut -c1-16)...) $(cat "$K1/kernel-release" 2>/dev/null)"
  echo "qts: $QTS_UIMAGE $([ "$QTS_UIMAGE" = none ] || echo "($(sha256sum < "$QTS_UIMAGE" | cut -c1-16)...)")"
  echo "macs: ${MACS_FILE:+built in from $MACS_FILE ($(grep -c "^[0-9a-f]" "$W/macs") ports)}"
  echo "initramfs: $(sha256sum < "$W/initramfs.cpio.gz" | cut -c1-16)...; rescue overlay $(sha256sum < "$W/rescue.cpio.gz" | cut -c1-16)..."
  echo "cmdline: $CMDLINE"
  echo "shim: CNT_ADDR=$CNT_ADDR WDT_BASE=$WDT_BASE PMSG_ZONE=$PMSG_ZONE MAX_STARTS=$MAX_STARTS QTS_DEST=$QTS_DEST"
  echo "keeper: KEEPER_ADDR=$KEEPER_ADDR KEEP_SECS=$KEEP_SECS KEEPER_CPU_FIRST=$KEEPER_CPU_FIRST PSCI=$PSCI ($ksz B)"
  echo "layout: $(cat "$W/layout.txt")"
  echo "--- mkimage"; cat "$W/mkimage.txt"
  echo "--- check"; cat "$W/check.txt"
  echo "--- sha256"; cat "$OUT/SHA256SUMS"; } > "$OUT/MANIFEST"
cp "$W/shim.dis" "$OUT/shim.dis"
rm -rf "$W"
cat "$OUT/MANIFEST"
