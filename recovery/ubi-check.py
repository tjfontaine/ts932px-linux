#!/usr/bin/env python3
"""ubi-check.py <file.ubi> [volume-name] [peb-size] [vid-hdr-offset]

Read-only sanity check of a ubinize image (ours or QNAP's): every PEB starts with a UBI EC header
with a good CRC, the same image sequence and VID header/data offsets; the layout volume's table
names the expected volume. Prints the geometry it finds. Exit 1 on any mismatch.
Run with `python3 -I` on files from outside (it only parses bytes)."""
import struct, sys, zlib

def crc(b):  # UBI: crc32_le(0xffffffff, b) with no final inversion = ~(standard CRC-32)
    return ~zlib.crc32(b) & 0xffffffff

def main():
    fn = sys.argv[1]
    want_name = sys.argv[2].encode() if len(sys.argv) > 2 else None
    d = open(fn, 'rb').read()
    ec0 = d[:64]
    if ec0[:4] != b'UBI#':
        sys.exit(f'{fn}: no UBI EC header at 0')
    vho, do, seq = struct.unpack('>III', ec0[16:28])
    offs = []
    i = d.find(b'UBI#')
    while i >= 0:
        offs.append(i); i = d.find(b'UBI#', i + 4)
    peb = int(sys.argv[3]) if len(sys.argv) > 3 else min(b - a for a, b in zip(offs, offs[1:]))
    if len(sys.argv) > 4 and int(sys.argv[4]) != vho:
        sys.exit(f'{fn}: VID header offset {vho}, expected {sys.argv[4]}')
    if len(d) % peb:
        sys.exit(f'{fn}: size {len(d)} not a multiple of PEB {peb}')
    vols = {}
    for p in range(0, len(d), peb):
        ec = d[p:p + 64]
        if ec[:4] != b'UBI#':
            sys.exit(f'{fn}: PEB {p // peb}: no EC header')
        if crc(ec[:60]) != struct.unpack('>I', ec[60:64])[0]:
            sys.exit(f'{fn}: PEB {p // peb}: EC header CRC bad')
        if struct.unpack('>III', ec[16:28]) != (vho, do, seq):
            sys.exit(f'{fn}: PEB {p // peb}: offsets or image sequence differ')
        vid = d[p + vho:p + vho + 64]
        if vid[:4] == b'UBI!':
            if crc(vid[:60]) != struct.unpack('>I', vid[60:64])[0]:
                sys.exit(f'{fn}: PEB {p // peb}: VID header CRC bad')
            vol_id, lnum = struct.unpack('>II', vid[8:16])
            vols.setdefault(vol_id, []).append(lnum)
    layout = 0x7fffefff
    if layout not in vols:
        sys.exit(f'{fn}: no layout volume')
    names = []
    for p in range(0, len(d), peb):
        vid = d[p + vho:p + vho + 64]
        if vid[:4] == b'UBI!' and struct.unpack('>I', vid[8:12])[0] == layout:
            for k in range(128):
                r = d[p + do + 172 * k:p + do + 172 * (k + 1)]
                rsv, = struct.unpack('>I', r[:4])
                if rsv:
                    if crc(r[:168]) != struct.unpack('>I', r[168:172])[0]:
                        sys.exit(f'{fn}: volume table record {k} CRC bad')
                    nl, = struct.unpack('>H', r[14:16])
                    names.append((k, r[16:16 + nl], rsv, r[12], r[16 + 128]))
            break
    if want_name and want_name not in [n for _, n, *_ in names]:
        sys.exit(f'{fn}: no volume named {want_name!r}: {names}')
    print(f'{fn}: {len(d)} B = {len(d) // peb} PEBs of {peb}; VID header at {vho}, data at {do}, '
          f'image_seq 0x{seq:08x}; volumes ' +
          ', '.join(f'{k}:{n.decode()} (type {t}, {r} PEBs reserved, flags {f})' for k, n, r, t, f in names) +
          '; all EC/VID/vtbl CRCs good')

main()
