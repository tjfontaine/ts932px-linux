#!/usr/bin/env bash
# install-docker.sh <root> <dl-dir>: add the container runtime to an image root being built by
# image/build-image.sh (as root). Docker CE from Docker's own Debian 13 (trixie) repository, pinned
# by SHA-256 like the ZFS debs: docker-ce (dockerd, docker-proxy), docker-ce-cli,
# containerd.io (containerd, containerd-shim-runc-v2, runc) and docker-compose-plugin.
# Why Docker CE and not Debian's docker.io: trixie ships 26.1.5, a release Docker no longer
# supports; 29.x is current upstream (containerd 2.x, the containerd image store, the nftables
# backend once it leaves "experimental"). Their library dependencies (iptables, nftables,
# libseccomp2, libsystemd0) come from trixie via image/system.toml [packages]; no maintainer scripts run.
# docker-ce 29 no longer ships docker-init (the `--init` process): Debian's tini-static
# (image/system.toml [packages] nas) is used instead, daemon.json "init-path".
# Bump: change the "docker" group in ../../inputs.lock from https://download.docker.com/linux/debian/
# dists/trixie/stable/binary-arm64/Packages (fields Filename and SHA256).
#   install-docker.sh <root>
set -euo pipefail
export PATH=$PATH:/usr/sbin:/sbin
HERE=$(cd "$(dirname "$0")" && pwd)
R=${1:?image root}
TI=$HERE/../../tools/ts-inputs   # pinned inputs (inputs.lock) and the manifest (image/system.toml)
for id in $("$TI" ids "$("$TI" system extract.docker)"); do
  u=$("$TI" field "$id" url); b=${u##*/}
  # containerd.io ships ./lib/systemd: plain `dpkg-deb -x` (tar) would replace the merged-/usr
  # symlink /lib with a directory and break every dynamic binary (no /lib/ld-linux-aarch64.so.1).
  dpkg-deb --fsys-tarfile "$("$TI" get "$id")" | tar -C "$R" --keep-directory-symlink -xf -
  echo "$b (download.docker.com)"
done
# No systemd here: ts-services supervises containerd and dockerd. Drop units and sysvinit bits.
rm -rf "$R"/lib/systemd/system/docker.* "$R"/usr/lib/systemd/system/docker.* "$R"/usr/lib/systemd/system/containerd.service \
       "$R"/lib/systemd/system/containerd.service "$R"/etc/init.d/docker "$R"/etc/default/docker 2>/dev/null || true
install -d "$R/etc/docker" "$R/etc/containerd"
install -m 0644 "$HERE/daemon.json" "$R/etc/docker/daemon.json"
install -m 0644 "$HERE/containerd-config.toml" "$R/etc/containerd/config.toml"
install -m 0755 "$HERE/ts-arm64-check" "$R/usr/local/sbin/ts-arm64-check"
grep -q '^docker:' "$R/etc/group" || echo "docker:x:$("$TI" system accounts.docker_gid):" >> "$R/etc/group"
mkdir -p "$R/var/lib/docker" "$R/var/lib/containerd"
for l in bin sbin lib; do [ -L "$R/$l" ] || { echo "install-docker: /$l is no longer the merged-/usr symlink" >&2; exit 1; }; done
# Debian makes iptables/ip6tables with update-alternatives in a maintainer script, which the extract
# build does not run: point them at the nft variants (the kernel has nf_tables, not legacy iptables).
for t in iptables ip6tables; do for x in "" -save -restore; do
  [ -e "$R/usr/sbin/$t-nft$x" ] || { echo "install-docker: $t-nft$x missing" >&2; exit 1; }
  ln -sfn "$t-nft$x" "$R/usr/sbin/$t$x"
done; done
for c in $("$TI" system image.require_commands_docker); do
  for d in usr/bin usr/sbin; do [ -e "$R/$d/$c" ] || [ -L "$R/$d/$c" ] && continue 2; done
  echo "install-docker: $c missing" >&2; exit 1
done
[ -x "$R/usr/libexec/docker/cli-plugins/docker-compose" ] || { echo "install-docker: compose plugin missing" >&2; exit 1; }
echo "install-docker: Docker CE 29.10.1, containerd 2.4.2, compose 5.8.1"
