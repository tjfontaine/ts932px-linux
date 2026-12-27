#!/usr/bin/env bash
# Build kexec-mod (fabianishere) for the QNAP TS-932PX running QTS 5.2.x (Linux 4.2.8, arm64, 64K pages),
# plus a static kexec binary that talks to /dev/kexec. Builds only; installs and loads nothing.
#
#   ./build.sh [workdir]        default workdir: /var/tmp/qnap-gpl
#
# Needs: gcc-aarch64-linux-gnu libc6-dev-arm64-cross bc bison flex, and the running kernel config
# copied off the NAS (read-only): ssh admin@<nas> 'cat /proc/config.gz' > $W/running-config.gz
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
W=${1:-/var/tmp/qnap-gpl}
SF=https://downloads.sourceforge.net/project/qosgpl/QNAP%20NAS%20GPL%20Source/QTS%205.2.3
KT=kexec-tools-2.0.29
export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-
mkdir -p "$W/dl" "$W/src"
cd "$W/dl"
# QNAP ships the kernel GPL tarball split in two parts (.0 is the gzip head, .1 the rest).
for p in 0 1; do
  f=QTS_Kernel_5.2.3.20250218.$p.tar.gz
  [ -s "$f" ] || curl -sL --retry 3 -C - -o "$f" "$SF/$f"
done
K=$W/src/GPL_QTS/src/linux-4.2
[ -f "$K/Makefile" ] || cat QTS_Kernel_5.2.3.20250218.0.tar.gz QTS_Kernel_5.2.3.20250218.1.tar.gz \
  | tar xzf - -C "$W/src" GPL_QTS/src/linux-4.2 GPL_QTS/kernel_cfg/TS-X32

# Use the NAS's own config (/proc/config.gz), not QNAP's TS-X32 file: that one differs (VA_BITS 39).
zcat "$W/running-config.gz" > "$K/.config"
make -C "$K" olddefconfig >/dev/null
make -C "$K" -j"$(nproc)" HOSTCFLAGS=-fcommon modules_prepare >/dev/null

cd "$W"
[ -d kexec-mod ] || git clone -q https://github.com/fabianishere/kexec-mod.git
cd kexec-mod
git checkout -q 4ba956f
git checkout -q -B qts-4.2
for p in "$HERE"/0*.patch; do
  git am -q "$p" 2>/dev/null || { git am --abort 2>/dev/null; git apply "$p"; }
done
# Debian's cross gcc defaults to PIE, which 4.2's -mcmodel=large module build rejects.
make -C kernel KDIR="$K" KCFLAGS="-fno-pie -fno-pic"

cd "$W"
[ -d $KT ] || { curl -sL -o $KT.tar.xz https://mirrors.edge.kernel.org/pub/linux/utils/kernel/kexec/$KT.tar.xz; tar xf $KT.tar.xz; }
cd $KT
# Static kexec whose kexec_load/reboot calls go to /dev/kexec (QTS's glibc is too old for LD_PRELOAD).
aarch64-linux-gnu-gcc -O2 -c -o redir.o "$W/kexec-mod/user/redir.c"
./configure -q --host=aarch64-linux-gnu --without-zlib --without-lzma --without-xen LDFLAGS=-static LIBS="$PWD/redir.o"
make -j"$(nproc)" >/dev/null

echo "built:"
ls -l "$W/kexec-mod/kernel/arch/arm64/kexec_mod_arm64.ko" "$W/kexec-mod/kernel/kexec_mod.ko" "$W/$KT/build/sbin/kexec"
strings "$W/kexec-mod/kernel/kexec_mod.ko" | grep '^vermagic='
