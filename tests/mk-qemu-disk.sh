#!/usr/bin/env bash
# A sparse disk image laid out like the NAS SSD before the A/B install (QTS partitions 1, 2, 4, 5,
# the freed partition 3 with the log GUID), for the qemu rig. ./mk-qemu-disk.sh <file>
set -euo pipefail
export PATH=$PATH:/usr/sbin:/sbin
F=${1:?file}
rm -f "$F"; truncate -s $((1953525168 * 512)) "$F"
sgdisk -o "$F" >/dev/null
sgdisk -a 8 -n 1:40:1060289 -t 1:0700 -c 1:primary -n 2:1060296:2120579 -t 2:0700 -c 2:primary \
  -n 3:3145728:1936762879 -t 3:0700 -c 3:primary -u 3:C93D9E8C-4F21-4324-86BB-FF1171047550 \
  -n 4:1936762888:1937840624 -t 4:0700 -c 4:primary -n 5:1937840632:1953503999 -t 5:0700 -c 5:primary "$F" >/dev/null
sgdisk -p "$F" | tail -6
