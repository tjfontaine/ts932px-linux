# ts932px-linux

**Open knowledge and open tooling for running upstream mainline Linux + native ZFS + an immutable A/B root OS on the QNAP TS-932PX (Annapurna Labs AL324, ARM64).**

This repository is not primarily about distributing prebuilt firmware blobs. It is a **reproducible knowledge base and agent-maintainable toolkit** so any owner (or their AI agent) can understand the hardware, rebase onto the next mainline kernel, verify every subsystem safely, and run their own stack on their own hardware without QTS.

## Goals

1. **Replace QTS completely** — native U-Boot boot into our own Linux stack, with QTS out of the boot chain.
2. **Run upstream mainline Linux** — clean, small, single-purpose patch series over mainline (7.x), not a frozen vendor fork.
3. **Agent-maintainable kernel updates** — pinned inputs (`inputs.lock`), reproducible builds, and automated QEMU/hardware verification so an agent can keep the kernel current.
4. **Full hardware parity** — PCIe layout, SATA + ASM1062, 10G SFP+ and 2.5G RTL8125, I2C, GPIO LEDs, MCU fan/power-recovery control, SP805 watchdog, and reserved memory / ramoops.
5. **Native ZFS at speed** — OpenZFS built against mainline with ARMv8 crypto acceleration and failure-tested on the box.
6. **Immutable A/B root OS** — read-only EROFS root image, separated writable state, try-once bootcounting, and automatic watchdog fallback.
7. **Safe, reproducible builds** — hermetic, byte-for-byte reproducible images verified under QEMU before touching a live slot.
8. **Largely hands-off bring-up** — designed so an agent can test remotely via self-returning kexec jumps, ramoops crash capture, and QEMU rigs without someone sitting in front of the NAS.

## Repository Layout

- `NARRATIVE.md` — The story of what we built, why it's CC0, and how we got from stock QTS to mainline Linux largely hands off.
- `knowledge/` — Hardware maps, vendor-diff audits, boot/recovery architecture, ZFS notes, dead ends, and the hands-off agent bring-up playbook (**the primary deliverable**).
- `kernel/` — Mainline kernel config, device tree (`qnap-ts932px.dts`), ordered patch series, and build scripts.
- `initramfs/` — Minimal boot/recovery initramfs, `fand` fan daemon, and crash-dump capture.
- `recovery/` — Native U-Boot stage-1 shim, recovery image builder, SP805 watchdog emulator, TFTP server, and QEMU recovery tests.
- `kexec-mod-qts42/` — Optional QTS 4.2 kexec bridge for hands-off bring-up from stock QTS.
- `image/` — Immutable A/B EROFS rootfs builder (`build-image.sh`), OpenZFS builder (`build-zfs.sh`), `debian.lock`, and `system.toml` manifest.
- `tools/` — Hardware probes, MCU/fan control, soak/benchmark tools, input pinning (`ts-inputs`), and reproducibility checks (`ts-repro-check`).
- `tests/` — Automated QEMU A/B boot, slot-switching, and verification tests.
- `examples/` — Generic Prometheus alert rules and OS rootfs hooks.

## License

All knowledge, documentation, build scripts, and tooling are dedicated to the public domain under **CC0-1.0** (see `LICENSE`). Patches modifying upstream GPL/CDDL projects (such as the Linux kernel or OpenZFS) remain under their respective upstream licenses.
