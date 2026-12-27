#!/usr/bin/env bash
# OpenZFS 2.4.5 for the TS-932PX image: Debian sid's arm64 userspace debs (pinned by SHA-256) and
# the kernel modules built from the same release's source (zfs-dkms) against our kernel build.
#   ./build-zfs.sh <kernel-workdir> [outdir]
# <kernel-workdir> is what kernel/build.sh built (it holds linux/ and build/).
# Output: $OUT/debs/*.deb (userspace, extracted into the image by build-image.sh) and
# $OUT/modules/*.ko (installed under /lib/modules/<krel>/extra/ by build-image.sh).
# Builds only; touches no device. Linux 7.3 support needs OpenZFS >= 2.4.5.
# Encryption: by default the modules carry ../zfs-accel/zfs-2.4.5-kcapi-linux.patch (the upstream
# kernel crypto API backend for zio_crypt, openzfs/zfs #18884 + #19194, backported to 2.4.5), so
# aes-256-gcm uses the kernel's ARMv8 gcm-aes-ce instead of the ICP's generic C. It needs a kernel
# built with kernel/patches/0031-crypto-export-*.patch; without it the build stops here rather
# than silently falling back to the ICP. ZFS_KCAPI=0 builds the stock modules. Needs autoconf,
# automake and libtool (configure is regenerated). See ../zfs-accel/README.md.
# NEON: the build also stops if configure cannot use kernel_neon_begin/end (kernel patch 0034);
# ZFS_NEON=0 skips that check.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ZFS_KCAPI=${ZFS_KCAPI:-1}
export PATH=$PATH:/usr/sbin:/sbin
K=$(cd "${1:?kernel workdir (holds linux/ and build/)}" && pwd)
OUT=${2:-$K/zfs}; mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
ZV=$("$HERE/../tools/ts-inputs" system zfs.version)   # image/system.toml
# The sid debs are pinned in ../inputs.lock (groups zfs-userspace and zfs-source), fetched once
# from snapshot.debian.org into the input cache and checked on every use.
TI=$HERE/../tools/ts-inputs
export ARCH=arm64 CROSS_COMPILE=${CROSS_COMPILE:-aarch64-linux-gnu-}
# Reproducible (R2): as kernel/build.sh, the workdirs are mapped out of __FILE__ (ZFS's VERIFY
# strings) and debug info; SOURCE_DATE_EPOCH for anything that reads the clock.
umask 022; export LC_ALL=C TZ=UTC
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git -C "$HERE" log -1 --format=%ct)}
export KCFLAGS="-ffile-prefix-map=$K/=/ts932px-build/ -ffile-prefix-map=$OUT/=/ts932px-build/zfs/"
export KAFLAGS=$KCFLAGS   # the .S files (blake3, sha2, setjmp) carry DWARF line tables too
rm -rf "$OUT/dl" "$OUT/debs"; mkdir -p "$OUT/dl" "$OUT/debs"
for id in $("$TI" ids zfs-userspace) $("$TI" ids zfs-source); do
  u=$("$TI" field "$id" url); b=${u##*/}
  cp "$("$TI" get "$id")" "$OUT/dl/$b"; chmod 0644 "$OUT/dl/$b"
  case $b in zfs-dkms*) ;; *) cp "$OUT/dl/$b" "$OUT/debs/" ;; esac
done

# Module source from zfs-dkms (upstream 2.4.5 plus Debian's patches, already applied there).
S=$OUT/src; rm -rf "$S" "$OUT/x"; mkdir -p "$OUT/x"
dpkg-deb -x "$OUT"/dl/zfs-dkms_*_all.deb "$OUT/x"
mv "$OUT/x/usr/src/zfs-$ZV" "$S"; rm -rf "$OUT/x"
cd "$S"
if [ "$ZFS_KCAPI" = 1 ]; then
  patch -p1 -s --no-backup-if-mismatch < "$HERE/../zfs-accel/zfs-2.4.5-kcapi-linux.patch"
  ./autogen.sh > "$OUT/autogen.log" 2>&1 || { tail -20 "$OUT/autogen.log" >&2; exit 1; }
fi
[ -x configure ] || ./autogen.sh >/dev/null
./configure -q --with-config=kernel --host=aarch64-linux-gnu \
  --with-linux="$K/linux" --with-linux-obj="$K/build" > "$OUT/configure.log" 2>&1 ||
  { tail -30 "$OUT/configure.log" >&2; exit 1; }
if [ "$ZFS_KCAPI" = 1 ] && ! grep -q '^#define HAVE_KERNEL_CRYPTO 1' zfs_config.h; then
  grep -A3 'kernel crypto API' "$OUT/configure.log" >&2 || true
  echo "kernel crypto API backend not selected: is the kernel built with the crypto export patch?" >&2
  exit 1
fi
# arm64 SIMD (fletcher_4 and raidz parity in NEON, SHA-256 with ARMv8 CE, BLAKE3): needs a kernel
# built with kernel/patches/0034-arm64-fpsimd-export-*.patch; without it ZFS silently runs scalar.
if [ "${ZFS_NEON:-1}" = 1 ] && ! grep -q '^#define HAVE_KERNEL_NEON 1' zfs_config.h; then
  grep -A2 'kernel_neon' "$OUT/configure.log" >&2 || true
  echo "kernel_neon_begin/end not usable: is the kernel built with the NEON export patch (0034)?" >&2
  exit 1
fi
make -s -j"$(nproc)" > "$OUT/make.log" 2>&1 || { grep -iE 'error' "$OUT/make.log" | head -30 >&2; exit 1; }
rm -rf "$OUT/modules"; mkdir -p "$OUT/modules"
find module -name '*.ko' -exec cp {} "$OUT/modules/" \;
ls "$OUT/modules"
modinfo -F vermagic "$OUT/modules/zfs.ko"
