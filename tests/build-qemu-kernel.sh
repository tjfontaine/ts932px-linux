#!/usr/bin/env bash
# Build the qemu test kernel from the tree kernel/build.sh patched: same series and fragment, plus
# tests/qemu.config. Output: <kernel-workdir>/build-qemu/arch/arm64/boot/Image (no modules).
# Starts from <kernel-workdir>/build/.config when it exists (the config the image's modules were
# built with), so the image's modules load in qemu; a kernel from the fragment alone, or an older
# build-qemu, fails every insmod with "struct module size" / version mismatches.
#   ./build-qemu-kernel.sh <kernel-workdir>
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); K=$(cd "${1:?kernel workdir}" && pwd)
export ARCH=arm64 CROSS_COMPILE=${CROSS_COMPILE:-aarch64-linux-gnu-}
BASE="$K/build/.config"; [ -f "$BASE" ] || BASE="$HERE/../kernel/qnap_ts932px.config"
echo "base config: $BASE"
cat "$BASE" "$HERE/qemu.config" > "$K/allconfig-qemu"
echo "CONFIG_EXTRA_FIRMWARE_DIR=\"$K/firmware\"" >> "$K/allconfig-qemu"
mkdir -p "$K/build-qemu"
make -s -C "$K/linux" O="$K/build-qemu" KCONFIG_ALLCONFIG="$K/allconfig-qemu" allnoconfig
make -C "$K/linux" O="$K/build-qemu" -j"$(nproc)" Image > "$K/build-qemu.log" 2>&1 || { tail -20 "$K/build-qemu.log"; exit 1; }
ls -l "$K/build-qemu/arch/arm64/boot/Image"
