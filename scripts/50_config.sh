#!/usr/bin/env bash
# Apply the local configuration on top of the upstream GKI defconfig.
#
# The fragment (config/dada.config) is appended to
# arch/arm64/configs/gki_defconfig, but every symbol it mentions is first
# removed from the upstream defconfig: kconfig would otherwise report
# "override: reassigning to symbol ..." for each of them and the result would
# depend on the order of the lines.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:?WORK is not set}"
KDIR="${WORK}/common"
REPO_ROOT="$(cd "${HERE}/.." && pwd)"
USE_WSF="${USE_WSF:-false}"
KERNEL_SOURCE="${KERNEL_SOURCE:-ack}"

DEFCONFIG="${KDIR}/arch/arm64/configs/gki_defconfig"
require_file "${DEFCONFIG}" "the GKI defconfig"

if [ "${KERNEL_SOURCE}" = "vendor" ]; then
	# The vendor tree brings its own configuration.  Only the version string
	# is changed, everything else is left exactly as the vendor ships it:
	# the whole point of this base is that it matches the OEM modules.
	FRAGMENT="${REPO_ROOT}/config/vendor.config"
	KSU_IN_TREE=true
else
	FRAGMENT="${REPO_ROOT}/config/dada.config"
	KSU_IN_TREE=false
fi
require_file "${FRAGMENT}" "the local configuration fragment"

# memcomp normally replaces the zram stack instead of adding to it: its own
# Kconfig requires !ZSWAP, and it takes a swap entry type out of MAX_SWAPFILES.
# MEMCOMP_WITH_ZRAM=true asks for the coexistence variant instead: memcomp
# compresses reclaimed anon pages while a built-in zram keeps providing the
# /dev/zram0 block device the vendor userspace expects (a kernel without it
# hangs Android before adbd).  See config/vendor-memcomp-zram.config.
MEMCOMP="${MEMCOMP:-false}"
MEMCOMP_WITH_ZRAM="${MEMCOMP_WITH_ZRAM:-false}"
MEMCOMP_COEXIST=false
if [ "${MEMCOMP}" = "true" ] && [ "${MEMCOMP_WITH_ZRAM}" = "true" ]; then
	MEMCOMP_COEXIST=true
fi

# The lz4kd compressor needs its own defconfig lines: the patch only adds
# the Kconfig declarations, so without the fragment the compressor would
# never be compiled in and the "lz4kd" build would be an exact copy of the
# baseline.  Only the vendor base needs it - the ACK base gets the very same
# symbols from config/dada.config.
FRAGMENTS=("${FRAGMENT}")
if [ "${KSU_IN_TREE}" = "true" ] && [ "${USE_LZ4KD:-true}" = "true" ] && [ "${MEMCOMP_COEXIST}" != "true" ]; then
	LZ4KD_FRAGMENT="${REPO_ROOT}/config/vendor-lz4kd.config"
	require_file "${LZ4KD_FRAGMENT}" "the vendor lz4kd configuration"
	FRAGMENTS+=("${LZ4KD_FRAGMENT}")
fi
if [ "${KSU_IN_TREE}" = "true" ] && [ "${VENDOR_ZRAM_BUILTIN:-false}" = "true" ]; then
	if [ "${USE_LZ4KD:-true}" = "true" ]; then
		die "VENDOR_ZRAM_BUILTIN and the lz4kd compressor want different default compressors"
	fi
	ZRAM_FRAGMENT="${REPO_ROOT}/config/vendor-zram-builtin.config"
	require_file "${ZRAM_FRAGMENT}" "the vendor built-in zram configuration"
	FRAGMENTS+=("${ZRAM_FRAGMENT}")
fi
# memcomp replaces the zram stack by default, so asking for both lz4kd/zram and
# memcomp is a configuration error there and fails here instead of letting
# kconfig silently drop one side.  MEMCOMP_WITH_ZRAM=true is the deliberate
# exception: it is the coexistence variant described above, and it needs the
# lz4kd compressor because the fragment keeps CONFIG_ZRAM_DEF_COMP_LZ4KD.
MEMCOMP="${MEMCOMP:-false}"
if [ "${MEMCOMP}" = "true" ]; then
	if [ "${KSU_IN_TREE}" != "true" ]; then
		die "MEMCOMP=true is only wired up for the vendor base (set KERNEL_SOURCE=vendor)"
	fi
	if [ "${MEMCOMP_WITH_ZRAM:-false}" = "true" ]; then
		if [ "${VENDOR_ZRAM_BUILTIN:-false}" = "true" ]; then
			die "MEMCOMP_WITH_ZRAM=true and VENDOR_ZRAM_BUILTIN=true are two zram variants: pick one"
		fi
		if [ "${USE_LZ4KD:-false}" != "true" ]; then
			die "MEMCOMP_WITH_ZRAM=true needs USE_LZ4KD=true: the coexistence fragment selects CONFIG_ZRAM_DEF_COMP_LZ4KD, whose symbol only exists after the lz4kd patch"
		fi
		MEMCOMP_FRAGMENT="${REPO_ROOT}/config/vendor-memcomp-zram.config"
		require_file "${MEMCOMP_FRAGMENT}" "the vendor memcomp+zram configuration"
		log "memcomp coexistence variant: memcomp for anon pages plus built-in zram for userspace"
	else
		if [ "${USE_LZ4KD:-true}" = "true" ] || [ "${VENDOR_ZRAM_BUILTIN:-false}" = "true" ]; then
			die "MEMCOMP=true replaces zram: set USE_LZ4KD=false and VENDOR_ZRAM_BUILTIN=false (or MEMCOMP_WITH_ZRAM=true for the coexistence variant)"
		fi
		MEMCOMP_FRAGMENT="${REPO_ROOT}/config/vendor-memcomp.config"
		require_file "${MEMCOMP_FRAGMENT}" "the vendor memcomp configuration"
	fi
	FRAGMENTS+=("${MEMCOMP_FRAGMENT}")
	if [ "${MEMCOMP_CONTROL:-false}" = "true" ]; then
		log "memcomp control build: the memcomp code is not applied, CONFIG_MEMCOMP will stay off"
	fi
fi
if [ "${KSU_IN_TREE}" = "true" ] && [ "${USE_WSF:-false}" = "true" ]; then
	WSF_FRAGMENT="${REPO_ROOT}/config/vendor-wsf.config"
	require_file "${WSF_FRAGMENT}" "the vendor WSF configuration"
	FRAGMENTS+=("${WSF_FRAGMENT}")
fi
if [ "${KSU_IN_TREE}" = "true" ] && [ "${USE_KPM:-true}" = "true" ]; then
	# SukiSU-Nova carries the KPM implementation, but its Kconfig defaults
	# CONFIG_KPM to "n".
	SUKISU_FRAGMENT="${REPO_ROOT}/config/vendor-sukisu.config"
	require_file "${SUKISU_FRAGMENT}" "the vendor root configuration"
	FRAGMENTS+=("${SUKISU_FRAGMENT}")
fi
if [ "${QEMU_WB_DEVICES:-false}" = "true" ]; then
	# The QEMU writeback scenarios that need a real block device: virtio-blk
	# (blkdebug error injection, ext4 swapfile) and ext4 itself.  The vendor
	# defconfig has both as modules, and a module cannot be loaded by the
	# freestanding /init, so they have to be built in - for these two QEMU
	# runs only.
	WB_FRAGMENT="${REPO_ROOT}/config/vendor-memcomp-qemu-wb.config"
	require_file "${WB_FRAGMENT}" "the QEMU writeback block device configuration"
	FRAGMENTS+=("${WB_FRAGMENT}")
fi

log "collecting the symbols of the local fragments"
SYMBOLS="$(cat "${FRAGMENTS[@]}" | sed -n -E 's/^(# )?(CONFIG_[A-Za-z0-9_]+)(=.*| is not set).*/\2/p' | sort -u)"
[ -n "${SYMBOLS}" ] || die "the fragment does not define any symbol"

log "removing the upstream values of those symbols"
python3 - "$DEFCONFIG" "${SYMBOLS}" <<'PY'
import re
import sys

path, symbols = sys.argv[1], sys.argv[2].split()
sym_re = re.compile(r"^(# )?(CONFIG_[A-Za-z0-9_]+)(=.*| is not set)$")

with open(path, encoding="utf-8") as fh:
    lines = fh.readlines()

kept, removed = [], []
for line in lines:
    m = sym_re.match(line.rstrip("\n"))
    if m and m.group(2) in symbols:
        removed.append(m.group(2))
        continue
    kept.append(line)

with open(path, "w", encoding="utf-8", newline="\n") as fh:
    fh.writelines(kept)

print("    removed %d upstream lines" % len(removed))
PY

log "appending the local configuration fragment"
printf '\n# --- Xiaomi 15 (dada) local configuration (%s) ---\n' "${FRAGMENT##*/}" >>"${DEFCONFIG}"
if [ "${USE_WSF}" = "true" ] && [ "${KSU_IN_TREE}" = "false" ]; then
	cat "${FRAGMENT}" >>"${DEFCONFIG}"
else
	# The WSF anti-downgrade lock is experimental and disabled by default.
	# Its Kconfig symbol only exists when the matching patch was applied, so
	# the fragment must not mention it in this case.
	log "dropping the WSF symbols from the fragment (WSF disabled)"
	grep -v '^CONFIG_WSF_' "${FRAGMENT}" >>"${DEFCONFIG}"
fi

# The lz4kd compressor on the vendor base (the coexistence variant carries the
# same zram symbols in config/vendor-memcomp-zram.config, so it is skipped).
if [ "${KSU_IN_TREE}" = "true" ] && [ "${USE_LZ4KD:-true}" = "true" ] && [ "${MEMCOMP_COEXIST}" != "true" ]; then
	printf '\n# --- lz4kd zram for the vendor base ---\n' >>"${DEFCONFIG}"
	cat "${LZ4KD_FRAGMENT}" >>"${DEFCONFIG}"
fi

# The built-in zram on the vendor base, without the lz4kd compressor.
if [ "${KSU_IN_TREE}" = "true" ] && [ "${VENDOR_ZRAM_BUILTIN:-false}" = "true" ]; then
	printf '\n# --- built-in zram for the vendor base ---\n' >>"${DEFCONFIG}"
	cat "${ZRAM_FRAGMENT}" >>"${DEFCONFIG}"
fi

# The memcomp stack.  Plain memcomp means "zram disabled, compressed anon pages
# in zsmalloc"; the coexistence variant keeps built-in zram for /dev/zram0.
if [ "${KSU_IN_TREE}" = "true" ] && [ "${MEMCOMP:-false}" = "true" ]; then
	if [ "${MEMCOMP_CONTROL:-false}" = "true" ]; then
		# Diagnostic build: same neighbourhood as memcomp (no zswap, LRU_GEN,
		# wide zsmalloc chain, and zram only in the coexistence variant) but
		# without the memcomp code itself.
		printf '\n# --- memcomp control (no memcomp code) ---\n' >>"${DEFCONFIG}"
		grep -v -E '^CONFIG_MEMCOMP' "${MEMCOMP_FRAGMENT}" >>"${DEFCONFIG}" || true
		printf '# CONFIG_MEMCOMP is not set\n' >>"${DEFCONFIG}"
	elif [ "${MEMCOMP_COEXIST}" = "true" ]; then
		printf '\n# --- memcomp + built-in zram (coexistence variant) ---\n' >>"${DEFCONFIG}"
		cat "${MEMCOMP_FRAGMENT}" >>"${DEFCONFIG}"
	else
		printf '\n# --- memcomp (in-memory compression) ---\n' >>"${DEFCONFIG}"
		cat "${MEMCOMP_FRAGMENT}" >>"${DEFCONFIG}"
	fi
fi

# The WSF anti-downgrade lock on the vendor base.
if [ "${KSU_IN_TREE}" = "true" ] && [ "${USE_WSF:-false}" = "true" ]; then
	printf '\n# --- WSF anti-downgrade lock ---\n' >>"${DEFCONFIG}"
	cat "${WSF_FRAGMENT}" >>"${DEFCONFIG}"
fi

# The root configuration (KPM) on the vendor base.
if [ "${KSU_IN_TREE}" = "true" ] && [ "${USE_KPM:-true}" = "true" ]; then
	printf '\n# --- SukiSU-Nova with KPM ---\n' >>"${DEFCONFIG}"
	cat "${SUKISU_FRAGMENT}" >>"${DEFCONFIG}"
fi

# The QEMU writeback scenarios that need a real block device: virtio-blk
# behind blkdebug (error injection) and ext4 (the swapfile extents).  The
# vendor defconfig ships both as modules, and modules cannot be loaded by the
# freestanding /init, so they are built in - for those two runs only.
if [ "${KSU_IN_TREE}" = "true" ] && [ "${QEMU_WB_DEVICES:-false}" = "true" ]; then
	printf '\n# --- QEMU writeback block devices ---\n' >>"${DEFCONFIG}"
	cat "${WB_FRAGMENT}" >>"${DEFCONFIG}"
fi

# The Qualcomm platform drivers are optional: the stock kernel of the device
# does not export their symbols either, so the faithful reproduction keeps
# them off.  VENDOR_PLATFORM_DRIVERS=true turns them on.
if [ "${KSU_IN_TREE}" = "true" ] && [ "${VENDOR_PLATFORM_DRIVERS:-false}" = "true" ]; then
	PLATFORM="${REPO_ROOT}/config/vendor-platform.config"
	require_file "${PLATFORM}" "the vendor platform driver configuration"
	log "enabling the Qualcomm platform drivers"
	cat "${PLATFORM}" >>"${DEFCONFIG}"
fi

# The protected export list only matters when CONFIG_MODULE_SIG_PROTECT is on
# (it is off here).  Removing it makes the intent explicit and keeps the
# module loader from ever consulting it.
#
# The vendor tree is the exception: it enables
# CONFIG_APEX_RELAX_GKI_MODULE_KMI and ships the matching symbol list, so
# the list stays where it is.
PROTECTED="${KDIR}/android/abi_gki_protected_exports_aarch64"
if [ -f "${PROTECTED}" ] && [ "${KSU_IN_TREE}" = "false" ]; then
	rm -f "${PROTECTED}"
	log "removed android/abi_gki_protected_exports_aarch64"
fi

# The KMI symbol list is only used to build the "unprotected symbols" table.
# The table has to stay empty for this kernel: with a self signed kernel the
# OEM modules are "vendor modules", and an empty table means "everything is
# accessible" (see kernel/module/gki_module.c).
log "checking that no KMI symbol whitelist is configured"
if grep -q '^CONFIG_UNUSED_KSYMS_WHITELIST' "${DEFCONFIG}"; then
	if [ "${KSU_IN_TREE}" = "false" ]; then
		die "CONFIG_UNUSED_KSYMS_WHITELIST is set: it would restrict the symbols the OEM modules may use"
	fi
	warn "CONFIG_UNUSED_KSYMS_WHITELIST is set (vendor tree), keeping the vendor setting"
fi

log "configuration applied"
grep -E '^(CONFIG_LOCALVERSION|CONFIG_MODULE_SIG|CONFIG_MODVERSIONS|CONFIG_ZRAM|CONFIG_ZRAM_MULTI_COMP|CONFIG_ZRAM_TRACK_ENTRY_ACTIME|CONFIG_ZRAM_DEF_COMP_LZ4KD|CONFIG_ZSWAP|CONFIG_MEMCOMP|CONFIG_ZSMALLOC|CONFIG_ZSMALLOC_CHAIN_SIZE|CONFIG_CRYPTO_LZ4KD|CONFIG_KSU|CONFIG_KPM|CONFIG_WSF|CONFIG_EXT4_FS|CONFIG_VIRTIO_BLK|CONFIG_VIRTIO_PCI)' "${DEFCONFIG}" | sed 's/^/    /' || true
