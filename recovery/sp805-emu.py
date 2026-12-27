#!/usr/bin/env python3
"""sp805-emu.py: an SP805 watchdog for the qemu stage-1 tests (recovery/test-stage1-qemu.sh).

qemu's virt machine has no SP805. The test runs the guest with its RAM in a shared file
(memory-backend-file, share=on) and puts a page of that RAM where the guest's SP805 lives (the
shim's WDT_BASE and an "arm,sp805" node in the test DT). This process maps the same file and plays
the device on that page:

  - writes: the guest's LOAD and INTCLR writes are seen as non-zero words, consumed (set back to
    0) and acted on as the SP805 does: a LOAD write reloads the counter from it, an INTCLR write
    clears the interrupt and reloads. CONTROL is read as written (INTEN runs the counter, RESEN
    lets a second expiry reset). LOCK is not enforced (the guests here always unlock first).
  - reads: VALUE and RIS are written back every poll (50 ms) so the guest sees the counter run;
    the PrimeCell ID registers are kept filled so Linux's AMBA bus binds sp805-wdt to the page.
  - expiry: the counter runs down at --hz (500 MHz, as on the box: 8.6 s per expiry at LOAD
    0xffffffff); the first expiry sets the interrupt and reloads, the second resets the VM
    (`system_reset` on the qemu monitor) if RESEN is set. A reset puts the device back to its
    reset state (stopped), as the box's SoC reset does.
  - --pet-file: while that file exists, the emulator itself reloads the counter every second, as
    QTS's qwatchdogd does through its driver (a LOAD write). The tests use it to stand in for a
    healthy QTS userspace, which qemu can't run.

Events go to --log, one line each, with seconds since start. Stops when qemu's monitor socket goes
away or on SIGTERM.
"""
import argparse, mmap, os, signal, socket, struct, sys, time

LOAD, VALUE, CONTROL, INTCLR, RIS, LOCK = 0x0, 0x4, 0x8, 0xc, 0x10, 0xc00
IDS = {0xfe0: 0x05, 0xfe4: 0x18, 0xfe8: 0x14, 0xfec: 0x00, 0xff0: 0x0d, 0xff4: 0xf0, 0xff8: 0x05, 0xffc: 0xb1}

ap = argparse.ArgumentParser()
ap.add_argument('--ram', required=True)
ap.add_argument('--offset', type=lambda x: int(x, 0), required=True, help='page offset in the RAM file')
ap.add_argument('--monitor', required=True)
ap.add_argument('--log', required=True)
ap.add_argument('--hz', type=float, default=500e6)
ap.add_argument('--pet-file')
a = ap.parse_args()

for _ in range(100):
    if os.path.exists(a.ram) and os.path.getsize(a.ram) >= a.offset + 0x1000:
        break
    time.sleep(0.1)
f = open(a.ram, 'r+b')
m = mmap.mmap(f.fileno(), 0x1000, offset=a.offset)
rd = lambda o: struct.unpack_from('<I', m, o)[0]
def wr(o, v): struct.pack_into('<I', m, o, v & 0xffffffff)

t0 = time.monotonic()
logf = open(a.log, 'a', buffering=1)
def log(msg): logf.write(f'{time.monotonic() - t0:8.2f} {msg}\n')

def reset_state():
    global load, count, intr, last_ctl
    load, count, intr, last_ctl = 0xffffffff, float(0xffffffff), False, 0
    for o in (LOAD, VALUE, CONTROL, INTCLR, RIS, LOCK):
        wr(o, 0)
    wr(VALUE, 0xffffffff)
    for o, v in IDS.items():
        wr(o, v)

def system_reset():
    try:
        s = socket.socket(socket.AF_UNIX); s.settimeout(2); s.connect(a.monitor)
        time.sleep(0.2); s.sendall(b'system_reset\n'); time.sleep(0.3); s.close()
        return True
    except OSError as e:
        log(f'monitor: {e}'); return False

stop = False
signal.signal(signal.SIGTERM, lambda *_: globals().__setitem__('stop', True))
reset_state()
log('start: device in reset state (stopped)')
counts = {'intclr': 0, 'load': 0, 'host': 0}
last_host = 0.0; last_summary = time.monotonic(); host_on = False
prev = time.monotonic()
while not stop:
    time.sleep(0.05)
    now = time.monotonic(); dt = now - prev; prev = now
    v = rd(LOAD)
    if v:
        load = v; count = float(v); wr(LOAD, 0); counts['load'] += 1
    if rd(INTCLR):
        intr = False; count = float(load); wr(INTCLR, 0); counts['intclr'] += 1
    ctl = rd(CONTROL) & 3
    if ctl != last_ctl:
        log(f'CONTROL {last_ctl} -> {ctl} (LOAD 0x{load:08x})'); last_ctl = ctl
    pet = bool(a.pet_file) and os.path.exists(a.pet_file)
    if pet != host_on:
        log('host reloads every 1 s (stand-in for qwatchdogd): ' + ('on' if pet else 'off')); host_on = pet
    if pet and now - last_host >= 1.0:
        count = float(load); last_host = now; counts['host'] += 1
    if ctl & 1:
        count -= dt * a.hz
        if count <= 0:
            if intr and ctl & 2:
                log('second expiry: RESET')
                reset_state(); system_reset(); prev = time.monotonic(); continue
            if not intr:
                log('first expiry: interrupt')
            intr = True; count += load
    wr(VALUE, max(0, int(count))); wr(RIS, int(intr))
    for o, val in IDS.items():
        if rd(o) != val:
            wr(o, val)
    if now - last_summary >= 10:
        log(f'reloads in the last 10 s: INTCLR {counts["intclr"]}, LOAD {counts["load"]}, host {counts["host"]}; '
            f'value {int(count)} ({count / a.hz:.1f} s), int {int(intr)}')
        counts = dict.fromkeys(counts, 0); last_summary = now
    if not os.path.exists(a.monitor):
        break
log('stop')
