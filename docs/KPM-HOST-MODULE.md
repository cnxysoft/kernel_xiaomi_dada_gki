# KPM host module (`kpm_host`)

KernelPatch KPM works on this kernel, but only while the **KPM host module**
(a KernelPatch LKM built by the SukiSU-Nova project) is loaded.  Without it the
kernel still reports `kpm supported=1` through the extension API, because the
capability bit comes from the KernelSU side, and every `ksud kpm` call then
fails with `Operation not supported on transport endpoint (-95)`.

This module loads the host module at boot so KPM is available all the time and
the user does not have to install it from the manager first.

## Where the host module comes from

The SukiSU-Nova manager APK ships one host module per KMI:

```
assets/kpm/modules/kpm-android12-5.10.ko
assets/kpm/modules/kpm-android13-5.10.ko
assets/kpm/modules/kpm-android13-5.15.ko
assets/kpm/modules/kpm-android14-5.15.ko
assets/kpm/modules/kpm-android14-6.1.ko
assets/kpm/modules/kpm-android15-6.6.ko     <- this device
assets/kpm/modules/kpm-android16-6.12.ko
assets/kpm/modules/kpm-android17-6.18.ko
```

`scripts/build_kpm_host_module.py` takes `--apk <manager.apk>` (and optionally
`--kmi android15-6.6`), extracts that file, checks it is an AArch64 ELF with a
`.modinfo` section, and packs it into `artifacts/kpm_host-<version>.zip`
together with `modules/kpm-host`.

The ko is **not** committed to this repository: it is a binary from the
manager's release, and the build script rebuilds the zip from the APK the user
already has.

## What is in the zip

| Path | Purpose |
| --- | --- |
| `module.prop` | module metadata (`id=kpm_host`) |
| `bin/kpm-host.sh` | `boot` / `status` / `load` / `unload` helper |
| `service.sh` | late_start service, waits for `ksud` and calls `boot` |
| `post-fs-data.sh` | intentionally does nothing (ksud is not up that early) |
| `kpm-android15-6.6.ko` | the host module taken from the manager APK |

`service.sh` runs `ksud insmod <ko>`.  `ksud insmod` passes the
`MODULE_INIT_IGNORE_VERMAGIC` / `_MODVERSIONS` flags, so the host module does not
have to carry this kernel's exact build string:

```
kpm-android15-6.6.ko vermagic: 6.6.127-4k-g46a034eca005-dirty ...
kernel vermagic             : 6.6.144-android15-8-4k ...
```

That mismatch is expected and harmless here; plain `insmod` would reject it,
which is why the helper falls back to `insmod` only when `ksud insmod` fails.

## Install

```sh
# 1. build the zip from the manager APK you installed
python scripts/build_kpm_host_module.py \
    --apk "path/to/SukiSU_Nova_v3.0.0-r1_35138-arm64-v8a-release.apk"

# 2. install and reboot
adb push artifacts/kpm_host-v1.0.0.zip /data/local/tmp/
adb shell su -c "ksud module install /data/local/tmp/kpm_host-v1.0.0.zip"
adb reboot
```

## Verify

```sh
adb shell su -c "sh /data/adb/modules/kpm_host/bin/kpm-host.sh status"
```

Healthy output on this device:

```
ko: /data/adb/modules/kpm_host/kpm-android15-6.6.ko
host: loaded
KernelPatchModule 733184 0 - Live 0x0000000000000000 (O)
kpm version: KernelPatchModule 0.1 kver=06067f kpver=000100
kpm list:
```

and, after loading a module:

```sh
adb shell su -c "ksud kpm load /data/local/tmp/kpm_noop.kpm"
adb shell su -c "ksud kpm list"          # kpm-noop
adb shell su -c "dmesg | grep kpm"       # kpm: loaded kpm-noop (1.0.0)
```

Boot log of a healthy load:

```
kpm: accctl: avc_denied hooked at ...
kpm: kconfig loaded, 220634 bytes
kpm: ABI v2 supercall installed at ... (wrapper)
kpm: ready, kver=06067f
```

## Why not our own LKM

`feat/kpm-lkm` (patches in `patches/kernelpatch*`, script
`scripts/65_build_kp_lkm.sh`) builds KernelPatch from the upstream pin plus a
SukiSU supercall shim.  That build loads, but any `ksud kpm load` freezes the
device inside `kp_call_init` (stage probe: stage 7 returns cleanly, stage 8
never returns, even for a `.kpm` whose init is `return 0;`).

The upstream-as-is variant (`feat/kpm-host`, `scripts/65b_build_kp_host.sh`,
run 48319417413) does not help either: it installs the APatch supercall and the
su/manager hooks, so `ksud` cannot drive it and it takes root away from
KernelSU on this kernel.

The host module shipped by the manager has neither problem: it is the KPM-only
build of KernelPatch that the manager's own `ksud` protocol expects.  Using it
is the supported pairing, and this module only adds "load it at boot".

## Limits

- The host module is loaded with `ksud insmod`; if `ksud` is not reachable yet
  the helper retries for about 60 seconds and then gives up.  Run
  `kpm-host.sh load` manually to retry.
- KPM modules loaded at runtime are **not** persisted across reboots; only the
  host is.  Load the `.kpm` files you need after boot (manager UI or `ksud kpm
  load`).
- Uninstalling the module also unloads the host (`uninstall.sh` runs
  `rmmod KernelPatchModule`), which makes every `ksud kpm` call fail again.

## Evidence (device `82481a60`, kernel `6.6.144-android15-8-4k`)

| Step | Result |
| --- | --- |
| `ksud insmod` manager host module | `Loaded kernel module`, `KernelPatchModule 733184` |
| `su -c id` with the host loaded | `uid=0(root) u:r=ksu:s0` (root untouched) |
| `ksud kpm load kpm_noop.kpm` | rc=0, no freeze |
| `ksud kpm list` | `kpm-noop` |
| reboot with this module installed | host loaded at 23.8 s, `kpm: ready, kver=06067f` |
| KPM load after the reboot | rc=0, `kpm-noop` listed again |
