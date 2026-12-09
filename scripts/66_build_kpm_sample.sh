#!/usr/bin/env bash
# Build a family of KernelPatch Modules (KPM): the hello sample that
# `ksud kpm load <file>` was originally verified with, plus three probe
# variants used to bisect the on-device load hang.
#
# What a `.kpm` is: an ELF64 / AArch64 **relocatable** object (ET_REL), not a
# kernel module and not a custom container.  KernelPatch maps it in kernel
# space, resolves the kernel symbols it imports against kallsyms, and calls the
# function pointers stored in the `.kpm.init` / `.kpm.ctl0` / `.kpm.exit`
# sections.  The upstream build recipe is `kpms/demo-hello/Makefile`: an
# aarch64 cross gcc compiles the sample against KernelPatch's stub headers and
# links it with `-r`.
#
# The variants (all built with the same compiler, headers, linker script and
# KernelPatch revision, so only the probe content differs):
#
#   kpm_hello.kpm       upstream kpms/demo-hello/hello.c: init/ctl/exit, printk,
#                       references the `kpver` symbol.  Baseline reproducer.
#   kpm_meta_only.kpm   a full `.kpm.info` but no `.kpm.init` / `.kpm.exit`
#                       (scripts/kpm-variants/meta_only.c): does the loader
#                       itself hang before any module code can run?
#   kpm_init_err.kpm    init is a single `return -EINVAL;`, no printk, no
#                       external symbol (scripts/kpm-variants/init_err.c): does
#                       the hang need more than "init code executes"?
#   kpm_noop.kpm        empty init and exit, no external symbol
#                       (scripts/kpm-variants/noop.c): does the loader plumbing
#                       (alloc/reloc/BTI/icache/indirect call) hang on its own?
#
# It also builds two of the upstream KernelPatch demo modules with their own
# Makefiles (`TARGET_COMPILE` / `KP_DIR` overridden, KernelPatch sources left
# alone) as reference modules for the "can our loader load somebody else's
# .kpm" experiment:
#
#   kp_demo_hello.kpm        kpms/demo-hello          the smallest official
#                                                    module
#   kp_demo_syscallhook.kpm  kpms/demo-syscallhook    the official module that
#                                                    hooks syscalls (larger,
#                                                    imports KernelPatch
#                                                    symbols)
#
# The script also fetches and builds `kptools` from the same pinned KernelPatch
# revision and uses `kptools -l -M` to self-check every produced file.  `-l -M`
# is the KPM metadata parser of the upstream tools (the same `.kpm.info` walk
# the loader does); `-d` only applies to kernel images (kallsyms), not a `.kpm`.
#
# Inputs (environment):
#   WORK             build root            (default: <repo>/work)
#   KP_REPO          KernelPatch repo      (default: bmax121 upstream)
#   KP_REF           commit to pin         (default: 48c21d793958...)
#   KPM_OUT          output directory      (default: <repo>/artifacts/kpm-sample)
#   VARIANTS_OUT     mirror directory for the reference-module comparison
#                                           (default: <repo>/artifacts/kpm-variants;
#                                           community .kpm downloads live there
#                                           too, so it is never wiped)
#   KPM_SAMPLE_SRC   hello sample source   (default: <KP clone>/kpms/demo-hello/hello.c)
#   CROSS_COMPILE    cross tool prefix     (default: aarch64-linux-gnu-)
#   BUILD_JOBS       parallel build jobs   (default: nproc)
#
# Outputs:
#   <KPM_OUT>/kpm_hello.kpm
#   <KPM_OUT>/kpm_meta_only.kpm
#   <KPM_OUT>/kpm_init_err.kpm
#   <KPM_OUT>/kpm_noop.kpm
#   <KPM_OUT>/kp_demo_hello.kpm
#   <KPM_OUT>/kp_demo_syscallhook.kpm
#   <KPM_OUT>/kpm_hello.txt      (KP revision, size, sha256, readelf header and
#                                 full section list, kptools KPM metadata dump)
#   <KPM_OUT>/kpm_variants.txt   (per variant: size, sha256, kptools -l -M
#                                 output, and the `.kpm.*` section list)
#   <VARIANTS_OUT>/              (copy of the manifests and every .kpm above)
#   KPM_SAMPLE_ARTIFACT, KPM_SAMPLE_SHA256, KPM_SAMPLE_SIZE, KPM_SAMPLE_KP_REF,
#   KPM_VARIANTS_MANIFEST, KPM_VARIANT_COUNT, KPM_VARIANTS_DIR
#                                 (written to $GITHUB_ENV when set)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"
REPO_ROOT="$(cd "${HERE}/.." && pwd)"

WORK="${WORK:-${REPO_ROOT}/work}"
KP_REPO="${KP_REPO:-https://github.com/bmax121/KernelPatch.git}"
# The same pin as scripts/65_build_kp_lkm.sh and docs/KPM-LKM.md: the KPM the
# device loads has to come from the KernelPatch revision the LKM was built
# from, otherwise the two sides can disagree on `.kpm.*` section semantics.
KP_REF="${KP_REF:-48c21d793958d9f026c85ef815283718fc5cacdd}"
KP_REF_SHORT="${KP_REF:0:12}"
KP_SRC="${WORK}/kpm-sample/kernelpatch"
KP_BUILD="${WORK}/kpm-sample/kptools-build"
KPM_BUILD="${WORK}/kpm-sample/build"
KPM_OUT="${KPM_OUT:-${REPO_ROOT}/artifacts/kpm-sample}"
# The reference-module comparison directory: the manifests and every .kpm the
# script builds are mirrored here, and the community .kpm samples downloaded
# for the same experiment are kept here, so the script must never wipe it.
VARIANTS_OUT="${VARIANTS_OUT:-${REPO_ROOT}/artifacts/kpm-variants}"
VARIANTS_DIR="${REPO_ROOT}/scripts/kpm-variants"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
BUILD_JOBS="${BUILD_JOBS:-$(nproc)}"

# ------------------------------------------------------- preconditions
command -v git >/dev/null 2>&1 || die "git is required to fetch KernelPatch"
command -v cmake >/dev/null 2>&1 || die "cmake is required to build kptools (apt-get install cmake)"
command -v make >/dev/null 2>&1 || die "make is required to build the upstream demo modules"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required to hash the artifacts"
CROSS_CC="${CROSS_COMPILE}gcc"
CROSS_READELF="${CROSS_COMPILE}readelf"
command -v "${CROSS_CC}" >/dev/null 2>&1 || die "no ${CROSS_CC} on PATH (apt-get install gcc-aarch64-linux-gnu)"
command -v "${CROSS_READELF}" >/dev/null 2>&1 || die "no ${CROSS_READELF} on PATH (apt-get install binutils-aarch64-linux-gnu)"
[ -f /usr/include/zlib.h ] || [ -n "${ZLIB_ROOT:-}" ] || die "zlib headers not found (apt-get install zlib1g-dev): kptools links -lz"

log "KPM variants: ${KP_REPO} @ ${KP_REF}"

# ---------------------------------------------------------------- source
fetch_kp_source() {
    local attempt
    for attempt in 1 2 3; do
        rm -rf "${KP_SRC}"
        if git clone --quiet --depth=1 --branch main "${KP_REPO}" "${KP_SRC}"; then
            return 0
        fi
        warn "clone of ${KP_REPO} failed (attempt ${attempt}/3)"
        sleep 5
    done
    return 1
}

mkdir -p "${WORK}/kpm-sample"
rm -rf "${KP_SRC}"
fetch_kp_source || die "unable to clone ${KP_REPO}"
if [ "$(git -C "${KP_SRC}" rev-parse HEAD)" != "${KP_REF}" ]; then
    log "fetching the pinned commit ${KP_REF}"
    git -C "${KP_SRC}" fetch --quiet --depth=1 origin "${KP_REF}" || die "unable to fetch KernelPatch commit ${KP_REF}"
    git -C "${KP_SRC}" checkout --quiet --detach FETCH_HEAD || die "unable to check out KernelPatch commit ${KP_REF}"
fi
ACTUAL="$(git -C "${KP_SRC}" rev-parse HEAD)"
[ "${ACTUAL}" = "${KP_REF}" ] || die "KernelPatch pin mismatch: wanted ${KP_REF}, got ${ACTUAL}"

KPM_SAMPLE_SRC="${KPM_SAMPLE_SRC:-${KP_SRC}/kpms/demo-hello/hello.c}"
KPM_SAMPLE_LDS="${KPM_SAMPLE_LDS:-$(dirname "${KPM_SAMPLE_SRC}")/hello.lds}"
require_file "${KPM_SAMPLE_SRC}" "the upstream KPM sample source"
require_file "${KPM_SAMPLE_LDS}" "the upstream KPM linker script"
require_file "${KP_SRC}/kernel/include/kpmodule.h" "the KernelPatch KPM ABI header"
require_file "${KP_SRC}/tools/CMakeLists.txt" "the kptools build description"
require_file "${VARIANTS_DIR}/meta_only.c" "the meta-only KPM probe source"
require_file "${VARIANTS_DIR}/init_err.c" "the init-error KPM probe source"
require_file "${VARIANTS_DIR}/noop.c" "the no-op KPM probe source"
log "KernelPatch source at ${ACTUAL} (version $(sed -n 's/^[[:space:]]*#define[[:space:]]*PATCH[[:space:]]*//p' "${KP_SRC}/version" | head -n1 | tr -d '\r'))"

# --------------------------------------------------------------- kptools
# kptools is the upstream host tool (C, cmake, zlib).  It is not needed to
# *link* a .kpm -- that is plain `gcc -r` -- but it is the reference parser for
# the KPM metadata, so every sample is checked with the same code the kernel
# side is based on.
#
# Several kptools sources include "preset.h", which lives in the kernel tree and
# is copied next to them by upstream's own build: `kernel/Makefile:149` does
# `cp -f include/preset.h ../tools/` and `.github/workflows/build.yml:162` does
# the same.  Without that copy cmake fails with
# `fatal error: preset.h: No such file or directory`.
require_file "${KP_SRC}/kernel/include/preset.h" "the KernelPatch preset header"
cp -f "${KP_SRC}/kernel/include/preset.h" "${KP_SRC}/tools/preset.h"
log "building kptools from ${KP_SRC}/tools"
rm -rf "${KP_BUILD}"
cmake -S "${KP_SRC}/tools" -B "${KP_BUILD}" -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "${KP_BUILD}" --parallel "${BUILD_JOBS}"
KPTOOLS="${KP_BUILD}/kptools"
[ -x "${KPTOOLS}" ] || die "kptools was not built at ${KPTOOLS}"
log "kptools: ${KPTOOLS} (version $("${KPTOOLS}" -v))"

# ------------------------------------------------------------ kpm build
mkdir -p "${KPM_BUILD}" "${KPM_OUT}"

# Compiler flags and include paths are copied from kpms/demo-hello/Makefile.
# -nostdinc: the KPM only sees KernelPatch's stub headers, no libc.
# -fno-pic/-fno-pie/-fno-stack-protector: there is no loader doing dynamic
# relocations or stack canary setup for us; KP's relocator handles rela entries.
KP_CFLAGS=(
    -nostdinc
    -fno-pic -fno-PIC -fno-pie -fno-stack-protector
    -fno-asynchronous-unwind-tables -fno-unwind-tables -fno-exceptions
)
KP_INCLUDES=(
    -I"${KP_SRC}/kernel"
    -I"${KP_SRC}/kernel/include"
    -I"${KP_SRC}/kernel/patch/include"
    -I"${KP_SRC}/kernel/linux/include"
    -I"${KP_SRC}/kernel/linux/arch/arm64/include"
    -I"${KP_SRC}/kernel/linux/tools/arch/arm64/include"
)

# kpm_sections <file>: names of the `.kpm.*` sections, one per line.  The
# `.rela.kpm.*` relocation sections are deliberately not matched (they do not
# start with `.kpm.`), so this lists the sections the loader looks up.
kpm_sections() {
    "${CROSS_READELF}" -SW "$1" | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^\.kpm\./) print $i }' | sort -u
}

# kpm_module_name <file>: the `name=` field kptools reads from `.kpm.info`.
kpm_module_name() {
    "${KPTOOLS}" -l -M "$1" | sed -n 's/^name=//p' | head -n1
}

assert_has_sections() {
    local file="$1"
    shift
    local have section
    have="$(kpm_sections "${file}")"
    for section in "$@"; do
        printf '%s\n' "${have}" | grep -qxF "${section}" || die "$(basename "${file}"): expected section ${section} is missing (have: $(printf '%s' "${have}" | tr '\n' ' '))"
    done
}

assert_no_sections() {
    local file="$1"
    shift
    local have section
    have="$(kpm_sections "${file}")"
    for section in "$@"; do
        if printf '%s\n' "${have}" | grep -qxF "${section}"; then
            die "$(basename "${file}"): unexpected section ${section} is present"
        fi
    done
}

# assert_no_undefined <file>: the probe must not import a single kernel symbol,
# so symbol resolution (kallsyms lookups) cannot be the thing that hangs.
assert_no_undefined() {
    local file="$1" undef
    undef="$("${CROSS_READELF}" -sW "${file}" | awk '$7 == "UND" && NF >= 8 { print $8 }')"
    [ -z "${undef}" ] || die "$(basename "${file}"): references external symbols ($(printf '%s' "${undef}" | tr '\n' ' ')), this probe must not"
}

build_variant() {
    local name="$1" src="$2"
    local obj="${KPM_BUILD}/${name}.o"
    local out="${KPM_OUT}/${name}.kpm"
    local header
    log "compiling ${name}: ${src#"${REPO_ROOT}/"}"
    "${CROSS_CC}" "${KP_CFLAGS[@]}" "${KP_INCLUDES[@]}" -T"${KPM_SAMPLE_LDS}" -c -O2 -o "${obj}" "${src}"
    log "linking ${out##*/} (ELF relocatable)"
    "${CROSS_CC}" -r -o "${out}" "${obj}"
    [ -s "${out}" ] || die "the produced ${out} is empty"
    header="$("${CROSS_READELF}" -h "${out}")"
    printf '%s\n' "${header}" | grep -q 'Type:[[:space:]]*REL' || die "${out}: not a relocatable ELF"
    printf '%s\n' "${header}" | grep -q 'Machine:[[:space:]]*AArch64' || die "${out}: not an AArch64 ELF"
}

# Per variant: "expected sections", "forbidden sections" and whether external
# symbols are allowed.  meta_only is expected to be rejected by the LKM loader
# with -ENOEXEC ("no .kpm.init or .kpm.exit section", lkm/kpm/module.c
# setup_load_info); that rejection is the point of the probe, so no init/exit
# is exactly what it must contain.
VARIANT_NAMES=(kpm_hello kpm_meta_only kpm_init_err kpm_noop)
VARIANT_SRCS=("${KPM_SAMPLE_SRC}" "${VARIANTS_DIR}/meta_only.c" "${VARIANTS_DIR}/init_err.c" "${VARIANTS_DIR}/noop.c")
VARIANT_MODULES=(kpm-hello-demo kpm-meta-only kpm-init-err kpm-noop)
VARIANT_WANT=(".kpm.info .kpm.init .kpm.exit" ".kpm.info" ".kpm.info .kpm.init .kpm.exit" ".kpm.info .kpm.init .kpm.exit")
VARIANT_NOTWANT=("" ".kpm.init .kpm.exit .kpm.ctl0 .kpm.ctl1 .kpm.event" "" "")
VARIANT_NO_UNDEF=(no yes yes yes)

VARIANTS_TMP="${KPM_BUILD}/kpm_variants.txt"
: >"${VARIANTS_TMP}"
ALL_NAMES=()

record_variant() {
    local name="$1" module="$2"
    local file="${KPM_OUT}/${name}.kpm"
    local size sha info sections
    size="$(wc -c <"${file}" | tr -d ' ')"
    sha="$(sha256sum "${file}" | cut -d' ' -f1)"
    info="$("${KPTOOLS}" -l -M "${file}")" || die "kptools rejected ${name}.kpm: not a valid KPM"
    printf '%s\n' "${info}" | grep -qxF "name=${module}" || die "kptools did not report the expected module name ${module} for ${name}.kpm"
    sections="$(kpm_sections "${file}")"
    {
        echo "== ${name} =="
        echo "file:   ${file}"
        echo "size:   ${size} bytes"
        echo "sha256: ${sha}"
        echo "-- kptools -l -M --"
        printf '%s\n' "${info}"
        echo "-- .kpm.* sections (readelf -S) --"
        printf '%s\n' "${sections}"
        echo
    } >>"${VARIANTS_TMP}"
    log "${name}.kpm: ${size} bytes, sha256 ${sha}"
    log "  .kpm.*: $(printf '%s' "${sections}" | tr '\n' ' ')"
    log "  kptools -l -M: name=${module}"
}

for index in "${!VARIANT_NAMES[@]}"; do
    name="${VARIANT_NAMES[${index}]}"
    out="${KPM_OUT}/${name}.kpm"
    build_variant "${name}" "${VARIANT_SRCS[${index}]}"
    # Word splitting is intentional: the arrays hold space separated lists.
    # shellcheck disable=SC2086
    assert_has_sections "${out}" ${VARIANT_WANT[${index}]}
    # shellcheck disable=SC2086
    assert_no_sections "${out}" ${VARIANT_NOTWANT[${index}]}
    if [ "${VARIANT_NO_UNDEF[${index}]}" = yes ]; then
        assert_no_undefined "${out}"
    fi
    record_variant "${name}" "${VARIANT_MODULES[${index}]}"
    ALL_NAMES+=("${name}")
done

# ------------------------------------------------ upstream reference demos
# The same pinned KernelPatch ships demo modules under kpms/.  Build two of
# them with their own Makefiles (only TARGET_COMPILE and KP_DIR are overridden,
# the KernelPatch sources are not touched) so the binaries are what upstream
# itself produces; then check and record them exactly like the probes.  These
# are the reference point for "can our loader load somebody else's .kpm": the
# smallest official module and the official module that actually hooks
# syscalls and imports KernelPatch symbols.
DEMO_DIRS=(demo-hello demo-syscallhook)
DEMO_OUTPUTS=(hello.kpm syscallhook.kpm)
DEMO_NAMES=(kp_demo_hello kp_demo_syscallhook)
DEMO_MODULES=(kpm-hello-demo kpm-syscall-hook-demo)

for index in "${!DEMO_DIRS[@]}"; do
    demo="${DEMO_DIRS[${index}]}"
    name="${DEMO_NAMES[${index}]}"
    demo_dir="${KP_SRC}/kpms/${demo}"
    require_file "${demo_dir}/Makefile" "the upstream ${demo} Makefile"
    log "building upstream ${demo} with its own Makefile (TARGET_COMPILE=${CROSS_COMPILE}, KP_DIR=${KP_SRC})"
    make -C "${demo_dir}" clean >/dev/null 2>&1 || true
    make -C "${demo_dir}" TARGET_COMPILE="${CROSS_COMPILE}" KP_DIR="${KP_SRC}"
    demo_kpm="${demo_dir}/${DEMO_OUTPUTS[${index}]}"
    [ -s "${demo_kpm}" ] || die "${demo} did not produce ${demo_kpm}"
    cp -f "${demo_kpm}" "${KPM_OUT}/${name}.kpm"
    [ -s "${KPM_OUT}/${name}.kpm" ] || die "the produced ${name}.kpm is empty"
    assert_has_sections "${KPM_OUT}/${name}.kpm" .kpm.info .kpm.init .kpm.exit
    record_variant "${name}" "${DEMO_MODULES[${index}]}"
    ALL_NAMES+=("${name}")
done

cp -f "${VARIANTS_TMP}" "${KPM_OUT}/kpm_variants.txt"
log "variants manifest: ${KPM_OUT}/kpm_variants.txt"

# ------------------------------------------------- hello full self-check
KPM_FILE="${KPM_OUT}/kpm_hello.kpm"
KPM_SIZE="$(wc -c <"${KPM_FILE}" | tr -d ' ')"
KPM_SHA256="$(sha256sum "${KPM_FILE}" | cut -d' ' -f1)"
ELF_HEADER="$("${CROSS_READELF}" -h "${KPM_FILE}")"
SECTION_HEADERS="$("${CROSS_READELF}" -S "${KPM_FILE}")"
KPM_INFO="$("${KPTOOLS}" -l -M "${KPM_FILE}")" || die "kptools rejected ${KPM_FILE}: not a valid KPM"

KPM_META="${KPM_OUT}/kpm_hello.txt"
{
    echo "kpm sample"
    echo "  kernelpatch: ${KP_REPO} @ ${ACTUAL}"
    echo "  source:      ${KPM_SAMPLE_SRC#"${KP_SRC}/"}"
    echo "  toolchain:   $("${CROSS_CC}" --version | head -n1)"
    echo "  kptools:     $("${KPTOOLS}" -v) (${KPTOOLS#"${KP_SRC}/"})"
    echo "  file:        ${KPM_FILE}"
    echo "  size:        ${KPM_SIZE} bytes"
    echo "  sha256:      ${KPM_SHA256}"
    echo
    echo "-- kptools -l -M --"
    printf '%s\n' "${KPM_INFO}"
    echo
    echo "-- readelf -h --"
    printf '%s\n' "${ELF_HEADER}"
    echo
    echo "-- readelf -S --"
    printf '%s\n' "${SECTION_HEADERS}"
} >"${KPM_META}"

# Mirror the manifests and every .kpm into the reference-module directory.  It
# also holds the downloaded community .kpm samples, so nothing in it is wiped
# here: only files this script produces are overwritten.
mkdir -p "${VARIANTS_OUT}"
cp -f "${KPM_OUT}"/*.kpm "${KPM_OUT}"/*.txt "${VARIANTS_OUT}/"
log "reference modules mirrored to ${VARIANTS_OUT}"

log "KPM samples in ${KPM_OUT}:"
for name in "${ALL_NAMES[@]}"; do
    file="${KPM_OUT}/${name}.kpm"
    log "  ${name}.kpm: $(wc -c <"${file}" | tr -d ' ') bytes, sha256 $(sha256sum "${file}" | cut -d' ' -f1)"
done

if [ -n "${GITHUB_ENV:-}" ]; then
    {
        echo "KPM_SAMPLE_ARTIFACT=${KPM_FILE}"
        echo "KPM_SAMPLE_SHA256=${KPM_SHA256}"
        echo "KPM_SAMPLE_SIZE=${KPM_SIZE}"
        echo "KPM_SAMPLE_KP_REF=${ACTUAL}"
        echo "KPM_VARIANTS_MANIFEST=${KPM_OUT}/kpm_variants.txt"
        echo "KPM_VARIANT_COUNT=${#ALL_NAMES[@]}"
        echo "KPM_VARIANTS_DIR=${VARIANTS_OUT}"
    } >>"${GITHUB_ENV}"
fi
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
        echo "### KPM samples"
        echo
        echo "KernelPatch \`${KP_REF_SHORT}\`, toolchain $("${CROSS_CC}" --version | head -n1)."
        echo
        echo "| variant | module | size | sha256 |"
        echo "|---|---|---|---|"
        for name in "${ALL_NAMES[@]}"; do
            file="${KPM_OUT}/${name}.kpm"
            echo "| \`${name}.kpm\` | $(kpm_module_name "${file}") | $(wc -c <"${file}" | tr -d ' ') | \`$(sha256sum "${file}" | cut -d' ' -f1)\` |"
        done
        echo
        echo "Manifest with per-variant \`kptools -l -M\` and \`.kpm.*\` sections: \`${KPM_OUT#"${REPO_ROOT}/"}/kpm_variants.txt\`"
    } >>"${GITHUB_STEP_SUMMARY}"
fi
