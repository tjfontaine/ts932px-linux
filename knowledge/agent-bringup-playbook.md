# Hands-Off Agent Bring-Up Playbook

One of the central goals of `ts932px-linux` is enabling an AI agent to bring up, test, and maintain a custom mainline Linux stack on real NAS hardware **without a human sitting in front of the device**. Across the entire bring-up from stock QTS to native mainline Linux + ZFS, only a couple of physical resets were needed.

## Starting Hardware & Preconditions

Before running a single experiment, two things made autonomous, hands-off bring-up possible:

1. **Zero irreplaceable data on the box — and accepting brick risk:**
   - Every byte of data on the NAS was backed up off-device and triple-checked first.
   - The existing QTS storage pool was deleted before bring-up began, so nothing on the disks mattered.
   - We went in genuinely comfortable losing everything on the device — and accepting that a bad hardware experiment could potentially brick it. That risk posture is what let us iterate fast and autonomously without second-guessing every boot.
2. **The starting hardware layout:**
   - **Disks:** 5x 4 TB 3.5" SATA HDDs (4 on the SoC `ahci_alpine` controller + bay 5 on the PCIe ASM1062) and 2x 1 TB 2.5" SATA SSDs (giving us room to shrink one SSD's freed pool partition for `ts-boot` + A/B `ts-sys-a`/`ts-sys-b` + `ts-state` while leaving QTS's small `md` partitions intact).
   - **RAM:** 16 GB DDR4 (non-ECC).
   - **Networking:** Both a 10GbE SFP+ port and a 2.5GbE RJ45 port cabled from the start — having a second NIC on a separate driver (`r8169` vs. `al_eth`) saved remote access when `al_eth` flaked during early bring-up.
   - **No serial console:** All debugging was done over the network using `ramoops`, `kdump`, switch link-flap logs, and the breadcrumb shim.

## What Makes Hands-Off Bring-Up Safe

### 1. Reproducible, Pinned Builds
- Every upstream tarball, Debian snapshot, and package hash is locked in `inputs.lock` and `image/debian.lock`.
- `tools/ts-repro-check` verifies byte-for-byte reproducibility across clean builds.
- Agents never guess what changed between two boots: every image carries `MANIFEST`, `RELEASE`, and `SHA256SUMS`.

### 2. Test in QEMU Before Touching Hardware
- `tests/run-qemu-ab.sh` and `recovery/test-stage1-qemu.sh` boot the exact ARM64 kernel, initramfs, and EROFS rootfs under QEMU.
- `BAD_INIT=1` builds a deliberately broken image to prove automatic fallback works before a real slot is written.
- `recovery/sp805-emu.py` emulates the SP805 watchdog behavior during stage-1 tests.

### 3. Self-Returning Experiments & Crash Capture
- Early kexec jumps from QTS always arm a hardware watchdog / return timer so a wedged kernel resets cleanly back to the known-good OS.
- `ramoops` (in reserved RAM) and `kdump` (`initramfs/kdump-save`) preserve kernel panics across resets so the agent can read the exact stack trace after the box comes back online — no serial console required for routine debugging.
- `tools/ts-attempt` logs every boot attempt with kernel version, result, and diagnostics.

### 4. Automated Hardware Verification (`ts-status`)
- Every boot is judged by machine-readable health checks (`tools/ts-status`): all SATA bays, NIC links, fan/MCU communication, ZFS pool health, and watchdog state.
- A trial slot is only promoted to **good** once `ts-status` passes.

### 5. Explicit Human Gates for Irreversible Actions
- The agent autonomously handles builds, QEMU tests, self-returning kexec trials, and soak tests.
- Writing to NAND flash / U-Boot environment or cutting over live storage requires explicit human review and a verified recovery path first.
