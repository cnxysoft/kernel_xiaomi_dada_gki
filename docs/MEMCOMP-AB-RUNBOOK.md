# Xiaomi 15 (`dada`) memcomp On-Device A/B Runbook

> **Status**: Draft — **dry-run verified only**. Do **not** flash or apply global memory pressure without explicit user time-window approval and Lead sign-off.  
> **Baseline**: All-fixes `0007..0010` kernel (`6.6.144-android15-8-4k`, `#1 SMP PREEMPT Thu Dec 10 05:47:18 UTC 2026`).  
> **Single variable**: Boot header `cmdline` only (`""` vs `memcomp.compressor=dsh_none`). Both arms carry the **byte-identical** kernel `Image` payload.

---

## 0. Verified Asset Table & Mandatory Pre-Flash Gate

### 0.1 Active A/B Pair (`AA` / `AB` — All-Fixes Baseline)

| Arm | `ab-run.sh` arg | Image Path | File Size | Image SHA-256 | Boot Header `cmdline` | Kernel Payload SHA-256 (`offset 4096`, `37886464 B`) |
| --- | --- | --- | --- | --- | --- | --- |
| **AA** (memcomp ON) | `AA` / `ALLFIXA` | `artifacts/memcomp-migrate-v4-avbf.img` | `100663296 B` | `7ec6ea82df41d429c7bbf2663bb75d3aa507ae335ef31ca4026a1200521fac42` | `""` (empty) | `ceb145d494b7341f07e6246129b5d0c8f53d1783f575463e3eb1545f472cc447` |
| **AB** (memcomp OFF) | `AB` / `ALLFIXB` | `artifacts/recon/ab/allfixB-no-memcomp-avbf.img` | `100663296 B` | `907685b02d671fd07ff1e843b9f4155b8ffe1e1f3195f6e4905da77e5f0c09b9` | `memcomp.compressor=dsh_none` | `ceb145d494b7341f07e6246129b5d0c8f53d1783f575463e3eb1545f472cc447` |

### 0.2 Rollback Assets

| Asset | Path | SHA-256 | Purpose |
| --- | --- | --- | --- |
| **Primary rollback** (known-good all-fixes `AA`) | `artifacts/memcomp-migrate-v4-avbf.img` | `7ec6ea82df41d429c7bbf2663bb75d3aa507ae335ef31ca4026a1200521fac42` | Default restore target after AB finishes or aborts. |
| **Pre-migrate backup** (pre-0007..0010 `boot_a`) | `artifacts/boot_a-backup-before-migrate.img` | `0d260c0b83fb56686ec288d7e9c6c0939ad4addf30752ed4b8e6e4a198e6b065` | Historical reference backup only (carries pre-0007 livelock). |

> **Deprecated / Do NOT Flash**: `artifacts/recon/ab/fixB-no-memcomp-avbf.img` (`2d9c71c8…`) and `artifacts/recon/ab/fixA-Image` (`daa309ca…`) are **invalid** — `fixA-Image` was extracted from boot v4 `header_size=1584` instead of page-aligned `4096`, shifting the kernel by `2512 B` (`arm64 Image magic: False`). Never pass `FA` or `FB` to `ab-run.sh`.

### 0.3 Mandatory Pre-Flash Gate (Dry-Run Command)

Run this read-only check before any flash and confirm all four assertions pass:

```bash
# 1. File SHA-256 matches table above
sha256sum artifacts/memcomp-migrate-v4-avbf.img artifacts/recon/ab/allfixB-no-memcomp-avbf.img

# 2. Boot header v4, payload offset 4096, arm64 Image magic: True, expected cmdline
python3 scripts/inspect_bootimg.py artifacts/memcomp-migrate-v4-avbf.img
python3 scripts/inspect_bootimg.py artifacts/recon/ab/allfixB-no-memcomp-avbf.img

# 3. Valid AVB footer + chained vbmeta (100663296 B)
python3 scripts/check_avb_footer.py artifacts/memcomp-migrate-v4-avbf.img
python3 scripts/check_avb_footer.py artifacts/recon/ab/allfixB-no-memcomp-avbf.img

# 4. Byte-identical kernel payload across both arms + script syntax
python3 -c '
import hashlib
p = lambda f: hashlib.sha256(open(f, "rb").read()[4096:4096+37886464]).hexdigest()
a, b = p("artifacts/memcomp-migrate-v4-avbf.img"), p("artifacts/recon/ab/allfixB-no-memcomp-avbf.img")
assert a == b == "ceb145d494b7341f07e6246129b5d0c8f53d1783f575463e3eb1545f472cc447", (a, b)
print("PAYLOAD MATCH OK:", a)
'
bash -n artifacts/recon/ab/ab-run.sh artifacts/recon/ab/device-probe.sh
```

**Dry-run record (2026-12-10)**: all 4 checks passed on `AA` (`7ec6ea82…`) and `AB` (`907685b0…`), payload sha256 `ceb145d4…` verified identical, `ab-run.sh` (`ROOT=../../..`, `AA|AB` cases) and `device-probe.sh` syntax OK.

---

## 1. Three-Step Execution (After User Grants Time Window)

Prerequisite: ADB connected (`82481a60`), battery ≥ 50%, pre-flash gate (§0.3) green, and current tombstone baseline recorded (`ls /data/tombstones`).

### Step 1 — Arm `AA` (memcomp ON, baseline already on `boot_a`)

If the device is already running `AA` (`7ec6ea82…`), use `--boot-only` to avoid an unnecessary flash; otherwise omit `--boot-only` to flash `AA` cleanly:

```bash
# Already booted on AA (skip flash):
bash artifacts/recon/ab/ab-run.sh AA 6 --boot-only

# Or fresh flash of AA:
bash artifacts/recon/ab/ab-run.sh AA 6
```

Confirm in `$OUT/boot-state.txt` before continuing:
- `cmdline=` does **not** contain `memcomp.compressor=dsh_none`
- `compressor=zstd` (`memcomp_active=Y`)
- `swaps=` lists `/dev/block/zram0`

### Step 2 — Arm `AB` (memcomp OFF, identical kernel payload)

Only proceed to `AB` after `AA` completes its window (or reproduces the target `composer` crash signature):

```bash
bash artifacts/recon/ab/ab-run.sh AB 6
```

Confirm in `$OUT/boot-state.txt` immediately after boot:
- `cmdline=` contains `memcomp.compressor=dsh_none`
- `memcomp_present=1` (sysfs exists), `compressor=dsh_none` (or empty/`none`) ⇒ `memcomp_active=N`
- `stat=` stays `0 0 0` throughout the run
- `swaps=` still lists `/dev/block/zram0` (`lz4kd` active)

### Step 3 — Restore `AA` & Archive Comparison

Immediately restore `AA` (`7ec6ea82…`) once `AB` completes (or aborts early):

```bash
adb reboot bootloader
fastboot flash boot_a artifacts/memcomp-migrate-v4-avbf.img
fastboot reboot
adb wait-for-device
```

Verify post-restore health (`sys.boot_completed=1`, `compressor=zstd`, `/dev/block/zram0` online, no new tombstones), then diff `$OUT_AA` vs `$OUT_AB` using the criteria in §3.

---

## 2. Observation Points & Sampled Fields

`artifacts/recon/ab/device-probe.sh` samples the following fields every ~10 s into `$OUT/samples.txt`, alongside `dmesg | tail -40` into `$OUT/dmesg-tail.txt` and `boot-state.txt` / `final-state.txt`:

| Category | Sampled Fields | Why It Matters |
| --- | --- | --- |
| **Arm identity & liveness** | `sample_ts`, `uptime`, `kernel`, `cmdline`, `memcomp_present`, `compressor` | Proves single-variable arm identity; detects silent kernel panic / soft reboot (`uptime` reset or ADB drop). |
| **Crash detection** | `tombstones` (`/data/tombstones` listing), `dmesg-tail.txt` | Primary event detector. Any new tombstone must be inspected for `composer-service` + `DemuraStateEnabled::HandleBacklightEvent` + `Scudo ERROR: internal unmap failure ... Addr 0x0 Size 0` + 16-byte `H->MemMap == {0, 0}` sandwich signature. |
| **memcomp activity** | `stat` (stored / compressed / pool bytes), `user_events` (evictions / refaults), `incomp_skip`, `memcomp_events` | Confirms `AA` actually exercised memcomp (`evictions`, `stored`, `refault/evictions` ratio) and `AB` remained inert (`stat == 0`). |
| **zram & swap coexistence** | `swaps`, `zram_algos`, `recomp`, `zram_mm_stat`, `zram_disksize` | Confirms `zram0` stays active in both arms and accepts incompressible fallback (`0007`) in `AA` and full anon swap in `AB`. |
| **Pressure exposure parity** | `meminfo` (`MemFree`, `MemAvailable`, `AnonPages`, `Cached`, `SwapTotal`, `SwapFree`), `psi_mem`, `vmstat` (`pswpin`, `pswpout`, `workingset_refault_anon`) | **Exposure-matching guard**: prevents falsely calling a quiet arm "clean" if it experienced materially lower memory pressure than the other arm. |
| **Display trigger** | `ab-run.sh` toggles `screen_brightness` (`260` ↔ `400`) each cycle | Exercises `DemuraStateEnabled::HandleBacklightEvent -> StageData` under memory pressure. |

---

## 3. Judgement Window & Decision Matrix

- **Minimum observation window**: **6 hours per arm** under comparable daily/controlled load, **or early stop** as soon as a verified matching `composer-service` Scudo `H->MemMap == {0, 0}` tombstone appears.
- **Exposure comparability check** (mandatory before declaring a silent arm negative): compare minimum `MemFree`, peak `AnonPages`, `psi_mem` `some/full` totals, and total reclaim activity (`user_events` evictions + `pswpout`) across `AA` and `AB`.

| `AA` (memcomp ON) | `AB` (memcomp OFF) | Exposure Comparable? | Verdict | Next Action |
| --- | --- | --- | --- | --- |
| Matching `H->MemMap={0,0}` crash | Matching `H->MemMap={0,0}` crash | Any | **H2 (Vendor / HAL / non-memcomp)** | memcomp cleared; pivot investigation to vendor display HAL (`Demura`) / `mi_reclaim` / `mi_mempool` / `mi_low_lat_mem`. |
| Matching `H->MemMap={0,0}` crash | 0 matching crashes | **Yes** (matched `MemFree` minima, PSI, reclaim volume) | **H1 (memcomp-involved)** | Capture full tombstone + `dmesg` + `memcomp` stats; bisect against remaining parity patches (`0011` A4 / `0012` A2) and vendor module interactions. |
| Matching `H->MemMap={0,0}` crash | 0 matching crashes | **No** (`AB` under-stressed) | **Inconclusive** | Extend `AB` window or match pressure profile before concluding H1. |
| 0 crashes | 0 crashes | **Yes** (comparable to historical `09:42`/`13:01` pressure) | **Non-reproducing on all-fixes** | Keep `AA` on device for 24 h+ daily soak; continue off-device QEMU parity verification (`0011` A4 / `0012` A2). |

---

## 4. Failure & Emergency Rollback Procedure

Trigger immediate rollback if any of the following occurs:
1. `ab-run.sh` logs `boot failed` (`sys.boot_completed != 1` within 240 s) or `ARM MISMATCH: abort`.
2. Repeated unexpected kernel panic / bootloop / display black-screen on `AB`.
3. User requests abort during the time window.

### Rollback Commands

- **Device reachable via ADB**:
  ```bash
  adb reboot bootloader
  fastboot flash boot_a artifacts/memcomp-migrate-v4-avbf.img
  fastboot reboot
  ```
- **Device stuck at boot / black screen (no ADB)**:
  1. Hold **Power + Volume Down** (~10 s) to enter Fastboot mode.
  2. Verify `fastboot devices` lists `82481a60`.
  3. Verify active slot (`fastboot getvar current-slot` — expected `a`) and flash `AA`:
     ```bash
     fastboot flash boot_a artifacts/memcomp-migrate-v4-avbf.img
     fastboot reboot
     ```
  4. Confirm `adb wait-for-device` and `sys.boot_completed=1`, then collect `/sys/fs/pstore/*` (if any) and `dmesg` before clearing state.
