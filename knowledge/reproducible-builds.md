# Safe, Reproducible Image Builds

Every root image built by `ts932px-linux` is designed to be **hermetic, auditable, and byte-for-byte reproducible** before it ever touches a live slot.

## Pinning & Inputs
- **`inputs.lock`:** Pins every upstream source tarball, kernel/ZFS source, and extra `.deb` by URL and SHA-256 hash. Managed and cached by `tools/ts-inputs`.
- **`image/debian.lock`:** Pins every Debian `trixie` + `trixie-security` arm64 package version and SHA-256 hash from fixed `snapshot.debian.org` timestamps.
- **`image/system.toml`:** Declares the entire image manifest (packages, accounts, SSH `permitopen`, ZFS ARC cap, boot files, and `require_commands` assertions).

## Build Pipeline
1. **Kernel:** `kernel/build.sh <workdir>` — applies the ordered patch series in `kernel/patches/` onto mainline, builds `Image`, `qnap-ts932px.dtb`, modules, and full-DWARF `vmlinux.xz`.
2. **OpenZFS:** `image/build-zfs.sh <workdir>` — builds `spl.ko` and `zfs.ko` against the exact kernel tree so kernel and ZFS modules are version-locked.
3. **Immutable Rootfs:** `image/build-image.sh <kernel-workdir> <outdir> [label]`
   - Runs `mmdebstrap --variant=extract` inside `unshare --mount --propagation private` against the local pinned mirror cache (no network required once cached).
   - Verifies every downloaded `.deb` against `image/debian.lock`.
   - Extracts pinned ZFS userspace + `makedumpfile` 1.8.0+ and verifies every ELF's `NEEDED` shared libraries exist in `/usr/lib`.
   - Verifies every command in `system.toml` (`require_commands`) is present.
   - Builds the matching initramfs + shim-wrapped `Image` + DTB and bundles them under `/boot` inside the image.
   - Packs `root.erofs` (`lz4hc,12`) with fixed `SOURCE_DATE_EPOCH` (HEAD commit timestamp) and fixed UUID.
   - Emits `MANIFEST`, `RELEASE`, and `SHA256SUMS`.

## Site Overlays (Consuming `ts932px-linux` as Upstream)
To keep site-specific configuration (hostnames, static IPs, SSH keys, containers, monitoring) out of the upstream OS repo:
- Pass `KEYS=/path/to/authorized_keys` (baked into `/root/.ssh/authorized_keys`, never committed).
- Pass `OVERLAY_INSTALL=/path/to/install-site.sh` and/or `OVERLAY_DIR=/path/to/rootfs-overlay` to `image/build-image.sh`.

## Verification Gates
- **Reproducibility:** `tools/ts-repro-check` runs two clean builds and asserts identical SHA-256 hashes across all output artifacts.
- **QEMU Preflight:** `tests/run-qemu-ab.sh` and `recovery/test-stage1-qemu.sh` boot the exact ARM64 image under QEMU, including `BAD_INIT=1` fallback tests.
- **Public-safety check:** `tools/ts-leak-check` scans the repo for private IPs, hostnames, domains, and keys.
