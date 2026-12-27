# U-Boot, SPI, and NAND Boot & Recovery

Hardware-verified analysis of the QNAP TS-932PX's bootloader (`al-boot` + U-Boot 2015.07), SPI flash layout, 512 MB raw NAND layout, and button-triggered TFTP recovery.

## SPI Flash TOC (`0x80000`)
The bootloader lives in SPI flash and is **never written** by QNAP's button recovery script:
- `preboot`
- `u-script` (id `6`, `0x81000`, len `0x5000`) — legacy `mkimage` script (`init_script`) containing the button-recovery logic
- `dt` (id `2`, `0x86000`, len `0xa000`, env `dt_location`) — QNAP's stock 4.2 device tree
- `uboot` (id `5`, `0x90000`, len `0xc0000`) — U-Boot linked at `0x1100000`
- `uboot-en` (id `7`, `0x150000`) — U-Boot environment
- `config` (id `0xc`)

## Normal NAND Boot (`bootcmd`)
After the 10 s `bootdelay` countdown, `autoboot_command()` loads and executes `init_script` from SPI, then runs `bootcmd`:
1. `nand read 0x08000000 0 0x2000000` (reads 32 MB `boot1_kernel`)
2. `run sata_cmd` (configures SATA SerDes RX/TX parameters)
3. `bootm 0x08000000 - 0x3b1b010` (`$fdtaddr = 0x3b1b010`, stock 4.2 DT loaded from SPI)
4. If slot 1 `bootm` fails (bad magic/CRC), `init_script` falls back to slot 2 (`0xF800000`, `boot_mode=recovery`).

## 512 MB Raw NAND Layout
| File (TFTP) | NAND Partition | Offset | Erase Length |
| --- | --- | --- | --- |
| `uImage` | `boot1_kernel` & `boot2_kernel` | `0x0` & `0xF800000` | 32 MB each |
| `rootfs2.ubi` | `boot1_rootfs2` & `boot2_rootfs2` | `0x2000000` & `0x11800000` | 216 MB each |
| `nasconfig.ubi` | `config` | `0x1F000000` | 16 MB (last 1 MB reserved for BBT) |

## Booting Our Own Mainline Kernel Directly from U-Boot (No SPI Writes)
U-Boot's `bootm` has **no signature verification or PC1 decryption** on NAND images. Any legacy `uImage` meeting these constraints boots:
- **Format:** Legacy `uImage` only (no FIT, no `booti`), arch `arm64`, OS `Linux`, type `kernel`, compression `none` or `gzip`, valid header & data CRCs.
- **Size limits:** Compressed file <= 32 MB (slot size); uncompressed <= 64 MB (`CONFIG_SYS_BOOTM_LEN = 0x4000000`), and at load address `0x4000000` must end below `0x8000000`.
- **Load/entry:** `0x4000000` (2 MB aligned for mainline 7.x; stock QTS 4.2 uses `0x4080000`).
- **Initramfs:** Built into the kernel (`CONFIG_INITRAMFS_SOURCE`) because `bootcmd` passes `-` for the ramdisk.
- **Device Tree without touching SPI:** `bootcmd` passes QNAP's 4.2 DT at `0x3b1b010`. Prepending a small assembly shim (`recovery/stage1-shim.S` / `recovery/shim-recovery.S`) replaces `x0` with our appended mainline DTB before jumping to the kernel.

## Button-Triggered TFTP Recovery
1. Hold the front copy button (`gpio input 0 == 0`) from power-on for ~20–25 s (until `al-boot` + U-Boot + 10 s `bootdelay` + >= 3 consecutive 1 s samples complete, and the status LED turns red via MCU `@C7`).
2. U-Boot configures `ipaddr=169.254.100.100`, `serverip=169.254.100.177` on **`al_eth1` (SFP+; the 2.5GbE ports are not usable by U-Boot)**.
3. It fetches `uImage`, `rootfs2.ubi`, and `nasconfig.ubi` over plain TFTP, writes them to NAND (both kernel slots, both rootfs slots, and config), then signals MCU `@C9` and powers off (`@C0`).
4. **Why it cannot brick the box:** SPI (U-Boot, `init_script`, env) is never written, so button recovery is always re-runnable. *(Note: a mid-transfer TFTP failure can leave both NAND kernel slots erased, dropping to the U-Boot prompt until recovery is re-run successfully.)*
5. Use `recovery/build-recovery.sh` and `recovery/tftp-serve.sh` to build and serve a self-contained mainline recovery image, or serve QNAP's stock recovery files to return to QTS.
