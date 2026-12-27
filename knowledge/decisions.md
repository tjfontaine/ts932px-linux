# Key Engineering Decisions

Architectural decisions made during the TS-932PX mainline Linux bring-up and the reasoning behind each.

| Decision | Why |
| --- | --- |
| **kexec from QTS first, zero flash writes** | Always keeps stock QTS as a fallback during early bring-up without needing a serial cable. |
| **Immutable A/B EROFS root + separate `ts-state`** | Clean atomic updates, automatic rollback, and zero drift between boots. Built in this shape from day one rather than converting a mutable install later. |
| **Three bind-mounted state dirs, not a whole `/etc` overlay** | Persisting only `/etc/dropbear`, `/var/log`, and `/var/lib/ts932px` prevents a shared `/etc` upper from shadowing a new image's `/etc` after an A/B update. |
| **`mmdebstrap --variant=extract` + BusyBox `ts-init` (no systemd)** | Fast (~25 s), reproducible (`-T`, `-U`), requires no arm64 binfmt on the build host, and shares watchdog/slot logic cleanly with the initramfs. |
| **Slot record (`slot.env`) on plain ext4 `ts-boot`** | Atomic rename + journaled, readable by both QTS 4.2 and U-Boot 2015 (`ext4load`, with `64bit`/`metadata_csum`/`orphan_file` disabled). Try is decremented *before* booting so a hang/panic can never loop. |
| **Default 2 tries for a trial slot** | One transient NIC flake shouldn't reject a good update, while a genuinely broken image still falls back cleanly after 2 boots. |
| **Power-off mapped to restart by default** | A remotely powered-off NAS requires someone physically at the button (`qnap_mcu.allow_poweroff=1` restores real power-off when wanted). |
| **Upstream `qnap-mcu` core + hwmon only; `fand` in userspace** | Avoids unchecked `@R`/`@C` commands at probe (`@C0` = power-off) and lets userspace weigh drive temperatures, which a DT thermal zone cannot. |
| **Debug & crash tooling baked into every release** | Kernel carries BTF, `kcore`, kprobes, ftrace, BPF events, and kdump; image carries `drgn`, `gdb`, `bpftrace`, `trace-cmd`; stripped modules in image with full-DWARF `vmlinux.xz` archived alongside each release. |
| **OpenZFS 2.4.5+ built against our exact kernel** | Pinned sid userspace `.deb`s + modules compiled from the matching source tree so kernel and ZFS never drift. |
| **Docker via containerd overlayfs on ZFS (block cloning), not zfs graph driver** | Verified 128 MiB copy-up block-cloned cleanly (`bclonesaved`), with container image layers unencrypted (`normalization=none`, `utf8only=off`) and app volumes separated. |
| **Keep 2.5G port cabled alongside 10G SFP+** | Provides a second path in during bring-up and an active-backup failover bond in steady state without special switch config. |
