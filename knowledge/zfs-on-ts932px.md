# Native ZFS on the TS-932PX

## Hardware Fit
- **CPU:** 4x Cortex-A57 with ARMv8 crypto extensions (AES, SHA, PMULL) — handles native ZFS encryption, fast checksums, and `lz4` compression well.
- **RAM:** 16 GB non-ECC. Cap the ARC (e.g. `zfs_arc_max` in `image/system.toml`, ~8 GB) to leave headroom for userspace and containers. Non-ECC means ZFS still catches on-disk corruption via end-to-end checksums and scrubs, though it cannot protect against silent RAM bitflips — pair with regular scrubs and off-box backups.
- **Networking:** Dual 10GbE SFP+ allows full-speed pool replication and client I/O.

## Build & Acceleration
- OpenZFS is built out-of-tree against our exact mainline kernel (`image/build-zfs.sh`) and bundled into the immutable EROFS image so kernel and ZFS modules can never drift out of sync.
- See `../zfs-accel/README.md` for ARMv8 NEON/crypto kernel export patches and benchmark methodology (`d7-crypto-bench.sh`).

## Required Failure Drills Before Production Use
Before trusting a pool with real data, run the full drill matrix:
1. **Degraded & Resilver:** Offline/pull a disk, write data while degraded, reattach, and verify clean resilver.
2. **Corruption Detection:** Inject corruption with `zinject`, run `zpool scrub`, and confirm automatic repair.
3. **Hard Reset Survival:** Verify clean pool import after normal reboot, SP805 watchdog reset, and hard power cut.
4. **Snapshot & Replication:** Verify snapshot creation, incremental send/receive, and restore readback (`tests/test-zfs-repl.py`).
5. **10G Throughput & 24h Soak:** Run sustained I/O and network load (`tools/ts-io-bench`, `tools/ts-soak`) while monitoring temperatures, fan response (`fand`), and memory pressure.
