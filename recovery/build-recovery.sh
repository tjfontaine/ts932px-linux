#!/usr/bin/env bash
# build-recovery.sh: build a copy-button recovery set for the TS-932PX (milestone 3, open work 5b).
# Builds files only; touches no device. See docs/hosts/qnap-linux-plan.md, "U-Boot recovery and NAND
# boot" (what U-Boot does with these files) and "Recovery image tooling (2026-12-08)".
#
#   ./build-recovery.sh <out-dir> [stage-dir]
#   UIMAGE=<stage-1 v3 uImage> ./build-recovery.sh <out-dir>   our button set (2026-12-12, "Retiring
#                  QTS"): that uImage as is (written by U-Boot to both kernel slots) plus the two
#                  small UBI images built here; no recovery kernel or initramfs is built
#
# stage-dir: a build's boot files (Image, ts932px.dtb, cmdline, initramfs.cpio.gz), e.g.
#   /var/tmp/qnap-m1/images/<version>/stage; default: the newest such dir. The Image may carry the
#   kexec breadcrumb shim (it is stripped). Its initramfs only donates the SATA modules (they must
#   match that kernel); the safety initramfs itself is rebuilt from initramfs/ in this repo.
#
# Output in <out-dir>:
#   uImage         legacy arm64 uImage, gzip, load/entry $LOAD (0x4000000): recovery shim + our DTB
#                  (bootargs + initrd range in /chosen) + safety initramfs + the stage's kernel
#   rootfs2.ubi    small valid UBI image, one dynamic volume "rootfs2" (autoresize) holding a marker
#   nasconfig.ubi  small valid UBI image, one empty dynamic volume "config" (autoresize)
#   SHA256SUMS, MANIFEST
#   payload.bin    the uncompressed uImage payload (for tests; not served)
#
# Environment (defaults in brackets):
#   KEYS=<authorized_keys> [~/.ssh/id_ed25519.pub]   baked into the initramfs, never in git
#   LOAD=<addr> [0x4000000]          U-Boot load/entry (2 MB aligned; bootm doesn't relocate)
#   CMDLINE_EXTRA=<args> [ts.recovery=1]  appended to the stage's cmdline (init's recovery mode)
#   KERNEL= DTB= CMDLINE_FILE= MODULES_FROM=   override single stage files (the qemu test uses
#                                    these: qemu kernel, a virt DT; MODULES_FROM=none for no modules)
#   PMSG_ZONE=<addr> [0xb1ff000]     breadcrumb address (the qemu test's ramoops sits elsewhere)
#   NAND geometry, from QNAP's own rootfs2.ubi/nasconfig.ubi (TS-X32X zip, 2026-12-08); still to
#   confirm from QTS's /sys/class/mtd (open fact):
#   UBI_PEB [131072]  UBI_PAGE [2048]  UBI_SUBPAGE [2048]  UBI_VID_OFF [2048]
#   UBI_SEQ_ROOTFS / UBI_SEQ_CONFIG  fixed image sequence numbers (reproducible output)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
Q=$(cd "$HERE/.." && pwd)
export PATH=$PATH:/usr/sbin:/sbin
OUT=${1:?out dir}
UIMAGE=${UIMAGE:-}
STAGE=${2:-$(ls -d /var/tmp/qnap-m1/images/*/stage 2>/dev/null | sort | tail -1)}
[ -n "$UIMAGE" ] || [ -d "$STAGE" ] || { echo "no stage dir" >&2; exit 1; }
[ -z "$UIMAGE" ] || [ -s "$UIMAGE" ] || { echo "no uImage $UIMAGE" >&2; exit 1; }
KEYS=${KEYS:-$HOME/.ssh/id_ed25519.pub}
LOAD=${LOAD:-0x4000000}
CMDLINE_EXTRA=${CMDLINE_EXTRA-ts.recovery=1}
KERNEL=${KERNEL:-$STAGE/Image}
DTB=${DTB:-$STAGE/ts932px.dtb}
CMDLINE_FILE=${CMDLINE_FILE:-$STAGE/cmdline}
MODULES_FROM=${MODULES_FROM:-$STAGE/initramfs.cpio.gz}
PMSG_ZONE=${PMSG_ZONE:-0xb1ff000}
UBI_PEB=${UBI_PEB:-131072}; UBI_PAGE=${UBI_PAGE:-2048}; UBI_SUBPAGE=${UBI_SUBPAGE:-2048}
UBI_VID_OFF=${UBI_VID_OFF:-2048}
UBI_SEQ_ROOTFS=${UBI_SEQ_ROOTFS:-1414742866}; UBI_SEQ_CONFIG=${UBI_SEQ_CONFIG:-1414742851}
CC=${CROSS_COMPILE:-aarch64-linux-gnu-}
for t in ${CC}gcc mkimage fdtput fdtget ubinize cpio gzip python3; do
  command -v "$t" >/dev/null || { echo "missing $t (Debian: gcc-aarch64-linux-gnu u-boot-tools device-tree-compiler mtd-utils cpio)" >&2; exit 1; }
done
[ -s "$KEYS" ] || { echo "no authorized key at $KEYS" >&2; exit 1; }

mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
W=$OUT/work; rm -rf "$W"; mkdir -p "$W"
REV=$(git -C "$Q" rev-parse --short=8 HEAD 2>/dev/null || echo nogit)
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git -C "$Q" log -1 --format=%ct)}
VER="ts932px-recovery-$(date -u -d "@$SOURCE_DATE_EPOCH" +%Y%m%d.%H%M)-$REV"

if [ -n "$UIMAGE" ]; then
  # Button set: the given uImage (stage-1 v3), checked by U-Boot's rules; then only the UBI images.
  cp "$UIMAGE" "$OUT/uImage"
  python3 "$HERE/uimage-check.py" "$OUT/uImage" > "$W/check.txt" || { cat "$W/check.txt"; exit 1; }
  VER="ts932px-button-$(dd if="$OUT/uImage" bs=1 skip=32 count=32 2>/dev/null | tr -d '\0')"
  echo "uImage: $UIMAGE ($(sha256sum < "$UIMAGE" | cut -c1-16)...)" > "$W/layout.txt"
  : > "$W/mkimage.txt"; KERNEL=$UIMAGE; DTB="(in the uImage)"; CMDLINE="(in the uImage)"
else

# 1. Kernel: strip the kexec breadcrumb shim if the stage Image has one.
python3 - "$KERNEL" "$W/Image" <<'EOF'
import struct, sys
d = open(sys.argv[1], 'rb').read()
assert d[56:60] == b'ARM\x64', 'kernel is not an arm64 Image'
if b'kexec-shim el=' in d[:0x1000] and d[0x200000 + 56:0x200000 + 60] == b'ARM\x64':
    d = d[0x200000:]; print('kernel: stripped the kexec shim')
to, isz, fl = struct.unpack_from('<QQQ', d, 8)
assert to == 0 and fl & 8, 'kernel must have text_offset 0 and be placeable anywhere'
open(sys.argv[2], 'wb').write(d)
print(f'kernel: {len(d)} bytes, image_size 0x{isz:x}')
EOF

# 2. Safety initramfs: rebuilt from this repo, with the SATA modules of the stage's kernel.
MD=
if [ "$MODULES_FROM" != none ]; then
  MD=$W/satamods; mkdir -p "$MD" "$W/mx"
  (cd "$W/mx" && zcat "$MODULES_FROM" | cpio -id --quiet 'lib/modules/*.ko')
  cp "$W"/mx/lib/modules/*.ko "$MD/"
fi
IW=$OUT/initramfs-work; mkdir -p "$IW/dl"
# reuse downloads/builds of the normal initramfs work dir (read only) if present
for f in /var/tmp/qnap-initramfs/dl/*; do [ -e "$IW/dl/${f##*/}" ] || cp -a "$f" "$IW/dl/" 2>/dev/null || true; done
MODULES_DIR=$MD "$Q/initramfs/build.sh" "$IW" "$KEYS" > "$W/initramfs.log"
cp "$IW/initramfs.cpio.gz" "$W/initramfs.cpio.gz"
zcat "$W/initramfs.cpio.gz" | cpio -t --quiet 2>/dev/null | grep -qx sbin/ts-reinstall ||
  { echo "initramfs lacks sbin/ts-reinstall" >&2; exit 1; }

# 3. DTB: our DT with bootargs and initrd placeholders in /chosen (the shim fills in the range).
CMDLINE="$(tr -s ' \n' ' ' < "$CMDLINE_FILE" | sed 's/ *$//') $CMDLINE_EXTRA"
cp "$DTB" "$W/our.dtb"
fdtput -c "$W/our.dtb" /chosen 2>/dev/null || true
fdtput -t s "$W/our.dtb" /chosen bootargs "$CMDLINE"
fdtput -t x "$W/our.dtb" /chosen linux,initrd-start 0 0
fdtput -t x "$W/our.dtb" /chosen linux,initrd-end 0 0
fdtput -t s "$W/our.dtb" /chosen ts932px,recovery "$VER"

# 4. Shim.
${CC}gcc -nostdlib -DPMSG_ZONE="$PMSG_ZONE" -c -o "$W/shim.o" "$HERE/shim-recovery.S"
${CC}ld -Ttext=0 -e 0 -o "$W/shim.elf" "$W/shim.o"
${CC}objcopy -O binary "$W/shim.elf" "$W/shim.bin"

# 5. Payload = shim | DTB | initramfs | kernel (2 MB aligned); patch the shim's parameters.
python3 - "$W" "$LOAD" <<'EOF'
import struct, sys
W, load = sys.argv[1], int(sys.argv[2], 0)
shim = open(f'{W}/shim.bin', 'rb').read()
dtb = open(f'{W}/our.dtb', 'rb').read()
ird = open(f'{W}/initramfs.cpio.gz', 'rb').read()
img = open(f'{W}/Image', 'rb').read()
al = lambda x, a: (x + a - 1) // a * a
assert shim[56:60] == b'ARM\x64' and shim[0x40:0x44] == b'TSRC' and len(shim) <= 0x1000

def prop_value_offset(fdt, path, name):
    """offset of property `name` value under node `path` in a flattened DT"""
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
            here = '/' + '/'.join(s for s in stack if s)
            if here == path and nm == name:
                assert ln == 8, f'{name}: want 8 bytes, got {ln}'
                return p
            p = al(p + ln, 4)
        elif tok == 4:
            pass
        elif tok == 9:
            raise KeyError(f'{path} {name} not found')

ist = prop_value_offset(dtb, '/chosen', 'linux,initrd-start')
ien = prop_value_offset(dtb, '/chosen', 'linux,initrd-end')
o_dtb = 0x1000
o_ird = al(o_dtb + len(dtb), 0x1000)
o_ker = al(o_ird + len(ird), 0x200000)
_, k_isz, k_fl = struct.unpack_from('<QQQ', img, 8)
buf = bytearray(shim) + bytes(o_dtb - len(shim)) + dtb + bytes(o_ird - o_dtb - len(dtb)) + ird
buf += bytes(o_ker - len(buf)) + img
struct.pack_into('<Q', buf, 16, o_ker + k_isz)                    # image_size incl. kernel BSS
struct.pack_into('<QQQQQQ', buf, 0x48, o_dtb, o_ird, len(ird), ist, ien, o_ker)
open(f'{W}/payload.bin', 'wb').write(buf)
end = load + o_ker + k_isz
# U-Boot: payload decompressed at load, compressed copy at 0x8000000, CONFIG_SYS_BOOTM_LEN 64 MB;
# QNAP's DT ($fdtaddr 0x3b1b010) below load; ramoops at 0xb000000.
assert len(buf) <= 0x4000000, 'payload over 64 MB (bootm limit)'
if load == 0x4000000:
    assert load + len(buf) <= 0x8000000, 'payload would overlap the compressed copy at 0x8000000'
    assert end <= 0xb000000, 'kernel image_size reaches ramoops at 0xb000000'
with open(f'{W}/layout.txt', 'w') as f:
    print(f'load 0x{load:x}: shim 0x0 ({len(shim)} B), dtb 0x{o_dtb:x} ({len(dtb)} B), '
          f'initramfs 0x{o_ird:x} ({len(ird)} B), kernel 0x{o_ker:x} (file {len(img)} B, image_size 0x{k_isz:x}); '
          f'payload {len(buf)} B; kernel ends at 0x{end:x}; initrd-start/end values at dtb+0x{ist:x}/0x{ien:x}', file=f)
EOF
cat "$W/layout.txt"

# 6. uImage (legacy, gzip, arm64, kernel). gzip -n: no name/time, so the output is reproducible.
gzip -9n -c "$W/payload.bin" > "$W/payload.gz"
mkimage -A arm64 -O linux -T kernel -C gzip -a "$LOAD" -e "$LOAD" -n "${VER:0:31}" -d "$W/payload.gz" "$OUT/uImage" > "$W/mkimage.txt"
cp "$W/payload.bin" "$OUT/payload.bin"
usz=$(stat -c %s "$OUT/uImage")
[ "$usz" -le $((32 * 1024 * 1024)) ] || { echo "uImage is $usz bytes: over the 32 MB kernel slot" >&2; exit 1; }

fi

# 7. UBI images (ubinize, NAND geometry above). Volume names as in QNAP's images.
LEB=$((UBI_PEB - 2 * UBI_PAGE))   # data offset = VID header page + 1 page (sub-page = page here)
printf 'TS932PX-RECOVERY %s\nThis volume is a placeholder: the recovery system lives in the uImage.\n' "$VER" > "$W/marker"
cat > "$W/rootfs2.ini" <<EOF
[rootfs2]
mode=ubi
image=$W/marker
vol_id=0
vol_type=dynamic
vol_name=rootfs2
vol_size=$((8 * LEB))
vol_flags=autoresize
EOF
cat > "$W/config.ini" <<EOF
[config]
mode=ubi
vol_id=0
vol_type=dynamic
vol_name=config
vol_size=$((8 * LEB))
vol_flags=autoresize
EOF
U="-p $UBI_PEB -m $UBI_PAGE -s $UBI_SUBPAGE -O $UBI_VID_OFF"
ubinize -o "$OUT/rootfs2.ubi" $U -Q "$UBI_SEQ_ROOTFS" "$W/rootfs2.ini"
ubinize -o "$OUT/nasconfig.ubi" $U -Q "$UBI_SEQ_CONFIG" "$W/config.ini"
python3 "$HERE/ubi-check.py" "$OUT/rootfs2.ubi" rootfs2 "$UBI_PEB" "$UBI_VID_OFF"
python3 "$HERE/ubi-check.py" "$OUT/nasconfig.ubi" config "$UBI_PEB" "$UBI_VID_OFF"
for f in rootfs2.ubi nasconfig.ubi; do
  [ "$(stat -c %s "$OUT/$f")" -le $((16 * 1024 * 1024)) ] || { echo "$f is too big" >&2; exit 1; }
done

# 8. Manifest.
(cd "$OUT" && sha256sum uImage rootfs2.ubi nasconfig.ubi > SHA256SUMS)
{ echo "version: $VER"
  echo "stage: $STAGE"
  echo "kernel: $KERNEL ($(sha256sum < "${W}/$([ -f "$W/Image" ] && echo Image || echo ../uImage)" | cut -c1-16)...)"
  echo "dtb: $DTB"
  echo "cmdline: $CMDLINE"
  echo "layout: $(cat "$W/layout.txt")"
  echo "ubi geometry: PEB $UBI_PEB, page $UBI_PAGE, sub-page $UBI_SUBPAGE, VID header at $UBI_VID_OFF, LEB $LEB"
  echo "--- mkimage"; cat "$W/mkimage.txt"
  echo "--- sizes"; ls -l "$OUT"/uImage "$OUT"/*.ubi
  echo "--- sha256"; cat "$OUT/SHA256SUMS"; } > "$OUT/MANIFEST"
rm -rf "$W"
cat "$OUT/MANIFEST"
