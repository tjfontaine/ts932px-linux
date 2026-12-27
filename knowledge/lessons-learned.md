# Lessons Learned (Facts Learned the Hard Way)

Hard-won hardware, kernel, bootloader, kexec, ZFS, and image-building facts discovered while bringing up mainline Linux 7.x on the QNAP TS-932PX.

## SP805 Watchdog & Timing
- **Clock rate:** SP805 runs on a 500 MHz `sbclk`. `LOAD = 0xffffffff` is **8.6 s per expiry**, so a hardware reset occurs **17.2 s after the last reload** (not 34 s).
- **QTS 4.2 behavior:** QTS's `sp805` driver does not touch the hardware at probe; only `qwatchdogd -t 1` reprograms and reloads it every 1 s. QTS's kernel needs ~14 s just to reach SPI flash, so an already-armed SP805 will reset a QTS boot unless something reloads it.
- **Pretimeout into kdump:** Patch 0028 uses the first SP805 expiry interrupt (SPI 13) as a pretimeout (governor `panic`) to trigger kdump; a second expiry with no ping masks the interrupt so the hardware reset still fires even if the handler wedges.
- **No-power-off safety:** Patch 0025 makes power-off restart instead (override with `qnap_mcu.allow_poweroff=1`). Both inits trap BusyBox's `reboot`/`halt`/`poweroff` signals and restart — a powered-off remote box requires a physical button press.
- **Boot timing:** QTS shuts down the 2.5G NIC ~5 s before kexec jump; `al_eth` probe blips the SFP+ port at +4–6 s; U-Boot takes ~24 s from reset to QTS's kernel.

## kexec, GICv3 & PCIe
- **`kexec -i` is required:** Purgatory SHA-256 verification with caches off outlasts the 17.2 s SP805 watchdog.
- **GICv3 secondary-core parking:** GICv3 wakes a powered-off core when an interrupt is pending. QTS has no CPU hotplug and keeps sending IPIs to parked cores, so each core must disable and clear its own SGIs and PPIs at its redistributor before `CPU_OFF`. Otherwise cores wake into garbage, causing random `-22` at `CPU_ON`, dead `al_eth`, or hung boots.
- **Keep PCIe links trained across kexec:** QTS's `kernel_restart_prepare()` holds `PERST#` (GPIO 38) low for 5 s, after which only U-Boot's SerDes setup can retrain external links. Skip QTS's PCIe reset in `kexec-mod-qts42` rather than trying to retrain links in mainline.
- **PCIe Max Read Request Size (MRRS):** The Alpine root port hangs on device reads larger than 128 bytes (and `r8169` requests 4096). Cap MRRS at 128 bytes for every device behind `pcie-al` (patch 0023).
- **Dangerous operations to avoid:** Never run `/dev/mem` sweeps of undocumented PBS registers or write `drivers_probe` on a dead `pcie-al` link — both wedge the kernel. Read only registers documented in the HAL.
- **Shim-wrapped Image:** `ts-attempt` stage `Image` must be wrapped with `kexec-mod-qts42/shim/mkshim.sh` (+2 MB). A raw `Image` boots, but `ts-status` will report `shim fail no breadcrumb`.

## SATA, Networking & MCU
- **SATA drivers as modules:** Built-in `libata` blocks init due to async probe; load `libahci`, `ahci`, and `ahci_alpine` as modules from init.
- **`ahci_alpine` `PORTS_IMPL`:** Mainline 7.x only fakes `PORTS_IMPL` below AHCI 1.3; QTS forces `0xf` (patch 0022).
- **`al_eth` dead-after-jump signature:** UDMA state registers read `0x2222`/`0x22222` (all fields `ABORT`), 0 interrupts, tail pointers advance with heads stuck at 0. `ip link down/up` (driver FLR) clears it; patch 0026 automates reset when stuck in `ABORT`.
- **Two NICs on one subnet:** With Linux defaults (`arp_ignore=0`), both NICs answer ARP for each other's IP, triggering gateway IP-conflict alerts. Init sets `arp_ignore=1` and `arp_announce=2` before DHCP. Testing a second NIC on the same subnet also requires policy routing.
- **Fan MCU (`ttyS1`, `MCU_SPEC=SPEC4`):** Speaks the upstream `qnap-mcu` protocol: `115200 8N1` raw, ASCII command + XOR checksum, reply echoes command (`@0` ack, `@8` bad checksum, `@9` error; firmware `4A00`).
  - `@FA` = fan 0 RPM (byte 4 × 30)
  - `@FZ0` = current PWM, `@FW0<pwm>` = set PWM (51–255)
  - `@T3` = system temperature
  - **NEVER send `@C0`:** it is immediate power-off.
- **Fan policy:** Under mainline, nothing adjusts the fan unless we do (it stays at QTS's last PWM 51 / ~660 RPM). Patch 0024 sets PWM 255 at probe and `fand` takes over in userspace (allowing drive-temperature-weighted curves).

## kdump, ramoops & Crash Diagnostics
- **pstore/ramoops survival:** `ramoops` survives kexec and was also observed surviving an SP805 hardware watchdog reset (lost on a full power cut). QTS's `init_check.sh` saves the previous boot's `console-ramoops` to `/mnt/HDA_ROOT/.logs/pstore_1_*`.
- **ramoops zone order differs:** QTS 4.2 orders `ftrace` then `pmsg`; mainline 7.x orders `pmsg` then `ftrace`. QTS has no `PSTORE_PMSG`, so its `pmsg` zone (`0xb1ff000`) is reserved and untouched — ideal for breadcrumbs/counters.
- **`log_buf_len=4M` breaks early boot:** Kills 7.x early boot on this board (resets at the 17.2 s window).
- **kdump syscall:** On arm64 without `PM_SLEEP_SMP`, only `CONFIG_KEXEC_FILE` is available — load the capture kernel with `kexec -s -p`.
- **`makedumpfile` >= 1.8.0 required:** Debian trixie's 1.7.6 cannot find free pages on a 7.x kernel (tries to dump 11.4 GB instead of ~560 MB). Pull 1.8.0+ from sid and cap vmcore size below `ts-state`'s free space. Also mount a `tmpfs` on `/tmp` when chrooting into read-only EROFS (makedumpfile writes a temp `vmcoreinfo` file there).
- **`pstore/blk` cannot write at panic:** `libata` has no panic-write path here. Rely on kdump + `ramoops` + netconsole.
- **Netconsole vs. `crash_kexec_post_notifiers`:** With `crash_kexec_post_notifiers`, panic lines only flush to consoles if kexec fails; netconsole shows the capture kernel, while the vmcore's dmesg has the panic.

## Immutable Rootfs, BusyBox & Debian Extract Builds
- **`CONFIG_BASIC_MODVERSIONS=y`:** A config built from `allnoconfig` without this causes every `insmod` to fail silently with `ENOEXEC`.
- **Merged-`/usr` trap with `dpkg-deb -x`:** Extracting `containerd.io` with `dpkg-deb -x` replaces the `/lib -> usr/lib` symlink with a real directory, breaking dynamic library lookup. Extract with `dpkg-deb --fsys-tarfile | tar --keep-directory-symlink -x` and assert `/bin`, `/sbin`, `/lib` remain symlinks.
- **`mmdebstrap` mount propagation:** Running `mmdebstrap` as root executes `mount --make-rprivate /` in the host's mount namespace, which breaks `systemd` `LoadCredential` in LXC build containers. Always run under `unshare --mount --propagation private`.
- **Extract builds skip maintainer scripts:**
  - Build `/etc/ssl/certs/ca-certificates.crt` manually by concatenating `/usr/share/ca-certificates/mozilla/*.crt` (otherwise Docker/HTTPS fails with x509 errors).
  - Link `iptables` → `iptables-nft` (no `update-alternatives`).
  - `docker-ce` 29 ships no `docker-init`: configure `init-path` to `tini-static`.
  - Sid `.deb` packages pulled into a trixie root do not bring dependencies automatically (e.g. `zpool` needs `libtirpc`); verify every ELF's `NEEDED` shared libraries at build time.
- **BusyBox quirks:**
  - `busybox-static` ash runs built-in applets ahead of `PATH`, so wrapper scripts named `reboot`/`halt`/`poweroff` are bypassed unless `-f` is used or PID 1 traps `TERM`/`USR1`/`USR2`.
  - `switch_root` preserves open file descriptors: the watchdog fd 3 survives cleanly into the new PID 1.
  - `ip` has no `-s` flag; read `/sys/class/net/<if>/statistics/`.
  - `udhcpc -b` blocks through its first discovery round (~30 s); background it per interface.
  - Under `set -e`, a failing command inside an `EXIT` trap overrides a successful exit code; save `$?` and append `|| true` to cleanup.
  - `trixie`'s `busybox-static` lacks `pgrep`; initramfs busybox lacks `mountpoint`. Validate every command required by scripts at image-build time.
- **Dropbear & SSH:** Dropbear has no `sftp-server`, so OpenSSH 9's `scp` fails; stream files with `ssh host 'cat > f' < f`. Remote `ssh host cmd` has a minimal `PATH`; pass `env PATH=...` into `chroot`.
- **`sgdisk --backup`:** Exits 0 even when it cannot write to a read-only path; write to `tmpfs` and assert the file is non-empty.

## ZFS, QTS Coexistence & Testing
- **ZFS mountpoint collision:** Creating a ZFS dataset whose mountpoint is already an active bind-mount mounts over live data. Use `zfs create -u` and mount on the next boot.
- **Wait for `ts-health` before next jump:** `ts-health` only judges a trial slot starting at uptime 90 s. Back-to-back `ts-attempt` jumps before `/run/ts-health.state` = `healthy` burn the slot's tries and mark a good image `BAD`.
- **QTS md resync & NIC drop:** After a reboot, QTS resyncs its `md` arrays (`jump.sh` aborts if resyncing), and QTS's 2.5G `r8169` port drops ~58 s after reset while bringing NICs up. Wait for QTS to settle before jumping.
- **Never edit a running bash script:** Bash reads scripts incrementally; run tests from a snapshot copy.
- **QEMU process cleanup:** Kill QEMU with `pkill -x qemu-system-aar`, never `pkill -f` (which can match your own shell).
- **QTS 4.2 under QEMU:** Stops early (no timer IRQs under GICv3, null QNAP buzzer hook under GICv2, `ramoops` address not RAM). Use it as the hang test case with `recovery/sp805-emu.py`.
