# nas-lib.sh: shared by the NAS scripts of the TS-932PX image (busybox sh). Sourced, not run.
# Everything ZFS keeps across boots lives on ts-state (bind-mounted at /var/lib/ts932px by
# ts-init), never in the image: the hostid, the pool cachefile, the "a pool should be here"
# marker, dataset keys. The image's /etc is a volatile overlay.
NAS_STATE=${NAS_STATE:-/var/lib/ts932px/zfs}
NAS_CACHE=$NAS_STATE/zpool.cache
NAS_EXPECTED=$NAS_STATE/pool.expected     # one pool name per line, written by ts-zpool-create
NAS_KEYS=$NAS_STATE/keys
NAS_METRICS=${NAS_METRICS:-/run/ts-metrics}
NAS_RUN=/run/ts-nas

nas_log() { echo "[${TS_WHO:-nas} $(cut -d' ' -f1 /proc/uptime)] $*" | tee -a /var/log/ts-nas.log > /dev/kmsg 2>/dev/null || true; }

# nas_state_ok: the state partition is mounted and its ts932px dir is bind-mounted here.
nas_state_ok() { grep -q ' /var/lib/ts932px ' /proc/mounts && [ -w /var/lib/ts932px ]; }

# nas_hostid: give the kernel a stable hostid (kept on ts-state, the same for slots A and B) so
# a pool is never "last accessed by another system" after an image update. spl reads /etc/hostid
# whenever it needs the hostid (its spl_hostid parameter is 0), so writing it before the first
# import is enough, even with the module loaded.
nas_hostid() {
  nas_state_ok || { nas_log "hostid: ts-state not mounted; not inventing a volatile hostid"; return 1; }
  mkdir -p "$NAS_STATE"
  [ -s "$NAS_STATE/hostid" ] || zgenhostid -o "$NAS_STATE/hostid" || return 1
  cmp -s "$NAS_STATE/hostid" /etc/hostid 2>/dev/null || cp "$NAS_STATE/hostid" /etc/hostid
  hostid
}

# nas_prom <file> : write stdin atomically to the node_exporter textfile directory.
nas_prom() { mkdir -p "$NAS_METRICS"; cat > "$NAS_METRICS/.$1.$$" && mv -f "$NAS_METRICS/.$1.$$" "$NAS_METRICS/$1"; }
