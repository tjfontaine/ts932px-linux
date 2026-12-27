# zfs-accel: accelerated ZFS native encryption on the TS-932PX (arm64)

Goal: `aes-256-gcm` on `tank/private` using the Alpine V2's ARMv8 AES + PMULL units, without
changing the on-disk format. Status: **proposed, proven in qemu; not on the box.** D7 on the box
(`d7-crypto-bench.sh`) gives the real numbers.

## Upstream state (checked 2026-12-08)

| Item | State | Use |
| --- | --- | --- |
| openzfs/zfs **#19194** "zio_crypt_os: add Linux kernel crypto API backend" | **merged** to master 2026-10-23 (da0903a63). Not in any release: not in 2.4.5, not in `zfs-2.4.6-staging`; will ship in 2.5 | **this route** |
| openzfs/zfs #18884 "zio_crypt: establish platform interface" (prerequisite) | landed on master by commits 008cd4505, 67458871e, 542327a8c, 1df943d88, f70484101 (PR shows "closed", merged by hand) | backported |
| issue **#12171** "use ARM crypto extensions" | open | — |
| PR **#16601** (WIP, OpenSSL ARMv8 AES-GCM into the ICP) | open, draft, last touched 2026-11-13 | no |
| PR #18743 (ICP: ARMv8 CE AES + PMULL) | open; its own description notes the in-kernel path is gated off on Linux >= 6.2 because `kernel_neon_begin/end` are GPL-only | no |

The ICP routes are unmerged and would also need a kernel export change (NEON begin/end). The
kernel-crypto route is merged upstream, reviewed by the maintainers, and uses the kernel's
`gcm-aes-ce` (built in: `CONFIG_CRYPTO_GHASH_ARM64_CE=y`).

## What is here

| File | What |
| --- | --- |
| `zfs-2.4.5-kcapi-linux.patch` | the backport, Linux paths only, applies to the Debian `zfs-dkms_2.4.5-1` source (offset 1 line in `include/Makefile.am`). 16 files |
| `make-patch.sh` | regenerates that patch from upstream git (cherry-picks 1004b197b, 008cd4505, 67458871e, 542327a8c, 1df943d88, f70484101, b6dde8a17, da0903a63 onto `zfs-2.4.5`, four mechanical conflict resolutions), checks the crypto files are byte-identical to master, prints the sha256 (reproduced: `f6a9eb96…14d4`) |
| `0028-crypto-export-the-AEAD-and-shash-API-used-by-OpenZFS.patch` | kernel patch for `kernel/patches/`: 12 `EXPORT_SYMBOL_GPL` -> `EXPORT_SYMBOL` in `crypto/aead.c`, `api.c`, `shash.c` |
| `build-zfs.sh.patch` | change to `image/build-zfs.sh`: apply the patch, regenerate configure, and **fail the build** if configure did not select the backend (`HAVE_KERNEL_CRYPTO`); `ZFS_KCAPI=0` builds stock |
| `d7-crypto-bench.sh` | D7, one command on the box (not run there) |
| `tests/` | qemu harness (`vm.sh`, `init`, `run.sh`, `lib.sh`), ZTS runfile and VM init |
| `results/` | logs of the runs below |
| `0034-arm64-fpsimd-export-kernel_neon_begin-end-without-th.patch` | NEON part (below): kernel patch for `kernel/patches/` |
| `build-zfs.sh-neon-guard.patch` | NEON part: optional fail-closed check for `image/build-zfs.sh` |
| `tests/neon/` | NEON part: qemu init, ZTS runfile, VM and rootfs scripts |

### Why the backport is safe to carry

- `module/zfs/zio_crypt.c` (the common logic: key wrap, IV/salt, MAC layout, objset HMACs),
  `zio_crypt_os_kcapi.c`, `zio_crypt_os_icp.c`'s interface and `kernel-crypto.m4` are
  **byte-identical** to master at da0903a63 (`make-patch.sh` checks it). The old
  `module/os/linux/zfs/zio_crypt.c` in 2.4.5 differed from master's pre-refactor copy only in the
  license header, so no 2.4.x fix is lost.
- Debian's dkms source differs from upstream 2.4.5 only in build files: `module/` and `include/`
  are identical.
- Userspace stays Debian's stock 2.4.5 (libzpool always uses the ICP; the patch is kernel-only in
  effect).

### Licensing (how the module links)

The kernel exports the crypto API GPL-only; ZFS is CDDL. Upstream's answer is a configure probe:
the backend is built only if the kernel exports the symbols non-GPL, otherwise the ICP is used
(silently). We build our own kernel, so `0028-…patch` exports exactly the 12 symbols the module
links (`crypto_alloc_aead`, `crypto_aead_setkey`, `crypto_aead_setauthsize`, `crypto_aead_encrypt`,
`crypto_aead_decrypt`, `crypto_req_done`, `crypto_destroy_tfm`, `crypto_alloc_shash`,
`crypto_shash_setkey`, `crypto_shash_digest`, `crypto_shash_init`, `crypto_shash_finup`; `nm -u`
on the built `zfs.ko` lists exactly these). This is the same position as Asahi users of the PR: fine
for a private build that is never distributed; do not publish the image or modules.

### Kernel config

No change is required: `CRYPTO_GHASH_ARM64_CE=y` provides `gcm(aes)` as `gcm-aes-ce` (priority 300,
built in), `CRYPTO_AEAD2`/`CRYPTO_HASH2` are built in. `hmac(sha512)` (key and objset MACs) comes
from `sha512.ko` (`CONFIG_CRYPTO_SHA512=m`) by module autoload at first key load; it worked in
qemu. Recommended for robustness at boot import: **`CONFIG_CRYPTO_SHA512=y`**. Only needed if
anyone ever uses aes-*-ccm: `CRYPTO_CCM`/`CRYPTO_CTR` (both `=m` today, autoloaded).

## Evidence (qemu, `-cpu cortex-a57 -smp 4`, our 7.3.8 config + tests/qemu.config + tcrypt)

Kernel: our 7.3.8 tree + `0028`. Two module sets built by the patched `build-zfs.sh` against it:
**stock** (`ZFS_KCAPI=0`, ICP, `icp_gcm_impl` = generic) and **kcapi**. Rootfs: the image's
`root.erofs`. Pool: raidz2 over 6 x 4 GB.

### 1. On-disk compatibility: 103 PASS, 0 FAIL (`results/compat-qemu-20261208.log`)

Module swapped between boots, every step on the same pool:

| Boot | Module | What | Result |
| --- | --- | --- | --- |
| p1 | stock | create raidz2; `aes-256-gcm` root (raw key) with 128K, 1M-recordsize, dedup and zvol children; an `aes-256-ccm` root; 217 files each (sizes 1 B to 8 MiB, compressible, 200 small); raw `send -w -R` | streams written |
| p2 | kcapi | read stock data, sha256 of every file, zvol; scrub; raw recv of stock's streams and verify; write set B; **write the same 8 MiB into the dedup dataset**; change-key (rewrap by kcapi); raw full + incremental sends | all PASS; **dedup ratio 3.00x**: kcapi's blocks deduplicated against stock's, i.e. byte-identical ciphertext and MAC (1.50x had they differed) |
| p3 | stock | read everything kcapi wrote, scrub, raw recv kcapi's full and incremental streams, load with the rewrapped key, verify | all PASS |
| p4-p6, p7-p9 | kcapi / stock alternating | `sync=always` writes, power off without export or txg sync (`zfs_txg_timeout=3600`); next boot with the *other* module claims and replays the encrypted ZIL | PASS both ways; `zdb -iv` before replay shows 19 log records (TX_WRITE copied and indirect) |

(The first p2/p3 pass had two harness mistakes, a wrong dedup expectation and an incremental recv
without `-F`; fixed and the whole sequence re-run from a new pool. The diagnosis showed a failed
raw recv still rewrites `keylocation`: stock libzfs behaviour, unrelated to the backend.)

### 2. Speed (relative only: TCG emulates both code paths, so absolute numbers mean nothing)

Interleaved in one boot (module swapped 3 times, 256 MiB, recordsize 1M, compression off,
export/import before reads; `results/bench-qemu-20261208.log`):

| MB/s (TCG) | stock (ICP generic) | kcapi (gcm-aes-ce) | plain, no encryption |
| --- | --- | --- | --- |
| aes-256-gcm write | 24-30 | 100-132 | 150-186 |
| aes-256-gcm read | 27-32 | 226-258 | 222-497 |

About **4-5x on writes and 8-9x on reads** under emulation; with kcapi the encrypted dataset runs
at 65-80 % of plain write and about half to all of plain read (noisy: another agent's qemu shared the host).
Kernel `tcrypt mode=211`: gcm-aes-ce at ~120-160 MB/s per op in TCG. On real A57s the kernel's
GCM is typically around 1 GB/s per core, the ICP's generic C far below that; **D7 measures it**.

The D7 script's dry run in qemu (`results/d7-dryrun-qemu-20261208.txt`, fio, 4-disk file raidz2
and a RAM pool) agrees: RAM pool aes-256-gcm write 29 -> 158 MB/s, read 34 -> 243 MB/s; plain
~300 / ~950 MB/s either way. Note the encrypted *warm* read stays slow on stock (34 MB/s): the ARC
keeps blocks encrypted, so every read decrypts, cached or not.

### 3. ZFS's own tests

- **ZTS encryption subset** (`tests/zfs-accel.run`, 57 tests incl. setup/cleanup: zfs_create
  encrypted + crypt_combos (all 6 suites), change-key x8, load-key, unload-key, clone_encrypted,
  receive raw/encrypted x6, zpool_import_encrypted x2, 13 rsend raw/encrypted) in qemu with the
  **kcapi** module, Debian sid arm64 rootfs with zfs-test 2.4.5: **51 PASS, 6 FAIL**
  (`results/zts-kcapi-20261208.txt`). All six are the VM's environment, shown by rerunning them
  under **both** modules (`results/zts-rerun-failures-kcapi-vs-stock.txt`): with `/dev/fd` added,
  send_encrypted_hierarchy passes on both; the other five fail identically on stock and kcapi
  (three load-key tests need libcurl for an https keylocation, two need udev's `/dev/zvol` links).
  Encrypted zvols are covered by the drills above (zvol sha256, raw send/recv).
- **ztest** on the patched tree's userspace (x86, under a 2.5 GB memory cap; exercises the
  refactored common `zio_crypt.c` with the ICP backend, half of its datasets encrypted with random
  suites): 4-minute runs with 0 assertions (`results/ztest-20261208.txt`). Run 1 aborted on a
  missing hostid (multihost import; environment, fixed with `ZFS_HOSTID`); run 4 got a SIGTERM from
  outside with no assertion. The kernel backend itself cannot run in userspace; the drills and
  ZTS cover it.

## Merge steps

1. `cp 0028-crypto-export-the-AEAD-and-shash-API-used-by-OpenZFS.patch ../kernel/patches/` and
   (recommended) set `CONFIG_CRYPTO_SHA512=y` in `kernel/qnap_ts932px.config`. Rebuild the kernel
   (`kernel/build.sh`) and the qemu kernel.
2. `git apply services/qnap-linux/zfs-accel/build-zfs.sh.patch` (from the repo root). Build host
   needs `autoconf automake libtool` (installed on the build host 2026-12-08).
3. `image/build-zfs.sh <kernel-workdir>`: it now stops with "kernel crypto API backend not
   selected" if step 1 is missing. Check: `nm -u modules/zfs.ko | grep -c crypto_` = 12.
4. Build the image as usual; in the rig: `grep zio_crypt_aead_create /proc/kallsyms` (non-empty =
   kcapi), `tests/lib.sh` phases p1-p3 if wanted.
5. On the box, D7 once on the current (stock) image and once on the new one:
   `d7-crypto-bench.sh --pool tank` (milestone 2; it exports/imports `tank`).
6. Rollback: `ZFS_KCAPI=0` rebuild, or boot the other A/B slot. The pool is readable by either
   module (proved above), so no data step is involved.
7. When OpenZFS 2.5 ships with #19194, drop the zfs patch and keep `0028`.

## Risks

- Carrying 8 master commits on 2.4.5 until 2.5. Mitigated by byte-identity with master, the
  cross-module drills, ztest and the ZTS subset; upstream ran the full ZTS on master.
- The kernel symbol export is a local licensing workaround: private use only.
- A future kernel without `0028`: configure silently falls back to the ICP; the `build-zfs.sh`
  check turns that into a build failure.
- Fail-closed at runtime: if `gcm(aes)`/`hmac(sha512)` cannot be allocated, `zfs load-key` fails
  and the private datasets stay unmounted (no data at risk; other slot or ZFS_KCAPI=0 recovers).
- The backend copies each block once before encrypting in place (upstream design); CPU cost only.
- Untested here: `-cpu max`, real hardware, multi-hour load. D7 and the D6 soak cover the box.

---

# NEON part: raidz parity, fletcher_4, SHA-256 and BLAKE3 in SIMD (2026-12-09)

Status: **proposed, proven in qemu; not on the box.** Private build, not distributed (same
licensing position as `0031`).

## Problem (box, stock modules: `/var/tmp/qnap-m2/zfs-bench-kstats.txt`)

`fletcher_4_bench` has only scalar/superscalar (about 2.7 GB/s). `vdev_raidz_bench` has only
original/scalar (gen_pq 103 MB/s, rec_pq 69 MB/s). `chksum_bench` has no ARMv8-CE or NEON rows.
Cause: arm64 `kernel_neon_begin`/`kernel_neon_end` are `EXPORT_SYMBOL_GPL`
(`arch/arm64/kernel/fpsimd.c`). ZFS's `kernel-fpu.m4` then leaves `HAVE_KERNEL_NEON` undefined, and
`simd_aarch64.h` makes `kfpu_allowed()` 0. Every SIMD implementation's `is_supported()` is false.

## Fix: `0034-arm64-fpsimd-export-kernel_neon_begin-end-without-th.patch`

Two lines: `EXPORT_SYMBOL_GPL(kernel_neon_begin/end)` becomes `EXPORT_SYMBOL`. It sits on top of
0029-0033 (made on the tree with them applied; none of them touches `fpsimd.c`).

Nothing else is needed on 7.3. The probe for Linux >= 7.0 is `kernel_neon_state_license`
(begin/end take a `struct user_fpsimd_state *`), and OpenZFS 2.4.5 already has that variant
(`HAVE_KERNEL_NEON_STATE`). The CPU feature checks read `ID_AA64PFR0`/`ID_AA64ISAR0` with `mrs` and
link no symbol. Proof (`results/neon-configure-probe-20261209.txt`):
- configure prints "result: kernel_neon_* with state" and `HAVE_KERNEL_NEON 1` and
  `HAVE_KERNEL_NEON_STATE 1` are defined;
- `nm -u zfs.ko` lists only `kernel_neon_begin` and `kernel_neon_end` as new imports;
- `Module.symvers` shows both as `EXPORT_SYMBOL`.

Kernel config: no change. `CONFIG_KERNEL_MODE_NEON=y` is already set.

## Evidence (qemu `-cpu cortex-a57 -smp 4 -m 2G`, 7.3.8 with 0029-0034, ZFS 2.4.5 + kcapi)

Two module builds against the same kernel:
- "neon": `image/build-zfs.sh` as is;
- "noneon": same source and configure, with `HAVE_KERNEL_NEON*` commented out of `zfs_config.h`.
  This reproduces what the box runs today.

### 1. Implementations listed and picked (`results/neon-core-qemu-20261209.log`)

| kstat | noneon (as the box today) | neon (0034) |
| --- | --- | --- |
| `vdev_raidz_bench` | original, scalar | + **aarch64_neon, aarch64_neonx2** |
| `fletcher_4_bench` | scalar, superscalar, superscalar4 | + **aarch64_neon** (fastest, native) |
| `chksum_bench` sha256 | generic, armv7 | + **neon, armv8-ce** |
| `chksum_bench` blake3 | generic | + **sse2, sse41** (SIMDe: these are NEON code on arm64) |
| `chksum_bench` sha512 | generic, armv7 | unchanged: the only arm64 SIMD path is armv8-ce, which needs the SHA512 extension. The Cortex-A57 lacks it (cpuinfo: `sha1 sha2`, no `sha512`), so this is correct |

`zfs_vdev_raidz_impl` lists `cycle [fastest] original scalar aarch64_neon aarch64_neonx2`. Under
TCG, "fastest" picked aarch64_neon for gen_p, gen_pq, gen_pqr and rec_p, and scalar for the other
rec_* (see the caveat in section 3). The box re-benchmarks at module load and picks for itself.

### 2. Correctness: all passed

- **raidz2, 6 disks, fletcher4, sha256 and blake3 datasets, `core` log:**
  1. noneon writes A. Verify and scrub are clean.
  2. Switch to neon: A verifies, scrub is clean. Neon writes B; A and B verify and scrub clean.
  3. 64 MiB of random bytes on the same offsets of 2 disks, plus another 32 MiB on one of them.
     Reads under damage verify OK (both disks show CKSUM errors, so rec_pq ran). Scrub repaired
     40.9M with 0 errors, the second scrub repaired 0B, and A and B verify.
  4. Reverse cross-check: noneon reads A and B, written and repaired by neon, and scrubs clean.
  5. Two disks zeroed over their first 200 MiB (labels and data): A and B verify while degraded.
     Scrub repaired 39.3M with 0 errors, then 0B on the second scrub.
- **Each NEON path forced** (`forced` log), so the run does not depend on TCG's "fastest" pick:
  - raidz `aarch64_neon` with fletcher `aarch64_neon`, sha256 `armv8-ce` and blake3 `sse2`;
  - then `aarch64_neonx2` with `aarch64_neon`, sha256 `neon` and blake3 `sse41`.
  For each: write and verify, 2-disk damage (33-34 CKSUM per disk, self-healed on read), 2 disks
  wiped (285-925 CKSUM, repaired), scrub clean, verify OK. Then a pool written with forced NEON is
  read and scrubbed clean by noneon.
- **`raidz_test -v`** (userspace, every impl against the reference): aarch64_neon and
  aarch64_neonx2 PASS for all 7 rec methods.
- **ZTS with the neon module, 29/29 PASS** (`results/neon-zts-qemu-20261209.txt`, 26 min):
  - checksum: run_sha2/blake3/edonr/skein, filetest_001/002;
  - raidz: 001_neg, 002_pos (raidz_test sweep, 300 s), dedup_overrun, zinject;
  - redundancy: raidz, raidz1, raidz2, raidz3;
  - zpool_scrub: 002-005, multiple_copies, error_scrub_001/002.

### 3. Speed (relative only)

TCG emulates NEON and the SHA instructions in C helpers, so these numbers are not hardware
numbers. The rows come from the same kstat table in the same boot:
- raidz gen_pq: aarch64_neon 142 vs scalar 52 MB/s (2.7x);
- raidz gen_pqr: 95 vs 66 MB/s (1.4x);
- raidz gen_p: 259 vs 238 MB/s;
- fletcher_4: 1.99 vs 1.71 GB/s;
- blake3: sse2 (NEON) 320-374 vs generic 80-100 MB/s (3.7x);
- sha256: neon 141 vs generic 128 MB/s. armv8-ce shows no gain under TCG.

On silicon, NEON parity and the SHA-256 CE instructions should be several times faster than these
ratios, and TCG's rec_* picks will not carry over. **The box agent's kstats after the merge are the
real numbers** (compare with the stock gen_pq of 103 MB/s per core).

## Merge steps (NEON)

1. `cp 0034-arm64-fpsimd-export-kernel_neon_begin-end-without-th.patch ../kernel/patches/`, then
   rebuild the kernel. No config change.
2. Optional, recommended: `git apply services/qnap-linux/zfs-accel/build-zfs.sh-neon-guard.patch`.
   `build-zfs.sh` then stops if configure did not define `HAVE_KERNEL_NEON`; `ZFS_NEON=0` skips the
   check. Checked with `git apply --check` against `image/build-zfs.sh` at d26c187.
3. Rebuild ZFS with `image/build-zfs.sh <kernel-workdir>` (no other change). Check:
   `grep NEON <out>/src/zfs_config.h` shows both defines, and `nm -u modules/zfs.ko | grep -c
   kernel_neon` = 2.
4. On the box after boot, check:
   - `cat /proc/spl/kstat/zfs/{vdev_raidz_bench,fletcher_4_bench,chksum_bench}` lists
     aarch64_neon/aarch64_neonx2, sha256-armv8-ce and blake3-sse2/sse41;
   - `cat /sys/module/zfs/parameters/zfs_vdev_raidz_impl`;
   - a scrub of `tank` is clean.
5. Rollback: boot the other A/B slot, or rebuild without 0034. The on-disk format does not change.
   The noneon and neon builds read each other's pools (proved above). A runtime fallback needs no
   rebuild: `echo scalar > /sys/module/zfs/parameters/zfs_vdev_raidz_impl` (likewise
   `zfs_fletcher_4_impl`, `zfs_sha256_impl`, `zfs_blake3_impl`).

## Risks (NEON)

- Licensing: same position as `0031`. A private build, never distributed.
- The kernel-mode NEON regions are preemptible on 7.x (the state buffer lives in ZFS's kfpu_ctx).
  This is upstream ZFS's normal arm64 path on GPL-compatible kernels and distro kernels with
  patched exports; we add no new code.
- Untested here: real Alpine V2 silicon and multi-hour load. The box agent's bench and the next
  soak cover them.

Reproduce: `tests/neon/fixup.sh` populates the ZTS rootfs (the mmdebstrap and mkfs steps are in its
header). `tests/neon/vm-neon.sh core|forced|zts` boots it. All runs used
`systemd-run --scope -p MemoryMax=2500M`.
