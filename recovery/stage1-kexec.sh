#!/bin/sh
# stage1-kexec.sh: start a stage-1 payload (recovery/build-stage1.sh's payload.bin) from a running A/B
# slot (our 7.3, booted natively through the stage-1 in NAND), with kexec_file_load. This is the test
# path for a new stage-1 before it is written to NAND (docs/hosts/qnap-linux-plan.md "Retiring QTS",
# step 1). No flash, SPI or env write. Run ON THE NAS as root, from a slot (normal mode only: the slot
# kernel has STRICT_DEVMEM, so no counter access) or from stage-1 recovery mode (`ts-boot:/nojump`;
# no STRICT_DEVMEM, so `counter` and `rescue` work there):
#
#   sh stage1-kexec.sh counter                 the RAM boot counter (count path starts), the rescue's
#                                              visit count, the shim breadcrumb (read only)
#   sh stage1-kexec.sh go <payload> [rescue]   load the payload and kexec into it. With `rescue`, the
#                                              RAM counter is set to 3 first, so the shim takes its
#                                              rescue path (as after three failed stage-1 starts)
#
# What covers a hang: the SP805 is reloaded to its longest period (17 s to the reset) just before
# `kexec -e` (as stage-1 does); the shim re-arms it as its first instructions; stage-1's sp805 driver
# takes over at ~2.4 s and its PID 1 holds it. A reset lands in U-Boot, which boots NAND slot 1 (the
# stage-1 written there), not this payload. The counter left at 3 by a rescue test is the v1 shim's
# QTS path (QTS 4.2 natively, proven 12-11; the md9 hook jumps back to the slot after ~300 s).
# kexec here is like `reboot -f` (what ts-init does on a reboot): sync, no service shutdown; the pool
# imports from its cachefile as after any restart.
set -u
CNT=0xb1fffc0; WDT=0xfd88c000; MAGIC=0x31535354
die() { echo "ABORT: $*" >&2; exit 1; }
dm() { busybox devmem "$@"; }
hx() { printf '0x%08x' "$1"; }

counter() {
  m=$(dm $CNT 32); c=$(dm $((CNT + 4)) 32); n=$(dm $((CNT + 8)) 32)
  p=$(dm $((CNT + 12)) 32); s=$(dm $((CNT + 16)) 32)
  v=$(dm $((CNT + 20)) 32); vn=$(dm $((CNT + 24)) 32)
  if [ $((m)) = $((MAGIC)) ] && [ $(( (c ^ n) & 0xffffffff )) = $((0xffffffff)) ]; then
    echo "counter: count $((c)) path $((p)) starts $((s))"
  else echo "counter: invalid ($m $c $n)"; fi
  if [ $(( (v ^ vn) & 0xffffffff )) = $((0xffffffff)) ]; then echo "rescue visits: $((v))"; else echo "rescue visits: none"; fi
  echo "breadcrumb: $(dd if=/dev/mem bs=4096 skip=$((0xb1fe000 / 4096)) count=1 2>/dev/null | tr -c '[:print:]\n' '.' | grep -a -o 'stage1-shim[^.]*' | head -1)"
}

go() {
  P=${1:?payload}; mode=${2:-normal}
  [ -s "$P" ] || die "no payload $P"
  [ "$(dd if="$P" bs=1 skip=56 count=4 2>/dev/null)" = "$(printf 'ARM\144')" ] || die "$P has no arm64 Image header"
  [ "$(dd if="$P" bs=1 skip=64 count=4 2>/dev/null)" = TSS1 ] || die "$P is not a stage-1 payload"
  [ "$(od -An -tu4 -j 68 -N 4 "$P" | tr -d ' ')" = 2 ] || die "$P: parameter block is not v2"
  case $mode in normal|rescue) ;; *) die "mode: normal or rescue" ;; esac
  MEM=1; dm $CNT 32 >/dev/null 2>&1 || MEM=
  [ -n "$MEM" ] || [ "$mode" = normal ] || die "no /dev/mem access (STRICT_DEVMEM): rescue mode only from stage-1 recovery mode"
  echo "payload $(sha256sum "$P" | cut -c1-16)..., $(wc -c < "$P") B, mode $mode"
  kexec -s -l "$P" --command-line="ts.kexec-test=1" || die "kexec load failed"
  if [ "$mode" = rescue ]; then
    dm $((CNT + 4)) 32 "$(hx 3)"; dm $((CNT + 8)) 32 "$(hx $(( ~3 & 0xffffffff )))"; dm $CNT 32 $MAGIC
    echo "counter set to 3 (the shim's rescue path)"
  fi
  [ -n "$MEM" ] && counter
  sync; sync
  # the SP805 to its longest period, then straight into the payload (documented registers). Without
  # /dev/mem the SP805 keeps PID 1's last reload (its first expiry is >= 8.6 s away; kexec -e hands
  # over in well under a second and the shim re-arms it first).
  [ -n "$MEM" ] && { dm $((WDT + 0xc00)) 32 0x1acce551; dm $WDT 32 0xffffffff; dm $((WDT + 0xc)) 32 1; dm $((WDT + 0xc00)) 32 0; }
  echo "kexec -e at $(cut -d' ' -f1 /proc/uptime) s"
  kexec -e
  die "kexec -e returned"
}

case "${1:-}" in
  counter) counter ;;
  go) shift; go "$@" ;;
  *) echo "usage: stage1-kexec.sh counter | go <payload> [rescue]" >&2; exit 2 ;;
esac
