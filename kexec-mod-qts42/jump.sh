#!/bin/sh
# Run ON THE NAS (QTS 4.2.8) from a directory holding:
#   kexec_mod_arm64.ko kexec_mod.ko kexec Image ts932px.dtb initramfs.cpio.gz cmdline
#
#   sh jump.sh preflight   checks only, changes nothing
#   sh jump.sh stage       load the modules and the new kernel; no jump (undo: unstage)
#   sh jump.sh unstage     kexec -u, unload the modules
#   sh jump.sh go          JUMP: needs the owner's go for each attempt. Detaches, syncs, kexec -e.
#
# The jump runs QTS's own kernel_restart_prepare() (notifiers, device_shutdown; its 5 s PCIe reset is
# skipped with pcie_keep=1, the default here, PCIE_KEEP=0 to keep it),
# then kexec-mod parks the secondaries with PSCI, releases the PCIe reset (pcie_release=1),
# dumps the kernel log to ramoops (kmsg_dump), re-arms the SP805 (~17 s, wdt_rearm=1) and jumps
# at EL1 (detect_el2=0). If the new kernel hangs before it pets the watchdog, the board warm-resets
# into QTS and ramoops survives; a power cycle (smart plug) always returns to QTS. No flash is written.
set -u
D=$(cd "$(dirname "$0")" && pwd)
K="$D/kexec"
die() { echo "ABORT: $*"; exit 1; }

# logpart: /dev/sdXN whose GPT entry has the log partition's unique GUID (C93D9E8C-4F21-4324-86BB-
# FF1171047550, mixed-endian on disk). QTS 4.2 has dd and hexdump (no od).
logpart() {
  for d in /sys/block/sd*; do
    d=${d##*/}
    l=$(dd if=/dev/$d bs=512 skip=2 count=32 2>/dev/null | hexdump -v -e '16/1 "%02x" "\n"' |
        grep -n '^8c9e3dc9214f244386bbff1171047550$' | head -1 | cut -d: -f1)
    [ -n "$l" ] && { echo /dev/$d$(( (l - 1) / 8 + 1 )); return; }
  done
}

preflight() {
  for f in kexec_mod_arm64.ko kexec_mod.ko kexec Image ts932px.dtb initramfs.cpio.gz cmdline; do
    [ -s "$D/$f" ] || die "missing $f"
  done
  [ "$(uname -r)" = 4.2.8 ] || die "not QTS 4.2.8"
  # Only the QTS system mirrors may exist; any other md array means data could be at risk.
  others=$(grep -E '^md[0-9]+ ' /proc/mdstat | cut -d' ' -f1 | grep -vxE 'md9|md13|md256|md321|md322')
  [ -z "$others" ] || die "non-system md arrays present: $others"
  grep -qE 'resync|recovery|reshape' /proc/mdstat && die "an md array is resyncing"
  grep -q '/share/CACHEDEV' /proc/mounts && die "a data volume is mounted"
  # The log partition must be free (pstore/blk and the initramfs write to it). Found by its GPT
  # unique GUID, not by disk letter (review finding 11); the same lookup as initramfs ts-lib.sh.
  L=$(logpart); [ -n "$L" ] || die "log partition (GUID C93D9E8C-...) not found"
  grep -qw "${L#/dev/}" /proc/mounts /proc/mdstat /proc/swaps && die "$L (log partition) is in use"
  echo "preflight ok: $(wc -c < "$D/Image") byte Image, cmdline: $(cat "$D/cmdline")"
}

stage() {
  preflight
  grep -q '^kexec_mod_arm64 ' /proc/modules || insmod "$D/kexec_mod_arm64.ko" detect_el2=0 wdt_rearm=1 || die "insmod arm64"
  grep -q '^kexec_mod ' /proc/modules || insmod "$D/kexec_mod.ko" pcie_keep=${PCIE_KEEP:-1} || die "insmod kexec_mod"
  [ -c /dev/kexec ] || die "/dev/kexec missing"
  echo 0 > /sys/module/kexec_mod/parameters/on_reboot
  # -i: purgatory would otherwise SHA-256 every segment with the MMU and both caches off
  # (cpu_soft_restart clears SCTLR.I/C), which on real hardware can take minutes and
  # outlast the re-armed ~17 s watchdog.
  "$K" -c -i -l "$D/Image" --dtb="$D/ts932px.dtb" --initrd="$D/initramfs.cpio.gz" \
       --command-line="$(cat "$D/cmdline")" || die "kexec -l failed"
  echo "staged: kexec_loaded=$(cat /sys/kernel/kexec_loaded 2>/dev/null || cat /sys/module/kexec_mod/kexec_loaded 2>/dev/null)"
  echo "params: $(for p in /sys/module/kexec_mod*/parameters/*; do printf '%s=%s ' "${p##*/}" "$(cat "$p")"; done)"
}

unstage() {
  [ -c /dev/kexec ] && "$K" -c -u
  rmmod kexec_mod 2>/dev/null; rmmod kexec_mod_arm64 2>/dev/null
  echo "unstaged: $(grep -c '^kexec_mod' /proc/modules) kexec modules loaded"
}

go() {
  preflight
  grep -q '^kexec_mod ' /proc/modules || die "not staged"
  echo "jumping in 3 s (detached); $(date)"
  setsid sh -c "sleep 3; sync; sync; echo 'house-agent: kexec -e now' > /dev/kmsg; \"$K\" -c -e" \
    > /dev/null 2>&1 < /dev/null &
}

case "${1:-}" in
  preflight) preflight ;; stage) stage ;; unstage) unstage ;; go) go ;;
  *) echo "usage: $0 preflight|stage|unstage|go"; exit 2 ;;
esac
