# ts-stage1.sh: stage-1 mode of the initramfs init (`ts.stage1=1` on the command line; sourced by
# init). Stage-1 is the small system in NAND slot 1 (recovery/build-stage1.sh, design in
# docs/hosts/qnap-linux-plan.md "M3"). It does what the QTS hook does today, without QTS:
#
#   1. note the shim's breadcrumb and the RAM boot counter (recovery/stage1-shim.S);
#   2. test hook: ts-boot:/stage1-test-hang holding N, and the counter <= N: stop petting the
#      watchdog here (the SP805 resets the box; the counter must survive that);
#   3. the RAM counter is cleared only when stage-1 has done its job: just before kexec -e, or when
#      it settles in recovery mode (every `return 1` below). A hang anywhere before that (a stuck
#      disk read, ts-slot, kexec -l) starves the watchdog with the count still up, so three of them
#      end in the shim's rescue path (v1: QTS); hangs after the jump are counted on disk (5);
#   4. ts-boot:/qts-once (v2 only: the DT's /chosen/ts932px,qts says a QTS Image is bundled):
#      removed, then the counter is set to QTS_REQ and the box restarts; the shim then boots the QTS
#      kernel it carries (QTS once). v3 has no QTS: the file is removed and ignored.
#      ts-boot:/rescue-once: removed, counter set to MAX, restart: the shim's rescue path (a test,
#      or a way into the disk-free rescue from a working system);
#      ts-boot:/macs ("<pci-address> <mac>" lines): overrides the MACs built into the initramfs;
#   5. ts-boot:/nojump: stay here (recovery mode: SSH, link-local fallback, watchdog held).
#      ts-boot:/stage1-jumps "<count> <nonce> <slot>": a jump whose nonce never came back in
#      ts-boot:/boot-ok (ts-health, after 600 s healthy) still counts; after MAX_JUMPS such jumps
#      in a row, stay in recovery mode (v1 booted QTS) until stage1-jumps is removed;
#   6. the slot `ts-slot choose` picks (the slot's own initramfs then counts trial tries), its boot
#      files from ts-boot:/<slot>/ (Image, ts932px.dtb, initramfs.cpio.gz, cmdline), plus
#      ts.jump=<nonce> (so the slot settles and reports health as after a hook jump) and
#      ts.via=stage1; jump counted before it happens; SP805 reloaded to its longest period (17 s to the
#      reset: 2 x 8.6 s at 500 MHz, as kexec-mod does), then kexec -e. Anything missing or failing: recovery mode.
# Never writes NAND, SPI or the U-Boot env. Writes: ts-boot (the files above) and the counter.

S1_CNT=${S1_CNT:-0xb1fffc0}       # must match the shim's CNT_ADDR
S1_MAX=${S1_MAX:-3}               # the shim's MAX_STARTS
S1_MAX_JUMPS=${S1_MAX_JUMPS:-3}
S1_WDT=${S1_WDT:-0xfd88c000}
S1_MAGIC=0x31535354
S1_QTS_REQ=${S1_QTS_REQ:-0x5154}  # the shim's QTS_REQ
S1_MAX_VISITS=${S1_MAX_VISITS:-3} # rescue visits in a row before the rescue stays
# qemu test overrides (recovery/test-stage1-qemu.sh): ts.s1cnt=<addr> ts.s1wdt=<addr>
for a in $(cat /proc/cmdline); do
  case $a in ts.s1cnt=*) S1_CNT=${a#*=} ;; ts.s1wdt=*) S1_WDT=${a#*=} ;; esac
done

s1_hex() { printf '0x%08x' "$1"; }
s1_cnt_read() {   # prints "count path starts" or "invalid"
  m=$(devmem $S1_CNT 32 2>/dev/null) || { echo invalid; return; }
  c=$(devmem $((S1_CNT + 4)) 32); n=$(devmem $((S1_CNT + 8)) 32)
  p=$(devmem $((S1_CNT + 12)) 32); s=$(devmem $((S1_CNT + 16)) 32)
  if [ $((m)) = $((S1_MAGIC)) ] && [ $(( (c ^ n) & 0xffffffff )) = $((0xffffffff)) ]; then
    echo "$((c)) $((p)) $((s))"
  else
    echo invalid
  fi
}
s1_cnt_set() {    # s1_cnt_set <count>: keeps the starts field
  devmem $((S1_CNT + 4)) 32 "$(s1_hex "$1")"
  devmem $((S1_CNT + 8)) 32 "$(s1_hex $(( ~$1 & 0xffffffff )))"
  devmem $S1_CNT 32 $S1_MAGIC
}
# The rescue's visit count: CNT_ADDR + 20 (value) and + 24 (~value); the shim never writes them.
s1_visits_read() {
  v=$(devmem $((S1_CNT + 20)) 32 2>/dev/null) || { echo 0; return; }
  n=$(devmem $((S1_CNT + 24)) 32)
  if [ $(( (v ^ n) & 0xffffffff )) = $((0xffffffff)) ] && [ $((v)) -lt 1000 ]; then echo $((v)); else echo 0; fi
}
s1_visits_set() {
  devmem $((S1_CNT + 20)) 32 "$(s1_hex "$1")"
  devmem $((S1_CNT + 24)) 32 "$(s1_hex $(( ~$1 & 0xffffffff )))"
}
s1_has_qts() { [ -e /proc/device-tree/chosen/ts932px,qts ]; }
s1_qts() {        # boot QTS through the shim (v2 only): counter to QTS_REQ, restart
  say "stage1: $*: booting QTS through the shim (counter set to QTS_REQ, restarting)"
  sync; umount /run/ts/boot 2>/dev/null
  s1_cnt_set "$((S1_QTS_REQ))"; sync; reboot -f
}
s1_rescue() {     # the shim's rescue path: counter to MAX, restart
  say "stage1: $*: restarting into the rescue (counter set to $S1_MAX)"
  sync; umount /run/ts/boot 2>/dev/null
  s1_cnt_set "$S1_MAX"; sync; reboot -f
}
s1_wdt_long() {   # reload the SP805 with its longest period (documented registers; as kexec-mod)
  devmem $((S1_WDT + 0xc00)) 32 0x1acce551
  devmem $((S1_WDT + 0x0)) 32 0xffffffff
  devmem $((S1_WDT + 0xc)) 32 1
  devmem $((S1_WDT + 0xc00)) 32 0
}

s1_settle() {     # stage-1 got somewhere: the shim's QTS fallback isn't needed
  s1_cnt_set 0; say "stage1: counter cleared ($(s1_cnt_read))"
}
stage1_boot() {   # 1 = recovery mode (counter cleared), 0 = test hang or kexec'd
  stage1_run; s1_r=$?
  [ $s1_r = 1 ] && s1_settle
  return $s1_r
}
stage1_run() {
  crumb=$(head -c 400 /sys/fs/pstore/pmsg-ramoops-0 2>/dev/null | grep -a 'stage1-shim' | head -1)
  say "stage1: shim breadcrumb: ${crumb:-none}"
  cnt=$(s1_cnt_read); say "stage1: boot counter (count path starts): $cnt"
  set -- $cnt; S1_COUNT=${1:-0}; [ "$S1_COUNT" = invalid ] && S1_COUNT=0
  echo "$cnt" > /run/stage1-counter
  BOOTDEV=$(partbyname ts-boot)
  mkdir -p /run/ts/boot
  if [ -z "$BOOTDEV" ] || ! mount -t ext4 -o rw "$BOOTDEV" /run/ts/boot; then
    say "stage1: no ts-boot partition ($BOOTDEV): recovery mode"; return 1
  fi
  B=/run/ts/boot
  if [ -s $B/stage1-test-hang ]; then
    read -r N < $B/stage1-test-hang; case $N in ''|*[!0-9]*) N=0 ;; esac
    if [ "$S1_COUNT" -le "$N" ]; then
      say "stage1: TEST: stage1-test-hang=$N, count $S1_COUNT: not petting the watchdog (expect an SP805 reset)"
      sync; umount $B; touch /run/wd-starve; return 0
    fi
    say "stage1: stage1-test-hang=$N but count $S1_COUNT: carrying on"
  fi
  [ -s $B/macs ] && { say "stage1: ts-boot:/macs overrides the built-in MACs"; net_macs $B/macs; }
  if [ -e $B/rescue-once ]; then rm -f $B/rescue-once; s1_rescue "ts-boot:/rescue-once"; fi
  if [ -e $B/qts-once ]; then
    rm -f $B/qts-once; sync
    if s1_has_qts; then s1_qts "ts-boot:/qts-once"; else say "stage1: ts-boot:/qts-once: no QTS in this stage-1 (v3): ignored"; fi
  fi
  if [ -e $B/nojump ]; then say "stage1: ts-boot:/nojump: staying in stage-1 (recovery mode)"; umount $B; return 1; fi
  count=0; last=; lslot=
  [ -s $B/stage1-jumps ] && read -r count last lslot < $B/stage1-jumps
  case $count in ''|*[!0-9]*) count=0 ;; esac
  okj=$(sed -n 's/^jump=//p' $B/boot-ok 2>/dev/null)
  if [ -n "$last" ] && [ "$okj" = "$last" ]; then
    [ "$count" -gt 0 ] && say "stage1: last jump ($last, slot $lslot) reached a healthy system: jump counter reset"
    count=0
  fi
  if [ "$count" -ge "$S1_MAX_JUMPS" ]; then
    say "stage1: $count jumps in a row without a healthy system: recovery mode (remove ts-boot:/stage1-jumps to retry)"
    umount $B; return 1
  fi
  PICK=$(sh /sbin/ts-slot choose $B/slot.env 2>/run/ts-why); WHY=$(cat /run/ts-why)
  case "$PICK" in a|b) ;; *) say "stage1: no bootable slot ($WHY): recovery mode"; umount $B; return 1 ;; esac
  K=/run/ts/kx; rm -rf $K; mkdir -p $K
  for f in Image ts932px.dtb initramfs.cpio.gz cmdline; do
    cp $B/$PICK/$f $K/ 2>/dev/null || { say "stage1: slot $PICK: $f missing: recovery mode"; umount $B; return 1; }
  done
  nonce=$(hexdump -v -n 8 -e '8/1 "%02x"' /dev/urandom)
  CL="$(tr -s ' \n' ' ' < $K/cmdline | sed 's/ *$//') ts.jump=$nonce ts.via=stage1"
  ver=$(sed -n "s/^$(echo $PICK | tr ab AB)_VERSION=//p" $B/slot.env)
  echo "$((count + 1)) $nonce $PICK" > $B/stage1-jumps.tmp && mv $B/stage1-jumps.tmp $B/stage1-jumps; sync
  say "stage1: slot $PICK ($ver; $WHY): jump $((count + 1)) of $S1_MAX_JUMPS, nonce $nonce"
  umount $B
  pet
  # kexec_load with the slot's own DT; kexec_file_load (running DT) if the kernel lacks kexec_load.
  if kexec -c -i -l $K/Image --dtb=$K/ts932px.dtb --initrd=$K/initramfs.cpio.gz --command-line="$CL" 2>>$LOG; then
    say "stage1: loaded with kexec_load (slot DT)"
  elif kexec -s -l $K/Image --initrd=$K/initramfs.cpio.gz --command-line="$CL" 2>>$LOG; then
    say "stage1: loaded with kexec_file_load (stage-1 DT)"
  else
    say "stage1: kexec load failed: recovery mode"; return 1
  fi
  say "stage1: kexec -e into slot $PICK"
  [ -s /run/disklog.pid ] && kill "$(cat /run/disklog.pid)" 2>/dev/null
  pet; s1_settle; s1_visits_set 0; sync
  [ "${S1_NO_WDT:-}" = 1 ] || s1_wdt_long
  kexec -e
  say "stage1: kexec -e returned: recovery mode"; disklog & echo $! > /run/disklog.pid; return 1
}
