#!/usr/bin/env python3
"""tftp-serve.py <set-dir> [bind-address] [port]

Read-only TFTP server for the TS-932PX copy-button recovery (U-Boot fetches `uImage`,
`rootfs2.ubi`, `nasconfig.ubi` from 169.254.100.177). Serves exactly those three names from
<set-dir> and nothing else (no paths, no writes). RFC 1350 with the blksize/tsize/timeout options
(RFC 2347-2349) that U-Boot asks for; block numbers roll over 65535 -> 0 as U-Boot expects, so
QNAP's 163 MB rootfs2.ubi goes through at any block size. One thread per transfer, each from its
own port (TFTP's transfer ID). Logs every request and its result to stdout.

Normally started by tftp-serve.sh, which checks the set and handles the address. Defaults:
bind 169.254.100.177, port 69 (needs root or CAP_NET_BIND_SERVICE).
"""
import os, socket, struct, sys, threading, time

NAMES = ('uImage', 'rootfs2.ubi', 'nasconfig.ubi')
RRQ, WRQ, DATA, ACK, ERROR, OACK = 1, 2, 3, 4, 5, 6


def log(*a):
    print(time.strftime('%H:%M:%S'), *a, flush=True)


def err(sock, peer, code, msg):
    sock.sendto(struct.pack('>HH', ERROR, code) + msg.encode() + b'\0', peer)


def transfer(bind, peer, path, name, opts):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((bind, 0))
    blksize, timeout, oack = 512, 1.0, {}
    if 'blksize' in opts:
        try:
            blksize = max(8, min(int(opts['blksize']), 1468)); oack['blksize'] = str(blksize)
        except ValueError:
            pass
    if 'timeout' in opts:
        try:
            timeout = float(max(1, min(int(opts['timeout']), 255))); oack['timeout'] = str(int(timeout))
        except ValueError:
            pass
    size = os.path.getsize(path)
    if 'tsize' in opts:
        oack['tsize'] = str(size)
    s.settimeout(timeout)
    t0 = time.time(); sent = 0; retries_total = 0

    def send_wait(pkt, want):  # send, wait for ACK `want` (mod 65536); retry up to 10 times
        nonlocal retries_total
        for _ in range(10):
            s.sendto(pkt, peer)
            end = time.time() + timeout
            while time.time() < end:
                try:
                    d, a = s.recvfrom(4 + 512)
                except socket.timeout:
                    break
                if a != peer:
                    err(s, a, 5, 'unknown transfer ID'); continue
                op, = struct.unpack('>H', d[:2])
                if op == ERROR:
                    raise RuntimeError('client error: ' + d[4:].split(b'\0')[0].decode(errors='replace'))
                if op == ACK and struct.unpack('>H', d[2:4])[0] == want:
                    return
            retries_total += 1
        raise TimeoutError(f'no ACK {want} after 10 tries')

    try:
        with open(path, 'rb') as f:
            if oack:
                send_wait(struct.pack('>H', OACK) + b''.join(k.encode() + b'\0' + v.encode() + b'\0' for k, v in oack.items()), 0)
            blk = 1
            while True:
                data = f.read(blksize)
                send_wait(struct.pack('>HH', DATA, blk & 0xffff) + data, blk & 0xffff)
                sent += len(data)
                if len(data) < blksize:
                    break
                blk += 1
        dt = time.time() - t0
        log(f'done {name} -> {peer[0]}:{peer[1]}: {sent} B in {dt:.1f} s ({sent / max(dt, 1e-3) / 1e6:.1f} MB/s), blksize {blksize}, {retries_total} retransmits')
    except Exception as e:  # noqa: BLE001 (log and drop the transfer)
        log(f'FAILED {name} -> {peer[0]}:{peer[1]} after {sent} B: {e}')
    finally:
        s.close()


def main():
    d = os.path.realpath(sys.argv[1])
    bind = sys.argv[2] if len(sys.argv) > 2 else '169.254.100.177'
    port = int(sys.argv[3]) if len(sys.argv) > 3 else 69
    for n in NAMES:
        if not os.path.isfile(os.path.join(d, n)):
            sys.exit(f'{d}: {n} missing')
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((bind, port))
    log(f'serving {", ".join(NAMES)} from {d} on {bind}:{port} (read only)')
    while True:
        pkt, peer = s.recvfrom(2048)
        if len(pkt) < 4:
            continue
        op, = struct.unpack('>H', pkt[:2])
        if op == WRQ:
            err(s, peer, 2, 'read only'); log(f'refused write from {peer[0]}'); continue
        if op != RRQ:
            continue
        parts = pkt[2:].split(b'\0')
        name = parts[0].decode(errors='replace')
        mode = parts[1].decode(errors='replace').lower() if len(parts) > 1 else ''
        opts = {}
        for i in range(2, len(parts) - 1, 2):
            if parts[i]:
                opts[parts[i].decode(errors='replace').lower()] = parts[i + 1].decode(errors='replace')
        log(f'RRQ {name!r} {mode} {opts} from {peer[0]}:{peer[1]}')
        if name.lstrip('/') not in NAMES:
            err(s, peer, 1, 'file not found'); log(f'refused {name!r}: not one of {NAMES}'); continue
        if mode != 'octet':
            err(s, peer, 0, 'octet mode only'); continue
        name = name.lstrip('/')
        threading.Thread(target=transfer, args=(bind, peer, os.path.join(d, name), name, opts), daemon=True).start()


if __name__ == '__main__':
    main()
