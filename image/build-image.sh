#!/usr/bin/env bash
# Build the TS-932PX A/B system image: a read-only erofs root (Debian trixie arm64, extracted, no
# maintainer scripts) carrying our kernel's modules, OpenZFS 2.4.5, Debian's dropbear (key only),
# busybox, smartmontools, fand, ts-status, ts-mcu and the slot tools; plus, inside it under /boot,
# the kernel (shim + Image), dtb, initramfs and cmdline built with it, so the four are versioned
# together. Also writes a ts-attempt stage dir with the same boot files.
#
#   ./build-image.sh <kernel-workdir> <outdir> [label]
#     <kernel-workdir>: what kernel/build.sh built (linux/, build/, out/), with zfs/ from build-zfs.sh
#   env: KEYS=<authorized_keys>  (default ~/.ssh/id_ed25519.pub; baked in, never in git)
#        BAD_INIT=1              a deliberately broken image (its /sbin/ts-init exits at once), for
#                                the fallback test
# Output: <outdir>/<version>/{root.erofs, stage/, MANIFEST, RELEASE, SHA256SUMS}. Needs sudo.
# What goes in is declared in image/system.toml (packages, pinned groups, accounts, filesystem,
# boot files, required commands); this script only executes it. Pins: ../inputs.lock and
# image/debian.lock, served from the input cache by tools/ts-inputs ("$TI system KEY" reads the
# manifest). SOURCE_DATE_EPOCH = the repo's HEAD commit time.
set -euo pipefail
export PATH=$PATH:/usr/sbin:/sbin
# Reproducible output (R2): fixed umask and collation; every timestamp is SOURCE_DATE_EPOCH (the
# HEAD commit time unless set), the version string carries the commit's time, not the clock.
umask 022; export LC_ALL=C TZ=UTC
HERE=$(cd "$(dirname "$0")" && pwd)
Q=$HERE/..
TI=$Q/tools/ts-inputs   # pinned inputs (../inputs.lock), their durable cache, and the manifest
sys() { "$TI" system "$1"; }
K=$(cd "${1:?kernel workdir}" && pwd); OUTDIR=${2:?outdir}; LABEL=${3-$(sys release.label)}
KEYS=${KEYS:-$HOME/.ssh/id_ed25519.pub}
NAME=$(sys release.name); HOSTNAME_=$(sys release.hostname)
REL=$(cat "$K/build/include/config/kernel.release")
UTS=$(sed -n 's/^#define UTS_VERSION "\(.*\)"$/\1/p' "$K/build/include/generated/utsversion.h")
[ -n "$UTS" ] || { echo "no UTS_VERSION in $K/build" >&2; exit 1; }
[ -s "$K/zfs/modules/zfs.ko" ] || { echo "no ZFS modules: run build-zfs.sh $K first" >&2; exit 1; }
GITREV=$(git -C "$HERE" rev-parse --short=8 HEAD)
DIRTY=$(git -C "$HERE" status --porcelain -- "$Q" | grep -v 'attempts.jsonl$' | grep -q . && echo -dirty || true)
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git -C "$HERE" log -1 --format=%ct)}
# TS_BUILD_REV=<rev> names the build after another commit; only for equality tests across
# commits that must produce the same bytes (RELEASE still records the real HEAD).
VREV=${TS_BUILD_REV:-$GITREV}
VERSION=$NAME-$(date -u -d "@$SOURCE_DATE_EPOCH" +%Y%m%d.%H%M)-$VREV$DIRTY${LABEL:+-$LABEL}${BAD_INIT:+-BAD}
O=$OUTDIR/$VERSION; W=$O/work; R=$W/root
mkdir -p "$O"; sudo rm -rf "$W"; mkdir -p "$W"
trap 'sudo rm -rf "$W"' EXIT     # the root tree is root-owned
echo "== $VERSION (kernel $REL)"
"$TI" fetch > "$W/inputs.log"   # every pinned input in the cache and checked, before any sudo step uses one

# 1. Debian userspace, extracted, from pinned snapshot.debian.org timestamps (inputs.lock
#    [debian] and [debian.security]). The package set must resolve to exactly image/debian.lock
#    (versions + SHA-256); mmdebstrap reads local partial mirrors in the input cache (copy://), so the
#    build needs no network once the cache is filled, and nothing floats with the mirrors.
PKGLIST=$(sys packages | xargs)   # every group of [packages], in order (core, then the NAS role)
PKGS=$(echo $PKGLIST | tr ' ' ,)
"$TI" debian-lock $PKGLIST
SRCLINES=$("$TI" debian-mirror)
mapfile -t SOURCES <<< "${SRCLINES//file:\/\//copy:\/\/}"
# Own mount namespace: root-mode mmdebstrap runs `mount --make-rprivate /`, which in
# an LXC build container broke LoadCredential for every unit started afterwards (2026-12-08).
sudo SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH" unshare --mount --propagation private mmdebstrap --quiet --variant=extract --architectures=arm64 --include="$PKGS" \
  --skip=cleanup/apt/cache trixie "$R" "${SOURCES[@]}"
"$TI" debian-check "$R/var/cache/apt/archives"
sudo find "$R/var/cache/apt/archives" -name '*.deb' -printf '%f\n' | sort > "$W/debs.txt"
sudo rm -rf "$R/var/cache/apt/archives"/*.deb "$R/var/lib/apt/lists"/* "$R"/var/cache/apt/*.bin
# The image has no apt; this line only says where its packages came from (not the build's mirror path).
"$TI" debian-sources | sudo tee "$R/etc/apt/sources.list" >/dev/null
for d in bin sbin lib; do [ -e "$R/$d" ] || sudo ln -s usr/$d "$R/$d"; done
# --variant=extract runs no maintainer scripts, so ca-certificates' postinst never built the bundle:
# docker pulls failed with "x509: certificate signed by unknown authority" (soak, 2026-12-10).
# Build /etc/ssl/certs/ca-certificates.crt as update-ca-certificates would (no arm64 binary needed).
sudo LC_ALL=C sh -c "cat '$R'/usr/share/ca-certificates/mozilla/*.crt > '$R/etc/ssl/certs/ca-certificates.crt'"
[ -s "$R/etc/ssl/certs/ca-certificates.crt" ] || { echo "no CA bundle" >&2; exit 1; }
sudo mkdir -p "$R"/{dev,proc,sys,run,tmp,mnt,state,root/.ssh,var/log,var/lib/ts932px,etc/dropbear,etc/ts932px,usr/lib/ts932px,boot}

# 2. Pinned extras over Debian ([extract] in the manifest): ZFS userspace (sid; its dependencies
#    are in trixie), then makedumpfile 1.8.0 from sid (replaces trixie's; its dependencies are the
#    trixie package's, which stays in [packages]).
for id in $("$TI" ids "$(sys extract.zfs)"); do
  u=$("$TI" field "$id" url); sudo dpkg-deb -x "$("$TI" get "$id")" "$R"; echo "${u##*/}" >> "$W/debs.txt"
done
for id in $("$TI" ids "$(sys extract.sid_extra)"); do
  u=$("$TI" field "$id" url); sudo dpkg-deb -x "$("$TI" get "$id")" "$R"; echo "${u##*/} (sid, replaces trixie's)" >> "$W/debs.txt"
done
[ -x "$R/usr/bin/makedumpfile" ] && sudo ln -sfn /usr/bin/makedumpfile "$R/usr/sbin/makedumpfile"

# 3. Kernel modules + ZFS modules, depmod.
sudo tar -C "$R/usr" -xJf "$K/out/modules-$REL.tar.xz"     # lib/modules/<rel> -> /usr/lib/modules
sudo rm -f "$R/usr/lib/modules/$REL/build" "$R/usr/lib/modules/$REL/source"
sudo mkdir -p "$R/usr/lib/modules/$REL/extra"
sudo cp "$K"/zfs/modules/*.ko "$R/usr/lib/modules/$REL/extra/"
# The kernel is built with full DWARF (for vmlinux); the image carries stripped modules.
sudo find "$R/usr/lib/modules/$REL" -name '*.ko' -exec aarch64-linux-gnu-strip --strip-debug {} +
sudo depmod -b "$R/usr" -F "$K/build/System.map" "$REL"
[ -s "$R/usr/lib/modules/$REL/modules.dep" ] && grep -q 'extra/zfs.ko' "$R/usr/lib/modules/$REL/modules.dep" ||
  { echo "depmod did not index zfs.ko" >&2; exit 1; }

# 4. busybox applets where Debian has no binary (never poweroff/halt: see usr/local/sbin/poweroff).
sudo cp /usr/bin/qemu-aarch64 "$R/qemu"
for a in $(sudo chroot "$R" /qemu /usr/bin/busybox --list-full); do
  b=${a##*/}
  case $b in poweroff|halt|busybox|linuxrc|init) continue ;; esac
  { [ -e "$R/usr/bin/$b" ] || [ -L "$R/usr/bin/$b" ] || [ -e "$R/usr/sbin/$b" ] || [ -L "$R/usr/sbin/$b" ]; } && continue
  case $a in *sbin/*) d=usr/sbin ;; *) d=usr/bin ;; esac
  sudo ln -s /usr/bin/busybox "$R/$d/$b"
done
sudo rm -f "$R/qemu"
sudo ln -sfn busybox "$R/usr/bin/sh"

# 5. Our files.
sudo cp -a --no-preserve=ownership "$HERE/rootfs/usr/." "$R/usr/"
sudo install -m 0755 "$HERE/rootfs/usr/local/sbin/poweroff" "$R/usr/sbin/poweroff"
sudo install -m 0755 "$HERE/rootfs/usr/local/sbin/poweroff" "$R/usr/sbin/halt"
sudo install -m 0644 "$Q/common/ts-lib.sh" "$R/usr/lib/ts932px/ts-lib.sh"
sudo install -m 0755 "$Q/common/ts-slot" "$R/usr/local/sbin/ts-slot"
sudo install -m 0755 "$Q/initramfs/fand" "$R/usr/local/sbin/fand"
sudo install -m 0755 "$Q/tools/ts-status" "$R/usr/local/sbin/ts-status"
sudo install -m 0755 "$Q/tools/ts-mcu" "$R/usr/local/sbin/ts-mcu"
sudo install -m 0755 "$Q/initramfs/udhcpc.script" "$R/etc/udhcpc.script"
if [ -n "${BAD_INIT:-}" ]; then
  printf '#!/bin/busybox sh\n# Deliberately broken image (BAD_INIT=1): PID 1 exits, the kernel panics and restarts.\necho "ts-init: deliberately broken image, exiting" > /dev/kmsg\nexit 1\n' |
    sudo tee "$R/usr/sbin/ts-init" >/dev/null
fi
sudo chmod 0755 "$R/usr/sbin/ts-init" "$R"/usr/local/sbin/*
for f in passwd shadow group; do sys "accounts.$f" | sudo tee "$R/etc/$f" >/dev/null; done
sudo chmod 0640 "$R/etc/shadow"
printf 'passwd: files\ngroup: files\nshadow: files\nhosts: files dns\n' | sudo tee "$R/etc/nsswitch.conf" >/dev/null
printf '/bin/sh\n' | sudo tee "$R/etc/shells" >/dev/null
echo "$HOSTNAME_" | sudo tee "$R/etc/hostname" >/dev/null
printf '127.0.0.1 localhost\n127.0.1.1 %s\n' "$HOSTNAME_" | sudo tee "$R/etc/hosts" >/dev/null
printf 'ZFS_MODULE_PARAMETERS=""\n' | sudo tee "$R/etc/ts932px/zfs.conf" >/dev/null
printf 'options zfs zfs_arc_max=%s\n' "$(sys zfs.arc_max)" | sudo tee "$R/etc/modprobe.d/zfs.conf" >/dev/null
# The key may only forward to the ports in [ssh] permitopen (the metrics tunnel).
PO=$(sys ssh.permitopen | sed 's/.*/permitopen="&"/' | paste -sd,)
BACKENDS=$(sys ssh.steward_backends 2>/dev/null | sed 's/.*/permitopen="&"/' | paste -sd, || true)
STEWARD=$(sys ssh.steward_fingerprint 2>/dev/null || true)
while IFS= read -r line || [[ -n $line ]]; do
  if [[ $line == ssh-* ]]; then
    opts=$PO
    if [[ -n $STEWARD && -n $BACKENDS && $(ssh-keygen -E sha256 -lf - <<<"$line" | cut -d' ' -f2) == "$STEWARD" ]]; then
      opts="$PO,$BACKENDS"
    fi
    printf '%s %s\n' "$opts" "$line"
  else
    printf '%s\n' "$line"
  fi
done < "$KEYS" | sudo install -m 0600 /dev/stdin "$R/root/.ssh/authorized_keys"
sudo chmod 0700 "$R/root" "$R/root/.ssh"
sudo rm -rf "$R"/usr/share/{doc,man,info,locale,lintian,bug} "$R/var/lib/dpkg"
echo "$VERSION" | sudo tee "$R/usr/lib/ts932px/VERSION" >/dev/null
echo "$UTS" | sudo tee "$R/usr/lib/ts932px/kernel-uts" >/dev/null
# 5b. Optional site/NAS overlay (install script and/or rootfs directory).
if [ -n "${OVERLAY_INSTALL:-}" ]; then
  sudo "$OVERLAY_INSTALL" "$R"
elif [ -x "$Q/nas/install-nas.sh" ]; then
  sudo "$Q/nas/install-nas.sh" "$R"
fi
if [ -n "${OVERLAY_DIR:-}" ]; then
  sudo cp -a --no-preserve=ownership "$OVERLAY_DIR/." "$R/"
fi
# 5c. Container runtime (TJ, 2026-12-08): Docker CE + containerd + compose, pinned (image/docker/).
sudo "$HERE/docker/install-docker.sh" "$R" | sudo tee -a "$W/debs.txt" >/dev/null

# Every command our scripts call must exist in the image ([image] require_commands).
miss=
for c in $(sys image.require_commands); do
  for d in usr/bin usr/sbin usr/local/sbin; do [ -e "$R/$d/$c" ] || [ -L "$R/$d/$c" ] && continue 2; done
  miss="$miss $c"
done
[ -z "$miss" ] || { echo "commands missing from the image:$miss" >&2; exit 1; }

# Every shared library an ELF in the image needs must be in the image (the sid ZFS debs come
# without their dependencies: zpool once lacked libtirpc).
sudo find "$R/usr" -type f \( -perm -u+x -o -name '*.so*' \) -print0 |
  xargs -0 aarch64-linux-gnu-readelf -d 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | sort -u > "$W/needed.txt" || true   # readelf fails on scripts
[ -s "$W/needed.txt" ] || { echo "no NEEDED entries found (readelf?)" >&2; exit 1; }
# Libraries found by RUNPATH (e.g. kexec-tools' xen plugins under usr/lib/xen-4.20) count too.
sudo find "$R/usr/lib" \( -type f -o -type l \) -name '*.so*' -printf '%f\n' | sort -u > "$W/have.txt"
miss=
while read -r so; do
  grep -qxF "$so" "$W/have.txt" || [ "$so" = ld-linux-aarch64.so.1 ] || miss="$miss $so"
done < "$W/needed.txt"
[ -z "$miss" ] || { echo "shared libraries missing from the image:$miss" >&2; exit 1; }

# 6. Boot files built with this image: initramfs (with the SATA modules), shim + Image, dtb, cmdline.
MODULES_DIR="$W/satamods"; mkdir -p "$MODULES_DIR"
for m in $(sys boot.initramfs_modules); do cp "$K/build/drivers/ata/$m.ko" "$MODULES_DIR/"; done
MODULES_DIR=$MODULES_DIR "$Q/initramfs/build.sh" "$W/initramfs" "$KEYS" > "$W/initramfs.log"
S=$O/stage; rm -rf "$S"; mkdir -p "$S"
"$Q/kexec-mod-qts42/shim/mkshim.sh" "$K/out/Image" "$S/Image" > /dev/null
cp "$K/out/dtbs/qnap-ts932px.dtb" "$S/ts932px.dtb"
cp "$W/initramfs/initramfs.cpio.gz" "$S/"
cp "$Q/$(sys boot.cmdline)" "$S/cmdline"
for id in $("$TI" ids "$(sys boot.kexec)"); do cp "$("$TI" get "$id")" "$S/$("$TI" field "$id" dest)"; done
chmod 0755 "$S/kexec"; chmod 0644 "$S"/kexec_mod*.ko
cp "$Q/$(sys boot.jump)" "$S/jump.sh"
echo "$VERSION" > "$S/VERSION"
sudo cp "$S"/* "$R/boot/"
# The plain Image (no shim) for kdump's capture kernel (kexec -s -p in ts-init); not a jump file.
sudo cp "$K/out/Image" "$R/boot/Image.kdump"
# Full-DWARF vmlinux next to the release (never in the image); ts-push copies it to ts-state.
cp "$K/out/vmlinux-$REL.xz" "$O/vmlinux.xz"; echo "$UTS" > "$O/uts-version"

# 7. The filesystem ([image]): erofs, fixed timestamp and UUID, root-owned.
[ "$(sys image.fs)" = erofs ] || { echo "image.fs: only erofs is supported" >&2; exit 1; }
sudo mkfs.erofs -z"$(sys image.compress)" -T"$SOURCE_DATE_EPOCH" -U "$(sys image.uuid)" --all-root \
  "$O/root.erofs" "$R" > "$W/mkfs.log"
sudo chown "$(id -u):$(id -g)" "$O/root.erofs"
{ echo "version: $VERSION"; echo "kernel: $REL ($UTS)"; echo "zfs: $(sys zfs.version) (sid debs + modules built here)"
  echo "boot files:"; (cd "$S" && sha256sum *)
  echo "packages:"; sort -u "$W/debs.txt"; } > "$O/MANIFEST"
(cd "$O" && sha256sum root.erofs > SHA256SUMS)
# RELEASE: what this build is and what went in, for ts-repro-check and (from R4) the slot record.
{ echo "version=$VERSION"; echo "commit=$(git -C "$HERE" rev-parse HEAD)$DIRTY"
  echo "source_date_epoch=$SOURCE_DATE_EPOCH"
  echo "root_sha256=$(sha256sum < "$O/root.erofs" | cut -d' ' -f1)"; echo "root_size=$(stat -c %s "$O/root.erofs")"
  echo "kernel=$REL"; echo "kernel_uts=$UTS"
  echo "inputs_lock_sha256=$(sha256sum < "$Q/inputs.lock" | cut -d' ' -f1)"
  echo "debian_lock_sha256=$(sha256sum < "$HERE/debian.lock" | cut -d' ' -f1)"
  echo "system_toml_sha256=$(sha256sum < "$HERE/system.toml" | cut -d' ' -f1)"
  echo "authorized_keys_sha256=$(sha256sum < "$KEYS" | cut -d' ' -f1)"
  "$TI" toolchain | sed 's/^/toolchain: /'; } > "$O/RELEASE"
sudo du -sh --apparent-size "$R" | sed 's/^/unpacked root: /'
sudo rm -rf "$W"
ls -l "$O/root.erofs"; cat "$O/SHA256SUMS"
echo "$O"
