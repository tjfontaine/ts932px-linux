#!/usr/bin/env bash
# test-tftp.sh <set-dir>...: test tftp-serve.sh off the house network, in two scratch network
# namespaces joined by a veth pair (server ns: 169.254.100.177 added by tftp-serve.sh
# --add-address and removed on exit; client ns: 169.254.100.100, the box's recovery address).
# For each set: fetch the three files with curl at blksize 1468 (U-Boot's) and with busybox tftp at
# 512 (QNAP's 163 MB rootfs2.ubi then needs the block-number rollover), compare SHA-256. Also: a
# name outside the set and a write are refused; the address is gone after the server stops.
# Needs root (sudo) for the namespaces. Touches no real interface.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ "$(id -u)" = 0 ] || exec sudo -E "$0" "$@"
export PATH=$PATH:/usr/sbin:/sbin
S=rcv-tftp-srv; C=rcv-tftp-cli
T=$(mktemp -d /var/tmp/rcv-tftp.XXXXXX)
SPID=
cleanup() {
  [ -n "$SPID" ] && kill -TERM -- -"$SPID" 2>/dev/null; sleep 1
  ip netns del $S 2>/dev/null; ip netns del $C 2>/dev/null; rm -rf "$T"
}
trap cleanup EXIT
pass=0; fail=0
ok()  { echo "PASS: $*"; pass=$((pass + 1)); }
bad() { echo "FAIL: $*"; fail=$((fail + 1)); }
ip netns add $S; ip netns add $C
ip link add rcv-s netns $S type veth peer name rcv-c netns $C
ip -n $S link set lo up; ip -n $S link set rcv-s up
ip -n $C link set lo up; ip -n $C addr add 169.254.100.100/16 dev rcv-c; ip -n $C link set rcv-c up

for SET in "$@"; do
  SET=$(cd "$SET" && pwd)
  echo "== $SET"
  setsid ip netns exec $S "$HERE/tftp-serve.sh" "$SET" --add-address rcv-s > "$T/server.log" 2>&1 &
  SPID=$!
  for _ in $(seq 1 20); do grep -q '^serving' "$T/server.log" && ip netns exec $S ss -lun | grep -q '169.254.100.177:69' && break; sleep 0.5; done
  ip -n $S -4 -o addr | grep -q '169.254.100.177/16' && ok "server address added in its namespace" || { bad "server did not start"; cat "$T/server.log"; continue; }
  for f in uImage rootfs2.ubi nasconfig.ubi; do
    want=$(sha256sum < "$SET/$f" | cut -d' ' -f1)
    t0=$(date +%s.%N)
    ip netns exec $C curl -s --max-time 900 --tftp-blksize 1468 -o "$T/c-$f" "tftp://169.254.100.177/$f" || true
    t1=$(date +%s.%N)
    [ "$(sha256sum < "$T/c-$f" 2>/dev/null | cut -d' ' -f1)" = "$want" ] &&
      ok "$f via curl, blksize 1468 ($(stat -c %s "$T/c-$f") B, $(awk "BEGIN{printf \"%.1f\", $t1 - $t0}") s)" || bad "$f via curl"
    (cd "$T" && ip netns exec $C busybox tftp -g -r "$f" -l "b-$f" 169.254.100.177 2>/dev/null) || true
    [ "$(sha256sum < "$T/b-$f" 2>/dev/null | cut -d' ' -f1)" = "$want" ] && ok "$f via busybox tftp, blksize 512" || bad "$f via busybox tftp"
    rm -f "$T/c-$f" "$T/b-$f"
  done
  ip netns exec $C curl -s --max-time 10 -o "$T/x" "tftp://169.254.100.177/../../etc/passwd" && bad "path outside the set served" || ok "name outside the set refused"
  echo hi > "$T/up"; (cd "$T" && ip netns exec $C busybox tftp -p -l up -r uImage 169.254.100.177 2>/dev/null) && bad "write accepted" || ok "write refused"
  kill -TERM -- -"$SPID"; wait "$SPID" 2>/dev/null || true; SPID=
  ip -n $S -4 -o addr | grep -q '169.254.100.177' && bad "address left behind" || ok "address removed when the server stopped"
  grep -E 'done|FAILED|refused' "$T/server.log" | sed 's/^/  server: /'
done
echo "== $pass passed, $fail failed"
[ $fail = 0 ]
