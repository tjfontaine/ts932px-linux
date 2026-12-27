#!/bin/sh
# Read the first-boot logs back from the log partition. Runs on QTS or on our kernel.
#   sh read-logs.sh /dev/sde3 [slot]     no slot: list slots; with a slot: print it
# Layout (see init): log slots of 1 MiB at 512 MiB + n (n = 0..63), boot counter at 512+64 MiB.
# pstore copies (ramoops from the previous kernel): 4 MiB each at 600 MiB + 4 * slot:
#   dd if=DEV bs=1M skip=$((600 + 4*slot)) count=4 | tr -d '\\000'
DEV=${1:?device}; SLOT=${2:-}
OFF=512
if [ -z "$SLOT" ]; then
  dd if="$DEV" bs=1048576 skip=$((OFF + 64)) count=1 2>/dev/null | head -c 32 | head -1
  n=0
  while [ $n -lt 64 ]; do
    h=$(dd if="$DEV" bs=1048576 skip=$((OFF + n)) count=1 2>/dev/null | head -c 200 | head -1)
    case "$h" in TS932PX-LOG*) echo "$h" ;; esac
    n=$((n + 1))
  done
else
  dd if="$DEV" bs=1048576 skip=$((OFF + SLOT)) count=1 2>/dev/null | tr -d '\000'
fi
