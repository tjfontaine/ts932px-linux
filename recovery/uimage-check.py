#!/usr/bin/env python3
"""uimage-check.py <uImage> [payload.bin]: the checks QNAP's U-Boot (2015.07) bootm runs on a
legacy uImage in NAND slot 1, done independently of mkimage, plus the TS-932PX's limits.

U-Boot (common/image.c, common/bootm.c, lib/gunzip.c): magic 0x27051956; header CRC32 over the
64-byte header with the CRC field zeroed; data CRC32 over ih_size bytes (verify=y is the default);
os/arch/type must be linux/arm64/kernel for bootm on arm64; comp gzip goes through gunzip(), which
accepts a gzip header with method 8 (deflate) and no reserved flag bits, skips FEXTRA/FNAME/
FCOMMENT/FHCRC, and inflates into at most CONFIG_SYS_BOOTM_LEN (64 MB here, from the plan doc);
the decompressed image must not overlap the compressed blob (bootcmd reads slot 1 to 0x8000000).
Board limits: the uImage fits the 32 MB boot1_kernel partition; the payload + kernel image_size
stay below ramoops (0xb000000).
Exit 0 and one line per check; any failure: exit 1.
"""
import gzip, struct, sys, zlib

BOOTM_LEN = 64 << 20
BLOB_ADDR = 0x8000000          # bootcmd: nand read 0x08000000 0 0x2000000
SLOT = 32 << 20
RAMOOPS = 0xb000000

u = open(sys.argv[1], 'rb').read()
fails = 0
def check(ok, what):
    global fails
    print(('ok   ' if ok else 'FAIL ') + what)
    fails += 0 if ok else 1

magic, hcrc, t, size, load, ep, dcrc, os_, arch, typ, comp = struct.unpack('>IIIIIIIBBBB', u[:32])
name = u[32:64].split(b'\0')[0].decode(errors='replace')
h = bytearray(u[:64]); h[4:8] = bytes(4)
check(magic == 0x27051956, f'magic 0x{magic:08x}')
check(zlib.crc32(bytes(h)) == hcrc, f'header CRC 0x{hcrc:08x}')
check(64 + size <= len(u), f'data size {size} B within the file ({len(u)} B)')
check(zlib.crc32(u[64:64 + size]) == dcrc, f'data CRC 0x{dcrc:08x}')
check((os_, arch, typ) == (5, 22, 2), f'os/arch/type {os_}/{arch}/{typ} = linux/arm64/kernel')
check(comp == 1, f'compression {comp} = gzip')
check(load == ep, f'load 0x{load:x} = entry 0x{ep:x}')
check(len(u) <= SLOT, f'uImage {len(u)} B fits the 32 MB slot ({SLOT - len(u)} B spare)')
g = u[64:64 + size]
check(g[:2] == b'\x1f\x8b' and g[2] == 8, 'gzip magic, method 8 (deflate)')
check(g[3] & 0xe0 == 0, f'gzip flags 0x{g[3]:02x}: no reserved bits')
isize, = struct.unpack('<I', g[-4:])
p = gzip.decompress(g)
check(len(p) == isize and zlib.crc32(p) == struct.unpack('<I', g[-8:-4])[0], 'gzip trailer CRC32 and ISIZE')
check(len(p) <= BOOTM_LEN, f'payload {len(p)} B <= CONFIG_SYS_BOOTM_LEN 64 MB')
board = load == 0x4000000      # the box's load address; other loads (qemu tests) skip address checks
if board:
    check(load + len(p) <= BLOB_ADDR, f'payload end 0x{load + len(p):x} <= compressed blob at 0x{BLOB_ADDR:x}')
else:
    print(f'skip address checks: load 0x{load:x} is not the box\'s 0x4000000')
if board and p[56:60] == b'ARM\x64':
    isz, = struct.unpack_from('<Q', p, 16)
    check(load + max(isz, len(p)) <= RAMOOPS, f'image_size end 0x{load + max(isz, len(p)):x} <= ramoops 0x{RAMOOPS:x}')
if len(sys.argv) > 2:
    check(p == open(sys.argv[2], 'rb').read(), 'gunzipped payload == payload.bin')
print(f'name "{name}", {len(u)} B uImage, {len(p)} B payload')
sys.exit(1 if fails else 0)
