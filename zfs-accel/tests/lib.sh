# zfs-accel test phases (sourced by run.sh inside the VM). Every check prints PASS/FAIL lines.
K1=file:///payload/keys/enc.key
K2=file:///payload/keys/enc2.key
M=/payload/manifests
mkdir -p $M

ok()   { echo "PASS: $*"; }
bad()  { echo "FAIL: $*"; }
check() { d=$1; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

# mkdata <dir> <seed-tag>: random files of awkward sizes, compressible files, many small files.
mkdata() {
  mkdir -p "$1"
  for s in 1 512 4095 4096 32767 32768 131071 131072 131073 1048575 1048577 3000000; do
    dd if=/dev/urandom of="$1/r$s" bs=$s count=1 2>/dev/null
  done
  dd if=/dev/urandom of="$1/r8m" bs=1M count=8 2>/dev/null
  i=0; while [ $i -lt 2000 ]; do echo "line $i of a compressible file $2"; i=$((i+1)); done > "$1/text"
  for n in 1 2 3; do cat "$1/text" "$1/text" "$1/text" > "$1/text$n"; done
  mkdir -p "$1/small"; i=0; while [ $i -lt 200 ]; do head -c $((i * 37 + 1)) /dev/urandom > "$1/small/f$i"; i=$((i+1)); done
}
manifest() { (cd "$1" && find . -type f | sort | xargs sha256sum) > "$2"; echo "manifest $2: $(wc -l < "$2") files"; }
verify() { (cd "$1" && sha256sum -c "$2" > /tmp/v.out 2>&1) && ok "sha256 of $1 matches $(basename $2) ($(wc -l < $2) files)" || bad "sha256 of $1 vs $(basename $2)"; }
zvsum() { dd if=$1 bs=1M count=16 2>/dev/null | sha256sum | cut -d' ' -f1; }
imp() {
  zpool import -d /dev $1 tank || { bad "zpool import"; return 1; }
  ok "zpool import $1"
}
loadkeys() {
  for ds in $(zfs list -H -o name,encryptionroot | awk '$1==$2{print $1}'); do
    loc=$(zfs get -H -o value keylocation $ds)
    [ "$(zfs get -H -o value keystatus $ds)" = available ] && continue
    # try both test keys: a raw recv can leave keylocation pointing at the other one
    zfs load-key -L $K1 $ds 2>/dev/null || zfs load-key -L $K2 $ds
    check "load-key $ds ($(zfs get -H -o value keystatus $ds))" [ "$(zfs get -H -o value keystatus $ds)" = available ]
  done
  zfs mount -a
}
scrub() {
  zpool scrub -w tank
  zpool status -v tank | sed -n '/scan:/,$p'
  check "scrub clean, no errors" sh -c "zpool status -x tank | grep -q 'is healthy'"
}

phase_p1() {   # stock: create the pool, write data set A, raw-send it
  head -c 32 /dev/urandom > /payload/keys/enc.key; head -c 32 /dev/urandom > /payload/keys/enc2.key
  zpool create -f -o ashift=12 -O compression=lz4 -O atime=off tank raidz2 $DISKS || { bad create; return 1; }
  zfs create tank/plain
  zfs create -o encryption=aes-256-gcm -o keyformat=raw -o keylocation=$K1 tank/enc
  zfs create -o recordsize=1M tank/enc/big
  zfs create -o dedup=on -o compression=off tank/enc/dd
  zfs create -o encryption=aes-256-ccm -o keyformat=raw -o keylocation=$K1 tank/ccm
  zfs create -V 64M -o volblocksize=16K tank/enc/vol
  zfs get -r -H -o name,value encryption tank
  mkdata /tank/enc/a A; mkdata /tank/enc/big/a Abig; mkdata /tank/ccm/a Accm
  sleep 2; dd if=/dev/urandom of=/dev/zvol/tank/enc/vol bs=1M count=16 2>/dev/null || dd if=/dev/urandom of=/dev/zd0 bs=1M count=16
  ls -l /dev/zvol/tank/enc/ 2>/dev/null; zvsum /dev/zd0 > $M/vol.sha
  dd if=/dev/urandom of=/tank/plain/ddsrc bs=1M count=8 2>/dev/null
  cp /tank/plain/ddsrc /tank/enc/dd/f1
  manifest /tank/enc/a $M/A; manifest /tank/enc/big/a $M/Abig; manifest /tank/ccm/a $M/Accm
  zpool sync tank
  echo "dedupratio after stock wrote f1: $(zpool get -H -o value dedupratio tank)"
  zfs snapshot -r tank/enc@a; zfs snapshot tank/ccm@a
  zfs send -w -R tank/enc@a > /tank/plain/A.raw && ok "raw send -R tank/enc@a ($(wc -c < /tank/plain/A.raw) bytes)"
  zfs send -w tank/ccm@a > /tank/plain/Accm.raw && ok "raw send tank/ccm@a"
  zpool export tank && ok "export"
}

phase_p2() {   # kcapi: read stock's data, raw recv stock's stream, write B, dedup proof, change-key
  imp; loadkeys
  verify /tank/enc/a $M/A; verify /tank/enc/big/a $M/Abig; verify /tank/ccm/a $M/Accm
  i=0; while [ ! -e /dev/zd0 ] && [ $i -lt 30 ]; do sleep 1; i=$((i+1)); done
  check "zvol 16 MiB sha256 matches" [ "$(zvsum /dev/zd0)" = "$(cat $M/vol.sha)" ]
  check "dedup file f1 matches its source" cmp /tank/enc/dd/f1 /tank/plain/ddsrc
  scrub
  zfs recv tank/recvA < /tank/plain/A.raw && ok "raw recv of the stock stream"
  zfs recv tank/recvccm < /tank/plain/Accm.raw && ok "raw recv of the stock ccm stream"
  loadkeys
  verify /tank/recvA/a $M/A; verify /tank/recvA/big/a $M/Abig; verify /tank/recvccm/a $M/Accm
  mkdata /tank/enc/b B; mkdata /tank/enc/big/b Bbig; mkdata /tank/ccm/b Bccm
  manifest /tank/enc/b $M/B; manifest /tank/enc/big/b $M/Bbig; manifest /tank/ccm/b $M/Bccm
  cp /tank/plain/ddsrc /tank/enc/dd/f2; zpool sync tank
  r=$(zpool get -H -o value dedupratio tank); echo "dedupratio after kcapi wrote the same 8 MiB as f2: $r"
  check "kcapi ciphertext+MAC identical to stock's: f2 dedups against f1 (ratio $r; 3 refs = stock f1, raw-received f1, kcapi f2; 1.50x if f2 had not deduped)" [ "$r" = "3.00x" ]
  zdb -DD tank | head -20
  zfs change-key -o keyformat=raw -o keylocation=$K2 tank/enc && ok "change-key tank/enc (rewrapped by kcapi)"
  zfs snapshot -r tank/enc@b; zfs snapshot tank/ccm@b
  zfs send -w -R -I @a tank/enc@b > /tank/plain/B-inc.raw && ok "raw incremental send @a..@b"
  zfs send -w -R tank/enc@b > /tank/plain/B.raw && ok "raw full send tank/enc@b"
  zfs send -w -i @a tank/ccm@b > /tank/plain/Bccm-inc.raw && ok "raw incremental send ccm"
  zfs umount -a; zfs unload-key -a; loadkeys
  zpool export tank && ok "export"
}

phase_p3() {   # stock: read everything kcapi wrote, raw recv kcapi's streams
  imp; loadkeys
  verify /tank/enc/a $M/A; verify /tank/enc/big/a $M/Abig; verify /tank/ccm/a $M/Accm
  verify /tank/enc/b $M/B; verify /tank/enc/big/b $M/Bbig; verify /tank/ccm/b $M/Bccm
  verify /tank/recvA/a $M/A
  check "dedup f2 (kcapi) matches source" cmp /tank/enc/dd/f2 /tank/plain/ddsrc
  check "dedupratio still 3.00x" [ "$(zpool get -H -o value dedupratio tank)" = "3.00x" ]
  scrub
  zfs recv tank/recvB < /tank/plain/B.raw && ok "raw recv of kcapi's full stream"
  zfs umount tank/recvA/big; zfs umount tank/recvA; zfs unload-key tank/recvA
  zfs recv -F tank/recvA < /tank/plain/B-inc.raw && ok "raw recv of kcapi's incremental onto recvA"
  zfs umount tank/recvccm; zfs unload-key tank/recvccm
  zfs recv -F tank/recvccm < /tank/plain/Bccm-inc.raw && ok "raw recv of kcapi's ccm incremental"
  loadkeys $K2
  verify /tank/recvB/a $M/A; verify /tank/recvB/b $M/B; verify /tank/recvB/big/b $M/Bbig
  verify /tank/recvA/b $M/B; verify /tank/recvccm/b $M/Bccm
  zfs list -r -o name,used,encryption,encryptionroot,keystatus tank
  zpool export tank && ok "export"
}

zilwrite() {   # zilwrite <dataset> <manifest>: sync writes, then power off without a txg sync
  zfs create -o sync=always $1; zpool sync tank
  echo 3600 > /sys/module/zfs/parameters/zfs_txg_timeout
  zpool sync tank; sleep 1
  mp=$(zfs get -H -o value mountpoint $1)
  for s in 100 4000 20000 40000 200000 1000000; do
    dd if=/dev/urandom of=$mp/z$s bs=$s count=1 conv=fsync 2>/dev/null
  done
  manifest $mp $2; sync
  echo "files written with sync=always; powering off without export or txg sync"
  touch /run/crash
}
phase_p4() { imp; loadkeys; zilwrite tank/enc/zilk $M/zilk; }
phase_p5() {
  zpool import -f -d /dev tank && ok "import after crash"; loadkeys $K2
  verify /tank/enc/zilk $M/zilk
  zilwrite tank/enc/zils $M/zils
}
phase_p6() {
  zpool import -f -d /dev tank && ok "import after crash"; loadkeys $K2
  verify /tank/enc/zils $M/zils; verify /tank/enc/zilk $M/zilk
  verify /tank/enc/a $M/A; verify /tank/enc/b $M/B
  scrub
  zpool export tank && ok "export"
}

up() { cut -d' ' -f1 /proc/uptime; }
rate() { python3 -c "import sys;b,t0,t1=map(float,sys.argv[1:]);print('%.1f MB/s (%.2f s)'%(b/1e6/(t1-t0),t1-t0))" $1 $2 $3; }
bench_one() {   # bench_one <dataset> <label>
  mp=$(zfs get -H -o value mountpoint $1); rm -f $mp/f; zpool sync tank
  t0=$(up); dd if=/tmp/src of=$mp/f bs=1M 2>/dev/null; zpool sync tank; t1=$(up)
  echo "RESULT $MOD $2 write $(rate $SZ $t0 $t1)"
  zpool export tank; zpool import -d /dev tank; loadkeys $KB >/dev/null; zfs mount -a
  t0=$(up); dd if=$mp/f of=/dev/null bs=1M 2>/dev/null; t1=$(up)
  echo "RESULT $MOD $2 read  $(rate $SZ $t0 $t1)"
}
phase_bench() {
  zpool import -f -d /dev tank 2>/dev/null || zpool create -f -o ashift=12 tank raidz2 $DISKS
  KB=$K2; loadkeys $K2 >/dev/null
  zfs destroy -r tank/bplain 2>/dev/null; zfs destroy -r tank/benc 2>/dev/null
  zfs create -o recordsize=1M -o compression=off tank/bplain
  zfs create -o recordsize=1M -o compression=off -o encryption=aes-256-gcm -o keyformat=raw -o keylocation=$K2 tank/benc
  MB=${BENCH_MB:-384}; SZ=$((MB * 1048576))
  dd if=/dev/urandom of=/tmp/src bs=1M count=$MB 2>/dev/null
  for i in 1 2; do bench_one tank/bplain plain; bench_one tank/benc aes-256-gcm; done
  grep -E 'gcm|ghash|hmac\(sha512\)' -A6 /proc/crypto | grep -E '^(name|driver|priority|refcnt)' | paste - - - - | head
  if [ "$MOD" = kcapi ]; then
    modprobe tcrypt mode=211 sec=1 2>/dev/null; dmesg | grep -A40 'testing speed of gcm(aes)' | grep -E 'testing|1024 bytes|4096 bytes|8192|16384' | head -24
  fi
  zpool export tank
}

phase_smoke() { grep -E '^(name|driver)' /proc/crypto | paste - - | grep -E 'gcm|ghash|sha512' ; lsmod | head -5; }

phase_diag() {
  imp
  for k in $K1 $K2; do echo "try $k:"; zfs load-key -n -L $k tank/recvA; done
  zfs get -H -o property,value keylocation,keyformat,encryptionroot,pbkdf2iters,receive_resume_token tank/recvA
  zfs list -t snapshot -r -o name,guid tank/recvA tank/enc
  zpool history -il tank | grep -iE 'recv|receive|change.?key|key' | tail -25
}

zilshow() { echo "-- zdb -ivv $1 (before key load/mount):"; zdb -ivv $1 2>&1 | grep -iE 'ZIL header|Block seqno|TX_WRITE|TX_CREATE|Total|claim' | sort | uniq -c | sort -rn | head -12; }
phase_p7() { imp; loadkeys; zilwrite tank/enc/zilk2 $M/zilk2; }
phase_p8() {
  zpool import -f -d /dev tank && ok "import after crash"
  zilshow tank/enc/zilk2
  loadkeys $K2; verify /tank/enc/zilk2 $M/zilk2
  echo "-- after replay:"; zdb -ivv tank/enc/zilk2 2>&1 | grep -iE 'ZIL header' | head -2
  zilwrite tank/enc/zils2 $M/zils2
}
phase_p9() {
  zpool import -f -d /dev tank && ok "import after crash"
  zilshow tank/enc/zils2
  loadkeys $K2; verify /tank/enc/zils2 $M/zils2; scrub; zpool export tank && ok export
}

loadmod() {   # swap the loaded zfs module set within one boot
  zpool export -a 2>/dev/null; rmmod zfs 2>/dev/null; rmmod spl 2>/dev/null
  rm -f /lib/modules/$KR/extra/*.ko; cp $P/zfs-$1/*.ko /lib/modules/$KR/extra/; depmod -a; modprobe zfs
  MOD=$1; grep -q ' zio_crypt_aead_create' /proc/kallsyms && echo "loaded $1: backend kcapi" || echo "loaded $1: backend ICP"
  zpool import -d /dev tank; loadkeys $K2 >/dev/null
}
phase_ab() {   # interleaved A/B in one boot, so host load drifts hit both modules alike
  zpool import -f -d /dev tank 2>/dev/null; loadkeys $K2 >/dev/null
  zfs destroy -r tank/bplain 2>/dev/null; zfs destroy -r tank/benc 2>/dev/null
  zfs create -o recordsize=1M -o compression=off tank/bplain
  zfs create -o recordsize=1M -o compression=off -o encryption=aes-256-gcm -o keyformat=raw -o keylocation=$K2 tank/benc
  MB=${BENCH_MB:-256}; SZ=$((MB * 1048576)); KB=$K2
  dd if=/dev/urandom of=/tmp/src bs=1M count=$MB 2>/dev/null
  for r in 1 2 3; do for m in stock kcapi; do
    loadmod $m; echo "round $r load $(cut -d' ' -f1-3 /proc/loadavg)"
    bench_one tank/benc aes-256-gcm; bench_one tank/bplain plain
  done; done
  zpool export tank
}
