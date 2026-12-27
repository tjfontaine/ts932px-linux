# Replacing QTS on a QNAP TS-932PX

*Note: This document, like much of the work in this repository, was written with AI. The hardware findings, build pipelines, and test results are real and were verified on the physical NAS.*

## What we did and why

I have a QNAP TS-932PX. The hardware is decent for a home NAS: four ARM Cortex-A57 cores, 16 GB of DDR4, nine SATA bays (five 3.5-inch HDD bays and four 2.5-inch SSD bays), two 10GbE SFP+ ports, and two 2.5GbE ports. The problem is the software. QTS runs on a heavily patched Linux 4.2.8 vendor kernel and locks you into QNAP's stack.

I wanted to replace QTS completely with my own software stack and an upstream mainline Linux kernel (7.x). Specifically, I wanted:

- An upstream mainline kernel with every piece of hardware from QTS working (all nine SATA bays, both 10GbE SFP+ ports, both 2.5GbE ports, the fan/LED MCU, the SP805 hardware watchdog, and raw NAND access).
- A patch series structured so an AI agent can keep the kernel up to date on new mainline releases without reverse engineering the board from scratch each time.
- Native OpenZFS running at speed, built against the exact kernel in the image.
- An immutable A/B root filesystem so updates are atomic and a broken boot falls back automatically.
- A safe, reproducible way to build and verify images before they touch hardware.
- A workflow where the agent could get the box from stock QTS to native Linux largely hands off, without me sitting in front of the NAS with a serial cable.

Across the entire bring-up, I only had to walk over and manually reset the box a couple of times.

## Why this is published as CC0

Most embedded Linux ports publish a forked kernel tree or a prebuilt image. A year later the kernel is stale, the maintainer moves on, and the next person with the same hardware has to rediscover the same quirks.

I wanted to treat this repo differently. The artifacts and scripts are here, and you can use them directly if you want, but the main point of publishing this is open knowledge and open tooling. The hardware map, the U-Boot disassembly notes, the dead ends, the QEMU test rigs, and the agent runbooks are the durable parts.

Everything we wrote is dedicated to the public domain under CC0-1.0 (patches against upstream Linux and OpenZFS keep their upstream licenses). It is your hardware. I do not care what you do with the knowledge. If you or your agent take the hardware notes in `knowledge/` and build a completely different OS stack without touching a line of my code, that is the exact outcome I want.

## Starting conditions

Two things made hands-off experimentation possible before we ran a single command:

1. I backed up every byte of data off the NAS, triple-checked the backups, and deleted the QTS storage pool. Nothing irreplaceable was on the box.
2. I went in comfortable with losing everything on the device, and accepting that a bad experiment could brick it. Without that mindset, you end up gatekeeping every boot and never get a fast feedback loop.

The hardware I started with was five 4 TB HDDs (four on the SoC AHCI controller and bay 5 on the PCIe ASM1062), two 1 TB SATA SSDs, 16 GB of non-ECC RAM, and no serial console. I kept both a 10GbE SFP+ port and a 2.5GbE RJ45 port cabled from day one. Having two NICs on separate drivers (`al_eth` and `r8169`) saved remote access when the 10G port flaked during early bring-up.

## How the bring-up worked

### Jumping from QTS without writing flash

Stock QTS 4.2.8 has no `CONFIG_KEXEC`, no CPU hotplug, and uses 64 KB pages. Flashing an untested mainline kernel to NAND without serial access is a fast way to end up with a silent box. Instead, we ported an out-of-tree `kexec-mod` module to QTS 4.2.8 so we could boot mainline kernels straight from RAM. If anything went wrong, a reset or power cycle returned to stock QTS.

Getting `kexec` to work reliably on this board taught us a few hard lessons that are now documented in `knowledge/kexec-from-vendor-kernel.md`:

- The SP805 hardware watchdog runs on a 500 MHz clock, which gives 17.2 seconds from the last reload to a hardware reset. We re-arm it right before jumping so a wedged kernel resets itself back to QTS. Because purgatory's SHA-256 check runs with caches off and takes minutes, `kexec -i` is mandatory.
- QTS's restart path holds PCIe `PERST#` (GPIO 38) low for five seconds. Once those external PCIe links drop, mainline Linux cannot retrain them because U-Boot's SerDes init is unavailable. Instead of trying to retrain them, `kexec-mod` patches `al_nas_do_pcie_reset()` to `RET` so the trained links survive the jump.
- Because QTS has no CPU hotplug, it keeps sending IPIs to parked secondary cores. On GICv3, a pending interrupt wakes a powered-off core, which then executes garbage in memory the new kernel has already overwritten. Each secondary core has to disable and clear its own SGIs and PPIs at its own GICv3 redistributor before calling PSCI `CPU_OFF`.
- Without serial, we relied on `ramoops` in reserved memory (0 to 64 MB), a tiny assembly shim that writes a breadcrumb before entering the kernel, and switch link-flap logs.

### Mainline kernel parity and ZFS

We audited QNAP's 4.2.8 tree against mainline and broke the delta into small, single-purpose patches in `kernel/patches/`. That covers the PCIe layout and 128-byte Max Read Request Size cap (the Alpine root port hangs on larger reads), SATA staggered spin-up, `al_eth` SFP I2C numbering and DMA coherency, `qnap-mcu` fan control (while never sending `@C0`, which powers the box off), SP805 pretimeout into kdump, and `al_nand`.

OpenZFS is compiled against the exact kernel tree and bundled into the root image so the kernel and ZFS modules never drift apart. We also tested ARMv8 crypto/NEON acceleration for native encryption and ran failure drills (degraded resilver, `zinject` corruption and scrub repair, watchdog-reset import, and 10G throughput soaks) before trusting the pool.

### Immutable A/B root and reproducible builds

Every upstream tarball, Debian snapshot, and package hash is pinned in `inputs.lock` and `image/debian.lock`. `image/build-image.sh` builds a read-only EROFS root image containing the userspace, kernel, DTB, initramfs, and ZFS modules versioned together. `tools/ts-repro-check` verifies that two clean builds produce identical bytes.

The image installs to one of two 4 GB slots (`ts-sys-a` or `ts-sys-b`) on the SSD, with a small `ts-boot` ext4 partition holding `slot.env` and a separate `ts-state` partition for host keys, logs, and crash dumps. Updates write the inactive slot and mark it for trial. On boot, `ts-health` checks `ts-status`, Dropbear, and `fand` starting at 90 seconds of uptime before marking the slot good. If a trial fails or hangs, the watchdog resets the box and the bootloader falls back to the last good slot.

Before any image touches hardware, we boot it under QEMU (`tests/run-qemu-ab.sh` and `recovery/test-stage1-qemu.sh`), including a deliberately broken `BAD_INIT=1` build to prove fallback works.

### Cutting QTS out of the boot chain

Disassembling U-Boot from a read-only SPI dump showed that `bootm` has no signature check on NAND images, and that SPI flash (U-Boot, the recovery script, and the environment) is never written by QNAP's button-triggered TFTP recovery. That meant we could put a minimal mainline stage-1 kernel with an appended DTB shim into NAND, have U-Boot boot it directly at EL2 (which also unlocks KVM), and have stage-1 read the same `ts-boot:/slot.env` to kexec into the active A/B slot. If anything ever goes sideways, holding the front button still triggers TFTP recovery over SFP+ to either our recovery image or stock QTS.

## Where to look in this repo

- `knowledge/` holds the hardware map, U-Boot/NAND notes, `kexec-mod` principles, ZFS notes, lessons learned, and dead ends.
- `AGENTS.md` has the operating rules for agents maintaining or rebasing the stack.
- `kernel/`, `image/`, `recovery/`, `tools/`, and `tests/` contain the reference implementation.
