#!/bin/sh
# stage1-jump.sh: start the stage-1 payload on the NAS from QTS 4.2.8 through kexec-mod, the same
# way U-Boot will start it from NAND slot 1 (test path; no flash, SPI or env write). Run ON THE NAS
# from a directory holding: payload.bin (build-stage1.sh), and kx/ from the A/B hook
# (kexec, kexec_mod.ko, kexec_mod_arm64.ko).
#
#   sh stage1-jump.sh preflight | stage | unstage | go | counter
#
# Differences from jump.sh (the slot path): the kernel is the stage-1 payload; the DT is QTS's own
# live DT (/sys/firmware/fdt) with QTS's own command line, as U-Boot passes it in x0; no initrd
# (the payload carries its own; an initrd here would land in QNAP's DT, which the shim hands to QTS
# on the fallback path); --mem-min keeps every kexec segment above 512 MB, clear of the QTS image's
# destination (0x4080000) and the ramoops region. kexec-mod re-arms the SP805 and enters at EL1
# (U-Boot enters at EL2: that difference is only testable natively).
# `counter` prints the stage-1 boot counter, the shim breadcrumb and the keeper's record from the
# ramoops region (/dev/mem, read only).
# PCIE_KEEP=0 runs QTS's own PCIe reset before the jump (as a QTS reboot does).
set -u
D=$(cd "$(dirname "$0")" && pwd)
KX=${KX:-/mnt/HDA_ROOT/ts932px/kx}
K="$KX/kexec"
die() { echo "ABORT: $*"; exit 1; }

preflight() {
  [ -s "$D/payload.bin" ] || die "missing payload.bin"
  for f in kexec kexec_mod.ko kexec_mod_arm64.ko; do [ -s "$KX/$f" ] || die "missing $KX/$f"; done
  [ "$(uname -r)" = 4.2.8 ] || die "not QTS 4.2.8"
  others=$(grep -E '^md[0-9]+ ' /proc/mdstat | cut -d' ' -f1 | grep -vxE 'md9|md13|md256|md321|md322')
  [ -z "$others" ] || die "non-system md arrays present: $others"
  grep -qE 'resync|recovery|reshape' /proc/mdstat && die "an md array is resyncing"
  grep -q '/share/CACHEDEV' /proc/mounts && die "a data volume is mounted"
  echo "preflight ok: payload $(wc -c < "$D/payload.bin") B, sha256 $(sha256sum "$D/payload.bin" | cut -c1-16)"
}

stage() {
  preflight
  cat /sys/firmware/fdt > /tmp/qts-live.dtb || die "cannot read /sys/firmware/fdt"
  grep -q '^kexec_mod_arm64 ' /proc/modules || insmod "$KX/kexec_mod_arm64.ko" detect_el2=0 wdt_rearm=1 || die "insmod arm64"
  grep -q '^kexec_mod ' /proc/modules || insmod "$KX/kexec_mod.ko" pcie_keep=${PCIE_KEEP:-1} || die "insmod kexec_mod"
  [ -c /dev/kexec ] || die "/dev/kexec missing"
  echo 0 > /sys/module/kexec_mod/parameters/on_reboot
  "$K" -c -i --mem-min=0x20000000 -l "$D/payload.bin" --dtb=/tmp/qts-live.dtb \
       --command-line="$(cat /proc/cmdline)" || die "kexec -l failed"
  echo "staged; params: $(for p in /sys/module/kexec_mod*/parameters/*; do printf '%s=%s ' "${p##*/}" "$(cat "$p")"; done)"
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
  setsid sh -c "sleep 3; sync; sync; echo 'house-agent: stage-1 kexec -e now' > /dev/kmsg; \"$K\" -c -e" \
    > /dev/null 2>&1 < /dev/null &
}

counter() {
  echo "counter (magic count ~count path starts):"
  dd if=/dev/mem bs=32 skip=$((0xb1fffc0 / 32)) count=1 2>/dev/null | hexdump -v -n 20 -e '5/4 "0x%08x " "\n"'
  # On the QTS path, 4.2's ramoops writes its 12-byte zone header (DBGC, start, size) over the
  # breadcrumb's first 12 bytes ("stage1-shim "), so match on the rest.
  echo "breadcrumb (0xb1ff000):"
  dd if=/dev/mem bs=4096 skip=$((0xb1ff000 / 4096)) count=1 2>/dev/null | head -c 400 | strings | grep 'path=' | head -1
  echo "keeper (magic state mpidr reloads streak seen secs; state 1 running, 2 handed over, 3 limit):"
  dd if=/dev/mem bs=32 skip=$((0xb1ffc00 / 32)) count=1 2>/dev/null | hexdump -v -n 28 -e '7/4 "0x%08x " "\n"'
}

case "${1:-}" in
  preflight) preflight ;; stage) stage ;; unstage) unstage ;; go) go ;; counter) counter ;;
  *) echo "usage: $0 preflight|stage|unstage|go|counter"; exit 2 ;;
esac
