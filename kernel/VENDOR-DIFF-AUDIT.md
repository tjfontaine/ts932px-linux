# QNAP 4.2.8 vendor diff audit (TS-932PX) against the 7.3.8 port

Date: 2026-12-07. Scope: every change QNAP's GPL tree (`GPL_QTS/src/linux-4.2`) makes to vanilla
Linux 4.2.8, checked against this directory's patch series (0001-0017), `qnap-ts932px.dts` and
`qnap_ts932px.config`. What counts as compiled comes from the running QTS kernel's config
(`running-config.gz`: arm64, `ARCH_ALPINE=y`, `MACH_QNAPTS=y`, 64K pages, VA_BITS 42, HZ=100,
PREEMPT_NONE, no CPU_IDLE, CPU_FREQ or HOTPLUG_CPU).

Method: vanilla 4.2.8 tarball diffed file by file against the vendor tree. Generated files,
`.orig`/`.rej` files, whitespace-only changes and other architectures (except arm `mach-alpine`) were
dropped. Each remaining source file was resolved through its Kbuild `obj-$(CONFIG_...)` line against
the running config. The arm64 `arm64-obj-y` indirection and the not-built `mach-`/`plat-`
`marvell`/`realtek` directories were corrected by hand. Working files are in
`/var/tmp/qnap-diff-audit/` on the agent host, outside the repo.
Everything here comes from reading source and configs. Nothing was run on the NAS.

## Prioritized gaps (hardware-relevant items the port lacks or changes)

| # | Item | Status in port | Impact | Suggested action |
| --- | --- | --- | --- | --- |
| 1 | **PCIe reset on reboot.** `kernel/reboot.c` calls `al_nas_do_pcie_reset()` after `device_shutdown()`: drives GPIO 38 (gpio4 block, pin 6; U-Boot's board config sets it as an output, high) low, waits 5 s, then restarts. It resets the external PCIe devices (bay-5 ASMedia AHCI, ASM1806 switch, both RTL8125 NICs, the Etron xHCI). | **Missing.** The DTS has no pl061 GPIO nodes at all; the sp805 restart only resets the SoC. | High for warm reboots and kexec. Without PERST#, devices behind port 1 can come back still holding their old state. That is a plausible cause of "disk/NIC missing after reboot". Cold boots are not affected. | Add the four pl061 nodes from the vendor DT. Then either a `gpio-restart` node (active-low, priority above sp805, `open-source`/delay tuned) or a reboot notifier. Until then, test with power-cycles, not `reboot`. |
| 2 | **al_eth adaptive interrupt moderation.** Vendor `al_eth.c`: `#ifdef CONFIG_ARCH_ALPINE` -> `AL_ETH_DEFAULT_ADAPTIVE_INT_MODERATION AL_FALSE`. | **Silently changed.** Patch 0005 (al_eth-standalone) hard-codes `AL_TRUE`; patch 0016 does not touch it, and the README does not mention it. | Medium. Throughput and latency differ from QTS, and it may explain low RX rates seen on 5.x/6.x. | Boot with `al_eth.adaptive_int_moderation=0` (or set the default to `AL_FALSE` in the port) and record it in the README's al_eth table. |
| 3 | **libata speed-down disabled on Alpine.** Vendor `libata-core.c` wraps `sata_set_spd()` in `#if !defined(CONFIG_ARCH_ALPINE)`, for **every** controller, so QTS never slows a link down after errors. QNAP also adds burst/bit-error bookkeeping, `target = 3` (6 Gbps) when no limit is set, and an SControl 0x304/0x300 reset for offline links. | **Deliberately not carried** (README, staggered spin-up section). Mainline EH will step a link down to 3.0/1.5 Gbps after errors. Patch 14's 6 Gbps loop then steps aside because the link has a limit. | Medium, a silent behaviour change. A marginal bay that QTS keeps at 6 Gbps can be slowed down under 7.3, so performance differs. That is safer for data, but it makes the comparison against QTS unfair. | Keep as is. During test boots, watch `dmesg` for "limiting SATA link speed" and compare `/sys/class/ata_link/*/sata_spd` against QTS. |
| 4 | **USB early handoff skipped.** Vendor `pci-quirks.c`: `quirk_usb_early_handoff()` returns at once on `ARCH_ALPINE`. | **Changed.** Mainline runs the BIOS-handoff and xHCI-halt code on the Etron EJ188 (patch 15 puts it on port 1, `xhci-pci=y`). | Low to medium. There is no BIOS, so the handoff normally finds nothing. But a slow or hung xHCI halt adds boot delay, and U-Boot may have left the controller running. | If boot stalls at the Etron, try `usbcore.nousb` to isolate it. Then consider a quirk or `pci=noearly`-style skip for 1b6f:7052. |
| 5 | **Bay LEDs on SoC GPIOs.** The vendor DT has `annapurna-labs,al-sata-sw-leds`: 8 GPIO-driven activity/presence LEDs (gpio4 pins 1,2,4,5; gpio2 pins 6,7; gpio3 pins 0,1) for the AHCI functions at 00:08 and 00:09, handled by QNAP's libahci hooks. | **Missing** (no pl061 nodes, no driver). | Cosmetic, but **contradicts the plan doc**: `docs/hosts/qnap-linux-plan.md` says bay LEDs are "I2C chip at 0x18 behind a PCA9543 mux". The 0x18 `pic,722A` part may drive other LEDs (fault or locate), but bay activity on QTS is GPIO. | When the pl061 nodes go in (gap 1), add `gpio-leds` with the `disk-activity`/`ata*` triggers. Correct the plan doc. |
| 6 | **DMA/IO coherency.** QTS arm64 has **no `al-ccu` driver**. The only `"al,alpine-ccu"` match is the arm32 `mach-alpine` code, which arm64 does not build. Coherency on QTS comes from: firmware/U-Boot programming the CCU; `dma-coherent` on the PCIe hosts in the vendor DT; `pci-internal-alpine`'s bus-0 notifier, which sets the unit-adapter AXI attribute registers (0x110 \|= 0x3, copied to 0x130/0x150/0x170 for slot < 6, `APP_CONTROL` 0x220 low 16 bits = 0x3ff); and `pci-external-alpine` calling `al_pcie_port_snoop_config()` (AXI ARCTL/AWCTL snoop bits 26/27). | Port is **non-coherent** throughout. That is safe, with no CCU driver needed, but the README's explanation is wrong (see contradictions). | Performance only. Correctness is fine as long as nothing is marked `dma-coherent` while snooping is off. Never add `dma-coherent` without also doing the adapter/snoop writes. | Read-only check on QTS: CCU registers at SoC base +0x4000/+0x5000 (vendor `io_coherency`) read 1 if U-Boot enabled snooping. If so, porting the notifier's writes plus `dma-coherent` is a later performance item. |
| 7 | **RTC kept in local time.** `kernel/time/ntp.c` disables `sync_cmos_clock` under `MACH_QNAPTS`, so the kernel never writes the RTC; QTS userspace keeps it in local time. | **Changed.** The port's fragment sets `RTC_HCTOSYS=y` and leaves `RTC_SYSTOHC` at its Kconfig default (y). An NTP-synced 7.3 boot will write UTC to the DS1337 every 11 minutes. | Low, but it could surprise someone. After a 7.3 test boot, QTS comes up 8 hours off (PT) until its own NTP fixes it, and scheduled jobs can fire at the wrong time. | Set `# CONFIG_RTC_SYSTOHC is not set` in the fragment, or run the test userspace with `LOCAL` in `/etc/adjtime` and no `hwclock --systohc`. |
| 8 | **QNAP md superblock extensions.** `md_p.h` adds `MD_SB_QNAP_RESCUE` (9) and `MD_SB_IN_MEM_BITMAP` (10). `md.c` writes non-standard `dev_roles` (0xff01 + raid_disk) for "QNAP_rescue" members, and adds BBM/TRIM qflags and in-memory bitmaps. | **Not applicable / not ported** (class B). Mainline md does not know these values. | High for data safety, low for the kernel itself. Mainline mdadm/md may treat a rescue-flagged member as faulty or spare, or rewrite the superblock without QNAP's bits. | Keep the rule: test boots must not auto-assemble or write the QTS arrays (no `md_mod` autodetect, `AUTO -all` in mdadm.conf, assemble read-only only by hand). |
| 9 | **RAID5/6 parity offload.** `ASYNC_TX_DMA=y` with `al_dma` (XOR, PQ, PQ-validate, memcpy) offloads md parity to the SoC's RAID engine. | **Missing** (no `al_dma` in mainline or the port). | Performance only. Parity runs on the A57 NEON code in 7.3. | Defer; measure md resync and write rates first. |
| 10 | **64K -> 4K pages.** QTS uses 64K pages. al_eth jumbo RX (MTU up to 9216) uses `netdev_alloc_frag()` with buffers larger than `PAGE_SIZE` under 4K. | **Changed** (4K pages, standard arm64). | Low to medium. Jumbo RX allocations can fail under memory fragmentation; at MTU 1500 nothing changes. | Test MTU 9000 under load if jumbo frames are ever wanted; otherwise stay at 1500. |
| 11 | **Default PCI DMA mask.** Vendor `drivers/pci/probe.c` sets the default DMA mask to the physical address mask on Alpine. | Mainline default (32-bit until the driver sets it). | Performance only (bounce buffers for drivers that never set a mask). | None. |
| 12 | **Minor/irrelevant:** QNAP 1G MDIO frequency 0xff8c (1G MAC, disabled here); al_eth stop retries and persistent ring info (README lists them); at803x SmartEEE disable (no AR803x PHY on SFP+); i2c-designware raw SCL counts (ss 0x855/0xb0b, fs 0x19d/0x320, about what mainline computes from the clock); SPI NOR/m25p80/cmdlinepart changes (loader/env; the plan says never touch SPI); `al_mc_edac` (no ECC fitted); `al_crypto` (not compiled in QTS either); `memmap=2M$...` carve-out (not supported on mainline arm64; ramoops uses a DT reserved-memory node instead, so covered). | n/a | none | none |

### Covered or equivalent

- **Alpine MSI-X** (`irq-alpine-msi.c`): same compose address (base + BIT(16), hwirq << 3), SPI 161
  with 158 vectors. Patch 1 makes the mainline driver probe. The GIC, irqdomain and platform-MSI
  changes are 4.x backports (class C) that mainline already contains.
- **SoC AHCI** (`ahci_alpine.c`, `ahci.c`, `libahci.c`): `ahci_alpine` binds 1c36:0031 (patch 3
  makes mainline `ahci` return -ENODEV for `board_ahci_al`). MSI-X uses group B, entries 3 + port,
  clear cause then unmask, as the vendor does. Staggered spin-up (`ahci.alpine_sss=1` in the QTS
  command line) is in patch 14. Its FLR saves and restores the same unit-adapter register list as
  the vendor. Differences are documented in the README (no listen mode for empty ports, the speed
  limit, see gap 3).
- **PCIe hosts**: mainline `pcie-al` and the vendor `pci-external-alpine` both rely on U-Boot link
  training and use target-bus config access. The bus-0 PFs on the internal bus need no driver.
- **Thermal**: `al_thermal` ported (patches 4/7); plain millidegrees, as the README says.
- **Reboot**: the vendor `alpine-reboot` only writes the watchdog LOAD_MIN with RESET_ENABLE. The
  mainline `sp805_wdt` restart handler does the same (apart from gap 1).
- **al_eth**: same driver version; the QNAP DA SerDes TX values, MSI-X fallback, I2C bus numbering
  and ethtool are covered by patches 16/17. Gap 2 is the one silent difference.
- **CPU errata**: QTS's extra errata entries are A53-only. The port's fragment enables the A57 ones
  (832075, 1319367, 1742098).
- **RTC drivers**: the vendor `rtc-ds1307` changes are local-time/QNAP-tool hooks (see gap 7);
  `rtc-rx8010` is in mainline, and the port leaves the node disabled, matching the board.
- **arm64 kernel/mm** (`head.S`, `mmu.c`, `cache.S`, `flush.c`, `dma-mapping.c`, `ioremap.c`,
  `bitops.S`, atomic prefetch, `L1_CACHE_SHIFT=7`): backports of 4.3-4.9 upstream work, all in 7.3.
  `arch/arm64/mm/init.c` (class A) only handles the `memmap=` reservation (gap 12).

## Contradictions with the README and plan

1. **README, "Still unknown", I/O coherency**: says "QNAP's kernel also turns coherency on through a
   CCU driver (`al-ccu`, `io_coherency = <1>`) that mainline lacks". The QTS **arm64** kernel has no
   such driver: `al,alpine-ccu` is matched only by arm32 `mach-alpine`, which is not built. The
   vendor DT node is inert on QTS too. Coherency there comes from U-Boot plus the PCIe drivers'
   adapter/snoop register writes (gap 6). The conclusion (leave it non-coherent) still stands.
2. **Plan doc, hardware table**: "Bay LEDs: I2C chip at 0x18 behind a PCA9543 mux; no driver;
   cosmetic." Bay activity/presence LEDs on QTS are 8 SoC GPIOs (`al-sata-sw-leds`, gap 5). The
   README's DT table already corrects the address (0x18 on the root bus, not behind the mux), but
   not what drives the LEDs.
3. **README, al_eth "Not taken over"** lists the QNAP differences but misses the
   adaptive-moderation default (gap 2), which is a behaviour change, not a QNAP tooling extra.
4. **README, Watchdog/restart row**: "replaces delroth's `alpine-reboot`". True for the SoC reset,
   but QTS's restart path also pulses PCIe reset through GPIO 38 (gap 1). The README does not
   mention it.
5. **Config fragment and RTC**: nothing in the README notes that QTS keeps the RTC in local time.
   With `RTC_SYSTOHC` at its default, the port changes the RTC's contents (gap 7).

Items the README already handles that the audit confirms: the global `sata_set_spd` disable is
documented as deliberately not carried (README, staggered spin-up section). That is correct, and
it is listed as gap 3 only because it is a silent difference at runtime.

## Counts

| | Files |
| --- | --- |
| Raw differences | 12761 added, 1184 modified, 2 removed, 6 whitespace-only |
| Dropped | 1432 generated (1297 under `include/config`), 48 other-arch, 6 whitespace |
| Kept | **12467** (11327 added, 1138 modified, 2 removed) |
| Compiled `.c`/`.S` in QTS's config | 477 (+8 unresolved) |
| Source not compiled | 6087 |
| Headers | 4559 |
| Other (docs, Kconfig, Makefiles, DTS) | 1336 |

Bulk of the not-compiled code: GPU trees (`drm_amd` 2653, `drm_intel` 2573, `drm_intel_15928` 2127,
`gpu/arm` 183), Intel sound (1849), Realtek/Marvell SoC support (`soc/realtek` 286, arm64 Marvell
and Realtek DTS 101), and other-vendor Ethernet drivers.

Compiled files by class: **A (hardware) 74, B (QNAP product feature) 324, C (generic backport)
79, other-platform 8.** The other-platform files are `mach-marvell`, `mach-realtek`, `plat-*`,
`irq-mvebu-sei`, `ohci-rtk` and `xhci-mvebu`. The resolver marks them as compiled, but they are not
built (`ARCH_MVEBU` and `RTD129X` are unset).

## Full classified inventory

### Class A: hardware support (74 compiled files)

| Area | Files | Port status |
| --- | --- | --- |
| Alpine HAL (`drivers/soc/alpine/`, 22 compiled of 44) | `al_hal_{ddr,exports,iofic,m2m_udma,pbs_utils,pcie,pcie_interrupts,serdes_hssp,sgpo,ssm,sys_fabric_utils,udma_config,udma_debug,udma_fast,udma_iofic,udma_main,unit_adapter}.c`, `al_init_sys_fabric.c`, `al_serdes.c`, `alpine_fabric.c`, `alpine_group_lm.c`, `alpine_serdes.c` | Partly. The parts al_eth/al_nand/al_thermal need are bundled into those drivers. The fabric/IOFIC/SerDes init is done by U-Boot and mainline. The unit-adapter coherency writes are not ported (gap 6). |
| PCIe (`pci-internal-alpine.c`, `pci-external-alpine.c`, `drivers/pci/probe.c`) | 3 | Covered by mainline `pcie-al` + ECAM, except snoop config (gap 6) and the DMA mask (gap 11). |
| MSI (`irq-alpine-msi.c`) | 1 | Covered (patch 1). |
| SATA (`ahci_alpine.c`, `ahci.c`, `libahci.c`, `libata-core.c`) | 4 | Covered (patches 3/14), except the speed-down disable (gap 3) and the GPIO LED hooks (gap 5). |
| DMA/RAID engine (`drivers/dma/al/`, 13 files incl. `al_hal_ssm_raid.c`) | 13 | Missing (gap 9). |
| Ethernet (`drivers/net/ethernet/al/`, 9 files) + `at803x.c` | 10 | Covered (patches 5/8/16/17), except gap 2. at803x not relevant. |
| Thermal (`drivers/thermal/al/`) | 2 | Covered (patches 4/7). |
| NAND (`drivers/mtd/nand/al/`) | 3 | Ported (patches 6/9), DT node disabled. |
| SPI NOR / MTD (`m25p80.c`, `spi-nor.c`, `cmdlinepart.c`, `spi-dw.c`, `spi-dw-mmio.c`) | 5 | Not needed (SPI is never touched). |
| GPIO (`gpio-pl061.c`, `gpiolib-legacy.c`) | 2 | Missing: no pl061 nodes (gaps 1, 5). |
| I2C (`i2c-designware-platdrv.c`) | 1 | Covered (mainline timing equivalent). |
| RTC (`rtc-ds1307.c`, `rtc-rx8010.c`), `kernel/time/ntp.c` | 3 | Drivers covered; local-time behaviour changed (gap 7). |
| Reboot (`alpine-reboot.c`, `kernel/reboot.c`) | 2 | SoC reset covered by sp805; PCIe reset missing (gap 1). |
| EDAC (`al_mc_edac.c`) | 1 | Not needed (no ECC). |
| USB (`pci-quirks.c`) | 1 | Changed (gap 4). |
| arm64 `mm/init.c` | 1 | `memmap=` carve-out; ramoops via DT instead (covered). |

### Class C: generic backports (79 compiled files)

All are upstream code from 4.3 to roughly 4.9 that QNAP or Annapurna pulled in for the Alpine
v2 bring-up. Every one of them is in 7.3, superseded or merged. Nothing to port.

- arm64: `kernel/head.S`, `kernel/vmlinux.lds.S`, `lib/bitops.S`, `mm/{cache.S,dma-mapping.c,flush.c,ioremap.c,mmu.c}`
  (plus `entry.S`, `cpu_ops.c`, which the resolver missed)
- IRQ/MSI: `drivers/irqchip/irq-gic{,-common,-v2m,-v3,-v3-its}.c`, `kernel/irq/{chip,irqdesc,irqdomain,manage,msi,proc}.c`,
  `drivers/base/platform-msi.c`, `drivers/pci/msi.c`
- PCI/OF: `drivers/pci/{ats,of,pci,pci-sysfs,remove}.c`, `drivers/of/{fdt,irq,of_mdio,of_pci,of_pci_irq,platform}.c`
- Driver core: `drivers/base/{class,core,cpu,dd,module,syscore}.c`, `drivers/base/power/{runtime,wakeirq}.c`
- Clocks: `drivers/clk/{clk-composite,clk-divider,clk-fixed-factor,clk-fixed-rate,clk-fractional-divider,clk-gpio-gate,clk-mux,clkdev}.c`
- async_tx: `crypto/async_tx/{async_memcpy,async_pq,async_raid6_recov,async_xor}.c` (needed by `al_dma`, gap 9)
- Misc: `drivers/block/nvme-core.c`, `drivers/dma-buf/fence.c`, `drivers/edac/edac_mc.c`, `drivers/gpio/gpiolib.c`,
  `drivers/mtd/{mtd_blkdevs,nand/nand_ids}.c`, `drivers/net/phy/{mdio_bus,phy,phy_device}.c`, `drivers/phy/phy-core.c`,
  `drivers/spi/spi.c`, `drivers/tty/serial/{8250/8250_dw,8250/8250_pci,of_serial}.c`, `kernel/events/core.c`,
  `kernel/time/timer.c`, `lib/{bitmap,iov_iter,radix-tree,show_mem,string}.c`,
  `mm/{debug,huge_memory,interval_tree,migrate,percpu,readahead}.c`

### Class B: QNAP product features (324 compiled files)

These are not needed for the hardware to work. They matter only where they change on-disk formats
or behaviour that a 7.3 boot could disturb (marked **data**). Only md, ata, scsi/sd, ntp, reboot and
`init`/`kernel` were read line by line. The other rows are summarized by directory, and their
"What" column is indicative only.

| Directory | Files | What |
| --- | --- | --- |
| `fs/` (core) | 28 | QNAP VFS hooks (ACL and file-event style changes) |
| `drivers/target`, `drivers/target/iscsi` | 26 + 18 | LIO extensions for QNAP iSCSI/VAAI (thin provisioning, ODX), "qlsm" hooks |
| `fs/ext4`, `fs/jbd2`, `fs/ext2`, `fs/ext3` | 24 + 6 + 5 + 4 | QNAP ext4 tweaks (quota/ACL/trim hooks). **data**: mount the QTS volumes read-only only. |
| `drivers/md`, `drivers/md/persistent-data` | 23 + 7 | `hal_event` reporting, QNAP rescue members, in-memory bitmap, BBM/TRIM, dm-thin changes for QNAP thin volumes. **data** (gap 8). |
| `fs/nfsd`, `fs/nfs`, `fs/cifs`, `net/sunrpc` | 12 + 3 + 8 + 3 | QNAP share/ACL hooks |
| `drivers/scsi`, `drivers/scsi/qla2xxx` | 11 + 3 | `sd` hal_event and disk-standby hooks, FC target |
| `fs/exfat` | 10 | QNAP-licensed exFAT (mainline has its own) |
| `drivers/net/ethernet` (non-al) | 9 | other NIC drivers' QNAP tweaks |
| `fs/proc`, `mm`, `kernel`, `kernel/sched`, `init` | 9 + 9 + 5 + 1 + 1 | `/proc/cpu/cpu_info`, OOM-kill policy, syscalls 450-454, `CMDLINE_EXTEND` (`ahci.alpine_sss=1 memmap=... ramoops...`), MCU boot buzzer (`kernel_booting_buzzer`, UART1) |
| `fs/{ecryptfs,fuse,overlayfs,pstore,ubifs,udf,fat,debugfs,quota}` | 5+5+5+4+2+2+1+1+1 | assorted QNAP features |
| `block`, `block/partitions` | 7 + 1 | QNAP I/O stats, partition handling |
| `drivers/ata` (non-alpine) | 5 | `libata-eh`/`libata-scsi` hal_event and standby hooks |
| `drivers/usb/{core,host,storage}` | 5 + 4 + 1 | QNAP USB naming and hotplug events |
| `net/{core,ipv4,ipv6,bridge,netfilter,sched,unix}` | 6+8+1+3+4+1+1 | QNAP network extras |
| `security`, `security/qlsm`, `security/keys` | 3 | QNAP LSM (`qlsm`) |
| Other (`drivers/{block,net/bonding,net/usb,tty,uio,qnap,input,cdrom,i2c,acpi,da_analyzer,pci}`, `crypto`, `lib`, `sound`) | about 20 | small QNAP hooks |

### Other-platform (8 compiled by name, actually not built)

`arch/arm64/mach-marvell/marvell.c`, `arch/arm64/mach-realtek/realtek.c`,
`arch/arm64/plat-marvell/{dev-softuart-3700,devs}.c`, `arch/arm64/plat-realtek/devs.c`,
`drivers/irqchip/irq-mvebu-sei.c`, `drivers/usb/host/ohci-rtk.c`, `drivers/usb/host/xhci-mvebu.c`.
