#!/usr/bin/env bash
# tftp-serve.sh <set-dir> [--add-address <iface>]: serve a copy-button recovery set (QNAP's or ours)
# to the TS-932PX's U-Boot from 169.254.100.177 (QNAP's fixed recovery server address).
#
#   <set-dir>   holds uImage, rootfs2.ubi, nasconfig.ubi (e.g. /var/tmp/qnap-recovery-qnap/files or a
#               build-recovery.sh output dir)
#   --add-address <iface>   add 169.254.100.177/16 to <iface> for the duration and remove it on exit.
#               Without it the address must already exist (the script checks). Only use an interface
#               on the NAS's L2 segment, at the box, when TJ runs the recovery test.
#
# Before serving, checks the set: the three files exist; uImage is a legacy uImage with good CRCs and
# fits the 32 MB kernel slot; the .ubi files are valid UBI for the NAND geometry and fit their
# partitions (216 MB rootfs slot, 15 MB config); SHA256SUMS if present. Prints sizes and SHA-256.
# Then runs tftp-serve.py (read only; exactly those three names) in the foreground; Ctrl-C stops it.
# Env: TFTP_ADDR (default 169.254.100.177), TFTP_PORT (69), UBI_PEB (131072), UBI_VID_OFF (2048).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
export PATH=$PATH:/usr/sbin:/sbin
SET=$(cd "${1:?set dir}" && pwd); shift
IFACE=
if [ "${1:-}" = --add-address ]; then IFACE=${2:?interface}; fi
ADDR=${TFTP_ADDR:-169.254.100.177}; PORT=${TFTP_PORT:-69}
UBI_PEB=${UBI_PEB:-131072}; UBI_VID_OFF=${UBI_VID_OFF:-2048}
SUDO=; [ "$(id -u)" = 0 ] || SUDO=sudo

# 1. The set.
for f in uImage rootfs2.ubi nasconfig.ubi; do [ -s "$SET/$f" ] || { echo "$SET/$f missing" >&2; exit 1; }; done
python3 -I - "$SET/uImage" <<'EOF'
import struct, sys, zlib
u = open(sys.argv[1], 'rb').read()
magic, hcrc, t, size, load, ep, dcrc, os_, arch, typ, comp = struct.unpack('>IIIIIIIBBBB', u[:32])
h = bytearray(u[:64]); h[4:8] = bytes(4)
ok = magic == 0x27051956 and zlib.crc32(bytes(h)) == hcrc and zlib.crc32(u[64:64 + size]) == dcrc
ok = ok and (os_, arch, typ) == (5, 22, 2) and comp in (0, 1) and len(u) <= 32 << 20
name = u[32:64].split(b'\0')[0].decode(errors='replace')
print(f'uImage: "{name}", load 0x{load:x} entry 0x{ep:x}, comp {["none", "gzip"][comp] if comp < 2 else comp}, {len(u)} B: {"OK" if ok else "BAD"}')
sys.exit(0 if ok else 1)
EOF
python3 -I "$HERE/ubi-check.py" "$SET/rootfs2.ubi" rootfs2 "$UBI_PEB" "$UBI_VID_OFF"
python3 -I "$HERE/ubi-check.py" "$SET/nasconfig.ubi" config "$UBI_PEB" "$UBI_VID_OFF"
[ "$(stat -c %s "$SET/rootfs2.ubi")" -le $((216 << 20)) ] || { echo "rootfs2.ubi over the 216 MB slot" >&2; exit 1; }
[ "$(stat -c %s "$SET/nasconfig.ubi")" -le $((15 << 20)) ] || { echo "nasconfig.ubi over the 15 MB config partition" >&2; exit 1; }
if [ -f "$SET/SHA256SUMS" ]; then (cd "$SET" && sha256sum -c SHA256SUMS); else (cd "$SET" && sha256sum uImage rootfs2.ubi nasconfig.ubi); fi

# 2. The address.
cleanup() { [ -n "$IFACE" ] && $SUDO ip addr del "$ADDR/16" dev "$IFACE" 2>/dev/null && echo "removed $ADDR from $IFACE"; return 0; }
if [ -n "$IFACE" ]; then
  ip -4 -o addr | grep -q " inet $ADDR/" && { echo "$ADDR already exists: $(ip -4 -o addr | grep " inet $ADDR/")" >&2; exit 1; }
  $SUDO ip addr add "$ADDR/16" dev "$IFACE"
  trap cleanup EXIT
  echo "added $ADDR/16 to $IFACE (removed on exit)"
else
  ip -4 -o addr | grep -q " inet $ADDR/" || { echo "no interface has $ADDR; use --add-address <iface>" >&2; exit 1; }
fi

# 3. Serve (foreground). A deliberate stop (Ctrl-C, systemctl stop) is a clean exit, not a failure:
# the GuestUnitFailed alert fires on exit 143 from a systemd-run unit.
trap 'exit 0' INT TERM
echo "serving; the box asks for uImage, then rootfs2.ubi, then nasconfig.ubi. Ctrl-C to stop."
$SUDO python3 -I -u "$HERE/tftp-serve.py" "$SET" "$ADDR" "$PORT"
