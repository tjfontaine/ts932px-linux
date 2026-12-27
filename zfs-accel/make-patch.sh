#!/usr/bin/env bash
# Regenerate zfs-2.4.5-kcapi-linux.patch from upstream OpenZFS: cherry-pick the zio_crypt platform
# interface (#18884), its fix, and the Linux kernel crypto API backend (#19194) from master onto the
# zfs-2.4.5 tag, resolving the four conflicts the same way each time, then diff the Linux-only
# paths (the Debian zfs-dkms source has no lib/, FreeBSD or test trees).
#   ./make-patch.sh [workdir]        default /var/tmp/zfs-accel-src; prints the patch's sha256
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
W=${1:-/var/tmp/zfs-accel-src}
[ -e "$W/.git" ] || git clone -q --filter=blob:none https://github.com/openzfs/zfs.git "$W"
cd "$W"
g() { git -c user.name=zfs-accel -c user.email=zfs-accel@localhost "$@"; }
g checkout -q -f --detach zfs-2.4.5
# 3f5811702 (linux/uio: don't require wrapped data to be const) is already in 2.4.5.
pick() { g cherry-pick -x "$1" >/dev/null 2>&1; }
pick 1004b197b   # uio: add zfs_uio_iov() accessor
pick 008cd4505   # zio_crypt: single field for mechname
# zio_crypt: add platform-specific headers. 2.4.5 keeps userspace-only headers in
# lib/libspl/include/sys, not master's lib/libzpool/include/sys.
if ! pick 67458871e; then
  g rm -q --cached include/os/freebsd/spl/sys/zio_crypt_os.h lib/libzpool/include/Makefile.am
  rm -f include/os/freebsd/spl/sys/zio_crypt_os.h lib/libzpool/include/Makefile.am
  g show 67458871e:lib/libzpool/include/sys/zio_crypt_os.h > lib/libspl/include/sys/zio_crypt_os.h
  sed -i 's|^\t%D%/sys/zone.h$|\t%D%/sys/zio_crypt_os.h \\\n\t%D%/sys/zone.h|' lib/libspl/include/Makefile.am
  g add lib/libspl/include/Makefile.am lib/libspl/include/sys/zio_crypt_os.h
  GIT_EDITOR=true g cherry-pick --continue >/dev/null
fi
pick 542327a8c   # zio_crypt: establish platform interface; rework common code to use it
# ICP and FreeBSD implementations: the old per-platform zio_crypt.c files differ from master's only
# in their license header, so deleting them (as upstream does) loses nothing.
pick 1df943d88 || { g rm -q module/os/linux/zfs/zio_crypt.c; GIT_EDITOR=true g cherry-pick --continue >/dev/null; }
pick f70484101 || { g rm -q module/os/freebsd/zfs/zio_crypt.c; GIT_EDITOR=true g cherry-pick --continue >/dev/null; }
pick b6dde8a17   # zio_crypt: free the key unwrap uios when decryption fails
pick da0903a63   # zio_crypt_os: add Linux kernel crypto API backend (#19194)
# The common zio_crypt.c must come out byte-identical to master's at the backend commit.
git diff --quiet da0903a63 HEAD -- module/zfs/zio_crypt.c module/os/linux/zfs/zio_crypt_os_kcapi.c \
  config/kernel-crypto.m4 include/sys/zio_crypt_os_icp.h include/os/linux/zfs/sys/zio_crypt_os.h \
  include/os/linux/zfs/sys/zio_crypt_os_kcapi.h ||
  { echo "backport drifted from upstream" >&2; exit 1; }
git diff --no-renames zfs-2.4.5 HEAD -- . ':!lib' ':!include/os/freebsd' ':!module/os/freebsd' \
  ':!module/Makefile.bsd' > "$W/zfs-2.4.5-kcapi-linux.patch"
sha256sum "$W/zfs-2.4.5-kcapi-linux.patch" "$HERE/zfs-2.4.5-kcapi-linux.patch"
