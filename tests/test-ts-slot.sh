#!/bin/sh
# Unit test of common/ts-slot's rules. Runs under any POSIX sh; to test with the image's busybox:
#   SH="qemu-aarch64 <root>/usr/bin/busybox sh" ./test-ts-slot.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd); T=$HERE/../common/ts-slot
SH=${SH:-sh}
d=$(mktemp -d); f=$d/slot.env; fails=0
ts() { $SH "$T" "$@" 2>/dev/null; }
eq() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fails=$((fails + 1)); fi; }
get() { sed -n "s/^$1=//p" "$f"; }

eq "no record -> none"            "$(ts boot $f)" none
ts init $f
eq "empty record -> none"         "$(ts boot $f)" none
ts set-trial $f a 1 v1
eq "first install: trial a"       "$(ts boot $f)" a
eq "tries consumed before boot"   "$(get TRIES)" 0
eq "unhealthy a, nothing good"    "$(ts boot $f)" none
eq "a marked bad"                 "$(get BAD)" a
ts set-trial $f a 1 v1
eq "retry a"                      "$(ts boot $f)" a
ts mark-good $f a
eq "a good"                       "$(get GOOD)/$(get TRIAL)/$(get BAD)" "a//"
eq "boots good a"                 "$(ts boot $f)" a
s0=$(get SEQ); ts boot $f >/dev/null
eq "plain good boot writes nothing" "$(get SEQ)" "$s0"
ts set-trial $f b 1 v2
eq "choose is read-only"          "$(ts choose $f)/$(get TRIES)" b/1
eq "update: trial b"              "$(ts boot $f)" b
ts mark-good $f b
eq "b promoted"                   "$(get GOOD)/$(get TRIAL)/$(get TRIES)" "b//0"
eq "boots b"                      "$(ts boot $f)" b
ts set-trial $f a 1 v3
eq "bad image into a: trial"      "$(ts boot $f)" a
eq "bad a falls back to b"        "$(ts boot $f)" b
eq "a bad, b good"                "$(get BAD)/$(get GOOD)/$(get TRIAL)" "a/b/"
ts set-trial $f a 2 v4
eq "2 tries: 1st"                 "$(ts boot $f)" a
eq "2 tries: 2nd"                 "$(ts boot $f)" a
eq "2 tries: fallback"            "$(ts boot $f)" b
eq "versions kept"                "$(get A_VERSION)/$(get B_VERSION)" "v4/v2"
ts set-trial $f a
eq "default tries is 2"           "$(get TRIAL)/$(get TRIES)" "a/2"
eq "default: 1st try"             "$(ts boot $f)" a
eq "one flaky boot: 2nd try"      "$(ts boot $f)" a
ts mark-good $f a
eq "promoted on the 2nd try"      "$(get GOOD)/$(get TRIAL)/$(get BAD)" "a//"
printf 'GOOD=x\nTRIES=zz\nTRIAL=;reboot\n' > $f
eq "garbage record -> none"       "$(ts boot $f)" none
eq "bad slot name refused"        "$(ts mark-good $f c; echo $?)" 2

# Review 2026-12-08, finding 1: the good slot can never be put on trial.
rm -f $f; ts init $f; ts set-trial $f a 2 v1; ts boot $f >/dev/null; ts mark-good $f a
eq "set-trial on the good slot refused"  "$(ts set-trial $f a 2 vX; echo $?)" 3
eq "  ... record unchanged"              "$(get GOOD)/$(get TRIAL)/$(get A_VERSION)" "a//v1"
eq "  ... later boots still pick a"      "$(ts boot $f)" a
printf 'SEQ=5\nGOOD=a\nTRIAL=\nTRIES=0\nBAD=a\n' > $f
eq "GOOD = BAD is never booted"          "$(ts boot $f)" none
# finding 3: withdraw a pending trial before rewriting the slot; a trial that won't mount
rm -f $f; ts init $f; ts set-trial $f a 2 v1; ts boot $f >/dev/null; ts mark-good $f a
ts set-trial $f b 2 v2
ts clear-trial $f b
eq "clear-trial withdraws b"             "$(get TRIAL)/$(get TRIES)/$(get GOOD)" "/0/a"
eq "clear-trial of another slot: no-op"  "$(ts clear-trial $f a; get SEQ)" "$(get SEQ)"
ts set-trial $f b 2 v2; eq "trial b picked" "$(ts boot $f)" b
eq "fail-trial b boots good a now"       "$(ts fail-trial $f b)" a
eq "  ... b bad, a good, no trial"       "$(get BAD)/$(get GOOD)/$(get TRIAL)" "b/a/"
# finding 4: mark-good with nothing to change does not write
s0=$(get SEQ); ts mark-good $f a
eq "mark-good no-op: no write"           "$(get SEQ)" "$s0"
# finding 6: a record that cannot be written: never the uncounted trial, the good slot instead
ts set-trial $f b 2 v3
if [ "$(id -u)" != 0 ]; then
  chmod a-w $d
  eq "unwritable record: boots good a"   "$(ts boot $f)" a
  eq "  ... trial not counted"           "$(get TRIES)" 2
  chmod u+w $d
fi
# finding 10: last line without a newline; CRLF
printf 'SEQ=3\r\nGOOD=b\r\nTRIAL=\r\nTRIES=0\r\nBAD=' > $f
eq "CRLF record parsed"                  "$(ts choose $f)" b
printf 'SEQ=3\nTRIAL=\nGOOD=a' > $f
eq "no final newline parsed"             "$(ts choose $f)" a
rm -rf "$d"; echo "fails: $fails"; [ $fails = 0 ]
