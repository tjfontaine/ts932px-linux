# Jumping from a Vendor Kernel with `kexec-mod`: Principles & Why

`kexec-mod-qts42/` exists to solve a fundamental embedded-Linux bring-up problem: **how do you develop, test, and prove a mainline Linux kernel on a closed ARM64 NAS remotely, without a serial cable and without writing to flash?**

## Why We Needed `kexec-mod`
Stock QTS on the TS-932PX runs an old vendor Linux 4.2.8 kernel compiled **without `CONFIG_KEXEC`**, **without CPU hotplug**, and with **64 KB pages**.

If you flash an untested mainline kernel to NAND on day one without a serial console, a single early-boot bug leaves you staring at a silent box. Instead, loading `kexec-mod` as an out-of-tree kernel module into the running vendor kernel gives you `/dev/kexec` in RAM with **zero flash writes**. Every boot attempt is temporary: if anything goes wrong, a reset or power cycle drops you straight back into stock QTS.

## The Five Principles Behind `kexec-mod-qts42/`

### 1. Every Remote Jump Must Be Self-Returning
Before leaving QTS, `kexec-mod` re-arms the SP805 hardware watchdog (`wdt_rearm=1`, ~17.2 s to reset) and dumps the kernel log to `ramoops`. If the new kernel hangs before it can pet the watchdog, the board automatically warm-resets back into QTS.
- **Why `kexec -i` is mandatory:** Stock `kexec` runs a purgatory SHA-256 check over the loaded kernel/initramfs with the MMU and CPU caches disabled (`SCTLR.I/C` cleared). On this hardware, that takes minutes — far longer than the 17.2 s hardware watchdog. Passing `-i` skips purgatory integrity hashing so the jump completes in milliseconds.

### 2. Preserve Hardware State Only the Bootloader Knows How to Initialize
Normally, QTS's `kernel_restart_prepare()` calls `al_nas_do_pcie_reset()`, which drives `PERST#` (GPIO 38) low for 5 seconds. Once the external PCIe links (ASM1062 SATA + RTL8125 2.5GbE) drop, mainline Linux cannot retrain them because U-Boot's proprietary SerDes initialization sequence is not available to Linux.
- **The principle:** Don't destroy trained hardware state you cannot recreate. With `pcie_keep=1`, `kexec-mod` patches `al_nas_do_pcie_reset()` to `RET` in memory so the external PCIe links stay trained across the jump into mainline.

### 3. Silence Every Interrupt Source Before Parking Cores on GICv3
Because QTS 4.2.8 has no CPU hotplug, the vendor kernel still believes parked secondary cores are online and continues sending them inter-processor interrupts (IPIs). On ARM GICv3, **a pending interrupt wakes a powered-off core** — causing it to resume executing garbage in memory that the new kernel has already overwritten. That manifests as non-deterministic failures: `-22` on `CPU_ON`, dead `al_eth` NICs, or random hangs.
- **The principle:** Before calling PSCI `CPU_OFF`, every secondary core must cleanly isolate itself from GICv3:
  1. Mask GICv3 Group 1 interrupts at the CPU interface (`0004`).
  2. Disable, clear, and route all SPIs to core 0, and stop per-core timers (`0005`).
  3. **Disable and clear its own SGIs and PPIs at its own GICv3 redistributor** (`0006`).
  Only when all three are done do parked cores stay asleep until the new kernel brings them up cleanly.

### 4. Leave Observable Evidence Across the Jump (No Serial Required)
Without a serial console, a silent early-boot hang gives you nothing to debug. Two mechanisms close the feedback loop:
- **`ramoops` / `pstore`:** Preserves kernel logs across kexec (and SP805 watchdog resets) in reserved RAM (`0–64 MB`).
- **The breadcrumb shim (`kexec-mod-qts42/shim/`):** A tiny assembly stub prepended to `Image` that records a breadcrumb in the reserved `pmsg` zone before jumping to the kernel. After a failed boot resets back to QTS, reading the breadcrumb immediately tells you whether the jump reached the new kernel or died in QTS/kexec.

### 5. Separate Kernel Bring-Up (EL1) from Bootloader Cutover (EL2)
QTS runs at EL1, so `kexec-mod` hands off at EL1 (`detect_el2=0`). That means you don't get KVM during Phase 1, but you *do* get to prove 100% of your hardware drivers, ZFS, and A/B rootfs with zero risk to flash. Once the OS is rock-solid, cutting over to native U-Boot stage-1 boot enters at EL2 and unlocks KVM as a clean, isolated final step.
