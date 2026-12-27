# Dead Ends (Don't Repeat)

Approaches we tested on the QNAP TS-932PX that failed or were refuted, recorded so neither humans nor agents waste time repeating them.

| Route | Result |
| --- | --- |
| Retraining external PCIe links from mainline 7.x (`PERST#` pulse + `LTSSM_EN` toggle) | Link stays in `detect`; no receiver. U-Boot's SerDes setup is required — skip QTS's PCIe reset on kexec instead. |
| Re-probing a dead `pcie-al` port via `drivers_probe` | Wedged the kernel. |
| Sweeping undocumented PBS registers via `/dev/mem` | Wedged the kernel. |
| Masking GICv3 Group 1 at the CPU interface before parking cores (`kexec-mod` 0004) | Not enough on its own. |
| Disabling all SPIs + per-core timers before parking cores (`kexec-mod` 0005) | Not enough — parked cores still woke inside QTS until each core disabled its own SGIs/PPIs at its redistributor (0006). |
| Blaming `initcall_debug` for the 17 s early-boot reset | Wrong — the actual culprit was `log_buf_len=4M`. |
| Treating dead `al_eth` (`eth1`) as missing interrupts | Refuted — MSI-X was fine; the UDMA engines were stuck in `ABORT` (`0x2222`/`0x22222`). |
| Stopping the `al_eth` MAC while `al_eth_up` sets up UDMA | `eth1` still died in 1 of 2 traced jumps; dropped. |
| Marking the entire internal PCIe bus `dma-coherent` in the DT | Fixed `eth1` but wedged SATA probe on 2 of 9 boots; replaced by per-device `al_eth` coherency (patch 0027). |
| Assuming SATA snoop was off and causing stale DMA reads | Refuted — both QTS and mainline 7.x read `0x110 = 0x3` on AHCI. |
| Lowering the RTL8125 NIC's MRRS from userspace | `r8169` raises it back to 4096 on link-up; must be capped in the `pcie-al` driver (patch 0023). |
| Rebuilding QTS's restart sequence by hand in `kexec-mod` | `kallsyms` lacks the required data symbols; patched QTS's reset function to `RET` instead. |
| Assuming `ramoops` never survives a hardware watchdog reset | Observed empty initially, but later proven **preserved across SP805 watchdog resets** (lost only on full power cut). |
