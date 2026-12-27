#!/usr/bin/env bash
# Build the small stage-1 kernel (stage1.config) from an already patched 7.3.8 tree (build.sh's
# workdir), in its own object directory. Builds only; touches no device.
#
#   ./build-stage1.sh [workdir]     default /var/tmp/qnap-m2 (uses $W/linux, $W/firmware)
#   output: $W/stage1-out/{Image,ts932px.dtb,config,modules/*.ko,uts-version,SHA256SUMS}
#
# Heavy: run it under a memory cap on the build host, e.g.
#   sudo systemd-run --scope -q -p MemoryMax=3G -- sudo -u agent ./build-stage1.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
W=${1:-/var/tmp/qnap-m2}
SRC=$W/linux; OBJ=$W/build-stage1; OUT=$W/stage1-out; FWDIR=$W/firmware
export ARCH=arm64 CROSS_COMPILE=${CROSS_COMPILE:-aarch64-linux-gnu-}
JOBS=${JOBS:-$(nproc)}
# Reproducible as build.sh (R2/R8): HEAD's commit time as the build stamp, fixed user/host/number,
# no "+" (LOCALVERSION set, empty), the workdir mapped out of debug info and __FILE__.
umask 022; export LC_ALL=C TZ=UTC
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git -C "$HERE" log -1 --format=%ct)}
export KBUILD_BUILD_TIMESTAMP=$(date -u -d "@$SOURCE_DATE_EPOCH" '+%a %b %e %H:%M:%S UTC %Y')
export KBUILD_BUILD_USER=build KBUILD_BUILD_HOST=ts932px KBUILD_BUILD_VERSION=1
export LOCALVERSION=
W=$(cd "$W" && pwd)
export KCFLAGS="-ffile-prefix-map=$W/=/ts932px-build/" KAFLAGS="-ffile-prefix-map=$W/=/ts932px-build/"
[ -d "$SRC/.git" ] || { echo "no kernel tree at $SRC (run build.sh first)" >&2; exit 1; }
# The tree must carry exactly this repo's patch series (subjects compared, newest last).
want=$(for p in "$HERE"/patches/*.patch; do sed -n 's/^Subject: \[PATCH[^]]*\] //p' "$p" | head -1 | cut -c1-30; done | md5sum)
got=$(git -C "$SRC" log --format=%s -n "$(ls "$HERE"/patches/*.patch | wc -l)" --reverse | cut -c1-30 | md5sum)
[ "$want" = "$got" ] || { echo "$SRC does not carry this repo's patches/ (rebuild it with build.sh)" >&2; exit 1; }

mkdir -p "$OBJ"
{ cat "$HERE/stage1.config"; echo "CONFIG_EXTRA_FIRMWARE_DIR=\"$FWDIR\""; } > "$W/allconfig-stage1"
make -s -C "$SRC" O="$OBJ" KCONFIG_ALLCONFIG="$W/allconfig-stage1" allnoconfig
bad=0
while IFS= read -r l; do
  k=${l%%=*}; v=${l#*=}
  g=$(grep -E "^$k=" "$OBJ/.config" | cut -d= -f2- || true)
  [ "$g" = "$v" ] || { echo "config: $k wanted $v, got ${g:-unset}" >&2; bad=1; }
done < <(grep -E '^CONFIG_[A-Z0-9_]+=' "$W/allconfig-stage1")
while IFS= read -r k; do
  ! grep -qE "^$k=" "$OBJ/.config" || { echo "config: $k wanted off, got on" >&2; bad=1; }
done < <(sed -nE 's/^# (CONFIG_[A-Z0-9_]+) is not set$/\1/p' "$W/allconfig-stage1")
[ $bad = 0 ] || { echo "stage-1 fragment not fully applied (see above)" >&2; exit 1; }

make -C "$SRC" O="$OBJ" -j"$JOBS" Image dtbs modules > "$W/build-stage1.log" 2>&1 ||
  { grep -E 'error|Error' "$W/build-stage1.log" | head -40 >&2; echo "build failed: $W/build-stage1.log" >&2; exit 1; }

rm -rf "$OUT"; mkdir -p "$OUT/modules"
cp "$OBJ/arch/arm64/boot/Image" "$OUT/"
cp "$OBJ/arch/arm64/boot/dts/amazon/qnap-ts932px.dtb" "$OUT/ts932px.dtb"
cp "$OBJ/.config" "$OUT/config"
find "$OBJ" -name '*.ko' -exec cp {} "$OUT/modules/" \;
sed -n 's/^#define UTS_VERSION "\(.*\)"/\1/p' "$OBJ/include/generated/utsversion.h" > "$OUT/uts-version"
cat "$OBJ/include/config/kernel.release" > "$OUT/kernel-release"
for f in "$OUT"/modules/*.ko; do ${CROSS_COMPILE}strip --strip-debug "$f"; done   # as the release's modules
(cd "$OUT" && sha256sum Image ts932px.dtb modules/*.ko > SHA256SUMS)
echo "stage-1 kernel $(cat "$OUT/kernel-release"): Image $(stat -c %s "$OUT/Image") B, modules: $(ls "$OUT/modules" | tr '\n' ' ')"
