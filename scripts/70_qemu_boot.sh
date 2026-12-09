#!/usr/bin/env bash
# Boot the freshly built Image under qemu-system-aarch64 (TCG, no KVM needed)
# and capture the early boot log from the PL011 serial console.
#
# Why this exists: the device has no serial console and no pstore/ramoops, so a
# kernel that hangs during init leaves no evidence on the phone at all.  The
# Image is a plain arm64 Image, so qemu's "virt" machine boots the very same
# binary, and "initcall_debug loglevel=8" makes the kernel print every initcall
# it enters: the last "calling ..." line without a matching "initcall ...
# returned" names the function that did not return.
#
# The initramfs is a minimal static /init (see the C source below): it creates
# /dev/console, prints "INIT REACHED" and then idles in pause() forever.  That
# line is the pass criterion:
#
#   "INIT REACHED" present -> the kernel finished its initcalls and userspace
#                             runs (the early hang is above userspace)
#   "INIT REACHED" absent  -> the kernel hung or panicked below userspace, and
#                             the last initcall line in the log is the suspect
#
# Usage:
#   IMAGE=/path/to/Image scripts/70_qemu_boot.sh
#
# Environment:
#   IMAGE         kernel Image to boot (default: $WORK/out/arch/arm64/boot/Image)
#   QEMU_LABEL    label used in the log file name (default: the kernel release)
#   QEMU_TIMEOUT  seconds after which qemu is killed (default: 120)
#   OUT_DIR       directory the logs are written to
#                 (default: <repo>/artifacts/qemu)
#   CROSS_CC      aarch64 cross compiler (default: aarch64-linux-gnu-gcc)
#   QEMU_BIN      qemu binary (default: qemu-system-aarch64)
#   QEMU_MACHINE  -M value (default: virt)
#   QEMU_CPU      -cpu value (default: max)
#   QEMU_SMP      vCPUs (default: 4)
#   QEMU_MEM      RAM in MiB (default: 4096)
#   QEMU_EXTRA    extra qemu arguments, e.g. "-dtb foo.dtb" (default: none)
#
# Exit status: 0 when the harness itself worked, i.e. qemu ran and the log was
# captured, no matter whether the kernel booted.  A hang is a *result*: the
# verdict is in $OUT_DIR/qemu-<label>.summary.txt and, in CI, in the GitHub
# step summary.  Exit status 1 means qemu could not run at all (missing
# binary, unusable Image, ...), which is a harness failure, not a kernel one.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

REPO_ROOT="$(cd "${HERE}/.." && pwd)"
WORK="${WORK:-/home/runner/gki-work}"
IMAGE="${IMAGE:-${WORK}/out/arch/arm64/boot/Image}"
QEMU_TIMEOUT="${QEMU_TIMEOUT:-120}"
CROSS_CC="${CROSS_CC:-aarch64-linux-gnu-gcc}"
QEMU_BIN="${QEMU_BIN:-qemu-system-aarch64}"
QEMU_MACHINE="${QEMU_MACHINE:-virt}"
QEMU_CPU="${QEMU_CPU:-max}"
QEMU_SMP="${QEMU_SMP:-4}"
QEMU_MEM="${QEMU_MEM:-4096}"
OUT_DIR="${OUT_DIR:-${REPO_ROOT}/artifacts/qemu}"

require_file "${IMAGE}" "the kernel image"
[ -s "${IMAGE}" ] || die "the kernel image is empty: ${IMAGE}"

# --------------------------------------------------------------- logging setup
# The label becomes part of a file name, so keep it to a safe alphabet.
KREL="$(kernel_release "${IMAGE}")"
LABEL="${QEMU_LABEL:-${KREL:-unknown}}"
LABEL="$(printf '%s' "${LABEL}" | tr -c 'A-Za-z0-9._-' '-')"
LABEL="${LABEL:-unknown}"

mkdir -p "${OUT_DIR}"
LOG="${OUT_DIR}/qemu-${LABEL}.log"
SUMMARY="${OUT_DIR}/qemu-${LABEL}.summary.txt"
: >"${LOG}"

BUILD="$(mktemp -d)"
trap 'rm -rf "${BUILD}"' EXIT

# report <line> - print a line, keep it for the summary and (in CI) for the
# GitHub step summary.  Keep the report small: the full log is an artifact.
REPORT=()
report() {
	printf '%s\n' "$*"
	REPORT+=("$*")
}

log "kernel image: ${IMAGE}"
ls -lh "${IMAGE}" || true
log "kernel release: ${KREL:-unknown}"

# ------------------------------------------------------------------- /init
# A tiny static init.  It has to be static because the initramfs has no
# libraries, and it has to create /dev/console itself: the kernel opens that
# node before exec'ing /init, but a plain cpio archive carries no device nodes,
# so without it the banner would go to a closed fd 1 and stay invisible.
cat >"${BUILD}/init.c" <<'INIT_C'
#include <fcntl.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <unistd.h>

/* write_all - unbuffered, because stdout's buffering would hide the banner if
 * this process ever died before an exit() call. */
static void write_all(const char *s)
{
	size_t left = strlen(s);

	while (left) {
		ssize_t n = write(1, s, left);
		if (n <= 0)
			return;
		s += n;
		left -= (size_t)n;
	}
}

int main(void)
{
	int fd;

	mkdir("/dev", 0755);
	mknod("/dev/console", S_IFCHR | 0600, makedev(5, 1));
	fd = open("/dev/console", O_RDWR | O_NOCTTY);
	if (fd >= 0) {
		dup2(fd, 0);
		dup2(fd, 1);
		dup2(fd, 2);
		if (fd > 2)
			close(fd);
	}

	write_all("\n=== QEMU-BOOT: INIT REACHED (userspace, pid 1) ===\n");

	mkdir("/proc", 0755);
	if (mount("proc", "/proc", "proc", 0, NULL) == 0) {
		char buf[512];
		int pfd = open("/proc/version", O_RDONLY);
		if (pfd >= 0) {
			ssize_t n = read(pfd, buf, sizeof(buf) - 1);
			close(pfd);
			if (n > 0) {
				buf[n] = 0;
				write_all("QEMU-BOOT: /proc/version: ");
				write_all(buf);
			}
		}
		write_all("QEMU-BOOT: /proc mounted\n");
	} else {
		write_all("QEMU-BOOT: warning: /proc mount failed\n");
	}

	write_all("QEMU-BOOT: init is idle, everything above is complete\n");
	for (;;)
		pause();
}
INIT_C

log "compiling the static /init with ${CROSS_CC}"
"${CROSS_CC}" -O2 -static -o "${BUILD}/init" "${BUILD}/init.c" \
	|| die "the cross compiler ${CROSS_CC} could not build the static /init"
file "${BUILD}/init" || true
if ! file "${BUILD}/init" | grep -q 'ARM aarch64'; then
	die "the cross compiler produced a non-aarch64 binary - is ${CROSS_CC} a cross compiler?"
fi

ROOTFS="${BUILD}/rootfs"
mkdir -p "${ROOTFS}/proc" "${ROOTFS}/dev" "${ROOTFS}/sys" "${ROOTFS}/tmp"
install -m 0755 "${BUILD}/init" "${ROOTFS}/init"
( cd "${ROOTFS}" && find . | cpio -o -H newc --quiet ) | gzip -9 >"${BUILD}/initramfs.cpio.gz"
log "initramfs: $(stat -c %s "${BUILD}/initramfs.cpio.gz") bytes"
cp "${BUILD}/init.c" "${OUT_DIR}/init-${LABEL}.c"

# ------------------------------------------------------------------- boot it
if ! command -v "${QEMU_BIN}" >/dev/null 2>&1; then
	die "${QEMU_BIN} not found - install qemu-system-arm (Debian/Ubuntu) first"
fi
QEMU_VERSION="$("${QEMU_BIN}" --version 2>&1 | head -n1)"
log "${QEMU_VERSION}"

# loglevel=8, not 7: initcall_debug prints with printk(KERN_DEBUG), which is
# level 7, and the console only shows levels *below* console_loglevel - level 7
# itself is filtered out at loglevel=7.  ignore_loglevel keeps every level
# visible even if the built-in CONFIG_CMDLINE of the GKI defconfig sets
# something else first (it does: console=ttynull stack_depot_disable=on ...).
APPEND="console=ttyAMA0 earlycon initcall_debug loglevel=8 ignore_loglevel panic=-1 rdinit=/init"
EXTRA=()
if [ -n "${QEMU_EXTRA:-}" ]; then
	# Deliberate word splitting: QEMU_EXTRA is a list of arguments.
	# shellcheck disable=SC2206
	EXTRA=(${QEMU_EXTRA})
fi

# qemu writes the kernel console to stdout; stdin is /dev/null so a tty that
# disappears or a closed pipe can never make qemu exit early.  timeout owns the
# upper bound, panic=-1 keeps a panic from rebooting, -no-reboot keeps it from
# spinning.  Exit code 124 from timeout is the expected "still running".
log "booting under qemu: -M ${QEMU_MACHINE} -cpu ${QEMU_CPU} -smp ${QEMU_SMP} -m ${QEMU_MEM} (timeout ${QEMU_TIMEOUT}s)"
set +e
timeout --signal=TERM --kill-after=15 "${QEMU_TIMEOUT}" \
	"${QEMU_BIN}" \
	-M "${QEMU_MACHINE}" -cpu "${QEMU_CPU}" -smp "${QEMU_SMP}" -m "${QEMU_MEM}" \
	-kernel "${IMAGE}" -initrd "${BUILD}/initramfs.cpio.gz" \
	-append "${APPEND}" \
	-display none -serial stdio -monitor none -nic none -no-reboot \
	"${EXTRA[@]}" </dev/null >"${LOG}" 2>&1
QEMU_RC=$?
set -e
log "qemu exited with status ${QEMU_RC} (124 = killed by the ${QEMU_TIMEOUT}s timeout, expected when the kernel hangs)"

# ------------------------------------------------------------------ verdict
LOG_LINES="$(wc -l <"${LOG}" | tr -d ' ')"
if [ "${LOG_LINES}" -eq 0 ]; then
	die "${QEMU_BIN} produced no output at all (status ${QEMU_RC}) - the harness did not start the guest"
fi
if grep -q 'qemu-system-aarch64: ' "${LOG}" && ! grep -q 'Booting Linux' "${LOG}"; then
	tail -n 20 "${LOG}" >&2
	die "${QEMU_BIN} refused to start the guest (see the errors above)"
fi

REACHED_INIT=false
grep -q 'INIT REACHED' "${LOG}" && REACHED_INIT=true
PANIC="$(grep -m1 -E 'Kernel panic|Unable to handle kernel|Internal error|Call trace:' "${LOG}" || true)"

# initcall_debug prints "calling  <fn> @ <pid>" and "initcall <fn> returned N
# after T usecs"; a "calling" without a following "returned" is the hang point.
LAST_CALLED="$(grep -E 'calling  ' "${LOG}" | tail -n1 || true)"
LAST_RETURNED="$(grep -E 'initcall .* returned ' "${LOG}" | tail -n1 || true)"
CALL_COUNT="$(grep -cE 'calling  ' "${LOG}" || true)"
RUN_INIT="$(grep -m1 -E 'Run /init as init process' "${LOG}" || true)"

{
	echo "label: ${LABEL}"
	echo "image: ${IMAGE}"
	echo "kernel release: ${KREL:-unknown}"
	echo "qemu: ${QEMU_VERSION}"
	echo "qemu args: -M ${QEMU_MACHINE} -cpu ${QEMU_CPU} -smp ${QEMU_SMP} -m ${QEMU_MEM} -append \"${APPEND}\" ${QEMU_EXTRA:-}"
	echo "qemu exit status: ${QEMU_RC} (124 = timeout)"
	echo "log lines: ${LOG_LINES}"
	if ${REACHED_INIT}; then
		echo "verdict: REACHED USERSPACE - the kernel completed its initcalls"
	else
		echo "verdict: HUNG BELOW USERSPACE - no \"INIT REACHED\" in the log"
	fi
	if [ -n "${PANIC}" ]; then
		echo "panic/abort line: ${PANIC}"
	fi
	if [ -n "${RUN_INIT}" ]; then
		echo "initramfs: ${RUN_INIT}"
	else
		echo "initramfs: the kernel never ran /init (no 'Run /init as init process')"
	fi
	echo "initcalls entered: ${CALL_COUNT}"
	echo "last initcall entered: ${LAST_CALLED}"
	echo "last initcall returned: ${LAST_RETURNED}"
	echo
	echo "last 20 log lines:"
	tail -n 20 "${LOG}"
} >"${SUMMARY}"

if ${REACHED_INIT}; then
	report "qemu boot: PASS - the kernel reached userspace (INIT REACHED)"
else
	report "qemu boot: HANG - the kernel did not reach userspace (no INIT REACHED)"
fi
report "  log: ${LOG}"
report "  summary: ${SUMMARY}"
report "  ${CALL_COUNT} initcalls entered, last one: ${LAST_CALLED:-<none>}"
if [ -n "${PANIC}" ]; then
	report "  panic: ${PANIC}"
fi
report "  last 5 log lines:"
while IFS= read -r line; do
	report "    ${line}"
done < <(tail -n 5 "${LOG}")

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
	{
		echo "## QEMU serial boot: \`${LABEL}\`"
		echo
		if ${REACHED_INIT}; then
			echo "**PASS** - the kernel reached userspace (\`INIT REACHED\`)."
		else
			echo "**HANG** - the kernel did not reach userspace (no \`INIT REACHED\`)."
		fi
		echo
		echo '| | |'
		echo '|---|---|'
		echo "| kernel | \`${KREL:-unknown}\` |"
		echo "| qemu | ${QEMU_VERSION} |"
		echo "| timeout | ${QEMU_TIMEOUT}s (exit ${QEMU_RC}) |"
		echo "| initcalls | ${CALL_COUNT} |"
		echo "| last initcall entered | \`${LAST_CALLED:-none}\` |"
		echo "| last initcall returned | \`${LAST_RETURNED:-none}\` |"
		echo
		echo '```'
		tail -n 20 "${LOG}"
		echo '```'
	} >>"${GITHUB_STEP_SUMMARY}"
fi

# A hang is the result we came for; only a broken harness is an error.
if ${REACHED_INIT}; then
	log "verdict: reached userspace"
else
	log "verdict: hung below userspace - the last initcall above is the suspect"
fi
