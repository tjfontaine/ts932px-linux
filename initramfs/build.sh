#!/usr/bin/env bash
# Build the TS-932PX first-boot initramfs (busybox + key-only dropbear + init).
#   ./build.sh [workdir] [authorized_keys_file]
# defaults: /var/tmp/qnap-initramfs, ~/.ssh/id_ed25519.pub
# Output: $W/initramfs.cpio.gz. The public key is baked in at build time and not kept in git.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# Reproducible (R2): fixed umask; the cpio is name-sorted, every mtime is SOURCE_DATE_EPOCH (the
# repo's HEAD commit time unless set), inode/dev numbers are renumbered, gzip stores no name/time.
umask 022; export LC_ALL=C
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git -C "$HERE" log -1 --format=%ct)}
W=${1:-/var/tmp/qnap-initramfs}
KEYS=${2:-$HOME/.ssh/id_ed25519.pub}
# busybox-static and the dropbear source are pinned in ../inputs.lock (group initramfs).
TI=$HERE/../tools/ts-inputs
BB_DEB=$("$TI" get busybox-static)
DB_TAR=$("$TI" get dropbear-src)
DB=$(u=$("$TI" field dropbear-src url); b=${u##*/}; echo "${b%.tar.bz2}")
mkdir -p "$W"
cd "$W"; rm -rf bb && mkdir bb && dpkg-deb -x "$BB_DEB" bb
if [ ! -x $DB/dropbearmulti ]; then
  rm -rf $DB && tar xjf "$DB_TAR" && cp "$HERE/dropbear-localoptions.h" $DB/localoptions.h
  (cd $DB && ./configure -q --host=aarch64-linux-gnu --enable-static --disable-zlib --disable-syslog \
     --disable-lastlog --disable-utmp --disable-utmpx --disable-wtmp --disable-wtmpx \
     --disable-pututline --disable-pututxline --disable-shadow >/dev/null \
   && make -s -j"$(nproc)" PROGRAMS="dropbear dropbearkey scp" MULTI=1 STATIC=1 >/dev/null 2>&1)
fi

R=$W/root; rm -rf "$R"
mkdir -p "$R"/{bin,sbin,etc/dropbear,proc,sys,dev,run,tmp,root/.ssh,var/log}
cp bb/usr/bin/busybox "$R/bin/busybox"
cp $DB/dropbearmulti "$R/bin/dropbearmulti"
for p in dropbear dropbearkey scp; do ln -s dropbearmulti "$R/bin/$p"; done
ln -s busybox "$R/bin/sh"
install -m 0755 "$HERE/init" "$R/init"
install -m 0755 "$HERE/fand" "$R/sbin/fand"
install -m 0755 "$HERE/kdump-save" "$R/sbin/kdump-save"
install -m 0755 "$HERE/ts-reinstall" "$R/sbin/ts-reinstall"
mkdir -p "$R/lib"
install -m 0644 "$HERE/../common/ts-lib.sh" "$R/lib/ts-lib.sh"
install -m 0755 "$HERE/../common/ts-slot" "$R/sbin/ts-slot"
install -m 0755 "$HERE/udhcpc.script" "$R/etc/udhcpc.script"
install -m 0644 "$HERE/ts-stage1.sh" "$R/lib/ts-stage1.sh"
# Stage-1 (recovery/build-stage1.sh): a static kexec-tools for kexec_load from the initramfs.
[ -n "${KEXEC_BIN:-}" ] && install -m 0755 "$KEXEC_BIN" "$R/sbin/kexec"
# Stage-1 / rescue (MAC fix b): QNAP's al_eth addresses, "<pci-address> <mac>" lines, from a
# root-only file on the build host (never in git). ts-init's net_macs format.
if [ -n "${MACS_FILE:-}" ]; then mkdir -p "$R/etc/ts932px"; install -m 0600 "$MACS_FILE" "$R/etc/ts932px/macs"; fi
# Optional kernel modules for init to load (flat, by name): MODULES_DIR=<dir with *.ko> ./build.sh
if [ -n "${MODULES_DIR:-}" ]; then
  mkdir -p "$R/lib/modules"; cp "$MODULES_DIR"/*.ko "$R/lib/modules/"; ls "$R/lib/modules"
fi
printf 'root:*:0:0:root:/root:/bin/sh\n' > "$R/etc/passwd"
printf 'root:x:0:\n' > "$R/etc/group"
printf 'passwd: files\ngroup: files\nhosts: files dns\n' > "$R/etc/nsswitch.conf"
printf '/bin/sh\n' > "$R/etc/shells"
install -m 0600 "$KEYS" "$R/root/.ssh/authorized_keys"
chmod 0700 "$R/root" "$R/root/.ssh"
find "$R" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
(cd "$R" && find . -print0 | LC_ALL=C sort -z | cpio --null -o -H newc --owner=0:0 --reproducible --quiet) |
  gzip -9n > "$W/initramfs.cpio.gz"
ls -l "$W/initramfs.cpio.gz"; sha256sum "$W/initramfs.cpio.gz"
