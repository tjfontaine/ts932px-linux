#!/usr/bin/env bash
# Build Linux 7.3.8 for the QNAP TS-932PX (Annapurna Labs Alpine v2 AL-324) from scratch:
# shallow-clone the stable tag, apply patches/, configure from qnap_ts932px.config on top of
# allnoconfig, cross-compile Image, DTBs and modules, and package them under $WORK/out.
# Builds only; touches no device.
#
#   ./build.sh [workdir]            default workdir: /var/tmp/qnap-linux-port/repro
#   INSTALL_DEPS=1 ./build.sh       also apt-get the build dependencies (needs sudo)
#   JOBS=8 ./build.sh               parallelism (default: nproc)
#
# Needs about 3 GB in the workdir (1.1 GB source + 1.5 GB objects).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${1:-/var/tmp/qnap-linux-port/repro}
# Pinned inputs (kernel tag and commit, firmware files) come from ../inputs.lock, fetched once into
# the durable input cache by tools/ts-inputs.
TI=$HERE/../tools/ts-inputs
KTAG=$("$TI" value kernel.tag)
KCOMMIT=$("$TI" value kernel.commit)
JOBS=${JOBS:-$(nproc)}
# Kernel load/entry address for the U-Boot legacy uImage. bootm in this U-Boot (2015.07) does not
# relocate an arm64 Image, so it must be 2 MB aligned (text_offset is 0). 0x4200000 lies inside the
# region QTS's own kernel occupies (loaded at 0x4080000, 28.6 MB), so it avoids $loadaddr/$fdtaddr.
UIMAGE_ADDR=0x4200000
# RTL8125 PHY patch firmware built into the kernel (CONFIG_EXTRA_FIRMWARE): the lock's
# "firmware" group (a pinned linux-firmware commit).
export ARCH=arm64 CROSS_COMPILE=${CROSS_COMPILE:-aarch64-linux-gnu-}
# Reproducible (R2; docs.kernel.org/kbuild/reproducible-builds.html): the build stamp is the repo's
# HEAD commit time (SOURCE_DATE_EPOCH, unless set), a fixed user/host/build number, no "+" for
# our patched tree (LOCALVERSION set, empty), and the workdir mapped out of debug info and
# __FILE__ so two workdirs give the same bytes. The release string is <tag>-qnap-ts932px.
umask 022; export LC_ALL=C TZ=UTC
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git -C "$HERE" log -1 --format=%ct)}
export KBUILD_BUILD_TIMESTAMP=$(date -u -d "@$SOURCE_DATE_EPOCH" '+%a %b %e %H:%M:%S UTC %Y')
export KBUILD_BUILD_USER=build KBUILD_BUILD_HOST=ts932px KBUILD_BUILD_VERSION=1
export LOCALVERSION=

need="gcc-aarch64-linux-gnu bc bison flex libssl-dev libelf-dev kmod cpio xz-utils u-boot-tools git make python3 curl"
if [ "${INSTALL_DEPS:-0}" = 1 ]; then
  sudo apt-get install -y -q $need
fi
export PATH=$PATH:/usr/sbin:/sbin   # depmod lives in sbin on Debian
for t in "${CROSS_COMPILE}gcc" bc bison flex git make depmod; do
  command -v "$t" >/dev/null || { echo "missing $t; run with INSTALL_DEPS=1 (Debian: $need)" >&2; exit 1; }
done

mkdir -p "$WORK"; WORK=$(cd "$WORK" && pwd)
export KCFLAGS="-ffile-prefix-map=$WORK/=/ts932px-build/" KAFLAGS="-ffile-prefix-map=$WORK/=/ts932px-build/"
SRC=$WORK/linux
OBJ=$WORK/build
OUT=$WORK/out
LOG=$WORK/build.log

# 1. Source: shallow clone of the stable tag (from the input cache), checked against the commit.
"$TI" kernel-src "$SRC"
cd "$SRC"

# 2. Patches, on a fresh branch from the tag every run.
git checkout -q -f --detach "$KCOMMIT"
git clean -qfdx
git -c user.name=build -c user.email=build@localhost -c advice.detachedHead=false \
  am -q --committer-date-is-author-date "$HERE"/patches/*.patch
# Use the repo's fragment (it is also in the series as arch/arm64/configs/qnap_ts932px.config).
cmp -s "$HERE/qnap_ts932px.config" arch/arm64/configs/qnap_ts932px.config ||
  { echo "note: using $HERE/qnap_ts932px.config (differs from the patched copy)"; cp "$HERE/qnap_ts932px.config" arch/arm64/configs/; }

# 3. Firmware blobs for CONFIG_EXTRA_FIRMWARE, fetched once and checked.
FWDIR=$WORK/firmware
# Also inside the source tree (ts-firmware/), so CONFIG_EXTRA_FIRMWARE_DIR is a relative path and
# the workdir does not end up in the config embedded in the kernel (IKCONFIG). $FWDIR stays for
# build-stage1.sh.
for id in $("$TI" ids firmware); do
  f=$("$TI" field "$id" dest)
  for d in "$FWDIR" "$SRC/ts-firmware"; do
    mkdir -p "$d/$(dirname "$f")"; cp "$("$TI" get "$id")" "$d/$f"; chmod 0644 "$d/$f"
  done
done

# 4. Config: the fragment (plus the firmware directory) over allnoconfig, then report anything
# Kconfig refused, including options the fragment turns off.
mkdir -p "$OBJ"
{ cat arch/arm64/configs/qnap_ts932px.config; echo 'CONFIG_EXTRA_FIRMWARE_DIR="ts-firmware"'; } >"$WORK/allconfig"
make -s O="$OBJ" KCONFIG_ALLCONFIG="$WORK/allconfig" allnoconfig
bad=0
while IFS= read -r l; do
  k=${l%%=*}; v=${l#*=}
  g=$(grep -E "^$k=" "$OBJ/.config" | cut -d= -f2- || true)
  [ "$g" = "$v" ] || { echo "config: $k wanted $v, got ${g:-unset}" >&2; bad=1; }
done < <(grep -E '^CONFIG_[A-Z0-9_]+=' "$WORK/allconfig")
while IFS= read -r k; do
  ! grep -qE "^$k=" "$OBJ/.config" || { echo "config: $k wanted off, got on" >&2; bad=1; }
done < <(sed -nE 's/^# (CONFIG_[A-Z0-9_]+) is not set$/\1/p' "$WORK/allconfig")
[ $bad = 0 ] || { echo "fragment not fully applied (see above)" >&2; exit 1; }

# 5. Build. Warnings are summarised at the end; errors stop the script.
if ! make O="$OBJ" -j"$JOBS" Image Image.gz dtbs modules >"$LOG" 2>&1; then
  grep -E 'error|Error' "$LOG" | head -40 >&2 || true
  echo "build failed; full log in $LOG" >&2
  exit 1
fi

# 6. Package.
KREL=$(cat "$OBJ/include/config/kernel.release")
rm -rf "$OUT"; mkdir -p "$OUT/dtbs"
cp "$OBJ/arch/arm64/boot/Image" "$OBJ/arch/arm64/boot/Image.gz" "$OBJ/System.map" "$OUT/"
cp "$OBJ/.config" "$OUT/config-$KREL"
# Full-DWARF vmlinux for drgn/gdb/crash: kept next to the release (and on ts-state), never in the
# image. Keyed by the build's uname -v so it always matches the running kernel.
xz -T0 -3 -c "$OBJ/vmlinux" > "$OUT/vmlinux-$KREL.xz"
cat "$OBJ/include/generated/utsversion.h" | sed -n 's/^#define UTS_VERSION "\(.*\)"/\1/p' > "$OUT/uts-version"
cp "$OBJ"/arch/arm64/boot/dts/amazon/qnap-ts*.dtb "$OUT/dtbs/"
make -s O="$OBJ" INSTALL_MOD_PATH="$OUT/modroot" modules_install
rm -f "$OUT"/modroot/lib/modules/*/build "$OUT"/modroot/lib/modules/*/source   # symlinks to the workdir
tar -C "$OUT/modroot" --sort=name --mtime="@$SOURCE_DATE_EPOCH" --owner=0 --group=0 --numeric-owner \
  -cJf "$OUT/modules-$KREL.tar.xz" lib
rm -rf "$OUT/modroot"
if command -v mkimage >/dev/null; then
  mkimage -A arm64 -O linux -T kernel -C gzip -a "$UIMAGE_ADDR" -e "$UIMAGE_ADDR" \
    -n "Linux $KREL" -d "$OBJ/arch/arm64/boot/Image.gz" "$OUT/uImage" >/dev/null
else
  echo "mkimage not found: no uImage (install u-boot-tools)" >&2
fi

# Image must fit in the 28.6 MB QTS footprint used for UIMAGE_ADDR (see top).
isz=$(stat -c %s "$OUT/Image")
[ "$isz" -lt $((0x4080000 + 28600000 - UIMAGE_ADDR)) ] || echo "WARNING: Image ($isz bytes) larger than the QTS kernel footprint; recheck UIMAGE_ADDR" >&2

{
  echo "kernel: $KREL ($KTAG + $(ls "$HERE"/patches/*.patch | wc -l) patches)"
  echo "warnings by file:"
  { grep -E ': warning: ' "$LOG" || true; } | sed -E 's|^.*/linux/||; s|:[0-9]+:[0-9]+: warning: .*\[(-W[^]]+)\]$| \1|' |
    sort | uniq -c | sort -rn
  echo "dtc warnings:"
  { grep -E 'Warning \(' "$LOG" || true; } | sed -E 's|^.*/linux/||' | sort -u
} > "$OUT/BUILD-SUMMARY.txt"
(cd "$OUT" && sha256sum Image Image.gz vmlinux-*.xz dtbs/*.dtb modules-*.tar.xz $( [ -f uImage ] && echo uImage ) > SHA256SUMS)
cat "$OUT/BUILD-SUMMARY.txt"
echo "artifacts in $OUT"
