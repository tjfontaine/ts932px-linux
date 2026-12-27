#!/bin/sh
# D7: cost of ZFS native encryption (aes-256-gcm) on the TS-932PX, one command, run as root on the
# box. Compares an unencrypted and an aes-256-gcm dataset side by side, first on a RAM-backed pool
# (crypto and ZFS CPU path only, no disks) and then on the real pool (sequential 1M write with
# end_fsync, and a cold read after export/import, as D5 does). Prints which encryption backend the
# loaded zfs module uses (kernel crypto API = the zfs-accel patch, or the ICP = stock), so running
# it once on each image gives the before/after numbers.
#
#   d7-crypto-bench.sh [--pool tank] [--size-gb 16] [--ram-mb 2048] [--no-export] [--no-disk]
#
# It creates and destroys only its own datasets <pool>/d7-plain and <pool>/d7-enc (own encryption
# root, throwaway 32-byte key in /run), and a file-backed pool d7ram in /dev/shm. Needs fio and
# python3 (both in the NAS image). --no-export skips the pool export/import, so the read figures are
# then warm (ARC) and labelled so. Milestone 2 only: the export briefly takes the pool away from
# everything else that uses it.
set -eu
POOL=tank; GB=16; RAMMB=2048; EXPORT=1; DISK=1
while [ $# -gt 0 ]; do
  case $1 in
    --pool) POOL=$2; shift ;; --size-gb) GB=$2; shift ;; --ram-mb) RAMMB=$2; shift ;;
    --no-export) EXPORT=0 ;; --no-disk) DISK=0 ;;
    *) sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2 ;;
  esac; shift
done
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
for t in zpool zfs fio python3; do command -v $t >/dev/null || { echo "missing $t" >&2; exit 1; }; done
TS=$(date -u +%Y%m%dT%H%M%SZ)
OUTD=/var/lib/ts932px; [ -d $OUTD ] && [ -w $OUTD ] || OUTD=/tmp
REPORT=$OUTD/d7-crypto-bench-$TS.txt
KEY=/run/d7-bench.key; RAMIMG=/dev/shm/d7ram.img
log() { echo "$*" | tee -a "$REPORT"; }

cleanup() {
  set +e
  zfs destroy -r "$POOL/d7-plain" 2>/dev/null; zfs destroy -r "$POOL/d7-enc" 2>/dev/null
  zpool destroy d7ram 2>/dev/null; rm -f "$RAMIMG" "$KEY"
}
trap cleanup EXIT INT TERM

cpu_ticks() { awk '/^cpu /{b=$2+$3+$4+$7+$8; print b, b+$5+$6}' /proc/stat; }
# run_fio <label> <dir> <rw> <size>: one sequential 1M job; prints MB/s and CPU busy %.
run_fio() {
  set -- "$1" "$2" "$3" "$4" "$(cpu_ticks)"
  j=$(fio --name=d7 --directory="$2" --filename=d7.dat --rw="$3" --bs=1M --size="$4" --numjobs=1 \
        --ioengine=psync --end_fsync=1 --output-format=json 2>/dev/null)
  set -- "$1" "$2" "$3" "$4" "$5" "$(cpu_ticks)"
  echo "$j" | python3 -c '
import json, sys
label, rw, before, after = sys.argv[1], sys.argv[2], sys.argv[3].split(), sys.argv[4].split()
j = json.load(sys.stdin)["jobs"][0]
d = j["write" if rw == "write" else "read"]
busy = (int(after[0]) - int(before[0])) / max(1, int(after[1]) - int(before[1])) * 100
print("%-34s %-5s %8.1f MB/s   cpu busy %5.1f %% (4 cores)" % (label, rw, d["bw_bytes"] / 1e6, busy))
' "$1" "$3" "$5" "$6" | tee -a "$REPORT"
}

log "D7 encryption benchmark $TS on $(hostname) kernel $(uname -r)"
log "zfs $(cat /sys/module/zfs/version 2>/dev/null)"
if grep -q ' zio_crypt_aead_create' /proc/kallsyms; then
  log "backend: kernel crypto API (zfs-accel patch)"
else
  log "backend: ICP (stock); icp_gcm_impl: $(cat /sys/module/zfs/parameters/icp_gcm_impl 2>/dev/null)"
fi
log "kernel gcm(aes): $(awk '/^name/{n=$3} /^driver/{if (n=="gcm(aes)") print $3}' /proc/crypto | tr '\n' ' ')"
log "cpu features: $(grep -m1 '^Features' /proc/cpuinfo | grep -oE '\b(aes|pmull|sha1|sha2)\b' | tr '\n' ' ')"
head -c 32 /dev/urandom > "$KEY"; chmod 0400 "$KEY"
ENC="-o encryption=aes-256-gcm -o keyformat=raw -o keylocation=file://$KEY"
COMMON="-o recordsize=1M -o compression=off -o atime=off"

# 1. RAM-backed pool: the encryption cost without disks in the way.
if [ "$RAMMB" -gt 0 ]; then
  log ""; log "-- RAM-backed pool (/dev/shm, $RAMMB MiB per test; cold read after export/import)"
  truncate -s $((RAMMB * 3))M "$RAMIMG"
  zpool create -f -o ashift=12 -m none d7ram "$RAMIMG"
  zfs create $COMMON -o mountpoint=/run/d7ram/plain d7ram/plain
  # shellcheck disable=SC2086
  zfs create $COMMON $ENC -o mountpoint=/run/d7ram/enc d7ram/enc
  for ds in plain enc; do run_fio "ram $ds" /run/d7ram/$ds write ${RAMMB}M; done
  zpool export d7ram; zpool import -d /dev/shm d7ram; zfs load-key d7ram/enc; zfs mount d7ram/enc
  for ds in plain enc; do run_fio "ram $ds" /run/d7ram/$ds read ${RAMMB}M; done
  zpool destroy d7ram; rm -f "$RAMIMG"
fi

# 2. The real pool.
if [ "$DISK" = 1 ]; then
  zpool list -H -o health "$POOL" | grep -qx ONLINE || { log "pool $POOL not ONLINE; skipping disk tests"; exit 1; }
  log ""; log "-- pool $POOL ($(zpool list -H -o size,alloc,free "$POOL" | tr '\t' ' ')), ${GB} GiB per test"
  zfs create $COMMON -o mountpoint=/run/d7/plain "$POOL/d7-plain"
  # shellcheck disable=SC2086
  zfs create $COMMON $ENC -o mountpoint=/run/d7/enc "$POOL/d7-enc"
  for ds in plain enc; do run_fio "$POOL $ds" /run/d7/$ds write ${GB}G; done
  how=warm
  if [ "$EXPORT" = 1 ]; then
    cf=$(zpool get -H -o value cachefile "$POOL")
    zpool export "$POOL"
    if [ "$cf" = - ] || [ -z "$cf" ]; then zpool import -d /dev/disk/by-id "$POOL"
    else zpool import -d /dev/disk/by-id -o cachefile="$cf" "$POOL"; fi
    # Mount the pool's datasets as boot does, but never over a running daemon's directory (e.g.
    # tank/docker over the ts-state bind Docker runs on before its first boot on the pool).
    zfs load-key -a >/dev/null
    zfs list -H -o name,canmount,mountpoint -r "$POOL" | while read -r n c m; do
      [ "$c" = on ] && case $m in /*) mountpoint -q "$m" || zfs mount "$n" ;; esac
    done
    how=cold
  fi
  for ds in plain enc; do run_fio "$POOL $ds ($how)" /run/d7/$ds read ${GB}G; done
fi
log ""; log "report: $REPORT"
