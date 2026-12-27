# QNAP TS-932PX Hardware Map

## Platform Summary
- **SoC:** Annapurna Labs Alpine v2 (AL324), 4x ARM Cortex-A57 (ARMv8-A with AES/SHA/PMULL crypto extensions)
- **RAM:** 16 GB DDR4 (non-ECC; single SO-DIMM slot)
- **Flash:** Raw NAND (Alpine `al_nand` controller) holding U-Boot, U-Boot env, and QTS firmware partitions
- **Storage Bays:** 9 bays total
  - 4x 3.5" SATA HDD bays on the SoC AHCI controller (`ahci_alpine`)
  - 1x 3.5" SATA HDD bay on a PCIe ASMedia ASM1062 controller
  - 4x 2.5" SATA SSD bays
- **Networking:**
  - 2x 10GbE SFP+ (`al_eth` Annapurna Labs Ethernet + I2C SFP cages)
  - 2x 2.5GbE RJ45 (Realtek RTL8125 over PCIe)
- **Management & Safety:**
  - Serial MCU (fan speed control, buzzer, power-recovery mode, chassis buttons/LEDs) — driven by `fand` and `tools/ts-mcu`
  - ARM SP805 hardware watchdog (with pretimeout interrupt wired on SPI 13)
  - GPIO LEDs and reset lines

## Key Mainline Reconciliation Findings
1. **Reserved Memory (0–64 MB):** QTS reserves the bottom 64 MB of RAM; keeping this reservation in `qnap-ts932px.dts` avoids collisions with firmware/bootloader state and gives a stable home for `ramoops` crash logs.
2. **PCIe Port Layout & Resets:** PCIe port topology and GPIO reset lines must match the vendor DTS so the ASM1062 SATA controller and RTL8125 NICs enumerate reliably across warm reboots and kexec jumps.
3. **SATA Staggered Spin-Up (`ahci_alpine`):** Mainline needs the QTS staggered spin-up workaround and selectable DMA coherency mode to prevent drive-init timeouts on cold boot.
4. **10G SFP+ (`al_eth`):** Requires explicit I2C bus numbering for the SFP cages, PHY access/teardown fixes, and disabling adaptive interrupt moderation by default for predictable throughput.
5. **Raw NAND (`al_nand`):** Mainline 7.x codeword/OOB layout requires the `al_nand` port patches to probe the flash chip cleanly for read-only dumps and U-Boot env inspection.
6. **GICv3 & kexec:** Jumping from QTS 4.2 requires masking GICv3 Group 1 and clearing/routing SPIs and SGIs on every core before handoff (`kexec-mod-qts42/`).
7. **KVM / EL2:** Native U-Boot boot enters Linux at EL2, enabling full KVM virtualization on the Cortex-A57 cores (verified with `tools/ts-kvm-check.c`).
