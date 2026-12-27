# AGENTS.md

Instructions and operating principles for AI agents maintaining or reproducing `ts932px-linux`.

## Mission & Ethos

1. **Open knowledge and open tooling first.** The code and reference images are secondary to the documented hardware truth, failure modes, and reproducible verification loops in `knowledge/`. Write down *why* a workaround exists and what failed so any human or agent can reproduce or rebuild it independently.
2. **Keep this repo generic and public-safe.** Never commit private IPs, hostnames, domains, SSH keys, disk serials, MAC addresses, or site-specific app configs. Keep site config in external overlays (`KEYS`, `OVERLAY_INSTALL`, `OVERLAY_DIR`). Run `./tools/ts-leak-check` before every commit.

## Safety & Hands-Off Bring-Up Principles

3. **Never touch a device with unbacked-up data.** Before starting bring-up or destructive storage work, verify all data is backed up off-device and the owner explicitly accepts the risk of data loss or bricking.
4. **Test in QEMU before touching hardware.** Before deploying any kernel, initramfs, stage-1, or rootfs change:
   - Build cleanly and verify artifact hashes (`MANIFEST`, `RELEASE`, `SHA256SUMS`).
   - Run the QEMU suites (`tests/run-qemu-ab.sh`, `recovery/test-stage1-qemu.sh`), including `BAD_INIT=1` fallback tests.
   - Keep the fallback A/B slot intact and bootable; never overwrite the running or only good slot.
5. **Every remote experiment must be self-returning.**
   - Keep the SP805 hardware watchdog armed (`wdt_rearm=1`, ~17.2 s) and use `kexec -i` so purgatory hashing cannot outlast the watchdog.
   - Never power off a remote box (`qnap_mcu.allow_poweroff=0` by default; never send MCU `@C0`).
   - Preserve crash evidence across resets (`ramoops`, `kdump`, breadcrumb shim, netconsole) so no serial cable is required for routine debugging.
   - Wait for `/run/ts-health.state` = `healthy` (uptime >= 90 s) before starting another jump on a trial slot.
6. **Preserve bootloader-trained hardware state across kexec.** When jumping from stock QTS, keep `pcie_keep=1` (skip QTS's `PERST#` reset) and silence every GICv3 wake source (Group 1, SPIs/timers, and per-core redistributor SGIs/PPIs) before PSCI `CPU_OFF`. See `knowledge/kexec-from-vendor-kernel.md`.
7. **Explicit human gates for irreversible actions.** Agents may autonomously build, run QEMU tests, run self-returning kexec trials, and run soak tests. Writing to NAND/SPI flash, modifying U-Boot environment, or cutting over live storage requires explicit human approval and a verified recovery path (TFTP recovery / stock way back) first.

## Kernel, ZFS & Build Discipline

8. **Reproducibility first.** Pin every upstream source, Debian snapshot, and package hash in `inputs.lock` and `image/debian.lock`. Verify byte-for-byte reproducibility with `./tools/ts-repro-check`.
9. **Small, single-purpose kernel patches.** Keep `kernel/patches/` cleanly separated by hardware subsystem so rebasing onto the next mainline Linux release is mechanical and auditable. Build OpenZFS against the exact kernel tree and bundle both into the immutable EROFS image so they never drift.
10. **Record dead ends and hardware truth.** Whenever a hardware quirk, register behavior, or refuted hypothesis is discovered, add it to `knowledge/lessons-learned.md` or `knowledge/dead-ends.md` so future agents never repeat the same dead end. Never run `/dev/mem` sweeps on undocumented PBS registers or `drivers_probe` on a dead `pcie-al` link.
