# Boot & Recovery Architecture

## Design Principle
**Never rely on a single mutable root filesystem, and never make an irreversible flash change without a proven way back.**

## SSD A/B Partition Layout (Coexisting with QTS During Bring-Up)
Partitions are located by GPT `PARTNAME` in sysfs (never by disk letter or partition number). Keeping QTS's small `md` partitions (1, 2, 4, 5) intact allows QTS to remain bootable as a last-resort fallback until native U-Boot boot is proven.

| Partition | GPT Name | Size | Format / Role |
| --- | --- | --- | --- |
| 1, 2, 4, 5 | *(QTS)* | unchanged | QTS `md9`/`md13`/`md321`/swap members (untouched during bring-up) |
| 3 | `primary` | 1 GiB | Shrunk (same start & GUID) to preserve the raw log region |
| 6 | `ts-boot` | 512 MiB | Plain ext4 (no `64bit`/`metadata_csum`/`orphan_file` so QTS 4.2 and U-Boot 2015 can read it): `slot.env`, `a/`, `b/` boot files |
| 7 | `ts-sys-a` | 4 GiB | Read-only EROFS root image, slot A |
| 8 | `ts-sys-b` | 4 GiB | Read-only EROFS root image, slot B |
| 9 | `ts-state` | 8 GiB | ext4: persisted `/etc/dropbear`, `/var/log`, `/var/lib/ts932px`, `crash/`, `debug/` |
| *(rest)* | free | ~905 GiB | Unallocated / available for ZFS |

## Slot State Machine (`ts-boot:/slot.env`)
Managed by `common/ts-slot` (unit-tested in `tests/test-ts-slot.sh`, 25 cases):
- Fields: `GOOD`, `TRIAL`, `TRIES`, `BAD`, `A_VERSION`, `B_VERSION`, `SEQ`.
- **Before booting:** if `TRIAL` has `TRIES > 0`, decrement `TRIES` and write `slot.env` atomically, then boot `TRIAL`. If `TRIES == 0`, set `BAD=TRIAL`, clear `TRIAL`, and boot `GOOD`.
- **Health promotion (`ts-health`):** starting at uptime 90 s, checks `ts-status`, Dropbear, and `fand` every 30 s. Once green, marks the trial slot `GOOD`. If still unhealthy after 600 s, restarts the box so the next boot falls back. A `GOOD` slot is never demoted automatically.
- **Overrides:** kernel cmdline `ts.slot=initramfs` (rescue shell) or `ts.slot=a|b` (boot without changing `slot.env`).

## Evolution Path
1. **Phase 1 — QTS kexec Bridge (Zero Flash Writes):**
   - Stock QTS boots from NAND, then `kexec-mod-qts42/` loads our mainline kernel + initramfs + DTB into RAM and jumps to it.
   - Early experiments use a self-returning timer / watchdog so any hang or panic automatically reboots back into stock QTS.
2. **Phase 2 — Immutable A/B Root OS on SSD:**
   - Root filesystem is a read-only EROFS image (`lz4hc,12`), built reproducibly (`image/build-image.sh`) with kernel, modules (including OpenZFS), DTB, and initramfs versioned together under `/boot`.
   - Two slots (**A** and **B**) on the SSD, plus a small writable state partition (`ts-state`) for `/etc` overlays, SSH host keys, and crash dumps.
   - An update writes the inactive slot and marks it **try-once**. On boot, `ts-health` verifies every subsystem (`ts-status`, ZFS, services) before marking the slot **good**. If the new slot fails or hangs, the SP805 hardware watchdog resets the box and the bootloader falls back to the last good slot.
3. **Phase 3 — Native U-Boot Boot (QTS-Free):**
   - U-Boot boots our minimal stage-1 kernel/shim (`recovery/build-stage1.sh`), which reads the A/B slot metadata and kexecs into the active slot's mainline kernel.
   - Because the A/B slot layout and metadata format are identical across QTS-hook and native U-Boot, switching to QTS-free boot only changes *who* picks the slot.

## Recovery Layers
- **Automatic slot fallback:** Unhealthy or hanging trial slot falls back to the previous known-good slot on reboot/watchdog reset.
- **Initramfs rescue shell:** Passing `ts.slot=initramfs` drops into a minimal Dropbear SSH shell where `tools/ts-reinstall` can rewrite a slot from RAM.
- **TFTP recovery image:** `recovery/build-recovery.sh` + `recovery/tftp-serve.sh` provide a network-bootable recovery image for U-Boot if both SSD slots are unbootable.
- **Pre-deploy QEMU verification:** `recovery/test-stage1-qemu.sh` and `tests/run-qemu-ab.sh` exercise normal boot, bad-init fallback (`BAD_INIT=1`), and slot switching in QEMU before any image touches hardware.
