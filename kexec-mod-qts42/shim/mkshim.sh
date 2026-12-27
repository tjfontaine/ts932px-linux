#!/usr/bin/env bash
# Build shim+kernel: ./mkshim.sh <arm64 Image> <out>
# The output is an arm64 Image (for kexec-tools) = shim padded to 2 MB + the given Image.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
IMG=$1; OUT=$2; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
CC=aarch64-linux-gnu-
${CC}gcc -nostdlib -c -o "$T/shim.o" "$HERE/shim.S"
${CC}ld -Ttext=0 -o "$T/shim.elf" "$T/shim.o"
${CC}objcopy -O binary "$T/shim.elf" "$T/shim.bin"
# The payload must itself be an arm64 Image; read its image_size (offset 16) and magic (56).
python3 - "$T/shim.bin" "$IMG" "$OUT" <<'EOF'
import struct, sys
shim, img, out = (open(sys.argv[1], 'rb').read(), open(sys.argv[2], 'rb').read(), sys.argv[3])
PAD = 0x200000
assert img[56:60] == b'ARM\x64', 'payload is not an arm64 Image'
text_offset, image_size, flags = struct.unpack_from('<QQQ', img, 8)
assert text_offset == 0, 'payload text_offset must be 0'
assert flags & 0x8, 'payload must be placeable anywhere (flags bit 3)'
assert len(shim) < PAD and shim[56:60] == b'ARM\x64'
total = PAD + image_size
buf = bytearray(shim) + bytes(PAD - len(shim)) + img
struct.pack_into('<Q', buf, 16, total)
open(out, 'wb').write(buf)
print(f'shim {len(shim)} B, payload image_size 0x{image_size:x}, total image_size 0x{total:x}, file {len(buf)} B')
EOF
