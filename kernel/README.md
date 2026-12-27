# Linux 7.3 for the QNAP TS-932PX

A patch series, board device tree and config fragment that build **Linux 7.3.8** (the latest
stable release on kernel.org when this was written, 2026-12-07) for the QNAP TS-932PX
(Annapurna Labs Alpine v2 AL-324, 4x Cortex-A57). Part of the plan in
[`docs/hosts/qnap-linux-plan.md`](../../../docs/hosts/qnap-linux-plan.md), Phase A step 1.

**Status: builds cleanly and is prepared for a first boot by kexec from QTS (see "First boot by kexec"); nothing has run on the hardware yet.** Every driver below is
"builds, untested on the TS-932PX". The device tree has been checked against the unit's own
(vendor) DTB; what that could not settle is marked `UNKNOWN` in the file and listed below.

## Files

| Path | What |
| --- | --- |
| `patches/` | `git format-patch` series against `v7.3.8` (stable tree, commit `5c98661699`) |
| `qnap-ts932px.dts` | the board device tree (also added by the series as `arch/arm64/boot/dts/amazon/qnap-ts932px.dts`) |
| `qnap_ts932px.config` | the board config fragment (also in the series as `arch/arm64/configs/qnap_ts932px.config`) |
| `build.sh` | clones `v7.3.8`, applies the series, configures, builds, packages; touches no device |

```
./build.sh                       # workdir /var/tmp/qnap-linux-port/repro, ~3 GB
INSTALL_DEPS=1 ./build.sh        # also apt-get the dependencies
```

Output in `<workdir>/out`: `Image`, `Image.gz`, `uImage` (gzip, load/entry `0x4200000`),
`dtbs/qnap-ts932px.dtb` (and `qnap-ts832x.dtb`), `modules-<release>.tar.xz`, the `.config`,
`System.map`, `SHA256SUMS`, and `BUILD-SUMMARY.txt` (warning counts per file).

## Sources

- **Pierre Bourdon's `linux-qnap-tsx32x`** (TS-832X, same SoC): branch `old-6.0.6` (known good) and
  `qnap-tsx32x` (rebased on 6.12.12, rolled back in May 2025; its only change after the rebase is
  `PCI_MSI_ARCH_FALLBACKS=y`, an attempt at the MSI-X failure explained below).
- His standalone drivers `al_eth-standalone` (`1a66c67`), `al_thermal-standalone` (`b55385e`),
  `al_nand-standalone` (`4fae763`), all from QNAP's 4.2.8 kernel. Imported **in tree**.
- **`mornepousse/liberate_nas_qnap-ts431p`** (Alpine v1, 6.12): the MSI-X device-tree fix and the
  al_eth C22 MDIO fix.
- **QNAP's 4.2.8 GPL kernel** (`/var/tmp/qnap-gpl/src/GPL_QTS/src/linux-4.2`) as the reference for
  `ahci_alpine`, the IOFIC handling and the NAND controller; QTS's `uImage` header for load addresses.

Commits keep Pierre Bourdon as author where the content is his; the import commits (4-6) are verbatim and
commits 7-9 are the forward-ports, so the 7.3 changes can be reviewed on their own (the
import commits alone do not build).

## The series

| # | Commit | Notes |
| --- | --- | --- |
| 1 | `arm64: dts: alpine-v2: make the MSI-X controller probe again` | **the 6.12 regression fix** (below) |
| 2 | `arm64: dts: alpine-v2: add I2C, watchdog, PBS, thermal, SerDes and external PCIe` | delroth; I2C and PCIe default disabled |
| 3 | `ata: add ahci_alpine ...` | delroth, ported; INTx fallback added |
| 4-6 | `import al_thermal` / `import al_eth` / `import al_nand` | verbatim, delroth |
| 7 | `thermal: alpine: port al_thermal to 7.3` | |
| 8 | `net: ethernet: amazon: al_eth: fix PHY access and teardown on 7.3` | |
| 9 | `mtd: rawnand: alpine: port al_nand to 7.3` | |
| 10 | `arm64: dts: amazon: add QNAP TS-832X` | delroth's board, for reference |
| 11 | `arm64: dts: amazon: add QNAP TS-932PX` | ours |
| 12 | `arm64: configs: add a QNAP TS-932PX config fragment` | |
| 13 | `arm64: dts: amazon: qnap-ts932px: reconcile with the vendor device tree` | 500 MHz sbclk, I2C layout, PCIe port 1, MSI SPI range |
| 14 | `ata: ahci_alpine: port the QTS staggered spin-up workaround (alpine_sss)` | `ahci_alpine.sss`, default on as in QTS (below) |
| 15 | `arm64: dts/config: qnap-ts932px: PCIe port layout from QTS lspci; xhci-pci built in` | switch on port 1; Etron xHCI |
| 16 | `net: al_eth: SFP+ path fixes from a review against QNAP's 4.2 driver` | QNAP DA TX settings, MSI-X fallback, ethtool (below) |
| 17 | `arm64: dts: amazon: qnap-ts932px: number the SFP+ I2C buses as QTS does` | `i2c0-2` aliases, mux channels |
| 18 | `net: al_eth: adaptive interrupt moderation off by default on Alpine, as QNAP` | audit gap 2 |
| 19 | `arm64: dts: amazon: qnap-ts932px: memory, GPIO, PCIe reset, bay LEDs, QTS ramoops layout` | audit gaps 1, 5; kexec readiness |
| 20 | `arm64: configs: qnap_ts932px: GPIO/LEDs/restart, RTL8125 firmware, pstore, RTC` | audit gap 7; logs without serial |
| 21-23 | DTS low 64 MB reserved; `ahci_alpine` PORTS_IMPL; pcie-al MRRS 128 | see the logbook |
| 24 | `mfd: qnap-mcu: add the TS-932PX; enable MCU fan control on it` | fan via upstream `qnap-mcu` + hwmon; config re-synced with what runs |

## What is ported, per driver

| Driver | Where | Config | Status |
| --- | --- | --- | --- |
| Alpine MSI-X (`irq-alpine-msi`) | mainline | `ALPINE_MSI=y` | mainline; **needed the DT fix** to probe at all |
| SoC AHCI, MSI-X (`ahci_alpine`) | `drivers/ata/` | `=y` | ported, builds, untested; QTS staggered spin-up workaround on by default |
| ASMedia AHCI 1b21:0625, bay 5 (`ahci`) | mainline | `=y` | mainline, untested here; external PCIe port 0, alone |
| RTL8125 2.5GbE x2 (`r8169`) | mainline | `=y` | mainline, untested here; behind the ASM1806 switch on external port 1 |
| Etron EJ188 xHCI 1b6f:7052 (`xhci-pci`) | mainline | `USB_XHCI_PCI=y` | mainline (Etron quirks are unconditional there); behind the switch on port 1; `usb-storage`, `uas` built in |
| 10GbE SFP+ (`al_eth`) | `drivers/net/ethernet/amazon/al_eth/` | `=y` | ported, builds, untested; QNAP DA TX settings; minimal ethtool |
| CPU thermal (`al_thermal`) | `drivers/thermal/alpine/` | `=y` | ported, builds, untested |
| NAND (`al_nand`) | `drivers/mtd/nand/raw/alpine/` | `=m` | ported; reads the chip since patch 0036 (read-only test 2026-12-12: ID 0x2c/0xac, partitions hash-identical to QTS dumps); write path untested; DT node disabled |
| External PCIe (`pcie-al`, DesignWare) | mainline | `PCIE_AL=y` | mainline, untested here |
| Watchdog + restart (`sp805_wdt`) | mainline | `=y` | mainline; replaces delroth's `alpine-reboot` for the SoC reset |
| PCIe reset on restart (`gpio-restart`, GPIO 38) | mainline | `POWER_RESET_GPIO_RESTART=y` | mainline; QTS's `al_nas_do_pcie_reset()` (below) |
| GPIO (`gpio-pl061`), 6 blocks | mainline | `=y` | mainline; nodes from the vendor DT |
| Bay LEDs (`leds-gpio`) | mainline | `=y` | mainline; 8 LEDs from the vendor `al-sata-sw-leds` node, no trigger |
| RTC DS1337 (`rtc-ds1307`), PCA9543 (`i2c-mux-pca954x`), DesignWare I2C | mainline | `=y` | mainline; RTC kept in local time as QTS does (`RTC_SYSTOHC` off) |
| Power-off | none | | **not implemented** (as on the TS-832X) |
| Fan, LEDs, buttons (QNAP MCU on ttyS1) | userspace | | no driver needed |

`al_nand` is a module, not built in as the brief asked: the NAND holds QTS's boot slots, so it
should only ever be loaded on purpose. Its probe keeps the bad block table in memory (no
`NAND_BBT_USE_FLASH`), so loading it does not write the flash.

## API changes handled (6.0/6.12 to 7.3)

- **MSI-X never came up after 6.0 (the "6.12 regression").** `al,alpine-msix` is an
  `IRQCHIP_DECLARE()` driver, so it is only initialised by `of_irq_init()`, which skips nodes without
  `interrupt-controller`. The YAML binding conversion dropped that property from `alpine-v2.dtsi`
  (between 6.0 and 6.12), so the MSI-X parent domain was never created and every device on the
  internal PCIe bus (SoC AHCI, al_eth) failed to get vectors. Pierre Bourdon's 6.12 attempt only
  turned on `PCI_MSI_ARCH_FALLBACKS`, which cannot help. The TS-431P port restored the property and
  confirmed the fix on Alpine v1. Patch 1 restores it and allows it in the binding. In 7.3 the driver
  has also been converted to the MSI-parent (`msi_lib`) model; that path is untested on this SoC.
  dtc warns `Missing '#interrupt-cells' in interrupt provider` for the node; expected, harmless.
- `ahci_alpine`: `pcim_iomap_regions_request_all()`/`pcim_iomap_table()` are gone; use
  `pcim_request_all_regions()` and `pcim_iomap()`. The per-port vector is now taken from the stored
  `msix_entry` (as QNAP's driver did) rather than `pci_irq_vector(dev, 3 + port)`. New: if MSI-X
  fails (or `ahci_alpine.use_msix=0`) it falls back to the legacy INTx that mainline `ahci` uses for
  this device (`board_ahci_al`), instead of failing the probe.
- `alpine-reboot` dropped: `sp805_wdt` has had a restart handler (priority 128, below PSCI's 129,
  the same arrangement delroth's 6.0.6 tree had) since 4.20.
- `al_thermal`: in-tree `thermal_hwmon.h` with `devm_thermal_add_hwmon_sysfs()`; removed a double
  unregister of the devm zone; **reports plain millidegrees** (QNAP returned `100000 + T` above
  100 C, which kept the 105 C critical trip from ever firing); PM ops macros.
- `al_eth`: added **Clause 22 MDIO hooks** (since 6.3 phylib does not fall back to the C45 ones, so
  1G PHYs were never found); fixed a **use-after-free** of the PHY device on every ifdown;
  `get_phy_device()` error handling. It otherwise compiled unchanged.
- `al_nand`: `onfi->async_timing_mode` is now `sdr_timing_modes`; `.remove` returns void; made its
  helpers static (global names like `nand_read_buff` collide when built in).
- DT: `pca9543` became `nxp,pca9543` with cell properties; generic node names; SP805 gets both clocks.

## Staggered spin-up (`ahci_alpine.sss`, patch 14)

QTS's kernel has `ahci.alpine_sss=1` built into its command line. In QNAP's 4.2 tree that flag
(`al_ahci_sss_enabled`, `drivers/ata/ahci.c`) does three things for the SoC AHCI only (vendor
Annapurna; the ASMedia controller is untouched):

1. **FLR before probe** (`al_ahci_flr()` -> HAL `al_pcie_perform_flr()`): saves 15 config dwords
   (command, BARs, and the unit adapter's AXI control, APP_CONTROL, VF BAR and SMCC registers at
   0x110-0x324), resets the function, restores them.
2. **Forces CAP.SSS** in `ahci_save_initial_config()` (both `cap` and `saved_cap`, so it is written
   back after HBA reset). Ports are then spun up one at a time (`PxCMD.SUD`) and libata scans the
   ports serially instead of in parallel.
3. **Replaces the COMRESET in `sata_link_hardreset()`** with `al_sata_link_hardreset()`: spin up,
   then poll SStatus every 10 us for up to 190 us; if the link is not at 6 Gbps, COMRESET again
   (up to 100 times). The QNAP build (`CONFIG_MACH_QNAPTS`) always does at least one COMRESET,
   accepts 6 Gbps, gives up ("SSS WA failed") on a present device that shows no speed, and keeps
   retrying 1.5/3 Gbps links until the last try, then accepts them. A port with no device for
   more than ten polls is left offline.

Patch 14 ports all three into `ahci_alpine` behind **`ahci_alpine.sss`** (bool, default **on**, like
QTS; `ahci_alpine.sss=0` gives the previous behaviour). The reset loop runs in the driver's own
`hardreset` (a copy of `ahci_do_hardreset()` around the vendor link reset) instead of a hook in
libata core, and waits for the device with `ata_wait_after_reset()` (adds 150 ms per port).
Deliberate differences from QTS:
- links with a speed limit (`libata.force=...:3.0G`, or EH slowing a failing link) use the standard
  hardreset, because the loop only aims for 6 Gbps;
- empty ports are not put into listen mode (QNAP's `al_ahci_port_stop()` -> `ahci_power_down()`);
- QNAP compiles `sata_set_spd()` out for every controller on Alpine; not carried over;
- parallel scan follows CAP.SSS and `ahci.ignore_sss`, as in mainline `ahci.c`.

Mainline already does the SSS mechanics once the bit is set (`ahci_power_up()` sets `PxCMD.SUD`,
`ahci.c` drops `ATA_HOST_PARALLEL_SCAN`), but only for controllers whose CAP register advertises
SSS; the Alpine unit does not, hence the forcing. The ASMedia ASM1062-family controller (bay 5,
mainline `ahci`) gets mainline behaviour: SSS only if its own CAP says so (`dmesg` "flags: ...
stag" shows it), `ahci.ignore_sss=1` to override. FLR uses the PCI core
(`pci_reset_function_locked()`); if the unit offers no reset method the driver logs "FLR not done"
and continues. Verified by build only; the speed-negotiation behaviour needs the hardware.

## SFP+ (`al_eth`) against QNAP's driver (patch 16)

QTS reports `al_eth v0.2 (Mar 29, 2016)`; the in-tree driver (from `al_eth-standalone`) is the
same version. Function by function, the link manager (`al_init_eth_lm.c`), SerDes, board-parameter
(`al_eth_board_params_init()`), retimer and interrupt-mode code are identical apart from what is
listed here. The 10G DA bring-up QTS logs (`Board info: phy exist No ... SFP connected Yes. media
5`, `New SFP mode detected ... -> AL_ETH_LM_MODE_10G_DA`, `using MSI-X per Queue interrupt mode`,
`link established`) comes from that shared code: media 5 is `AUTO_DETECT_AUTO_SPEED`, so the link
manager reads the module EEPROM over I2C to pick DA or optical, then programs the SerDes.

| Item | QTS | Before | Now |
| --- | --- | --- | --- |
| DA SerDes TX (amp / post-cursor / pre-cursor) | 3 / 4 / 0 (QNAP's `MACH_QNAPTS && ARM_AL2` block; the bytes are in the QTS kernel image) | 1 / 2 / 2 (Annapurna default) | **QNAP's**, `NET_AL_ETH_QNAP_DA_TX=y` |
| SFP+ I2C buses | i2c-1 and i2c-2 (PCA9543 channels), given to al_eth by U-Boot as numbers | mux channels unnamed; numbering left to probe order | channels described, **`i2c0-2` aliases** fix the numbers (patch 17) |
| MSI-X fallback | `pci_enable_msix()` "only N available" -> retry with 1 | `_exact()` never returns N, so any failure went to INTx | retry with one vector on error |
| SFP EEPROM reads | `i2c_get_adapter()` never released | same leak, every poll | `i2c_put_adapter()` |
| ethtool | QNAP `get_settings`: 10000/Full, autoneg off | whole ethtool block compiled out (old API) | `get_drvinfo`, `get_link`, `get_link_ksettings` (speed/duplex from the link manager, port DA/FIBRE from the detected mode) |
| TX queue choice | QNAP removes `ndo_select_queue` | driver picks queue = current CPU | removed, as QNAP |
| MAC address | read from the EC register U-Boot programs; random if invalid | same | same (never hard-coded) |
| Adaptive interrupt moderation | **off** on Alpine (`CONFIG_ARCH_ALPINE`) | on (al_eth-standalone hard-coded `AL_TRUE`) | **off** (patch 18); `al_eth.adaptive_int_moderation=1` turns it on |

Not taken over: QNAP's 10 s MAC-statistics kthread and register mutex (for its own tools), the 1G
MDIO frequency tweak (1G ports only, disabled on this board), keeping ring buffer arrays allocated
across ifdown, retrying `al_eth_adapter_stop()` three times, `get_module_eeprom` (neither has it,
so `ethtool -m` fails on both). U-Boot's board parameters name no SFP-present GPIO (the vendor DT
ports have none), so presence is polled over I2C; if a GPIO number did come through, mainline's
dynamic GPIO numbering would make the request fail and the driver falls back to I2C polling.

Verified by build: all of it compiles warning-free in the new code. Needs the device: that 7.3
reaches `10G_DA` and `link established` on 00:02.0, the TX settings give a clean link (they are
QNAP's, so expected), the I2C numbering matches what U-Boot passes (check `dmesg` for "Failed to
get i2c adapter"), and MSI-X per queue.

## Other QNAP differences (vendor-diff audit, patches 18-20)

From [`VENDOR-DIFF-AUDIT.md`](VENDOR-DIFF-AUDIT.md):

- **PCIe reset on restart (gap 1).** QTS's `kernel_restart_prepare()` calls
  `al_nas_do_pcie_reset()` after `device_shutdown()`: GPIO 38 low for 5 s, then the SoC reset with
  it still low, so everything on the external ports (bay-5 AHCI, ASM1806 switch, both RTL8125, the
  Etron xHCI) starts from reset. Patch 19 adds the six PL061 blocks and a `gpio-restart` node on
  gpio4 line 6 (active low, priority 192, above PSCI's 129 and sp805's 128): 1 ms pulse, then held
  low for 5 s (`wait-delay`), then the next restart handler resets the SoC. At probe it only claims
  the line at its inactive level (driven high, as U-Boot and the kexec loader leave it), so it
  never resets anything at boot. No gpio-hog on that line. The watchdog's own reset (a hang)
  does not go through it, as on QTS. Mainline `kexec` does not run restart handlers either.
- **Adaptive interrupt moderation (gap 2)**: off by default, as QNAP (patch 18).
- **Speed-down (gap 3)**: mainline behaviour kept deliberately (QNAP compiles `sata_set_spd()` out
  for every controller). Safer for data; watch `dmesg` for "limiting SATA link speed".
- **USB early handoff (gap 4)**: mainline kept on purpose. QNAP skips `quirk_usb_early_handoff()`
  on Alpine. Mainline's xHCI part halts the controller before the driver binds (bounded waits: the
  BIOS handoff only if a legacy-support capability exists, the halt about 16 ms). After a kexec
  from QTS that halt is what we want: it stops the Etron controller from still running QTS's rings.
  If boot stalls at the Etron, `usbcore.nousb` isolates it.
- **Bay LEDs (gap 5)**: eight `gpio-leds` from the vendor `al-sata-sw-leds` node, active low
  (QNAP drives 1 for off), `default-state = "keep"`. Mainline has no per-ATA-port trigger, so none
  is set; userspace can drive `/sys/class/leds/sata-*`, or use `disk-activity` (all LEDs blink
  together). The bay order is not recorded. The plan doc's "I2C chip at 0x18" for bay LEDs is
  wrong (that `pic,722A` part may drive other LEDs); fix it there.
- **RTC in local time (gap 7)**: `RTC_SYSTOHC` off, so 7.3 never writes UTC into the DS1337.
  `RTC_HCTOSYS` stays on, so the 7.3 system clock starts off by the UTC offset until NTP or
  userspace corrects it (`hwclock --localtime --hctosys`).
- **md (gap 8)**: `MD_AUTODETECT` off; md is built in but the kernel never assembles anything.
  The QTS system mirrors (md9, md13, md256, md321, md322) carry QNAP superblock extensions: the
  initramfs must not run `mdadm --assemble --scan` (`AUTO -all`), and only ever assemble read-only
  by hand.

## Logs without serial

**ramoops, shared with QTS.** The node at 0xb000000 (2 MB) has exactly QTS's layout: QTS's
built-in command line sets `mem_address=0xb000000 mem_size=0x200000 console_size=0x100000` and
4.2's ramoops defaults the rest to 4 KB (`MIN_MEM_SIZE`: record, ftrace, pmsg) with ECC off.
Both kernels put the dmesg records first (254 x 4 KB), then the 1 MB console, then two 4 KB zones
(4.2: ftrace then pmsg; 7.3: pmsg then ftrace; same offsets, the swapped pair just reinitialises).
dmesg and console zones use signature 0 in both, the buffer header is the same struct, and 4.2's
record parser reads 7.3's `====sec.usec-D` header. `PSTORE_COMPRESS` is off, so records are plain
text. Result: after a watchdog warm reset into QTS, QTS's ramoops finds 7.3's console log and any
oops/panic records. A hang leaves only the console zone; a panic or oops also writes a dmesg
record. `PSTORE_CONSOLE` replays the boot log from the start, so it captures everything that
reached the log buffer, subject to the console log level (hence `ignore_loglevel`).

**pstore/blk: not usable alongside ramoops, built as a module only.** Checked in the 7.3 source:
- pstore accepts **one backend**; `pstore_register()` returns -EBUSY for a second one. ramoops
  probes from the DT before `pstore_blk`'s `late_initcall`, so a built-in pstore/blk with
  `pstore_blk.blkdev=` would only log "backend 'ramoops' already loaded".
- Built in, `blkdev=PARTUUID=...` **is** accepted (`early_lookup_bdev()` handles `PARTUUID=`), and
  `best_effort=y` works for a plain SCSI disk (generic `kernel_write`, no MTD needed). But the
  lookup runs once at `late_initcall`, when the AHCI disks are usually still being scanned
  (asynchronously, serially with staggered spin-up), with no retry.
- best_effort has **no panic writer** ("no dedicated panic_write!"): `pstore/zone` uses
  `panic_write` on panic and that is NULL, and the generic writer refuses atomic context. With
  `panic_on_oops=1` every oops is a panic, so kmsg records would never be written; only console
  output while the system is alive gets there.

What works instead, if a disk copy is wanted: `pstore_blk` is `=m`. Boot with
`pstore.backend=pstore_blk` (this stops ramoops from registering, losing the QTS-readable log),
then from the initramfs once the disk is there: `insmod pstore_blk.ko blkdev=/dev/sdX3
best_effort=y kmsg_size=64 console_size=256` (a module takes a device path; resolve the PARTUUID
first, e.g. `findfs PARTUUID=...`). Not recommended for the first boot: ramoops is better there.
Simpler: have the initramfs copy `/sys/fs/pstore/*` to the freed partition on every boot.

## First boot by kexec from QTS

Artifacts (after `build.sh`): `<workdir>/out/Image` (arm64 Image, header checked: magic `ARM\x64`,
`text_offset` 0, little-endian, 4 KB pages, placement-anywhere) and
`<workdir>/out/dtbs/qnap-ts932px.dtb`. kexec-tools' arm64 Image loader takes them with `--dtb`.

Checked for kexec:
- `/memory` in the DTB matches the live vendor DT (four ranges, 16 GB).
- CPUs use `enable-method = "psci"`, PSCI 0.2 over **SMC** as in the vendor DT. 7.3 calls the same
  64-bit `CPU_ON` ID (0xc4000003) QTS 4.2 uses for its own boot, so secondaries parked with
  `CPU_OFF` come back with `CPU_ON`.
- No md autodetect. Built in: `ahci_alpine`, `ahci`, `sd`, ext4, r8169 (RTL8125), xhci-pci,
  usb-storage, initramfs (gzip, xz, zstd), devtmpfs.
- RTL8125: r8169 asks for `rtl_nic/rtl8125a-3.fw` or `rtl8125b-2.fw` at `ifup` (a PHY patch; it
  works without it after a warning). Both are built into the Image (`CONFIG_EXTRA_FIRMWARE`,
  pinned linux-firmware commit, checksums in `build.sh`), so the initramfs needs no firmware.
- External PCIe: `pcie-al` does not reset endpoints. The DesignWare core waits about 0.9 s at
  probe for each port's link and **fails that port's probe if the link is not up**, with no retry.
  The kexec loader releases PERST# 200 ms before the jump and 7.3 takes seconds to get there, so
  the links should be trained. If a port is missing (`dmesg | grep -i 'link'`), the fix would be
  to release PERST# earlier in the loader; a per-port PERST# in `pcie-al` (a `reset-gpios`
  property and a deassert plus 100 ms wait before `dw_pcie_host_init()`) would be a new patch.
- GPIO 38 in 7.3's numbering: chip `fd88b000.gpio` (gpio4), line 6. Bases are dynamic from 512 in
  probe order, so probably GPIOs 544-551 and line 550, but check the chip label in
  `/sys/kernel/debug/gpio`; the line shows as an output, high, active low, claimed by
  `pcie-reset`.

**Watchdog.** The kexec loader re-arms the SP805 to about 17 s before the jump. In 7.3, `sp805_wdt`
probe sets the load to its maximum (about 17 s at 500 MHz), sees the timer **running** and keeps
it enabled (it does not disarm it), and marks it `WDOG_HW_RUNNING`. With
`WATCHDOG_HANDLE_BOOT_ENABLED=y` the watchdog core then pings it from a kernel worker (every ~8 s)
until userspace opens `/dev/watchdog`, for at most `watchdog.open_timeout` seconds (0 = forever).
So:
- hang before the sp805 probe (a few seconds into boot): reset ~17 s after the jump;
- after probe, the kernel keeps it alive until the open timeout; if the initramfs never opens
  `/dev/watchdog`, the board resets `open_timeout` + ~17 s after the probe;
- once the initramfs opens it, it must write to it at least every ~15 s (`wdctl` shows 17 s);
  closing it without the magic `V` leaves it armed ("watchdog did not stop!") and the board resets;
  writing `V` before close stops it;
- a hard hang (interrupts off on all CPUs) stops the kernel pings and resets the board; a soft
  lockup on one CPU does not, unless `softlockup_panic=1`.

Recommended command line (no `root=`: the initramfs is the root):

```
console=ttyS0,115200 earlycon=uart8250,mmio32,0xfd883000 printk.time=1 ignore_loglevel
panic=10 panic_on_oops=1 softlockup_panic=1 watchdog.open_timeout=120 pci=pcie_bus_peer2peer
```

`panic=10` and `panic_on_oops=1` are also the compiled-in defaults. `pci=pcie_bus_peer2peer` is in
U-Boot's own bootargs for QTS. Not needed: `ahci_alpine.sss` (on by default), any `ramoops.*` or
`memmap=` (the DT has the node; arm64 7.3 has no `memmap=$`), `raid=noautodetect` (autodetect is
not built). Optional escape hatches: `ahci_alpine.use_msix=0`, `ahci_alpine.sss=0`,
`usbcore.nousb`, `initcall_blacklist=al_eth_init`.

## Build result (Debian 13, aarch64-linux-gnu-gcc 14.2.0)

`build.sh` from a fresh clone succeeds in about 10 minutes on 4 cores. With all 20 patches:
`Image` 16.3 MB (`Image.gz`/`uImage` 7.0 MB), both DTBs, 118 modules. It also fetches the two
RTL8125 firmware blobs (pinned, checksummed) and checks that options the fragment turns off stay
off. No errors; patches 14-20 add no warnings. Compiler warnings come only from
the vendor `al_eth` HAL (implicit fallthrough, missing prototypes, one 3.2 KB stack frame in
`al_hal_serdes_25g.c`, an unused `al_eth_get_coalesce`), plus the expected dtc
`interrupt_provider` warning on the MSI-X node. Details and checksums of that build in
[`BUILD-RESULT.txt`](BUILD-RESULT.txt); the build is not bit-for-bit reproducible (timestamps), so
expect different checksums on a rebuild.

## The device tree, checked against the vendor DTB

Source: the DTB U-Boot (alpine_db-2.21.20) passes to QTS's 4.2.8 kernel, read from the running NAS
(`/var/tmp/qnap-gpl/dt/`, not in this repo: it carries MAC addresses and serial-like values). It uses
Annapurna Labs' vendor bindings, so values were translated, not copied (patch 13).

Settled by the vendor DT:

| Item | Before (guess or mainline) | Vendor DT / now |
| --- | --- | --- |
| `sbclk` (SP805, SP804, I2C clock) | 1 MHz (mainline dtsi) | **500 MHz**. At 1 MHz a "60 s" watchdog would have fired after ~60 ms. SP805 max timeout at 500 MHz: 2 x 2^32 / 500 MHz = **~17 s** (the driver clamps longer requests) |
| DS1337 RTC | 0x68 behind the PCA9543, channel 0 | **0x68 on the root I2C bus** |
| PCA9543 | 0x70 | 0x70, root bus, no children described |
| Bay-LED controller (`pic,722A`) | behind the mux (audit) | 0x18 on the root bus; no driver |
| RX8010 | absent | listed at 0x32 (shared TS-x32X tree); added **disabled** |
| External PCIe | port 0 only | **ports 0 and 1 enabled** (2, 3 disabled); port 1 added. QTS `lspci`: port 0 = bay-5 ASMedia AHCI only, port 1 = ASM1806 switch with both RTL8125 and the Etron xHCI |
| MSI-X SPI range | 160-319 (mainline) | **161-318** |
| Arch timer | from CNTFRQ_EL0 | vendor passes `clock-frequency = 58333312`; kept |
| ramoops | 1 MB at 0xb000000 | QTS: `memmap=2M$0xb000000`, 2 MB, 1 MB console (built-in cmdline), 4 KB records/ftrace/pmsg (4.2 defaults), no ECC; **same layout** (patch 19, see "Logs without serial") |
| GPIO | none | **six PL061 blocks** (0xfd887000-0xfd88b000, 0xfd897000; SPI 2-7), 8 lines each; QTS numbers them 0-47 |
| PCIe reset | none | GPIO 38 = gpio4 line 6, active low, pulsed by QTS on restart: **gpio-restart** |
| Bay LEDs | none (plan doc said the I2C chip at 0x18) | **8 SoC GPIOs** (gpio4 1, 2, 4, 5; gpio2 6, 7; gpio3 0, 1), active low: **gpio-leds** |
| NAND | 0xfa100000, SPI 1 (Alpine v1 map) | confirmed; vendor partitions added, read-only; still disabled |
| I2C timing | none | `clocks = <&sbclk>`, SDA hold 100 ns (vendor) |
| SP804 timer0 | enabled (mainline) | disabled, as the vendor has it |

Matched already: GICv3 at the mainline addresses, PSCI 0.2 over SMC, UART clocks 500 MHz,
thermal/PBS/SerDes addresses, the 1 MB secure-monitor reservation, the 105 C critical trip,
16 GB of RAM (2 GB at 0, 4 GB at 0x1_0000_0000, 8 GB at 0x2_0000_0000, 2 GB at 0x4_0000_0000).
Since patch 19 the DTS carries that `/memory` node itself: U-Boot overwrites it on a normal boot,
but kexec-tools passes our DTB through unchanged.

Still unknown:
- **Port 1's DBI offset** (+0x2000, from the vendor `cfg-space-offset`) differs from port 0's
  (+0x10000) and is untested with `pcie-al`. Port 1 now carries both 2.5GbE NICs and USB, so it
  matters most. Linux numbers the PCI domains in probe order, not as QTS does.
- **Which SFP+ cage is on which PCA9543 channel**: not needed (the aliases reproduce QTS's bus
  numbers, and U-Boot names the bus per port), but unrecorded.
- **I/O coherency.** The vendor DT marks all PCIe hosts `dma-coherent` and has an `al-ccu` node
  (`io_coherency = <1>`), but QTS's **arm64** kernel has no CCU driver (only arm32 `mach-alpine`
  matches it). Coherency on QTS comes from U-Boot programming the CCU plus the PCIe drivers'
  unit-adapter AXI writes and snoop bits (audit gap 6). This port leaves everything non-coherent:
  correct (CPU cache maintenance; extra snooping does no harm), slower. Never add `dma-coherent`
  without also doing those writes. After a kexec from QTS the snoop settings QTS made are still
  in place, which is harmless.
- Not taken over: the vendor's PSCI CPU idle state (`arm,psci-suspend-param = 0x10000`) and the
  second I2C controller (`i2c-gen`, disabled there too). The vendor PSCI node lists no `cpu_off`
  ID; PSCI 0.2 uses standard IDs, but CPU hotplug/kexec CPU parking is untested.

## Known risks

1. **MSI-X/IRQ** (the reason the 6.12 move failed). Patch 1 fixes the known cause, but the 7.3 MSI
   code is a rewrite (MSI-parent domains, per-device MSI domains) and has never run on Alpine v2.
   Symptoms if it is still broken: `failed to request irq`, AHCI/al_eth probe errors, or interrupts
   that never arrive (`/proc/interrupts` stuck at 0, command timeouts). Escape hatches:
   `ahci_alpine.use_msix=0` (SoC AHCI over INTx), `pci=nomsi` (everything over INTx; al_eth may not
   work), `initcall_blacklist=al_eth_init` (skip al_eth).
2. **Endpoints behind the external port and MSI.** r8169 and the ASMedia AHCI behind the external
   DesignWare port send their MSIs to the Alpine MSI-X doorbell. Whether that works with mainline
   `pcie-al` (no inbound ATU setup) is untested; if not, r8169 can be forced to INTx (`pci=nomsi`).
3. **Watchdog timeout ceiling.** Fixed: `sbclk` is now the vendor's 500 MHz (it was 1 MHz, which
   would have made the SP805 fire ~1000x early). The SP805 cannot count past ~17 s at 500 MHz, so
   keep systemd's `RuntimeWatchdogSec` at 15 s or less (longer values are clamped to ~17 s).
4. **No power-off.** PSCI SYSTEM_OFF is not known to work; `poweroff` (and a critical thermal trip)
   ends in a halted CPU, not a powered-off box. Fan control is userspace (MCU byte on ttyS1); until
   that daemon runs, the fan stays where the MCU left it.
5. **4K pages.** QTS and delroth use 64K pages. 4K is right for Debian userspace but is a change from
   the only configuration known to boot on this SoC; if something in the Alpine drivers assumed 64K
   (DMA ring sizes, page-sized buffers in al_eth), it would show here.
6. **U-Boot load address.** `uImage` is built for `0x4200000` (2 MB aligned, inside QTS's own kernel
   region); U-Boot 2015.07's `bootm` does not relocate arm64 Images. Unverified on the device.
7. **al_eth** is vendor HAL code: minimal ethtool only, MACs come from what U-Boot programmed
   (otherwise random; set them from the U-Boot env or the MCU), and RX performance was low on 5.x.
   SFP detection depends on the I2C bus numbers matching U-Boot's (patch 17).
8. **SATA staggered spin-up** is now ported (patch 14) but has never run outside QTS's 4.2 libata.
   If disks go missing or the reset loop misbehaves, boot with `ahci_alpine.sss=0` (delroth's
   behaviour, which ran fine on a TS-832X) and watch for drives at 1.5/3 Gb/s or link resets. The
   FLR at probe is new on 7.3 too; `sss=0` also skips it.
9. **I/O coherency off** (see above): correct but slower DMA until checked.
10. **ZFS**: OpenZFS builds out of tree against this kernel (DKMS), but on arm64 it cannot use the
   kernel's NEON helpers (`kernel_neon_begin` is GPL-only), so checksums and RAIDZ parity run scalar.
11. **Kexec from a running QTS.** Devices start in whatever state QTS's `device_shutdown()` left
    them. The SoC AHCI is FLR'd at probe (`sss=1`), the Etron xHCI is halted by the early-handoff
    quirk, the external PCIe devices come out of the loader's PERST# pulse; al_eth relies on its
    own adapter reset at probe and is the least certain.

## Test plan (each step needs TJ's go; nothing writes flash)

1. **Offline, done**: builds clean with this script. Optional: `make dtbs_check` once `dtschema` is
   installed.
2. **Read-only from QTS**: the DTB (patch 13) and `lspci` (patch 15) are done; both external ports
   are in use. Still wanted: `i2cdetect -l` and `-y 0/1/2` (confirm i2c-1/2 are the mux channels and
   the SFP+ EEPROMs answer at 0x50), `/proc/iomem`.
3. **First boot** by kexec from QTS (see "First boot by kexec" for the command line and watchdog),
   with an initramfs that never assembles md arrays. Check, in order: CPUs online (4), memory
   size, `dmesg | grep -i msi`, `/proc/interrupts`, `/sys/kernel/debug/gpio`.
4. **Disks**: `lsblk` shows all bays; `ahci_alpine` ports use MSI-X lines in `/proc/interrupts`;
   `dmesg` shows "SSS flag set, parallel bus scan disabled" and each SoC port at 6.0 Gbps (no
   "SSS WA failed", few "PHY hardreset repeated"); read test (`dd` from each disk to `/dev/null`)
   and `smartctl`. If MSI-X fails, retry with `ahci_alpine.use_msix=0`; if spin-up misbehaves,
   `ahci_alpine.sss=0`.
5. **2.5GbE and USB**: both RTL8125 and the Etron xHCI enumerate behind the switch on port 1
   (`lspci -t`), link at 2500, `iperf3` both ways; a USB stick shows up in `lsblk`.
6. **SFP+**: `al_eth` probes, `dmesg` shows `New SFP mode detected ... 10G_DA` and `link
   established` on the cabled port, `ethtool` shows 10000/Full, MAC addresses sane, `iperf3`;
   ifdown/ifup a few times (exercises the teardown fix).
7. **RTC**: `hwclock -r` (DS1337 on the root bus at 0x68).
8. **Thermal**: `/sys/class/thermal/thermal_zone0/temp` near QTS's reading (~62 C idle).
9. **Watchdog/restart**: `reboot` comes back; `wdctl` shows a ~17 s max timeout; then a runtime
   watchdog of 15 s or less.
10. **pstore**: force a panic (`echo c > /proc/sysrq-trigger`), check `/sys/fs/pstore` after reboot,
    and that QTS (after a watchdog reset) also finds the record.
11. **NAND** (optional, read-only): enable the node, `modprobe al_nand`, compare `mtd` reads with QTS's
    `/dev/mtd*` dumps.
