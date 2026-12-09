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
# /dev/console, prints "INIT REACHED" and then idles in a sleep loop forever.
# It is built without any libc (raw aarch64 syscalls), so the runner needs no
# arm64 glibc headers -- only the cross gcc.  That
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
#   QEMU_INIT_MODE  "idle" (default) or "pressure".  "pressure" makes /init
#                 touch QEMU_PRESSURE_MIB of anonymous memory and print a line
#                 every 256 MiB, which drives the reclaim/compression paths
#                 that an idle init never reaches.  A deadlock in there shows
#                 up as a log that stops mid-way instead of "PRESSURE: DONE".
#   QEMU_PRESSURE_MIB  size of that anonymous mapping (default: 6144)
#   QEMU_CHECK_ZRAM  "true" makes /init additionally mount sysfs and devtmpfs
#                 and report whether /sys/block/zram0 and /dev/zram0 exist,
#                 asking zram-control for a device only when the built-in
#                 driver did not create zram0 itself (default: false).  That
#                 is the state the vendor Android userspace needs before it
#                 starts adbd, so the memcomp+zram variant checks it here.
#   QEMU_CHECK_MEMCOMP  "true" makes /init mount sysfs and print the memcomp
#                 counters (/sys/kernel/mm/memcomp/{user_events,writeback,stat})
#                 before and after the pressure phase.  That is how a serial log
#                 proves the baseline (every writeback counter is 0) and whether
#                 the compress/readback paths moved under load.  Default: false.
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
QEMU_INIT_MODE="${QEMU_INIT_MODE:-idle}"
QEMU_PRESSURE_MIB="${QEMU_PRESSURE_MIB:-6144}"
QEMU_CHECK_ZRAM="${QEMU_CHECK_ZRAM:-false}"
case "${QEMU_CHECK_ZRAM}" in
true | false) ;;
*) die "QEMU_CHECK_ZRAM must be 'true' or 'false', not '${QEMU_CHECK_ZRAM}'" ;;
esac
QEMU_CHECK_MEMCOMP="${QEMU_CHECK_MEMCOMP:-false}"
case "${QEMU_CHECK_MEMCOMP}" in
true | false) ;;
*) die "QEMU_CHECK_MEMCOMP must be 'true' or 'false', not '${QEMU_CHECK_MEMCOMP}'" ;;
esac
case "${QEMU_INIT_MODE}" in
idle | pressure) ;;
*) die "QEMU_INIT_MODE must be 'idle' or 'pressure', not '${QEMU_INIT_MODE}'" ;;
esac
case "${QEMU_PRESSURE_MIB}" in
'' | *[!0-9]*) die "QEMU_PRESSURE_MIB must be a number of MiB" ;;
*) [ "${QEMU_PRESSURE_MIB}" -ge 256 ] || die "QEMU_PRESSURE_MIB must be at least 256" ;;
esac

require_file "${IMAGE}" "the kernel image"
[ -s "${IMAGE}" ] || die "the kernel image is empty: ${IMAGE}"

# --------------------------------------------------------------- logging setup
# The label becomes part of a file name, so keep it to a safe alphabet.
KREL="$(kernel_release "${IMAGE}")"
LABEL="${QEMU_LABEL:-${KREL:-unknown}}${QEMU_INIT_MODE:+-${QEMU_INIT_MODE}}"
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
/* A minimal static /init, written without any libc so that building it needs
 * nothing but a cross gcc: on ubuntu-24.04 "gcc-aarch64-linux-gnu" does not
 * pull in the arm64 glibc headers (they are a Recommends of the cross gcc),
 * so a libc-using /init fails with "/usr/include/fcntl.h: bits/wordsize.h:
 * No such file or directory".  Raw syscalls avoid that dependency entirely.
 *
 * aarch64 ABI: x8 = syscall number, x0..x5 = arguments, svc #0, x0 = result
 * (negative errno).
 */
typedef long sarg;

#define SYS_write 64
#define SYS_read 63
#define SYS_openat 56
#define SYS_close 57
#define SYS_dup3 24
#define SYS_mount 40
#define SYS_mkdirat 34
#define SYS_mknodat 33
#define SYS_clone 220
#define SYS_wait4 260
#define SYS_nanosleep 101
#define SYS_mmap 222
#define SYS_exit_group 94

#define AT_FDCWD (-100)
#define SIGCHLD 17
#define WNOHANG 1
#define O_RDONLY 0
#define O_WRONLY 1
#define O_RDWR 2
#define O_NOCTTY 0400
#define S_IFCHR 0020000
#define S_IRUSR 0400
#define S_IWUSR 0200
#define PROT_READ 1
#define PROT_WRITE 2
#define MAP_PRIVATE 2
#define MAP_ANONYMOUS 0x20
#define MAP_NORESERVE 0x4000

/* /dev/console is char 5:1; the kernel's new_encode_dev() is
 * (major << 8) | minor. */
#define CONSOLE_DEV ((5L << 8) | 1L)

static long syscall6(long n, long a, long b, long c, long d, long e, long f)
{
	register long x8 __asm__("x8") = n;
	register long x0 __asm__("x0") = a;
	register long x1 __asm__("x1") = b;
	register long x2 __asm__("x2") = c;
	register long x3 __asm__("x3") = d;
	register long x4 __asm__("x4") = e;
	register long x5 __asm__("x5") = f;

	__asm__ volatile("svc #0"
			 : "+r"(x0)
			 : "r"(x8), "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5)
			 : "memory");
	return x0;
}

static void write_all(const char *s)
{
	unsigned long left = 0;

	while (s[left])
		left++;
	while (left) {
		long n = syscall6(SYS_write, 1, (long)s, (long)left, 0, 0, 0);

		if (n <= 0)
			return;
		s += n;
		left -= (unsigned long)n;
	}
}

static void write_num(unsigned long v)
{
	char b[24];
	int i = 0;

	if (!v) {
		write_all("0");
		return;
	}
	while (v && i < 24) {
		b[i++] = (char)('0' + (int)(v % 10));
		v /= 10;
	}
	while (i) {
		char c = b[--i];

		syscall6(SYS_write, 1, (long)&c, 1, 0, 0, 0);
	}
}

static void sleep_secs(unsigned long secs)
{
	long ts[2];

	ts[0] = (long)secs;
	ts[1] = 0;
	syscall6(SYS_nanosleep, (long)ts, 0, 0, 0, 0, 0);
}

static void dump_meminfo_head(void)
{
	char buf[1024];
	long fd = syscall6(SYS_openat, AT_FDCWD, (long)"/proc/meminfo", O_RDONLY, 0, 0, 0);
	long n;

	if (fd < 0)
		return;
	n = syscall6(SYS_read, fd, (long)buf, (long)sizeof(buf) - 1, 0, 0, 0);
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	if (n > 0) {
		buf[n] = 0;
		write_all("QEMU-BOOT: /proc/meminfo:\n");
		write_all(buf);
	}
}

#ifdef CHECK_MEMCOMP
/* memcomp counters.  Printing them from /init (and not only letting the kernel
 * log what it likes) makes the serial log carry the evidence itself: with the
 * S0 observability patch every writeback counter must read 0, and under the
 * pressure phase payload_reads / payload_releases must move.  An attribute
 * that does not exist prints an explicit "(open failed)", so a missing sysfs
 * file can never be mistaken for a zero counter. */
static void memcomp_file(const char *when, const char *name, const char *path)
{
	char buf[4096];
	long fd, n;

	write_all("QEMU-BOOT: MEMCOMP ");
	write_all(when);
	write_all(" ");
	write_all(name);
	write_all(": ");
	fd = syscall6(SYS_openat, AT_FDCWD, (long)path, O_RDONLY, 0, 0, 0);
	if (fd < 0) {
		write_all("(open failed)\n");
		return;
	}
	n = syscall6(SYS_read, fd, (long)buf, (long)sizeof(buf) - 1, 0, 0, 0);
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	if (n <= 0) {
		write_all("(read failed)\n");
		return;
	}
	buf[n] = 0;
	write_all(buf);
	if (buf[n - 1] != '\n')
		write_all("\n");
}

static void memcomp_check(const char *when)
{
	syscall6(SYS_mkdirat, AT_FDCWD, (long)"/sys", 0755, 0, 0, 0);
	if (syscall6(SYS_mount, (long)"sysfs", (long)"/sys", (long)"sysfs", 0, 0, 0) != 0)
		write_all("QEMU-BOOT: MEMCOMP: warning: /sys mount failed\n");

	memcomp_file(when, "compressor", "/sys/kernel/mm/memcomp/compressor");
	memcomp_file(when, "user_events", "/sys/kernel/mm/memcomp/user_events");
	memcomp_file(when, "writeback", "/sys/kernel/mm/memcomp/writeback");
	memcomp_file(when, "stat", "/sys/kernel/mm/memcomp/stat");
}
#endif

#ifdef CHECK_ZRAM
/* zram coexistence variant: prove that the built-in zram driver registered and
 * can hand out a device without any userspace module loader.  The vendor
 * ramdisk does the same thing (modprobe zram, then init formats
 * /dev/block/zram0); a kernel where /dev/zram0 never appears is exactly the
 * state in which Android waits before it starts adbd, so this is the QEMU
 * counterpart of the device symptom. */
static void zram_check(void)
{
	char buf[256];
	long fd, n;

	syscall6(SYS_mkdirat, AT_FDCWD, (long)"/sys", 0755, 0, 0, 0);
	if (syscall6(SYS_mount, (long)"sysfs", (long)"/sys", (long)"sysfs", 0, 0, 0) != 0)
		write_all("QEMU-BOOT: ZRAM: warning: /sys mount failed\n");
	if (syscall6(SYS_mount, (long)"devtmpfs", (long)"/dev", (long)"devtmpfs", 0, 0, 0) != 0)
		write_all("QEMU-BOOT: ZRAM: warning: devtmpfs mount on /dev failed\n");

	/* The Android vendor zram driver creates its default device from
	 * zram_init() (num_devices=1), so zram0 is normally there before any
	 * userspace runs; only ask zram-control for one when it is absent.
	 * hot_add is not always built in, so it must never be the only probe. */
	fd = syscall6(SYS_openat, AT_FDCWD, (long)"/sys/block/zram0/disksize",
		      O_RDONLY, 0, 0, 0);
	if (fd >= 0) {
		write_all("QEMU-BOOT: ZRAM: zram0 was created by the built-in driver (no userspace needed)\n");
	} else {
		long ctl = syscall6(SYS_openat, AT_FDCWD,
				    (long)"/sys/class/zram-control/hot_add",
				    O_WRONLY, 0, 0, 0);
		if (ctl >= 0) {
			syscall6(SYS_write, ctl, (long)"1\n", 2, 0, 0, 0);
			syscall6(SYS_close, ctl, 0, 0, 0, 0, 0);
			fd = syscall6(SYS_openat, AT_FDCWD,
				      (long)"/sys/block/zram0/disksize",
				      O_RDONLY, 0, 0, 0);
			if (fd >= 0)
				write_all("QEMU-BOOT: ZRAM: zram0 created through zram-control\n");
		}
		if (fd < 0) {
			write_all("QEMU-BOOT: ZRAM: FAILED, /sys/block/zram0 is missing and zram-control did not create one (zram is not built in)\n");
			return;
		}
	}
	n = syscall6(SYS_read, fd, (long)buf, (long)sizeof(buf) - 1, 0, 0, 0);
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	if (n > 0) {
		buf[n] = 0;
		write_all("QEMU-BOOT: ZRAM: /sys/block/zram0/disksize=");
		write_all(buf);
	}

	fd = syscall6(SYS_openat, AT_FDCWD, (long)"/dev/zram0", O_RDWR, 0, 0, 0);
	if (fd < 0) {
		write_all("QEMU-BOOT: ZRAM: FAILED, /dev/zram0 does not exist\n");
		return;
	}
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	write_all("QEMU-BOOT: ZRAM: /dev/zram0 is present and openable\n");
	write_all("=== QEMU-BOOT: ZRAM OK (zram0 usable, memcomp is the other backend) ===\n");
}
#endif

#ifdef PRESSURE_TEST
/* One process that just makes memory pressure: mmap MAP_NORESERVE and touch a
 * byte every 4 KiB, 256 MiB at a time.  Without a swap backend this ends in
 * OOM; with memcomp as the anonymous-reclaim backend it exercises
 * compress-on-reclaim, direct reclaim from the allocating task and the
 * zsmalloc pool - the paths an idle init never reaches. */
static void pressure_test(void)
{
	unsigned long mib;
	char *p;
	long pid = syscall6(SYS_clone, SIGCHLD, 0, 0, 0, 0, 0);

	if (pid != 0) {
		unsigned long secs = 0;
		long st = 0;

		/* Heartbeat from pid 1 while the child allocates: as long as these
		 * lines keep coming, the scheduler and the console work and the stall
		 * is in the allocating/reclaiming task, not a global deadlock. */
		for (;;) {
			long r = syscall6(SYS_wait4, -1, (long)&st, WNOHANG, 0, 0, 0);

			if (r != 0)
				break;
			sleep_secs(5);
			secs += 5;
			write_all("PRESSURE: heartbeat ");
			write_num(secs);
			write_all("s, child still running\n");
			if (secs % 30 == 0)
				dump_meminfo_head();
		}
		write_all("PRESSURE: child exited, status ");
		if ((st & 0x7f) == 0) {
			write_num((unsigned long)((st >> 8) & 0xff));
		} else {
			write_all("signal ");
			write_num((unsigned long)(st & 0x7f));
		}
		write_all("\nPRESSURE: DONE\n");
		return;
	}

	p = (char *)syscall6(SYS_mmap, 0, (long)((unsigned long)PRESSURE_MIB << 20),
			     PROT_READ | PROT_WRITE,
			     MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE,
			     -1, 0);
	if ((long)p < 0) {
		write_all("PRESSURE: mmap failed\n");
		syscall6(SYS_exit_group, 1, 0, 0, 0, 0, 0);
	}
	for (mib = 256; mib <= (unsigned long)PRESSURE_MIB; mib += 256) {
		unsigned long i, end = (mib << 20) >> 12;

		for (i = ((mib - 256) << 20) >> 12; i < end; i++)
			p[i << 12] = (char)i;
		write_all("PRESSURE: touched ");
		write_num(mib);
		write_all(" MiB\n");
	}
	write_all("PRESSURE: SURVIVED\n");
	syscall6(SYS_exit_group, 0, 0, 0, 0, 0, 0);
	for (;;)
		;
}
#endif

void _start(void)
{
	long fd;

	syscall6(SYS_mkdirat, AT_FDCWD, (long)"/dev", 0755, 0, 0, 0);
	syscall6(SYS_mknodat, AT_FDCWD, (long)"/dev/console",
		 S_IFCHR | S_IRUSR | S_IWUSR | 0600, CONSOLE_DEV, 0, 0);
	fd = syscall6(SYS_openat, AT_FDCWD, (long)"/dev/console",
		      O_RDWR | O_NOCTTY, 0, 0, 0);
	if (fd >= 0) {
		if (fd != 0)
			syscall6(SYS_dup3, fd, 0, 0, 0, 0, 0);
		if (fd != 1)
			syscall6(SYS_dup3, fd, 1, 0, 0, 0, 0);
		if (fd != 2)
			syscall6(SYS_dup3, fd, 2, 0, 0, 0, 0);
		if (fd > 2)
			syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	}

	write_all("\n=== QEMU-BOOT: INIT REACHED (userspace, pid 1) ===\n");

	syscall6(SYS_mkdirat, AT_FDCWD, (long)"/proc", 0755, 0, 0, 0);
	if (syscall6(SYS_mount, (long)"proc", (long)"/proc", (long)"proc", 0, 0, 0) == 0) {
		char buf[512];
		long n;
		long pfd = syscall6(SYS_openat, AT_FDCWD, (long)"/proc/version",
				    O_RDONLY, 0, 0, 0);

		if (pfd >= 0) {
			n = syscall6(SYS_read, pfd, (long)buf, (long)sizeof(buf) - 1, 0, 0, 0);
			syscall6(SYS_close, pfd, 0, 0, 0, 0, 0);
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

#ifdef CHECK_ZRAM
	zram_check();
#endif

#ifdef CHECK_MEMCOMP
	memcomp_check("before");
#endif

#ifdef PRESSURE_TEST
	write_all("QEMU-BOOT: pressure mode, touching ");
	write_num(PRESSURE_MIB);
	write_all(" MiB of anonymous memory\n");
	dump_meminfo_head();
	pressure_test();
	dump_meminfo_head();
#endif

#ifdef CHECK_MEMCOMP
	memcomp_check("after");
#endif

	write_all("QEMU-BOOT: init is idle, everything above is complete\n");
	for (;;)
		sleep_secs(3600);
}
INIT_C

log "compiling the static /init with ${CROSS_CC}"
# Freestanding on purpose: -nostdlib plus raw aarch64 syscalls in init.c mean
# the runner needs no arm64 libc at all.  On ubuntu-24.04 the arm64 glibc
# headers (libc6-dev-arm64-cross) are only a Recommends of the cross gcc, so a
# libc-based /init fails with <bits/wordsize.h>: No such file or directory.
CFLAGS=(-O2 -static -nostdlib -ffreestanding -fno-builtin -fno-stack-protector
	-fno-asynchronous-unwind-tables -fno-unwind-tables -Wl,-e,_start)
if [ "${QEMU_INIT_MODE}" = "pressure" ]; then
	CFLAGS+=(-DPRESSURE_TEST -DPRESSURE_MIB="${QEMU_PRESSURE_MIB}")
fi
if [ "${QEMU_CHECK_ZRAM}" = "true" ]; then
	CFLAGS+=(-DCHECK_ZRAM)
fi
if [ "${QEMU_CHECK_MEMCOMP}" = "true" ]; then
	CFLAGS+=(-DCHECK_MEMCOMP)
fi
"${CROSS_CC}" "${CFLAGS[@]}" -o "${BUILD}/init" "${BUILD}/init.c" \
	|| die "the cross compiler ${CROSS_CC} could not build the static /init"
if command -v file >/dev/null 2>&1; then
	file "${BUILD}/init"
	if ! file "${BUILD}/init" | grep -q 'ARM aarch64'; then
		die "the cross compiler produced a non-aarch64 binary - is ${CROSS_CC} a cross compiler?"
	fi
elif command -v readelf >/dev/null 2>&1; then
	readelf -h "${BUILD}/init" | grep -q 'AArch64' \
		|| die "the cross compiler produced a non-aarch64 binary - is ${CROSS_CC} a cross compiler?"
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
# "Freeing unused kernel memory" is printed by start_kernel() right before it
# execs /init: a log that gets there but never says INIT REACHED means the
# kernel booted and the initramfs (or rdinit=) is what is broken - very
# different from a kernel that never leaves its initcalls.
FREEING="$(grep -m1 -E 'Freeing unused kernel memory' "${LOG}" || true)"
AFTER_FREEING="$(awk '/Freeing unused kernel memory/ { found = 1; next } found' "${LOG}" | wc -l | tr -d ' ')"
if ${REACHED_INIT}; then
	VERDICT="reached-userspace"
elif [ -n "${PANIC}" ]; then
	VERDICT="panic"
elif [ -n "${FREEING}" ]; then
	VERDICT="init-not-started"
else
	VERDICT="hang-in-initcall"
fi

# initcall_debug prints "calling  <fn> @ <pid>" and "initcall <fn> returned N
# after T usecs"; a "calling" without a following "returned" is the hang point.
LAST_CALLED="$(grep -E 'calling  ' "${LOG}" | tail -n1 || true)"
LAST_RETURNED="$(grep -E 'initcall .* returned ' "${LOG}" | tail -n1 || true)"
CALL_COUNT="$(grep -cE 'calling  ' "${LOG}" || true)"
RUN_INIT="$(grep -m1 -E 'Run /init as init process' "${LOG}" || true)"
ZRAM_OK_LINE="$(grep -m1 -F 'QEMU-BOOT: ZRAM OK' "${LOG}" || true)"
ZRAM_FAIL_LINE="$(grep -m1 -E 'QEMU-BOOT: ZRAM: (FAILED|warning)' "${LOG}" || true)"
ZRAM_SIZE_LINE="$(grep -m1 -F 'QEMU-BOOT: ZRAM: /sys/block/zram0/disksize=' "${LOG}" || true)"
MEMCOMP_LINE="$(grep -m1 -E 'memcomp: (using|disabled|falling back|compressor)' "${LOG}" || true)"
# With QEMU_CHECK_MEMCOMP=true /init prints one line per sysfs attribute
# ("QEMU-BOOT: MEMCOMP <when> <name>: <content>"), and an attribute that spans
# several lines keeps printing until the next "QEMU-BOOT:" line.  Split those
# blocks out so the summary/report can quote them without the whole log.
memcomp_block() {
	awk -v pat="QEMU-BOOT: MEMCOMP $1 $2: " '
		index($0, pat) == 1 { f = 1; print substr($0, length(pat) + 1); next }
		/^QEMU-BOOT:/ { f = 0 }
		f' "${LOG}"
}
MEMCOMP_COMPRESSOR="$(memcomp_block before compressor || true)"
MEMCOMP_WB_BEFORE="$(memcomp_block before writeback || true)"
MEMCOMP_WB_AFTER="$(memcomp_block after writeback || true)"
MEMCOMP_UE_BEFORE="$(memcomp_block before user_events || true)"
MEMCOMP_UE_AFTER="$(memcomp_block after user_events || true)"
MEMCOMP_WB_STATE="$(printf '%s\n' "${MEMCOMP_WB_BEFORE}" | awk '$1 == "state" { print $2; exit }')"
MEMCOMP_WB_NONZERO="$(printf '%s\n' "${MEMCOMP_WB_BEFORE}" | awk '
	$1 ~ /^(migrated_payload_bytes|block_written_bytes|pool_bytes_freed)$/ && $2 != 0 {
		printf "%s=%s ", $1, $2
	}' || true)"
# The compress/readback counters must move once the pressure phase ran; a flat
# zero there means the instrumentation did not reach the reclaim path at all.
memcomp_counter() {
	printf '%s\n' "$1" | awk -v k="$2" '$1 == k { print $2; exit }'
}
MEMCOMP_READS_BEFORE="$(memcomp_counter "${MEMCOMP_UE_BEFORE}" payload_reads || true)"
MEMCOMP_READS_AFTER="$(memcomp_counter "${MEMCOMP_UE_AFTER}" payload_reads || true)"
MEMCOMP_EVICT_BEFORE="$(memcomp_counter "${MEMCOMP_UE_BEFORE}" evictions || true)"
MEMCOMP_EVICT_AFTER="$(memcomp_counter "${MEMCOMP_UE_AFTER}" evictions || true)"

{
	echo "label: ${LABEL}"
	echo "image: ${IMAGE}"
	echo "kernel release: ${KREL:-unknown}"
	echo "qemu: ${QEMU_VERSION}"
	echo "qemu args: -M ${QEMU_MACHINE} -cpu ${QEMU_CPU} -smp ${QEMU_SMP} -m ${QEMU_MEM} -append \"${APPEND}\" ${QEMU_EXTRA:-}"
	echo "qemu exit status: ${QEMU_RC} (124 = timeout)"
	echo "init mode: ${QEMU_INIT_MODE} (pressure target: ${QEMU_PRESSURE_MIB} MiB)"
	echo "log lines: ${LOG_LINES}"
	case "${VERDICT}" in
	reached-userspace)
		echo "verdict: REACHED USERSPACE - the kernel completed its initcalls and ran /init"
		;;
	panic)
		echo "verdict: PANIC - the kernel died above (see the panic/abort line)"
		;;
	init-not-started)
		echo "verdict: KERNEL BOOTED, INIT DID NOT RUN - the log passes"
		echo "         'Freeing unused kernel memory' and ${AFTER_FREEING} line(s) follow it,"
		echo "         but never prints INIT REACHED: look at the initramfs / rdinit=, not"
		echo "         at the initcalls"
		;;
	*)
		echo "verdict: HUNG IN KERNEL INIT - no \"INIT REACHED\" and no"
		echo "         'Freeing unused kernel memory': the last initcall above never returned"
		;;
	esac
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
	if [ "${QEMU_CHECK_ZRAM}" = "true" ]; then
		echo "zram check: requested (QEMU_CHECK_ZRAM=true)"
		echo "zram size: ${ZRAM_SIZE_LINE:-<none>}"
		echo "memcomp: ${MEMCOMP_LINE:-<none>}"
		if [ -n "${ZRAM_OK_LINE}" ]; then
			echo "zram device: OK - /dev/zram0 appeared and can be opened"
		else
			echo "zram device: NOT AVAILABLE - ${ZRAM_FAIL_LINE:-<no zram line in the log>}"
		fi
	fi
	if [ "${QEMU_CHECK_MEMCOMP}" = "true" ]; then
		echo "memcomp check: requested (QEMU_CHECK_MEMCOMP=true)"
		echo "memcomp compressor: ${MEMCOMP_COMPRESSOR:-<none>}"
		echo "memcomp writeback state (before): ${MEMCOMP_WB_STATE:-<none>}"
		echo "memcomp writeback counters (before): ${MEMCOMP_WB_NONZERO:-0/0/0 (expected in S0)}"
		echo "memcomp user_events (before):"
		printf '%s\n' "${MEMCOMP_UE_BEFORE:-<none>}"
		echo "memcomp user_events (after):"
		printf '%s\n' "${MEMCOMP_UE_AFTER:-<none>}"
		echo "memcomp writeback (after):"
		printf '%s\n' "${MEMCOMP_WB_AFTER:-<none>}"
	fi
	echo
	echo "last 20 log lines:"
	tail -n 20 "${LOG}"
} >"${SUMMARY}"

case "${VERDICT}" in
reached-userspace)
	report "qemu boot: PASS - the kernel reached userspace (INIT REACHED)"
	;;
panic)
	report "qemu boot: PANIC - the kernel died during boot"
	;;
init-not-started)
	report "qemu boot: KERNEL BOOTED BUT INIT DID NOT RUN - the initramfs/rdinit= is the suspect, not the kernel"
	;;
*)
	report "qemu boot: HANG - the kernel never finished its initcalls (no INIT REACHED)"
	;;
esac
report "  log: ${LOG}"
report "  summary: ${SUMMARY}"
report "  ${CALL_COUNT} initcalls entered, last one: ${LAST_CALLED:-<none>}"
if [ "${QEMU_CHECK_ZRAM}" = "true" ]; then
	if [ -n "${ZRAM_OK_LINE}" ]; then
		report "  zram: OK - /dev/zram0 appeared and can be opened"
	else
		report "  zram: NOT AVAILABLE - ${ZRAM_FAIL_LINE:-<no zram line in the log>}"
	fi
	report "  memcomp: ${MEMCOMP_LINE:-<no memcomp line in the log>}"
fi
if [ "${QEMU_CHECK_MEMCOMP}" = "true" ]; then
	report "  memcomp compressor: ${MEMCOMP_COMPRESSOR:-<no compressor (sysfs missing)>}"
	report "  memcomp writeback state: ${MEMCOMP_WB_STATE:-<no writeback attr (sysfs missing)>}"
	if [ -n "${MEMCOMP_WB_NONZERO}" ]; then
		report "  memcomp writeback counters: NOT ZERO before any writeback: ${MEMCOMP_WB_NONZERO}(S0 expects 0/0/0)"
	else
		report "  memcomp writeback counters: 0/0/0 (expected in S0)"
	fi
	report "  memcomp evictions: ${MEMCOMP_EVICT_BEFORE:-?} -> ${MEMCOMP_EVICT_AFTER:-?}, payload_reads: ${MEMCOMP_READS_BEFORE:-?} -> ${MEMCOMP_READS_AFTER:-?}"
	if [ -n "${MEMCOMP_READS_AFTER}" ] && [ "${MEMCOMP_READS_AFTER}" = "0" ] \
		&& [ "${QEMU_INIT_MODE}" = "pressure" ]; then
		report "  WARNING: payload_reads stayed 0 under the pressure phase - the payload read path was not reached"
	fi
fi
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
		elif [ -n "${PANIC}" ]; then
			echo "**PANIC** - the kernel died during boot."
		elif [ -n "${FREEING}" ]; then
			echo "**KERNEL BOOTED, INIT DID NOT RUN** - \`Freeing unused kernel memory\` is in the log (${AFTER_FREEING} line(s) after it) but not \`INIT REACHED\`; the initramfs/\`rdinit=\` is the suspect."
		else
			echo "**HANG** - the kernel never left its initcalls (no \`INIT REACHED\`, no \`Freeing unused kernel memory\`)."
		fi
		echo
		echo "| | |"
		echo '|---|---|'
		echo "| verdict | \`${VERDICT}\` |"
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
case "${VERDICT}" in
reached-userspace) log "verdict: reached userspace" ;;
panic) log "verdict: panic during boot - see ${LOG}" ;;
init-not-started) log "verdict: kernel booted but /init never ran - check the initramfs and rdinit=" ;;
*) log "verdict: hung in kernel init - the last initcall above is the suspect" ;;
esac
