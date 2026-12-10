# Xiaomi 15 (`dada`) memcomp On-Device A/B Runbook

> **Status**: Updated after on-device cmdline audit (2026-12-10). Do **not** flash or apply global memory pressure without explicit user time-window approval and Lead sign-off.  
> **Baseline**: Same source tree `origin/main@c09685f` (`6.6.144-android15-8-4k`, all-fixes `0007..0010`).  
> **Single variable**: Compile-time `CONFIG_MEMCOMP=y` (`use_memcomp=true`) vs `CONFIG_MEMCOMP=n` (`use_memcomp=false`).

---

## 0. Critical Warning: Why `memcomp.compressor=dsh_none` Is NOT a Valid Control

On-device verification proved that booting with `cmdline` `memcomp.compressor=dsh_none` **does NOT disable memcomp**:

- `patches/memcomp/0001-mm-memcomp-add-the-in-memory-compression-core.patch:874-882` (`memcomp_compressor_setup()`) only `strscpy()`s the string into `memcomp_compressor`; there is **no disable semantic**.
- When the requested algorithm (`dsh_none`) is unavailable, `memcomp_init()` logs `memcomp: falling back to zstd` and runs memcomp normally (`/sys/kernel/mm/memcomp/stat` keeps counting).
- Consequently, **all cmdline-only B images (`allfixB-no-memcomp-avbf.img` `907685b0…`, `armB-no-memcomp-avbf.img`, `fixB-no-memcomp-avbf.img` `2d9c71c8…`) are INVALID as memcomp-OFF controls**. Never use them for A/B discrimination, or the control arm will silently run memcomp (`zstd`) and produce a false control.
- Note additionally that `fixB-no-memcomp-avbf.img` (`2d9c71c8…`) and `fixA-Image` (`daa309ca…`) had a 2512 B header-offset shift (`arm64 Image magic: False`, unbootable).

The **only valid single-variable control arm** is a same-tree **`CONFIG_MEMCOMP=n`** (`use_memcomp=false`) build.

---

## 1. Verified Asset Table & Mandatory Pre-Flash Gate

### 1.1 Active A/B Pair (`CONFIG_MEMCOMP=y` vs `CONFIG_MEMCOMP=n`)

| Arm | Image Path | Build Source | File Size | Image SHA-256 | `CONFIG_MEMCOMP` | Expected Runtime State |
| --- | --- | --- | --- | --- | --- | --- |
| **A** (memcomp ON, all-fixes `0007..0010`) | `artifacts/memcomp-migrate-v4-avbf.img` | `main` all-fixes (`use_memcomp=true use_lz4kd=true`) | `100663296 B` | `7ec6ea82df41d429c7bbf2663bb75d3aa507ae335ef31ca4026a1200521fac42` | `CONFIG_MEMCOMP=y` | `memcomp_present=1`, `compressor=zstd`, `stat` actively counting, `zram0` online |
| **Control** (memcomp OFF, `CONFIG_MEMCOMP=n`) | `control-nomemcomp-boot.img` (CI `48529428024`) | `main@c09685f` (`use_memcomp=false use_lz4kd=true`) | `100663296 B` | `35483285b35343423ab5922fa05214be307391ac4eb4c9c1ed650c2d83fedd3c` | `# CONFIG_MEMCOMP is not set` | `memcomp_present=0` (`/sys/kernel/mm/memcomp` absent), `zram0` (`lz4kd`) online |

> Future follow-up arm **A+** (once `0011` A4 + `0012` A2 merge into `main`): rebuild from the updated `main` with `use_memcomp=true use_lz4kd=true` and verify against the same pre-flash gate below before replacing Arm A.

### 1.2 Rollback Assets

| Asset | Path | SHA-256 | Purpose |
| --- | --- | --- | --- |
| **Known-good control** (`CONFIG_MEMCOMP=n`) | `control-nomemcomp-boot.img` (CI `48529428024`) | `35483285b35343423ab5922fa05214be307391ac4eb4c9c1ed650c2d83fedd3c` | Safe fallback without memcomp if stability is prioritized. |
| **All-fixes `AA`** (`0007..0010`) | `artifacts/memcomp-migrate-v4-avbf.img` | `7ec6ea82df41d429c7bbf2663bb75d3aa507ae335ef31ca4026a1200521fac42` | Baseline `0007..0010` memcomp image. |
| **Pre-migrate backup** | `artifacts/boot_a-backup-before-migrate.img` | `0d260c0b83fb56686ec288d7e9c6c0939ad4addf30752ed4b8e6e4a198e6b065` | Historical pre-0007..0010 backup (carries pre-0007 livelock; archive only). |

### 1.3 Mandatory Pre-Flash Gate (Dry-Run Command)

Run this read-only check on any candidate `boot.img` before flashing and confirm all assertions pass:

```bash
IMG_A="artifacts/memcomp-migrate-v4-avbf.img"
IMG_CTRL="<path-to>/control-nomemcomp-boot.img"

# 1. File SHA-256 matches table above
sha256sum "$IMG_A" "$IMG_CTRL"

# 2. Boot header v4, payload offset 4096, arm64 Image magic: True
python3 scripts/inspect_bootimg.py "$IMG_A"
python3 scripts/inspect_bootimg.py "$IMG_CTRL"

# 3. Valid AVB footer + chained vbmeta (100663296 B)
python3 scripts/check_avb_footer.py "$IMG_A"
python3 scripts/check_avb_footer.py "$IMG_CTRL"

# 4. Verify CONFIG_MEMCOMP single-variable delta directly from embedded IKCONFIG
python3 scripts/extract_ikconfig.py "$IMG_A"    | grep -E 'CONFIG_MEMCOMP=|CONFIG_ZRAM='
python3 scripts/extract_ikconfig.py "$IMG_CTRL" | grep -E 'CONFIG_MEMCOMP|CONFIG_ZRAM='

# 5. Probe script syntax
bash -n artifacts/recon/ab/device-probe.sh
```

Required IKCONFIG delta:
- Arm **A**: `CONFIG_MEMCOMP=y`, `CONFIG_ZRAM=y`
- Arm **Control**: `# CONFIG_MEMCOMP is not set` (or absent), `CONFIG_ZRAM=y`

---

## 2. Three-Step Execution (After User Grants Time Window)

Prerequisite: ADB connected (`82481a60`), battery ≥ 50%, pre-flash gate (§1.3) green, and current tombstone baseline recorded (`ls /data/tombstones`).

### Step 1 — Arm **A** (`CONFIG_MEMCOMP=y`)

1. If Arm A is not already flashed on `boot_a`:
   ```bash
   adb reboot bootloader
   fastboot flash boot_a artifacts/memcomp-migrate-v4-avbf.img
   fastboot reboot
   adb wait-for-device
   ```
2. Push `device-probe.sh` and capture `boot-state.txt`:
   - Confirm `memcomp_present=1`, `compressor=zstd`, `swaps=` lists `/dev/block/zram0`.
   - Confirm `dmesg` does **not** report memcomp init failure.
3. Run the controlled observation / pressure window while sampling `device-probe.sh` every ~10 s + `dmesg | tail -40`.

### Step 2 — Control Arm (`CONFIG_MEMCOMP=n`, CI `48529428024`)

1. Flash `control-nomemcomp-boot.img` (`35483285…`):
   ```bash
   adb reboot bootloader
   fastboot flash boot_a <path-to>/control-nomemcomp-boot.img
   fastboot reboot
   adb wait-for-device
   ```
2. Capture `boot-state.txt` immediately after boot and **enforce the control gate**:
   - **Must** observe `memcomp_present=0` (`/sys/kernel/mm/memcomp` does not exist).
   - **Must** observe `swaps=` lists `/dev/block/zram0` (`lz4kd` active).
   - If `memcomp_present=1`, **ABORT IMMEDIATELY** (wrong image flashed).
3. Run the **identical** workload/driver and sampling loop for at least the same duration and equal-or-higher memory pressure exposure (`AnonPages` peak, `MemFree` minimum, PSI).

### Step 3 — Restore Target Image & Archive Comparison

Restore the user-approved daily image (`control-nomemcomp-boot.img` for safety, or newly built `0011+0012` Arm A+ if proceeding to the next experiment):

```bash
adb reboot bootloader
fastboot flash boot_a <approved-restore-image.img>
fastboot reboot
adb wait-for-device
```

Verify post-restore health (`sys.boot_completed=1`, `/dev/block/zram0` online, expected `memcomp_present`, no new tombstones), then compare Arm A vs Control using §4.

---

## 3. Observation Points & Sampled Fields

`artifacts/recon/ab/device-probe.sh` records the following key=value fields every ~10 s:

| Category | Sampled Fields | Why It Matters |
| --- | --- | --- |
| **Arm identity & liveness** | `sample_ts`, `uptime`, `kernel`, `cmdline`, `memcomp_present`, `compressor` | Proves `CONFIG_MEMCOMP=y` (`memcomp_present=1`, `compressor=zstd`) vs `CONFIG_MEMCOMP=n` (`memcomp_present=0`); detects reboot/hang. |
| **Crash detection** | `tombstones` (`/data/tombstones`), `dmesg-tail.txt` | Primary event detector. Any new tombstone must be inspected for `composer-service` + `DemuraStateEnabled::HandleBacklightEvent -> StageData` + `Scudo ERROR: internal unmap failure ... Addr 0x0 Size 0` + 16-byte `H->MemMap == {0, 0}` sandwich signature. |
| **memcomp activity** | `stat` (stored / compressed / pool), `user_events` (evictions / refaults), `incomp_skip`, `memcomp_events` | Quantifies memcomp eviction churn & compression ratio in Arm A; confirms complete absence in Control. |
| **zram & swap coexistence** | `swaps`, `zram_algos`, `recomp`, `zram_mm_stat`, `zram_disksize` | Confirms `zram0` (`lz4kd`) functions in both arms. |
| **Pressure exposure parity** | `meminfo` (`MemFree`, `MemAvailable`, `AnonPages`, `Cached`, `SwapTotal`, `SwapFree`), `psi_mem`, `vmstat` (`pswpin`, `pswpout`, `workingset_refault_anon`) | **Exposure-matching guard**: ensures a silent arm experienced equal or greater pressure than the crashing arm. |

---

## 4. Judgement Window & Decision Matrix

- **Controlled stress window**: ≥ **45 minutes** (or ≥ **2×** Arm A's time-to-crash, e.g. ≥ 32–45 min when Arm A crashes at 16 min), **or** **6 hours** under daily soak; early stop upon reproducing a verified matching `composer-service` Scudo `H->MemMap == {0, 0}` tombstone.
- **Exposure comparability check**: Control must reach equal-or-higher peak `AnonPages`, equal-or-lower minimum `MemFree`, and comparable display backlight toggle count.

| Arm A (`CONFIG_MEMCOMP=y`) | Control (`CONFIG_MEMCOMP=n`) | Exposure Comparable? | Verdict | Next Action |
| --- | --- | --- | --- | --- |
| Matching `H->MemMap={0,0}` crash | Matching `H->MemMap={0,0}` crash | Any | **H2 (Non-memcomp / Vendor HAL)** | memcomp cleared; focus on vendor display HAL (`Demura`) / `mi_reclaim` / `mi_mempool` / `mi_low_lat_mem`. |
| Matching `H->MemMap={0,0}` crash | 0 matching crashes | **Yes** (`Control` ≥ Arm A pressure) | **H1 (memcomp-involved)** | Proceed to Arm **A+** (`+0011` A4 / `+0012` A2) under identical driver to test whether eliminating 2.08× eviction churn & `nr_reclaimed==0` stalls shifts or eliminates time-to-crash. |
| Matching `H->MemMap={0,0}` crash | 0 matching crashes | **No** (`Control` under-stressed) | **Inconclusive** | Extend Control window or raise pressure to match Arm A before concluding H1. |
| 0 crashes | 0 crashes | **Yes** | **Non-reproducing on tested build** | Proceed to 24 h daily soak. |

---

## 5. Failure & Emergency Rollback Procedure

Trigger immediate rollback if any of the following occurs:
1. `sys.boot_completed != 1` within 240 s, or `memcomp_present` mismatches the expected arm.
2. Repeated kernel panic / bootloop / display black-screen.
3. User requests abort during the window.

### Rollback Commands

- **Device reachable via ADB**:
  ```bash
  adb reboot bootloader
  fastboot flash boot_a <path-to>/control-nomemcomp-boot.img
  fastboot reboot
  ```
- **Device stuck at boot / black screen (no ADB)**:
  1. Hold **Power + Volume Down** (~10 s) to enter Fastboot mode.
  2. Verify `fastboot devices` lists `82481a60` and `fastboot getvar current-slot` returns `a`.
  3. Flash the known-good image (`control-nomemcomp-boot.img` `35483285…` or `artifacts/memcomp-migrate-v4-avbf.img` `7ec6ea82…`):
     ```bash
     fastboot flash boot_a <path-to>/control-nomemcomp-boot.img
     fastboot reboot
     ```
  4. Verify `adb wait-for-device` + `sys.boot_completed=1`, and archive `/sys/fs/pstore/*` (if present) and `dmesg`.
