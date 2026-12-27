# TS-932PX Open Knowledge Base

Everything in this directory is dedicated to the public domain under **CC0-1.0**. Use it directly, feed it to an AI agent, or build your own OS stack from scratch on your own hardware.

## Documents

1. **[Hardware Map](hardware-map.md)** — Complete subsystem map of the QNAP TS-932PX (Annapurna Labs AL324), device tree reconciliation, and hardware quirks discovered against QTS 4.2.
2. **[Boot & Recovery Architecture](boot-and-recovery.md)** — From stock QTS kexec bring-up to native U-Boot stage-1 boot, immutable A/B EROFS slots, watchdog fallback, and TFTP recovery.
3. **[ZFS on the TS-932PX](zfs-on-ts932px.md)** — Running OpenZFS natively on mainline Linux with ARMv8 crypto acceleration, 16 GB non-ECC tuning, and failure-drill methodology.
4. **[Hands-Off Agent Bring-Up Playbook](agent-bringup-playbook.md)** — How an AI agent safely develops, tests, and deploys kernel and OS changes remotely with minimal physical intervention.
5. **[Lessons Learned](lessons-learned.md)** — Hard-won hardware, SP805, kexec/GICv3, PCIe, MCU, kdump/ramoops, BusyBox, and Debian extract-build facts.
6. **[Dead Ends](dead-ends.md)** — Approaches we tested that failed or were refuted, so nobody repeats them.
7. **[Key Engineering Decisions](decisions.md)** — Core architectural choices and why each was made.
8. **[U-Boot, SPI & NAND](uboot-and-nand.md)** — SPI TOC, 512 MB NAND layout, `bootm` constraints, DTB shim, and button-triggered TFTP recovery.
9. **[Safe, Reproducible Builds](reproducible-builds.md)** — Input pinning (`inputs.lock`, `debian.lock`), EROFS build pipeline, site overlays, and verification gates.
10. **[Jumping from a Vendor Kernel (`kexec-mod`)](kexec-from-vendor-kernel.md)** — Why we needed an out-of-tree kexec module and the five hardware/firmware principles that make zero-flash-write remote bring-up work.

## Deep-Dive References in This Repo

- `../kernel/VENDOR-DIFF-AUDIT.md` — Detailed diff audit between QNAP's QTS 4.2 kernel and upstream mainline Linux.
- `../kernel/README.md` — Patch series rationale and kernel rebase guide.
- `../zfs-accel/README.md` — OpenZFS ARMv8 NEON/crypto acceleration notes and benchmarks.
