#!/bin/sh
# qts-hook.sh: the QTS auto-jump hook (design: docs/hosts/qnap-linux-plan.md, "QTS auto-jump hook:
# design for TJ"; approved by TJ 2026-12-09, queue item 05a50c6f). Runs on QTS 5.2 (kernel 4.2.8,
# busybox 1.24 sh) from one crontab line on md9, every minute:
#   * * * * * /bin/sh /mnt/HDA_ROOT/ts932px/qts-hook.sh >/dev/null 2>&1 # ts932px-autojump
# Once per QTS boot, after QTS has settled, it jumps into the A/B system on the SSD unless a skip
# flag is set or the last 3 jumps never reached a healthy system. Any failure before the jump
# leaves QTS up. Writes only under /mnt/HDA_ROOT/ts932px/ (md9) and /tmp; ts-boot is mounted
# read-only (noload: no journal replay). Never writes NAND, flash, the U-Boot env or an HDD.
#
#   sh qts-hook.sh            what cron runs
#   DRY_RUN=1 sh qts-hook.sh  print the decision: no done flag, no counter write, no jump
#   FORCE=1 sh qts-hook.sh    ignore the once-per-boot flag and the settle wait (by hand)
#
# Files in $H (/mnt/HDA_ROOT/ts932px): qts-hook.sh, ts-slot, kx/{kexec,kexec_mod.ko,
# kexec_mod_arm64.ko,jump.sh}, nojump (skip flag), jumps ("<count> <nonce>"), hook.log.
# Skip flags: $H/nojump; nojump at the root of ts-boot; a file named nojump at the root of a
# USB stick. Loop protection: after 3 jumps whose nonce never came back in ts-boot:/boot-ok
# (written by ts-health after 600 s of continuous health), stay in QTS until $H/jumps is removed.
set -u
H=${H:-/mnt/HDA_ROOT/ts932px}
DONE=/tmp/ts932px-hook.done
LOCK=/tmp/ts932px-hook.lock
MNT=/tmp/ts932px-boot
KX=/tmp/kx7
SETTLE_S=${SETTLE_S:-180}
MAX_JUMPS=${MAX_JUMPS:-3}
DRY=${DRY_RUN:-0}
FORCE=${FORCE:-0}

log() {
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) up=$(cut -d. -f1 /proc/uptime) $*" >> "$H/hook.log"
  [ "$DRY" = 1 ] || [ "$FORCE" = 1 ] && echo "$*"
  # keep the log under 64 KB
  [ "$(wc -c < "$H/hook.log")" -gt 65536 ] && { tail -c 32768 "$H/hook.log" > "$H/hook.log.tmp" && mv "$H/hook.log.tmp" "$H/hook.log"; }
  return 0
}
cleanup() { grep -q " $MNT " /proc/mounts && umount "$MNT"; rmdir "$LOCK" 2>/dev/null; }

# 1. Once per boot, one at a time (no flock on QTS: mkdir is atomic; a lock older than 10 min is stale).
[ "$FORCE" = 1 ] || [ ! -e $DONE ] || exit 0
if ! mkdir $LOCK 2>/dev/null; then
  [ -n "$(find $LOCK -maxdepth 0 -mmin +10 2>/dev/null)" ] && rmdir $LOCK 2>/dev/null
  exit 0
fi
trap cleanup EXIT

# 2. Let QTS settle: its init done, uptime >= 180 s, no md resync (jump.sh would refuse; retry later).
if [ "$FORCE" != 1 ]; then
  [ -e /tmp/.boot_done ] || exit 0
  [ "$(cut -d. -f1 /proc/uptime)" -ge "$SETTLE_S" ] || exit 0
  grep -qE 'resync|recovery|reshape' /proc/mdstat && exit 0
fi

# 3. The decision is taken now, once for this boot.
[ "$DRY" = 1 ] || touch $DONE

# 4. Skip flags.
[ -e "$H/nojump" ] && { log "skip: $H/nojump present: staying in QTS"; exit 0; }
for m in $(awk '$1 ~ /^\/dev\/sd/ {print $2}' /proc/mounts); do
  d=$(awk -v m="$m" '$2 == m {print $1; exit}' /proc/mounts); d=${d#/dev/}; d=$(echo "$d" | sed 's/[0-9]*$//')
  readlink -f /sys/block/$d 2>/dev/null | grep -q /usb || continue
  [ -e "$m/nojump" ] && { log "skip: nojump on USB stick ($m): staying in QTS"; exit 0; }
done
# USB partitions QTS has not mounted (yet): look read-only.
for p in /sys/block/sd*/sd*[0-9]; do
  [ -e "$p" ] || continue
  d=${p%/*}; d=${d##*/}; n=${p##*/}
  readlink -f /sys/block/$d | grep -q /usb || continue
  grep -q "^/dev/$n " /proc/mounts && continue
  mkdir -p /tmp/ts932px-usb
  if mount -r /dev/$n /tmp/ts932px-usb 2>/dev/null; then
    f=0; [ -e /tmp/ts932px-usb/nojump ] && f=1
    umount /tmp/ts932px-usb
    [ $f = 1 ] && { log "skip: nojump on USB stick (/dev/$n): staying in QTS"; exit 0; }
  fi
done

# 5. ts-boot: the GPT partition named "ts-boot" on the disk that also holds the log partition
# (unique GUID C93D9E8C-4F21-4324-86BB-FF1171047550), as jump.sh finds the log partition.
TSB_NAME=740073002d0062006f006f0074000000   # "ts-boot" in UTF-16LE plus the terminator
LOG_GUID=8c9e3dc9214f244386bbff1171047550
TSB=
for b in /sys/block/sd*; do
  d=${b##*/}
  t=$(dd if=/dev/$d bs=512 skip=2 count=32 2>/dev/null | hexdump -v -e '128/1 "%02x" "\n"')
  echo "$t" | cut -c33-64 | grep -qx $LOG_GUID || continue
  i=$(echo "$t" | cut -c113-144 | grep -nx $TSB_NAME | head -1 | cut -d: -f1)
  [ -n "$i" ] && [ -b /dev/$d$i ] && { TSB=/dev/$d$i; break; }
done
[ -n "$TSB" ] || { log "no ts-boot partition found: staying in QTS"; exit 0; }
mkdir -p $MNT
mount -t ext4 -o ro,noload "$TSB" $MNT 2>/dev/null || { log "cannot mount $TSB read-only: staying in QTS"; exit 0; }
[ -e $MNT/nojump ] && { log "skip: nojump on ts-boot: staying in QTS"; exit 0; }

# 6. Loop protection.
count=0; last=
[ -s "$H/jumps" ] && read -r count last < "$H/jumps"
case $count in ''|*[!0-9]*) count=0 ;; esac
okj=$(sed -n 's/^jump=//p' $MNT/boot-ok 2>/dev/null)
if [ -n "$last" ] && [ "$okj" = "$last" ]; then
  [ "$count" -gt 0 ] && log "last jump ($last) reached a healthy system: counter reset"
  count=0
fi
if [ "$count" -ge "$MAX_JUMPS" ]; then
  log "$count jumps in a row without a healthy system: staying in QTS (remove ts932px/jumps to retry)"
  exit 0
fi

# 7. The slot the initramfs will pick (read-only here; the initramfs does the counting).
slot=$(sh "$H/ts-slot" choose $MNT/slot.env 2>/tmp/ts932px-why) || slot=none
why=$(cat /tmp/ts932px-why 2>/dev/null)
case $slot in a|b) ;; *) log "no bootable slot ($why): staying in QTS"; exit 0 ;; esac
rm -rf $KX; mkdir -p $KX
for f in Image ts932px.dtb initramfs.cpio.gz cmdline; do
  cp $MNT/$slot/$f $KX/ 2>/dev/null || { log "slot $slot: $f missing on ts-boot: staying in QTS"; exit 0; }
done
for f in kexec kexec_mod.ko kexec_mod_arm64.ko jump.sh; do
  cp "$H/kx/$f" $KX/ || { log "kx/$f missing on md9: staying in QTS"; exit 0; }
done
chmod +x $KX/kexec
ver=$(sed -n "s/^$(echo $slot | tr ab AB)_VERSION=//p" $MNT/slot.env)
umount $MNT
nonce=$(dd if=/dev/urandom bs=8 count=1 2>/dev/null | hexdump -v -e '8/1 "%02x"')
echo "$(cat $KX/cmdline) ts.jump=$nonce" > $KX/cmdline.new && mv $KX/cmdline.new $KX/cmdline

if [ "$DRY" = 1 ]; then
  log "dry run: would jump to slot $slot ($ver; $why), jump $((count + 1)) of $MAX_JUMPS, nonce $nonce"
  sh $KX/jump.sh preflight
  exit 0
fi

# 8. Count the jump before it happens (a hang still counts).
echo "$((count + 1)) $nonce" > "$H/jumps.tmp" && mv "$H/jumps.tmp" "$H/jumps"; sync

# 9. Stage and go (jump.sh preflight refuses data md arrays, a resync, a mounted volume, a busy log partition).
out=$(sh $KX/jump.sh stage 2>&1) || { log "jump.sh stage refused: $(echo "$out" | tail -1): staying in QTS"; sh $KX/jump.sh unstage >/dev/null 2>&1; exit 0; }
log "jumping to slot $slot ($ver; $why), jump $((count + 1)) of $MAX_JUMPS, nonce $nonce"
sync
sh $KX/jump.sh go >/dev/null 2>&1
