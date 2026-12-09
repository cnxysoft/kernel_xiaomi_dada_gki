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
#                 QEMU_WRITEBACK=true turns this on as well.
#   QEMU_WRITEBACK  "true" runs the real-writeback test: /init formats the
#                 built-in brd (/dev/ram0) as a swap device, swapon(2)s it,
#                 pages WRITEBACK_MIB of anonymous memory out to memcomp,
#                 writes the sysfs trigger to force one writeback pass, then
#                 faults every page back and compares it with the pattern it
#                 was stored with.  The log then carries the writeback
#                 counters, the page verdict and the ram0 block statistics, so
#                 a pass proves bytes reached a device and came back intact.
#                 Requires CONFIG_BLK_DEV_RAM=y (the vendor defconfig has it;
#                 QEMU's virtio-blk is a module here) and is opt-in because it
#                 makes the boot take longer.  Default: false.
#   QEMU_WB_MIB     MiB of anonymous memory the writeback test pages out
#                 (default: 16)
#   QEMU_WB_MB      size of the ram disk used as the swap device, in MiB
#                 (default: 64)
#
# Exit status: 0 when the harness itself worked, i.e. qemu ran and the log was
# captured, no matter whether the kernel booted - except that a requested
# writeback test which did not pass (missing device, no entry migrated, any
# page mismatch, a device error) exits 1, because a data-path defect is not a
# result to archive.  A hang is a *result*: the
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
QEMU_WRITEBACK="${QEMU_WRITEBACK:-false}"
case "${QEMU_WRITEBACK}" in
true | false) ;;
*) die "QEMU_WRITEBACK must be 'true' or 'false', not '${QEMU_WRITEBACK}'" ;;
esac
QEMU_WB_MIB="${QEMU_WB_MIB:-16}"
case "${QEMU_WB_MIB}" in
'' | *[!0-9]*) die "QEMU_WB_MIB must be a number of MiB" ;;
*) [ "${QEMU_WB_MIB}" -ge 1 ] || die "QEMU_WB_MIB must be at least 1" ;;
esac
QEMU_WB_MB="${QEMU_WB_MB:-64}"
case "${QEMU_WB_MB}" in
'' | *[!0-9]*) die "QEMU_WB_MB must be a number of MiB" ;;
*) [ "${QEMU_WB_MB}" -ge 8 ] || die "QEMU_WB_MB must be at least 8" ;;
esac
QEMU_WB_SWAPFILE_MIB="${QEMU_WB_SWAPFILE_MIB:-32}"
case "${QEMU_WB_SWAPFILE_MIB}" in
'' | *[!0-9]*) die "QEMU_WB_SWAPFILE_MIB must be a number of MiB" ;;
*) [ "${QEMU_WB_SWAPFILE_MIB}" -ge 8 ] \
	|| die "QEMU_WB_SWAPFILE_MIB must be at least 8" ;;
esac
# QEMU_WB_SCENARIO picks what the writeback test proves:
#   basic    brd swap device, one forced pass, every page read back
#   control  the same boot without memcomp.wb_type= (writeback must
#            stay inert and every counter must read zero)
#   fail     virtio-blk whose writes are rejected: the batch has to
#            revert to zsmalloc without losing data
#   swapoff  switch the device off while entries still encode it
#   swapfile the same pass through a swapfile on ext4, i.e. through
#            the extent mapping instead of a block device
#   release  free every other member of packed pages while the rest
#            stays on the device (the page must survive the release)
#   race     drain from a thread while this thread faults the pages
#            back in (a fault between claim and settle must not
#            see a hole)
#   leak     process exit and shmem truncate with entries still on
#            the device (swapoff is the oracle: a leaked slot
#            reference turns into -EBUSY)
#   mixed    a target too small for the pass plus I/O errors on a
#            sector range: settled + reverted + skipped must add up
#   isolate  two devices, only the target may be written, and
#            runtime retargeting must not break existing entries
QEMU_WB_SCENARIO="${QEMU_WB_SCENARIO:-}"
if [ -z "${QEMU_WB_SCENARIO}" ] && [ "${QEMU_WRITEBACK}" = "true" ]; then
	QEMU_WB_SCENARIO=basic
fi
case "${QEMU_WB_SCENARIO}" in
'' | basic | control | fail | swapoff | swapfile | release | race | leak | mixed | isolate) ;;
*) die "QEMU_WB_SCENARIO must be basic, control, fail, swapoff, swapfile, release, race, leak, mixed or isolate, not '${QEMU_WB_SCENARIO}'" ;;
esac
if [ -n "${QEMU_WB_SCENARIO}" ]; then
	QEMU_WRITEBACK=true
fi
# The writeback test prints the memcomp counters itself; asking for both is the
# normal case, so make the dependency one-way instead of warning about it.
if [ "${QEMU_WRITEBACK}" = "true" ]; then
	QEMU_CHECK_MEMCOMP=true
fi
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

/* swapon(2), swapoff(2), madvise(2), fallocate(2) and fsync(2) are the
 * generic aarch64 numbers. */
#define SYS_swapon 224
#define SYS_swapoff 225
#define SYS_madvise 233
#define SYS_fallocate 47
#define SYS_fsync 82
#define S_IFBLK 0060000
#define MADV_PAGEOUT 21
#define O_CREAT 0100
#define O_TRUNC 01000
#define O_ACCMODE 3

/* Scenarios that fork a thread or exit a process, and the shmem one
 * that needs a shared mapping it can truncate underneath itself. */
#define SYS_exit 93
#define SYS_ftruncate 46
#define MAP_SHARED 1
#define MADV_DONTNEED 4
#define CLONE_VM 0x00000100
#define CLONE_FS 0x00000200
#define CLONE_FILES 0x00000400
#define CLONE_SIGHAND 0x00000800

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

#ifdef WRITEBACK_TEST
/* Real writeback: prove the payloads leave zsmalloc for a swap device and come
 * back byte for byte.  QEMU_WB_SCENARIO picks what is being proven:
 *
 *   basic    the built-in brd (/dev/ram0) is the swap device; one forced pass
 *            must settle entries and every page must fault back intact
 *   control  the same boot without memcomp.wb_type=, so the writeback entry
 *            point must stay inert and every counter must read zero
 *   fail     virtio-blk whose writes blkdebug rejects: the batch must revert
 *            to zsmalloc instead of losing or corrupting data
 *   swapoff  the device is switched off while entries still encode its type,
 *            so the walk has to move them back into zsmalloc first
 *   swapfile the same pass on a swapfile in an ext4 image, i.e. through
 *            swap_page_sector()/offset_to_swap_extent() instead of a bdev
 *
 * Everything here is raw syscalls, so the file stays libc-free. */
#define WB_SYSFS "/sys/kernel/mm/memcomp/writeback"
#define WB_PAGES (((unsigned long)WRITEBACK_MIB << 20) >> 12)
#define WB_SWAPFILE_BYTES (((unsigned long)WRITEBACK_SWAPFILE_MIB) << 20)
#define WB_RAM_DEV "/dev/ram0"
#define WB_RAM_MAJOR 1
#define WB_RAM_MINOR 0
#define WB_ROOT_DEV "/dev/vda"
#define WB_ROOT_MNT "/mnt"
#define WB_SWAPFILE "/mnt/swapfile"

static unsigned long wb_strlen(const char *s)
{
	unsigned long n = 0;

	while (s[n])
		n++;
	return n;
}

static int wb_match(const char *s, const char *p)
{
	while (*p) {
		if (*s++ != *p++)
			return 0;
	}
	return 1;
}

/* Read @path into @buf, NUL-terminated; the length, or -1. */
static long wb_read_file(const char *path, char *buf, long size)
{
	long fd = syscall6(SYS_openat, AT_FDCWD, (long)path, O_RDONLY, 0, 0, 0);
	long n;

	if (fd < 0)
		return -1;
	n = syscall6(SYS_read, fd, (long)buf, size - 1, 0, 0, 0);
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	if (n < 0)
		return -1;
	buf[n] = 0;
	return n;
}

/* Write exactly @len bytes of @buf to @path; 0 or a negative errno. */
static long wb_write_file(const char *path, const char *buf, long len)
{
	long fd = syscall6(SYS_openat, AT_FDCWD, (long)path, O_WRONLY, 0, 0, 0);
	long off = 0;

	if (fd < 0)
		return fd;
	while (off < len) {
		long w = syscall6(SYS_write, fd, (long)(buf + off), len - off,
				  0, 0, 0);

		if (w <= 0) {
			syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
			return w ? w : -5;
		}
		off += w;
	}
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	return 0;
}

/* Value of "key value" in a sysfs buffer; 0 when the key is absent. */
static unsigned long wb_value(const char *buf, const char *key)
{
	const char *p = buf;
	unsigned long len = wb_strlen(key);

	while (*p) {
		if (wb_match(p, key) && p[len] == ' ') {
			unsigned long v = 0;
			const char *q = p + len + 1;

			while (*q >= '0' && *q <= '9')
				v = v * 10 + (unsigned long)(*q++ - '0');
			return v;
		}
		while (*p && *p != '\n')
			p++;
		if (*p)
			p++;
	}
	return 0;
}

/* A file holding one decimal number, e.g. /sys/block/ram0/size. */
static unsigned long wb_number_file(const char *path)
{
	char buf[128];
	unsigned long v = 0, i = 0;

	if (wb_read_file(path, buf, sizeof(buf)) < 0)
		return 0;
	while (buf[i] >= '0' && buf[i] <= '9')
		v = v * 10 + (unsigned long)(buf[i++] - '0');
	return v;
}

/* A swap header for a @pages page device: version 1 at offset 1024, the last
 * usable page at 1028, no bad pages, and "SWAPSPACE2" in the last ten bytes of
 * page 0.  read_swap_header() rejects anything else. */
static int wb_write_swap_header(long fd, unsigned long pages)
{
	char hdr[4096];
	static const char magic[] = "SWAPSPACE2";
	unsigned long last = pages - 1;
	long i, off = 0;

	for (i = 0; i < 4096; i++)
		hdr[i] = 0;
	hdr[1024] = 1; /* version, little endian */
	hdr[1028] = (char)(last & 0xff);
	hdr[1029] = (char)((last >> 8) & 0xff);
	hdr[1030] = (char)((last >> 16) & 0xff);
	hdr[1031] = (char)((last >> 24) & 0xff);
	/* hdr[1032..1035] stays 0: nr_badpages */
	for (i = 0; i < 10; i++)
		hdr[4086 + i] = magic[i];
	while (off < 4096) {
		long w = syscall6(SYS_write, fd, (long)(hdr + off), 4096 - off,
				  0, 0, 0);

		if (w <= 0)
			return -1;
		off += w;
	}
	return 0;
}

/* The pattern a page carries, from its index: three bytes that a misplaced
 * or stale page cannot reproduce by accident. */
static void wb_fill_page(char *page, unsigned long i)
{
	page[0] = (char)(i * 7 + 3);
	page[100] = (char)(i + 11);
	page[4095] = (char)(i ^ 0x5a);
}

static int wb_page_ok(const char *page, unsigned long i)
{
	return (unsigned char)page[0] == (unsigned char)(i * 7 + 3) &&
	       (unsigned char)page[100] == (unsigned char)(i + 11) &&
	       (unsigned char)page[4095] == (unsigned char)(i ^ 0x5a);
}

/*
 * The magnitude of a failed syscall, 0 on success.  The parameter is signed:
 * the callers hand over the raw negative return value, and comparing an
 * unsigned one against zero always says "success".
 */
static unsigned long wb_err(long rc)
{
	return rc < 0 ? (unsigned long)(-rc) : 0;
}

/*
 * Print the value token after @key verbatim instead of parsing it: some
 * counters are signed, and target_type is -1 when no device was named.
 */
static void wb_print_token(const char *buf, const char *key)
{
	const char *p = buf;
	unsigned long len = wb_strlen(key);

	while (*p) {
		if (wb_match(p, key) && p[len] == ' ') {
			char tok[32];
			unsigned long n = 0;
			const char *q = p + len + 1;

			while (*q && *q != ' ' && *q != '\n' && *q != '\r' &&
			       n + 1 < sizeof(tok))
				tok[n++] = *q++;
			tok[n] = 0;
			write_all(tok);
			return;
		}
		while (*p && *p != '\n')
			p++;
		if (*p)
			p++;
	}
	write_all("-");
}

static void wb_num(const char *name, unsigned long v)
{
	write_all("QEMU-BOOT: WB: ");
	write_all(name);
	write_all(" ");
	write_num(v);
}

/* A counter from /proc/meminfo ("SwapUsed:            0 kB"). */
static unsigned long wb_meminfo(const char *key)
{
	char buf[4096];

	if (wb_read_file("/proc/meminfo", buf, sizeof(buf)) < 0)
		return 0;
	return wb_value(buf, key);
}

/* A counter from /proc/vmstat ("pswpout 264"): swap I/O the block layer
 * actually accounted for, independent of memcomp's own counters. */
static unsigned long wb_vmstat(const char *key)
{
	char buf[8192];

	if (wb_read_file("/proc/vmstat", buf, sizeof(buf)) < 0)
		return 0;
	return wb_value(buf, key);
}

/* 1 when the writeback side reports "state enabled", 0 otherwise. */
static int wb_enabled(const char *buf)
{
	const char *p = buf;

	while (*p) {
		if (wb_match(p, "state "))
			return wb_match(p + 6, "enabled") ? 1 : 0;
		while (*p && *p != '\n')
			p++;
		if (*p)
			p++;
	}
	return 0;
}

/* One writeback counter dump; @tag distinguishes the state right after the
 * forced pass from the state after every page faulted back. */
static void wb_print_stats(const char *tag)
{
	char buf[4096];

	if (wb_read_file(WB_SYSFS, buf, sizeof(buf)) < 0) {
		write_all("QEMU-BOOT: WB: FAILED, the writeback attribute is missing\n");
		return;
	}
	write_all("QEMU-BOOT: WB: ");
	write_all(tag);
	write_all(" settled ");
	write_num(wb_value(buf, "settled"));
	write_all(" migrated ");
	write_num(wb_value(buf, "migrated_payload_bytes"));
	write_all(" written ");
	write_num(wb_value(buf, "block_written_bytes"));
	write_all(" pool ");
	write_num(wb_value(buf, "pool_bytes_freed"));
	write_all(" read_io ");
	write_num(wb_value(buf, "read_io"));
	write_all(" read_cached ");
	write_num(wb_value(buf, "read_cached"));
	write_all(" write_errors ");
	write_num(wb_value(buf, "write_errors"));
	write_all(" read_errors ");
	write_num(wb_value(buf, "read_errors"));
	write_all(" reverted ");
	write_num(wb_value(buf, "reverted"));
	write_all(" skipped ");
	write_num(wb_value(buf, "skipped"));
	write_all(" staged ");
	write_num(wb_value(buf, "staged"));
	write_all(" swapoff_entries ");
	write_num(wb_value(buf, "swapoff_entries"));
	write_all(" swapoff_fail ");
	write_num(wb_value(buf, "swapoff_fail"));
	write_all(" target_type ");
	write_num(wb_value(buf, "target_type"));
	write_all(" enabled ");
	write_num((unsigned long)wb_enabled(buf));
	write_all("\n");
}

/* First line of /sys/block/<dev>/stat, prefixed with @tag. */
static void wb_block_stat(const char *tag, const char *path)
{
	char buf[4096];
	char *q = buf;

	if (wb_read_file(path, buf, sizeof(buf)) < 0)
		return;
	while (*q && *q != '\n')
		q++;
	*q = 0;
	write_all("QEMU-BOOT: WB: ");
	write_all(tag);
	write_all(" stat ");
	write_all(buf);
	write_all("\n");
}

static void wb_setup_devtmpfs(void)
{
	syscall6(SYS_mkdirat, AT_FDCWD, (long)"/dev", 0755, 0, 0, 0);
	if (syscall6(SYS_mount, (long)"devtmpfs", (long)"/dev",
		     (long)"devtmpfs", 0, 0, 0) != 0)
		write_all("QEMU-BOOT: WB: note: devtmpfs mount failed\n");
	syscall6(SYS_mkdirat, AT_FDCWD, (long)WB_ROOT_MNT, 0755, 0, 0, 0);
}

static void wb_mknod(const char *path, unsigned long major, unsigned long minor)
{
	syscall6(SYS_mknodat, AT_FDCWD, (long)path,
		 S_IFBLK | S_IRUSR | S_IWUSR | 0600, (major << 8) | minor, 0, 0);
}

/* Create @WB_SWAPFILE in the ext4 image on @WB_ROOT_DEV.  The file has to be
 * fully allocated: iomap_swapfile_activate() refuses a swapfile with holes or
 * unwritten extents, and ext4 keeps fallocate() space unwritten until a write
 * lands in it, so every page is written once here. */
static int wb_make_swapfile(void)
{
	static char zero[4096];
	unsigned long pages = WB_SWAPFILE_BYTES >> 12;
	unsigned long i;
	long fd, rc;

	if (syscall6(SYS_mount, (long)WB_ROOT_DEV, (long)WB_ROOT_MNT,
		     (long)"ext4", 0, 0, 0) != 0) {
		write_all("QEMU-BOOT: WB: FAILED, mounting the ext4 image failed\n");
		return -1;
	}
	fd = syscall6(SYS_openat, AT_FDCWD, (long)WB_SWAPFILE,
		      O_RDWR | O_CREAT | O_TRUNC, 0600, 0, 0);
	if (fd < 0) {
		write_all("QEMU-BOOT: WB: FAILED, creating the swapfile failed\n");
		return -1;
	}
	rc = syscall6(SYS_fallocate, fd, 0, 0L, (long)WB_SWAPFILE_BYTES, 0, 0);
	if (rc) {
		write_all("QEMU-BOOT: WB: FAILED, fallocate on the swapfile failed\n");
		syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
		return -1;
	}
	if (wb_write_swap_header(fd, pages)) {
		write_all("QEMU-BOOT: WB: FAILED, could not write the swapfile header\n");
		syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
		return -1;
	}
	for (i = 1; i < pages; i++) {
		long w = syscall6(SYS_write, fd, (long)zero, 4096, 0, 0, 0);

		if (w != 4096) {
			write_all("QEMU-BOOT: WB: FAILED, filling the swapfile failed\n");
			syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
			return -1;
		}
	}
	rc = syscall6(SYS_fsync, fd, 0, 0, 0, 0, 0);
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	if (rc) {
		write_all("QEMU-BOOT: WB: FAILED, fsync on the swapfile failed\n");
		return -1;
	}
	return 0;
}

/* Shared middle of every scenario.  @dev is the swap device to activate with
 * @pages pages; @do_swapoff switches it off again before the pages are faulted
 * back; @stat_tag/@stat_path name the block device whose statistics prove that
 * the I/O really went out ("" disables it). */
static void wb_flow(const char *name, const char *dev, unsigned long pages,
		    int do_swapoff, const char *stat_tag, const char *stat_path)
{
	char buf[4096];
	char *p;
	unsigned long i, mismatches = 0;
	unsigned long pswpout_before, pswpout_after, pswpin_before, pswpin_after;
	long rc;

	write_all("QEMU-BOOT: WB: scenario ");
	write_all(name);
	write_all("\n");
	if (!pages) {
		write_all("QEMU-BOOT: WB: FAILED, the swap device has no pages\n");
		return;
	}

	rc = syscall6(SYS_swapon, (long)dev, 0, 0, 0, 0, 0);
	wb_num("swapon rc", wb_err(rc));
	write_all("\n");
	if (rc < 0) {
		write_all("QEMU-BOOT: WB: FAILED, swapon rejected ");
		write_all(dev);
		write_all("\n");
		return;
	}

	/* Baseline before this test writes anything: settled must be 0 and
	 * target_type is the device swapon() just activated (-1 when the
	 * memcomp.wb_type= parameter was not given). */
	if (wb_read_file(WB_SYSFS, buf, sizeof(buf)) >= 0) {
		wb_num("before settled", wb_value(buf, "settled"));
		write_all(" target_type ");
		wb_print_token(buf, "target_type");
		write_all("\n");
	}

	p = (char *)syscall6(SYS_mmap, 0, (long)(WB_PAGES << 12),
			     PROT_READ | PROT_WRITE,
			     MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
	if ((long)p < 0) {
		write_all("QEMU-BOOT: WB: FAILED, mmap failed\n");
		return;
	}
	for (i = 0; i < WB_PAGES; i++)
		wb_fill_page(p + (i << 12), i);
	rc = syscall6(SYS_madvise, (long)p, (long)(WB_PAGES << 12),
		      MADV_PAGEOUT, 0, 0, 0);
	wb_num("madvise rc", wb_err(rc));
	write_all("\n");
	sleep_secs(2);

	/* Property 1: before the forced pass the dedicated device must hold
	 * nothing.  Every page that left memory went to memcomp - the plain
	 * swap path must never have seen it, so pswpout has not moved and
	 * SwapUsed still reads zero. */
	pswpout_before = wb_vmstat("pswpout");
	pswpin_before = wb_vmstat("pswpin");
	write_all("QEMU-BOOT: WB: pretrigger pswpout ");
	write_num(pswpout_before);
	write_all(" pswpin ");
	write_num(pswpin_before);
	write_all(" swaptotal ");
	write_num(wb_meminfo("SwapTotal:"));
	write_all(" swapused ");
	write_num(wb_meminfo("SwapUsed:"));
	write_all("\n");

	/* The explicit trigger: memory pressure never reaches this port's
	 * swap device (memcomp intercepts every anonymous store), so a pass
	 * has to be asked for. */
	rc = wb_write_file(WB_SYSFS, "4096\n", 5);
	wb_num("trigger rc", wb_err(rc));
	write_all("\n");
	sleep_secs(2);
	pswpout_after = wb_vmstat("pswpout");
	wb_print_stats("stats");

	if (do_swapoff) {
		/* Property 3: entries still encode this device's type, so
		 * swapoff must migrate them back through memcomp_swapoff()
		 * instead of failing with -EBUSY. */
		rc = syscall6(SYS_swapoff, (long)dev, 0, 0, 0, 0, 0);
		wb_num("swapoff rc", wb_err(rc));
		write_all("\n");
		wb_print_stats("after-swapoff");
		wb_num("swapoff used", wb_meminfo("SwapUsed:"));
		write_all("\n");
	}

	/* Fault every page back (the SWAPPED branch reads the device) and
	 * compare it with what was stored. */
	for (i = 0; i < WB_PAGES; i++) {
		if (!wb_page_ok(p + (i << 12), i))
			mismatches++;
	}
	pswpin_after = wb_vmstat("pswpin");
	write_all("QEMU-BOOT: WB: verified pages ");
	write_num(WB_PAGES);
	write_all(" mismatches ");
	write_num(mismatches);
	write_all("\n");
	/* The read counters only move here: they are the fault path's. */
	wb_print_stats("after");
	write_all("QEMU-BOOT: WB: vmstat pswpout ");
	write_num(pswpout_before);
	write_all(" -> ");
	write_num(pswpout_after);
	write_all(", pswpin ");
	write_num(pswpin_before);
	write_all(" -> ");
	write_num(pswpin_after);
	write_all("\n");
	if (stat_tag[0])
		wb_block_stat(stat_tag, stat_path);

	write_all("QEMU-BOOT: WB: DONE\n");
}

/* ---- S2: concurrency, error mixing and device isolation ---- */

#define WB_TYPE_SYSFS "/sys/kernel/mm/memcomp/wb_type"
#define WB_RAM1_DEV "/dev/ram1"
#define WB_RAM1_MINOR 1
#define WB_SHM_DIR "/shm"
#define WB_SHM_FILE "/shm/wbfile"

/* Write @n as the forced-pass trigger.  Returns 0 or a negative errno. */
static long wb_trigger(unsigned long n)
{
	char buf[32];
	char digits[24];
	unsigned long len = 0, ndigits = 0;
	long rc;

	do {
		digits[ndigits++] = (char)('0' + n % 10);
		n /= 10;
	} while (n);
	while (ndigits)
		buf[len++] = digits[--ndigits];
	buf[len++] = '\n';
	rc = wb_write_file(WB_SYSFS, buf, (long)len);
	return rc < 0 ? rc : 0;
}

/* Retarget writeback at runtime ("none" switches it off). */
static long wb_store_type(const char *value)
{
	char buf[32];
	unsigned long len = 0;
	long rc;

	while (value[len] && len < sizeof(buf) - 2) {
		buf[len] = value[len];
		len++;
	}
	buf[len++] = '\n';
	rc = wb_write_file(WB_TYPE_SYSFS, buf, (long)len);
	return rc < 0 ? rc : 0;
}

/*
 * Create a brd node, size it, and put a swap header on it.  Returns 0, or a
 * negative value when the device or its sysfs geometry is missing (the caller
 * has printed the reason by then).
 */
static int wb_prepare_brd(const char *dev, const char *size_path,
			  unsigned long minor)
{
	unsigned long pages;
	long fd, rc;

	wb_mknod(dev, WB_RAM_MAJOR, minor);
	pages = wb_number_file(size_path) >> 3;
	wb_num("device pages", pages);
	write_all("\n");
	if (!pages) {
		write_all("QEMU-BOOT: WB: FAILED, ");
		write_all(dev);
		write_all(" is missing (brd geometry on the cmdline?)\n");
		return -1;
	}
	fd = syscall6(SYS_openat, AT_FDCWD, (long)dev, O_RDWR, 0, 0, 0);
	if (fd < 0) {
		write_all("QEMU-BOOT: WB: FAILED, cannot open ");
		write_all(dev);
		write_all("\n");
		return -1;
	}
	rc = wb_write_swap_header(fd, pages);
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	if (rc) {
		write_all("QEMU-BOOT: WB: FAILED, cannot write the swap header on ");
		write_all(dev);
		write_all("\n");
		return -1;
	}
	return 0;
}

/* Map, fill and page out WB_PAGES anonymous pages. */
static char *wb_make_swapped_pages(void)
{
	char *p;
	unsigned long i;
	long rc;

	p = (char *)syscall6(SYS_mmap, 0, (long)(WB_PAGES << 12),
			     PROT_READ | PROT_WRITE,
			     MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
	if ((long)p < 0) {
		write_all("QEMU-BOOT: WB: FAILED, mmap failed\n");
		return 0;
	}
	for (i = 0; i < WB_PAGES; i++)
		wb_fill_page(p + (i << 12), i);
	rc = syscall6(SYS_madvise, (long)p, (long)(WB_PAGES << 12),
		      MADV_PAGEOUT, 0, 0, 0);
	wb_num("madvise rc", wb_err(rc));
	write_all("\n");
	return p;
}

/* Fault every page back in and count the ones that changed. */
static unsigned long wb_verify_pages(char *p)
{
	unsigned long i, mismatches = 0;

	for (i = 0; i < WB_PAGES; i++) {
		if (!wb_page_ok(p + (i << 12), i))
			mismatches++;
	}
	write_all("QEMU-BOOT: WB: verified pages ");
	write_num(WB_PAGES);
	write_all(" mismatches ");
	write_num(mismatches);
	write_all("\n");
	return mismatches;
}

#ifdef WB_SCENARIO_RELEASE
/*
 * Packing puts consecutive members on one swap page.  Freeing every other
 * member therefore has to leave the page alive for the half that stays:
 * a first releaser that tore the page down would make those reads fail.
 */
static void wb_scenario_release(void)
{
	char *p;
	unsigned long i, mismatches = 0, released = 0;
	long rc;

	if (wb_prepare_brd(WB_RAM_DEV, "/sys/block/ram0/size", WB_RAM_MINOR))
		return;
	rc = syscall6(SYS_swapon, (long)WB_RAM_DEV, 0, 0, 0, 0, 0);
	wb_num("swapon rc", wb_err(rc));
	write_all("\n");
	if (rc < 0) {
		write_all("QEMU-BOOT: WB: FAILED, swapon rejected the device\n");
		return;
	}
	p = wb_make_swapped_pages();
	if (!p)
		return;
	sleep_secs(2);
	wb_trigger(WB_PAGES);
	sleep_secs(2);
	wb_print_stats("stats");

	/*
	 * Free one member of every packed pair.  The other member keeps the
	 * slot alive and must still hold its own payload.
	 */
	for (i = 0; i < WB_PAGES; i += 2) {
		rc = syscall6(SYS_madvise, (long)(p + (i << 12)), 4096,
			      MADV_DONTNEED, 0, 0, 0);
		if (rc < 0)
			break;
		released++;
	}
	wb_num("released members", released);
	write_all("\n");
	/*
	 * Swap the device off before the survivors are touched: the walk has to
	 * find the 2048 entries that are still on it and pull them back.
	 */
	rc = syscall6(SYS_swapoff, (long)WB_RAM_DEV, 0, 0, 0, 0, 0);
	wb_num("swapoff rc", wb_err(rc));
	write_all("\n");
	wb_print_stats("after-swapoff");
	wb_num("swapoff used", wb_meminfo("SwapUsed:"));
	write_all("\n");
	/* Every survivor must read back byte for byte after the walk restored it. */
	for (i = 1; i < WB_PAGES; i += 2) {
		if (!wb_page_ok(p + (i << 12), i))
			mismatches++;
	}
	write_all("QEMU-BOOT: WB: verified pages ");
	write_num(WB_PAGES / 2);
	write_all(" mismatches ");
	write_num(mismatches);
	write_all("\n");
	wb_print_stats("after");
	write_all("QEMU-BOOT: WB: DONE\n");
}
#endif

#ifdef WB_SCENARIO_RACE
/*
 * A thread sharing this mm drains while this thread faults the same pages
 * back in.  A fault that lands between claim and settle must find the
 * payload (in zsmalloc or on the device), never a hole - and a page whose
 * member is being written must not be lost either.
 */
static void wb_scenario_race(void)
{
	char *p, *stack, *sp;
	unsigned long i, round, mismatches = 0;
	long pid, rc, status;

	if (wb_prepare_brd(WB_RAM_DEV, "/sys/block/ram0/size", WB_RAM_MINOR))
		return;
	rc = syscall6(SYS_swapon, (long)WB_RAM_DEV, 0, 0, 0, 0, 0);
	wb_num("swapon rc", wb_err(rc));
	write_all("\n");
	if (rc < 0) {
		write_all("QEMU-BOOT: WB: FAILED, swapon rejected the device\n");
		return;
	}
	p = (char *)syscall6(SYS_mmap, 0, (long)(WB_PAGES << 12),
			     PROT_READ | PROT_WRITE,
			     MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
	if ((long)p < 0) {
		write_all("QEMU-BOOT: WB: FAILED, mmap failed\n");
		return;
	}
	for (i = 0; i < WB_PAGES; i++)
		wb_fill_page(p + (i << 12), i);

	for (round = 0; round < 4; round++) {
		rc = syscall6(SYS_madvise, (long)p, (long)(WB_PAGES << 12),
			      MADV_PAGEOUT, 0, 0, 0);
		wb_num("madvise rc", wb_err(rc));
		write_all("\n");
		sleep_secs(1);
		stack = (char *)syscall6(SYS_mmap, 0, 65536,
					 PROT_READ | PROT_WRITE,
					 MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
		if ((long)stack < 0) {
			write_all("QEMU-BOOT: WB: FAILED, no stack for the trigger thread\n");
			return;
		}
		sp = stack + 65536 - 16;
		pid = syscall6(SYS_clone,
			       CLONE_VM | CLONE_FS | CLONE_FILES |
			       CLONE_SIGHAND | SIGCHLD,
			       (long)sp, 0, 0, 0, 0);
		if (pid == 0) {
			unsigned long k;

			for (k = 0; k < 16; k++)
				wb_trigger(WB_PAGES / 8);
			syscall6(SYS_exit, 0, 0, 0, 0, 0, 0);
		}
		if (pid < 0) {
			write_all("QEMU-BOOT: WB: FAILED, clone failed\n");
			return;
		}
		/* Concurrently fault the pages the other thread is draining. */
		for (i = 0; i < WB_PAGES; i++) {
			volatile char c = p[i << 12];

			(void)c;
		}
		syscall6(SYS_wait4, pid, (long)&status, 0, 0, 0, 0);
		wb_num("round", round + 1);
		write_all("\n");
	}
	/* Whatever the races left cold, page it out once more, settle it
	 * and prove every page through the SWAPPED read path. */
	rc = syscall6(SYS_madvise, (long)p, (long)(WB_PAGES << 12),
		      MADV_PAGEOUT, 0, 0, 0);
	wb_num("final madvise rc", wb_err(rc));
	write_all("\n");
	sleep_secs(1);
	wb_trigger(WB_PAGES);
	sleep_secs(1);
	wb_print_stats("stats");
	mismatches = wb_verify_pages(p);
	wb_print_stats("after");
	if (mismatches)
		write_all("QEMU-BOOT: WB: note: the race damaged pages\n");
	write_all("QEMU-BOOT: WB: DONE\n");
}
#endif

#ifdef WB_SCENARIO_LEAK
/*
 * Process exit and shmem truncate with entries still on the device: both
 * drop the last memcomp reference, so every swap slot has to come back.
 * swapoff is the oracle - a leaked slot reference keeps inuse_pages above
 * zero and turns into -EBUSY, and a walk that finds nothing proves the
 * entries really were released rather than left dangling.
 */
static void wb_scenario_leak(void)
{
	char buf[4096];
	char *p;
	unsigned long i, mismatches = 0;
	long pid, rc, status, fd;

	if (wb_prepare_brd(WB_RAM_DEV, "/sys/block/ram0/size", WB_RAM_MINOR))
		return;
	rc = syscall6(SYS_swapon, (long)WB_RAM_DEV, 0, 0, 0, 0, 0);
	wb_num("swapon rc", wb_err(rc));
	write_all("\n");
	if (rc < 0) {
		write_all("QEMU-BOOT: WB: FAILED, swapon rejected the device\n");
		return;
	}

	/* Phase 1: a process that exits while its entries are on the device. */
	pid = syscall6(SYS_clone, SIGCHLD, 0, 0, 0, 0, 0);
	if (pid == 0) {
		char *q = wb_make_swapped_pages();

		if (!q)
			syscall6(SYS_exit, 1, 0, 0, 0, 0, 0);
		sleep_secs(2);
		wb_trigger(WB_PAGES);
		sleep_secs(2);
		syscall6(SYS_exit, 0, 0, 0, 0, 0, 0);
	}
	if (pid < 0) {
		write_all("QEMU-BOOT: WB: FAILED, clone failed\n");
		return;
	}
	syscall6(SYS_wait4, pid, (long)&status, 0, 0, 0, 0);
	sleep_secs(1);
	wb_num("child exit status", (unsigned long)((status >> 8) & 0xff));
	write_all("\n");
	wb_print_stats("child-exit");
	rc = syscall6(SYS_swapoff, (long)WB_RAM_DEV, 0, 0, 0, 0, 0);
	wb_num("swapoff rc", wb_err(rc));
	write_all("\n");
	wb_print_stats("after-swapoff");
	wb_num("swapoff used", wb_meminfo("SwapUsed:"));
	write_all("\n");

	/* Phase 2: shmem pages truncated while they sit on the device. */
	rc = syscall6(SYS_swapon, (long)WB_RAM_DEV, 0, 0, 0, 0, 0);
	wb_num("reswapon rc", wb_err(rc));
	write_all("\n");
	syscall6(SYS_mkdirat, AT_FDCWD, (long)WB_SHM_DIR, 0755, 0, 0, 0);
	rc = syscall6(SYS_mount, (long)"tmpfs", (long)WB_SHM_DIR,
		      (long)"tmpfs", 0, 0, 0);
	wb_num("tmpfs mount rc", wb_err(rc));
	write_all("\n");
	fd = syscall6(SYS_openat, AT_FDCWD, (long)WB_SHM_FILE,
		      O_RDWR | O_CREAT | O_TRUNC, 0600, 0, 0);
	if (fd < 0) {
		write_all("QEMU-BOOT: WB: FAILED, cannot create the shmem file\n");
		return;
	}
	rc = syscall6(SYS_ftruncate, fd, (long)(WB_PAGES << 12), 0, 0, 0, 0);
	wb_num("ftruncate rc", wb_err(rc));
	write_all("\n");
	p = (char *)syscall6(SYS_mmap, 0, (long)(WB_PAGES << 12),
			     PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if ((long)p < 0) {
		write_all("QEMU-BOOT: WB: FAILED, mmap of the shmem file failed\n");
		return;
	}
	for (i = 0; i < WB_PAGES; i++)
		wb_fill_page(p + (i << 12), i);
	rc = syscall6(SYS_madvise, (long)p, (long)(WB_PAGES << 12),
		      MADV_PAGEOUT, 0, 0, 0);
	wb_num("shmem madvise rc", wb_err(rc));
	write_all("\n");
	sleep_secs(2);
	wb_trigger(WB_PAGES);
	sleep_secs(2);
	wb_print_stats("shmem-stats");
	mismatches = wb_verify_pages(p);
	wb_print_stats("after-shmem-readback");
	rc = syscall6(SYS_ftruncate, fd, 0, 0, 0, 0, 0);
	wb_num("truncate rc", wb_err(rc));
	write_all("\n");
	sleep_secs(1);
	wb_print_stats("after-truncate");
	rc = syscall6(SYS_swapoff, (long)WB_RAM_DEV, 0, 0, 0, 0, 0);
	wb_num("truncate swapoff rc", wb_err(rc));
	write_all("\n");
	wb_print_stats("after-truncate-swapoff");
	wb_num("swapoff used", wb_meminfo("SwapUsed:"));
	write_all("\n");
	if (mismatches)
		write_all("QEMU-BOOT: WB: note: the shmem readback damaged pages\n");
	write_all("QEMU-BOOT: WB: DONE\n");
}
#endif

#ifdef WB_SCENARIO_MIXED
/*
 * A small device (fewer swap pages than the pass needs) behind a blkdebug
 * rule that rejects writes to a leading sector range: part of the pass
 * settles, part reverts on I/O error, and part never gets a swap page at
 * all.  settled + reverted + skipped must add up to the request, and
 * settled + reverted must equal the members a pass actually claimed.
 */
static void wb_scenario_mixed(unsigned long pages)
{
	char *p;
	unsigned long i, mismatches = 0, pswpout_before, pswpout_after;
	long rc;

	rc = syscall6(SYS_swapon, (long)WB_ROOT_DEV, 0, 0, 0, 0, 0);
	wb_num("swapon rc", wb_err(rc));
	write_all("\n");
	if (rc < 0) {
		write_all("QEMU-BOOT: WB: FAILED, swapon rejected the device\n");
		return;
	}
	wb_num("device pages", pages);
	write_all("\n");
	wb_print_stats("before");
	p = wb_make_swapped_pages();
	if (!p)
		return;
	sleep_secs(2);
	pswpout_before = wb_vmstat("pswpout");
	write_all("QEMU-BOOT: WB: pretrigger pswpout ");
	write_num(pswpout_before);
	write_all(" pswpin ");
	write_num(wb_vmstat("pswpin"));
	write_all(" swaptotal ");
	write_num(wb_meminfo("SwapTotal:"));
	write_all(" swapused ");
	write_num(wb_meminfo("SwapUsed:"));
	write_all("\n");
	rc = wb_trigger(WB_PAGES);
	wb_num("trigger rc", wb_err(rc));
	write_all("\n");
	sleep_secs(2);
	pswpout_after = wb_vmstat("pswpout");
	wb_print_stats("stats");
	mismatches = wb_verify_pages(p);
	wb_print_stats("after");
	write_all("QEMU-BOOT: WB: vmstat pswpout ");
	write_num(pswpout_before);
	write_all(" -> ");
	write_num(pswpout_after);
	write_all("\n");
	rc = syscall6(SYS_swapoff, (long)WB_ROOT_DEV, 0, 0, 0, 0, 0);
	wb_num("swapoff rc", wb_err(rc));
	write_all("\n");
	wb_print_stats("after-swapoff");
	wb_num("swapoff used", wb_meminfo("SwapUsed:"));
	write_all("\n");
	write_all("QEMU-BOOT: WB: DONE\n");
}
#endif

#ifdef WB_SCENARIO_ISOLATE
/*
 * Two swap devices: an ordinary one activated first (better priority) and
 * the writeback target activated second.  Ordinary swapping must not touch
 * the target, and retargeting at runtime must not break entries that are
 * already on the old device - a SWAPPED entry carries its own device type.
 */
static void wb_scenario_isolate(void)
{
	char *p;
	unsigned long i, mismatches = 0;
	long rc;

	if (wb_prepare_brd(WB_RAM1_DEV, "/sys/block/ram1/size", WB_RAM1_MINOR))
		return;
	if (wb_prepare_brd(WB_RAM_DEV, "/sys/block/ram0/size", WB_RAM_MINOR))
		return;
	rc = syscall6(SYS_swapon, (long)WB_RAM1_DEV, 0, 0, 0, 0, 0);
	wb_num("ordinary swapon rc", wb_err(rc));
	write_all("\n");
	rc = syscall6(SYS_swapon, (long)WB_RAM_DEV, 0, 0, 0, 0, 0);
	wb_num("target swapon rc", wb_err(rc));
	write_all("\n");
	/* ram1 took type 0, ram0 took type 1. */
	rc = wb_store_type("1");
	wb_num("type store rc", wb_err(rc));
	write_all("\n");
	wb_print_stats("before");
	p = wb_make_swapped_pages();
	if (!p)
		return;
	sleep_secs(2);
	write_all("QEMU-BOOT: WB: pretrigger pswpout ");
	write_num(wb_vmstat("pswpout"));
	write_all(" pswpin ");
	write_num(wb_vmstat("pswpin"));
	write_all(" swaptotal ");
	write_num(wb_meminfo("SwapTotal:"));
	write_all(" swapused ");
	write_num(wb_meminfo("SwapUsed:"));
	write_all("\n");
	rc = wb_trigger(WB_PAGES);
	wb_num("trigger rc", wb_err(rc));
	write_all("\n");
	sleep_secs(2);
	wb_print_stats("stats");
	/* The ordinary device must not hold a single memcomp entry: swapoff
	 * it and require that the walk had nothing to do. */
	rc = syscall6(SYS_swapoff, (long)WB_RAM1_DEV, 0, 0, 0, 0, 0);
	wb_num("ordinary swapoff rc", wb_err(rc));
	write_all("\n");
	wb_print_stats("after-ordinary-swapoff");
	/* Turn the write side off: the entries already on ram0 keep working. */
	rc = wb_store_type("none");
	wb_num("disable rc", wb_err(rc));
	write_all("\n");
	wb_print_stats("after-disable");
	mismatches = wb_verify_pages(p);
	wb_print_stats("after-verify");
	rc = wb_store_type("1");
	wb_num("reenable rc", wb_err(rc));
	write_all("\n");
	wb_trigger(WB_PAGES);
	sleep_secs(1);
	wb_print_stats("after-reenable");
	rc = syscall6(SYS_swapoff, (long)WB_RAM_DEV, 0, 0, 0, 0, 0);
	wb_num("swapoff rc", wb_err(rc));
	write_all("\n");
	wb_print_stats("after-swapoff");
	wb_num("swapoff used", wb_meminfo("SwapUsed:"));
	write_all("\n");
	if (mismatches)
		write_all("QEMU-BOOT: WB: note: the retarget damaged pages\n");
	write_all("QEMU-BOOT: WB: DONE\n");
}
#endif

static void writeback_test(void)
{
	unsigned long pages;
	long fd, rc;

	wb_setup_devtmpfs();

#if defined(WB_SCENARIO_FAIL) || defined(WB_SCENARIO_SWAPFILE) || \
	defined(WB_SCENARIO_MIXED)
	/* virtio-blk: devtmpfs created /dev/vda for us as soon as the driver
	 * probed it.  The scenarios that need it select CONFIG_VIRTIO_BLK=y
	 * through config/vendor-memcomp-qemu-wb.config. */
	pages = wb_number_file("/sys/block/vda/size") >> 3;
	wb_num("vda sectors", pages << 3);
	write_all(" pages ");
	write_num(pages);
	write_all("\n");
	if (!pages) {
		write_all("QEMU-BOOT: WB: FAILED, /dev/vda is missing (CONFIG_VIRTIO_BLK=y?)\n");
		return;
	}
#ifdef WB_SCENARIO_FAIL
	/* The header is already in the image the host prepared.  blkdebug
	 * rejects every write, but swapon only reads the header, so the device
	 * still activates - which is exactly the state in which a writeback
	 * pass has to give up without losing the payloads. */
	wb_flow("fail", WB_ROOT_DEV, pages, 0, "vda", "/sys/block/vda/stat");
#elif defined(WB_SCENARIO_MIXED)
	wb_scenario_mixed(pages);
#else
	if (wb_make_swapfile())
		return;
	wb_flow("swapfile", WB_SWAPFILE, WB_SWAPFILE_BYTES >> 12, 0, "vda",
		"/sys/block/vda/stat");
#endif
#elif defined(WB_SCENARIO_ISOLATE)
	/* Two brd devices, both activated by /init: nothing else may have
	 * taken a swap type before them. */
	wb_scenario_isolate();
#else
	/* The brd scenarios: CONFIG_BLK_DEV_RAM=y is in the vendor defconfig,
	 * and the cmdline gives it its geometry, so no driver work is needed. */
#ifdef WB_SCENARIO_RELEASE
	wb_scenario_release();
	return;
#elif defined(WB_SCENARIO_RACE)
	wb_scenario_race();
	return;
#elif defined(WB_SCENARIO_LEAK)
	wb_scenario_leak();
	return;
#endif
	wb_mknod(WB_RAM_DEV, WB_RAM_MAJOR, WB_RAM_MINOR);
	pages = wb_number_file("/sys/block/ram0/size") >> 3;
	wb_num("ram0 sectors", pages << 3);
	write_all(" pages ");
	write_num(pages);
	write_all("\n");
	if (!pages) {
		write_all("QEMU-BOOT: WB: FAILED, /dev/ram0 is missing (CONFIG_BLK_DEV_RAM=y and brd.rd_size on the cmdline?)\n");
		return;
	}
	fd = syscall6(SYS_openat, AT_FDCWD, (long)WB_RAM_DEV, O_RDWR, 0, 0, 0);
	if (fd < 0) {
		write_all("QEMU-BOOT: WB: FAILED, /dev/ram0 cannot be opened read-write\n");
		return;
	}
	rc = wb_write_swap_header(fd, pages);
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	if (rc) {
		write_all("QEMU-BOOT: WB: FAILED, could not write the swap header\n");
		return;
	}
#ifdef WB_SCENARIO_CONTROL
	/* No memcomp.wb_type= on the cmdline: the writeback side must be off,
	 * the trigger must fail with -ENODEV and every counter must stay 0. */
	wb_flow("control", WB_RAM_DEV, pages, 0, "ram0", "/sys/block/ram0/stat");
#elif defined(WB_SCENARIO_SWAPOFF)
	wb_flow("swapoff", WB_RAM_DEV, pages, 1, "ram0", "/sys/block/ram0/stat");
#else
	wb_flow("basic", WB_RAM_DEV, pages, 0, "ram0", "/sys/block/ram0/stat");
#endif
#endif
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

#ifdef WRITEBACK_TEST
	writeback_test();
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
if [ "${QEMU_WRITEBACK}" = "true" ]; then
	CFLAGS+=(-DWRITEBACK_TEST -DWRITEBACK_MIB="${QEMU_WB_MIB}"
		-DWRITEBACK_SWAPFILE_MIB="${QEMU_WB_SWAPFILE_MIB}")
	case "${QEMU_WB_SCENARIO}" in
	control) CFLAGS+=(-DWB_SCENARIO_CONTROL) ;;
	fail) CFLAGS+=(-DWB_SCENARIO_FAIL) ;;
	swapoff) CFLAGS+=(-DWB_SCENARIO_SWAPOFF) ;;
	swapfile) CFLAGS+=(-DWB_SCENARIO_SWAPFILE) ;;
	release) CFLAGS+=(-DWB_SCENARIO_RELEASE) ;;
	race) CFLAGS+=(-DWB_SCENARIO_RACE) ;;
	leak) CFLAGS+=(-DWB_SCENARIO_LEAK) ;;
	mixed) CFLAGS+=(-DWB_SCENARIO_MIXED) ;;
	isolate) CFLAGS+=(-DWB_SCENARIO_ISOLATE) ;;
	*) CFLAGS+=(-DWB_SCENARIO_BASIC) ;;
	esac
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
case "${QEMU_WB_SCENARIO}" in
basic | swapoff)
	# brd takes its size in KiB.  memcomp.wb_type pins writeback to the
	# ram disk's swap type: swap devices are numbered in activation order
	# and this /init activates nothing else, so ram0 is type 0.
	APPEND="${APPEND} memcomp.wb_type=0 brd.rd_nr=1 brd.rd_size=$((QEMU_WB_MB * 1024))"
	;;
	fail | swapfile | mixed)
	# virtio-blk is the only swap device here and /init activates it
	# first, so its type is 0 as well.  No brd: these scenarios need a
	# real request path (blkdebug injection / ext4 extents).
	APPEND="${APPEND} memcomp.wb_type=0"
	;;
	release | race | leak)
	# brd again, with the type pinned in advance: these scenarios prove
	# what happens to entries that are already on the device.
	APPEND="${APPEND} memcomp.wb_type=0 brd.rd_nr=1 brd.rd_size=$((QEMU_WB_MB * 1024))"
	;;
	isolate)
	# Two ram disks; /init activates the ordinary one first (lower
	# type) and stores memcomp.wb_type through sysfs afterwards, so the
	# cmdline must not enable writeback on its own.
	APPEND="${APPEND} brd.rd_nr=2 brd.rd_size=$((QEMU_WB_MB * 1024))"
	;;
'')
	# control: deliberately no memcomp.wb_type=, so the writeback entry
	# point must stay inert.  It proves the default (no parameter) is a
	# no-op, which is what a stock boot sees.
	APPEND="${APPEND} brd.rd_nr=1 brd.rd_size=$((QEMU_WB_MB * 1024))"
	;;
esac
EXTRA=()
WB_DEVICE_ARGS=()
case "${QEMU_WB_SCENARIO}" in
fail)
	# A raw image whose swap header this script writes, behind a
	# blkdebug node that rejects every write with EIO: swapon only reads
	# the header, so the device activates and the writeback batch then
	# has to revert instead of settling.
	WB_RAW_IMG="${BUILD}/wb-raw.img"
	rm -f "${WB_RAW_IMG}"
	python3 - "${WB_RAW_IMG}" "${QEMU_WB_MB}" <<'PY'
import struct
import sys

path, mib = sys.argv[1], int(sys.argv[2])
pages = (mib << 20) >> 12
header = bytearray(4096)
struct.pack_into("<I", header, 1024, 1)
struct.pack_into("<I", header, 1028, pages - 1)
header[4086:4096] = b"SWAPSPACE2"
with open(path, "wb") as fh:
    fh.truncate(mib << 20)
    fh.seek(0)
    fh.write(header)
PY
	printf '[inject-error]\nevent = "write_aio"\nerrno = "5"\n' \
		>"${BUILD}/blkdebug.conf"
	WB_DEVICE_ARGS=(
		-blockdev "driver=file,node-name=wbfile,filename=${WB_RAW_IMG}"
		-blockdev "driver=blkdebug,node-name=wbfail,image=wbfile,config=${BUILD}/blkdebug.conf"
		-blockdev "driver=raw,node-name=wbraw,file=wbfail"
		-device "virtio-blk-pci,drive=wbraw"
	)
	;;
	mixed)
	# A quarter MiB of swap (63 usable slots) behind a blkdebug rule that
	# rejects the first write overlapping sector 400 (slot page 50) with
	# EIO.  The pass fills two batches and runs out of swap pages before the
	# last batch flushes, and that flush loses one page: settled, reverted
	# and skipped all appear in a single pass.
	WB_RAW_IMG="${BUILD}/wb-mixed.img"
	rm -f "${WB_RAW_IMG}"
python3 - "${WB_RAW_IMG}" <<'PY'
import struct
import sys

path = sys.argv[1]
pages = (1 << 18) >> 12
header = bytearray(4096)
struct.pack_into("<I", header, 1024, 1)
struct.pack_into("<I", header, 1028, pages - 1)
header[4086:4096] = b"SWAPSPACE2"
with open(path, "wb") as fh:
    fh.truncate(pages << 12)
    fh.seek(0)
    fh.write(header)
PY
	printf '[inject-error]\nevent = "write_aio"\nerrno = "5"\nsector = "400"\nonce = "on"\n' >"${BUILD}/blkdebug.conf"
	WB_DEVICE_ARGS=(
		-blockdev "driver=file,node-name=wbfile,filename=${WB_RAW_IMG}"
		-blockdev "driver=blkdebug,node-name=wbmix,image=wbfile,config=${BUILD}/blkdebug.conf"
		-blockdev "driver=raw,node-name=wbmixraw,file=wbmix"
		-device "virtio-blk-pci,drive=wbmixraw"
	)
	;;
swapfile)
	# An ext4 image as the root disk: /init mounts it, creates a
	# swapfile and swapon()s it, so every writeback I/O goes through
	# swap_page_sector()/offset_to_swap_extent().
	WB_ROOT_IMG="${BUILD}/wb-root.img"
	rm -f "${WB_ROOT_IMG}"
	truncate -s "$((QEMU_WB_MB))M" "${WB_ROOT_IMG}"
	mke2fs -q -t ext4 -b 4096 -F -L wbroot "${WB_ROOT_IMG}" \
		|| die "mke2fs could not create ${WB_ROOT_IMG} (install e2fsprogs)"
	WB_DEVICE_ARGS=(
		-blockdev "driver=file,node-name=wbroot,filename=${WB_ROOT_IMG}"
		-blockdev "driver=raw,node-name=wbrootraw,file=wbroot"
		-device "virtio-blk-pci,drive=wbrootraw"
	)
	;;
esac
if [ -n "${QEMU_EXTRA:-}" ]; then
	# Deliberate word splitting: QEMU_EXTRA is a list of arguments.
	# shellcheck disable=SC2206
	EXTRA+=(${QEMU_EXTRA})
fi
if [ "${#WB_DEVICE_ARGS[@]}" -gt 0 ]; then
	EXTRA+=("${WB_DEVICE_ARGS[@]}")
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
	# The serial console ends every line with CRLF; drop the CR before the
	# consumers above index into the fields.
	awk -v pat="QEMU-BOOT: MEMCOMP $1 $2: " '
		{ sub(/\r$/, "") }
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
	printf '%s\n' "$1" | awk -v k="$2" '{ sub(/\r$/, "") } $1 == k { print $2; exit }'
}
MEMCOMP_READS_BEFORE="$(memcomp_counter "${MEMCOMP_UE_BEFORE}" payload_reads || true)"
MEMCOMP_READS_AFTER="$(memcomp_counter "${MEMCOMP_UE_AFTER}" payload_reads || true)"
MEMCOMP_EVICT_BEFORE="$(memcomp_counter "${MEMCOMP_UE_BEFORE}" evictions || true)"
MEMCOMP_EVICT_AFTER="$(memcomp_counter "${MEMCOMP_UE_AFTER}" evictions || true)"

# The writeback test prints one line per step ("QEMU-BOOT: WB: ..."); the
# verdict line carries the numbers the summary and CI gate on.
WB_FAIL_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: FAILED' "${LOG}" || true)"
WB_SWAPON_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: swapon rc' "${LOG}" || true)"
WB_PRETRIGGER_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: pretrigger' "${LOG}" || true)"
WB_TRIGGER_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: trigger rc' "${LOG}" || true)"
WB_STATS_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: stats ' "${LOG}" || true)"
WB_SWAPOFF_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: swapoff rc' "${LOG}" || true)"
WB_SWAPOFF_STATS_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: after-swapoff ' "${LOG}" || true)"
WB_AFTER_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: after ' "${LOG}" || true)"
WB_VERIFY_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: verified pages' "${LOG}" || true)"
WB_VMSTAT_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: vmstat' "${LOG}" || true)"
WB_DEVICE_LINE="$(grep -m1 -E 'QEMU-BOOT: WB: (ram0|vda) stat' "${LOG}" || true)"
WB_SECTORS_LINE="$(grep -m1 -E 'QEMU-BOOT: WB: (ram0|vda) sectors' "${LOG}" || true)"
WB_ORDINARY_SWAPOFF_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: ordinary swapoff rc' "${LOG}" || true)"
WB_AFTER_ORDINARY_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: after-ordinary-swapoff ' "${LOG}" || true)"
WB_TRUNCATE_SWAPOFF_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: truncate swapoff rc' "${LOG}" || true)"
WB_AFTER_TRUNCATE_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: after-truncate-swapoff ' "${LOG}" || true)"
WB_TYPE_STORE_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: type store rc' "${LOG}" || true)"
WB_DISABLE_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: disable rc' "${LOG}" || true)"
WB_REENABLE_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: reenable rc' "${LOG}" || true)"
WB_RELEASED_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: released members' "${LOG}" || true)"
WB_CHILD_LINE="$(grep -m1 -F 'QEMU-BOOT: WB: child exit status' "${LOG}" || true)"
WB_DONE=false
grep -q 'QEMU-BOOT: WB: DONE' "${LOG}" && WB_DONE=true
wb_field() {
	printf '%s\n' "$1" | awk -v k="$2" '{
		sub(/\r$/, "")
		for (i = 1; i < NF; i++)
			if ($i == k) { print $(i + 1); exit }
	}'
}
WB_SETTLED="$(wb_field "${WB_STATS_LINE}" settled || true)"
WB_MIGRATED="$(wb_field "${WB_STATS_LINE}" migrated || true)"
WB_WRITTEN="$(wb_field "${WB_STATS_LINE}" written || true)"
WB_REVERTED="$(wb_field "${WB_STATS_LINE}" reverted || true)"
WB_POOL_FREED="$(wb_field "${WB_STATS_LINE}" pool || true)"
# The walk counters only move during swapoff, so read them from the sample
# taken right after it (falling back to the post-fault one).
WB_SWAPOFF_SAMPLE="${WB_SWAPOFF_STATS_LINE:-${WB_AFTER_LINE}}"
WB_SWAPOFF_ENTRIES="$(wb_field "${WB_SWAPOFF_SAMPLE}" swapoff_entries || true)"
WB_SWAPOFF_FAIL="$(wb_field "${WB_SWAPOFF_SAMPLE}" swapoff_fail || true)"
WB_SWAPOFF_READ_IO="$(wb_field "${WB_SWAPOFF_SAMPLE}" read_io || true)"
WB_SWAPOFF_READ_CACHED="$(wb_field "${WB_SWAPOFF_SAMPLE}" read_cached || true)"
WB_ENABLED="$(wb_field "${WB_STATS_LINE}" enabled || true)"
WB_TRIGGER_RC="$(wb_field "${WB_TRIGGER_LINE}" rc || true)"
WB_SWAPOFF_RC="$(wb_field "${WB_SWAPOFF_LINE}" rc || true)"
WB_SWAPUSED_PRE="$(wb_field "${WB_PRETRIGGER_LINE}" swapused || true)"
WB_PSWPOUT_PRE="$(wb_field "${WB_PRETRIGGER_LINE}" pswpout || true)"
WB_READ_IO="$(wb_field "${WB_AFTER_LINE}" read_io || true)"
WB_READ_CACHED="$(wb_field "${WB_AFTER_LINE}" read_cached || true)"
WB_WRITE_ERRORS="$(wb_field "${WB_STATS_LINE}" write_errors || true)"
WB_MISMATCHES="$(wb_field "${WB_VERIFY_LINE}" mismatches || true)"
WB_SKIPPED="$(wb_field "${WB_STATS_LINE}" skipped || true)"
WB_STAGED="$(wb_field "${WB_STATS_LINE}" staged || true)"
WB_RELEASED="$(wb_field "${WB_RELEASED_LINE}" members || true)"
WB_CHILD_EXIT="$(wb_field "${WB_CHILD_LINE}" status || true)"
WB_ORDINARY_SWAPOFF_RC="$(wb_field "${WB_ORDINARY_SWAPOFF_LINE}" rc || true)"
WB_ORDINARY_ENTRIES="$(wb_field "${WB_AFTER_ORDINARY_LINE}" swapoff_entries || true)"
WB_TRUNCATE_SWAPOFF_RC="$(wb_field "${WB_TRUNCATE_SWAPOFF_LINE}" rc || true)"
WB_TRUNCATE_ENTRIES="$(wb_field "${WB_AFTER_TRUNCATE_LINE}" swapoff_entries || true)"
WB_TYPE_STORE_RC="$(wb_field "${WB_TYPE_STORE_LINE}" rc || true)"
WB_DISABLE_RC="$(wb_field "${WB_DISABLE_LINE}" rc || true)"
WB_REENABLE_RC="$(wb_field "${WB_REENABLE_LINE}" rc || true)"
# How far the block layer's own swap-out counter moved across the forced
# pass: the only legitimately non-zero delta in these scenarios.
WB_PSWPOUT_DELTA="$(printf '%s\n' "${WB_VMSTAT_LINE}" | awk '{
	sub(/\r$/, "")
	for (i = 1; i < NF; i++)
		if ($i == "pswpout") {
			before = $(i + 1); after = $(i + 3)
			print (after > before ? after - before : 0)
			exit
		}
}')"
WB_READBACK="$(( ${WB_READ_IO:-0} + ${WB_READ_CACHED:-0} ))"
# Readback at the moment swapoff returned: the walk reads every entry back
# through the device, so anything beyond this after the faults would mean an
# entry still lives on the device.
WB_SWAPOFF_READBACK="$(( ${WB_SWAPOFF_READ_IO:-0} + ${WB_SWAPOFF_READ_CACHED:-0} ))"
WB_VERDICT="not-requested"
if [ "${QEMU_WRITEBACK}" = "true" ]; then
	if [ -n "${WB_FAIL_LINE}" ]; then
		WB_VERDICT="failed"
	elif ! ${WB_DONE}; then
		WB_VERDICT="incomplete"
	elif [ "${WB_MISMATCHES:-1}" != "0" ]; then
		WB_VERDICT="corrupted"
	else
		case "${QEMU_WB_SCENARIO}" in
		control)
			# Booted without memcomp.wb_type=: the writeback side must
			# not exist at all, and the trigger must be refused.
			if [ "${WB_ENABLED:-x}" != "0" ]; then
				WB_VERDICT="control-writeback-enabled"
			elif [ -z "${WB_TRIGGER_RC}" ]; then
				WB_VERDICT="control-trigger-unreadable"
			elif [ "${WB_TRIGGER_RC}" = "0" ]; then
				WB_VERDICT="control-trigger-accepted"
			elif [ "${WB_SETTLED:-x}" != "0" ] ||
				[ "${WB_WRITTEN:-x}" != "0" ] ||
				[ "${WB_MIGRATED:-x}" != "0" ] ||
				[ "${WB_WRITE_ERRORS:-x}" != "0" ] ||
				[ "${WB_REVERTED:-x}" != "0" ] ||
				[ "${WB_READBACK}" != "0" ]; then
				WB_VERDICT="control-leak"
			elif [ "${WB_SWAPUSED_PRE:-x}" != "0" ] ||
				[ "${WB_PSWPOUT_PRE:-x}" != "0" ]; then
				WB_VERDICT="control-swap-used"
			else
				WB_VERDICT="pass"
			fi
			;;
		fail)
			# Every write is rejected: the batch must revert to
			# zsmalloc instead of settling, and nothing may be lost.
			if [ "${WB_SETTLED:-x}" != "0" ]; then
				WB_VERDICT="unexpected-settle"
			elif [ "${WB_WRITE_ERRORS:-0}" = "0" ]; then
				WB_VERDICT="no-write-error"
			elif [ "${WB_REVERTED:-0}" = "0" ]; then
				WB_VERDICT="no-revert"
			elif [ "${WB_POOL_FREED:-0}" != "0" ]; then
				WB_VERDICT="pool-leak"
			elif [ "${WB_READBACK}" != "0" ]; then
				WB_VERDICT="device-read"
			else
				WB_VERDICT="pass"
			fi
			;;
		swapoff)
			# Entries still encode the device's type: the swapoff walk
			# has to pull them back into zsmalloc.
			if [ "${WB_SWAPOFF_RC:-x}" != "0" ]; then
				WB_VERDICT="swapoff-failed"
			elif [ "${WB_SWAPOFF_ENTRIES:-0}" = "0" ]; then
				WB_VERDICT="swapoff-walk-empty"
			elif [ "${WB_SWAPOFF_FAIL:-0}" != "0" ]; then
				WB_VERDICT="swapoff-errors"
			elif [ "${WB_READBACK}" -gt "${WB_SWAPOFF_READBACK:-0}" ]; then
				WB_VERDICT="still-on-device"
			elif [ "${WB_SETTLED:-0}" = "0" ]; then
				WB_VERDICT="no-writeback"
			else
				WB_VERDICT="pass"
			fi
			;;
		swapfile)
			if [ "${WB_SETTLED:-0}" = "0" ]; then
				WB_VERDICT="no-writeback"
			elif [ "${WB_WRITE_ERRORS:-0}" != "0" ]; then
				WB_VERDICT="io-errors"
			elif [ "${WB_PSWPOUT_DELTA:-0}" = "0" ]; then
				WB_VERDICT="no-swap-io"
			elif [ "${WB_READBACK}" = "0" ]; then
				WB_VERDICT="no-readback"
			else
				WB_VERDICT="pass"
			fi
			;;
		release)
			# Freeing half of every packed page must not disturb the
			# other half, and the freed slots must really go away.
			if [ "${WB_RELEASED:-0}" != "2048" ]; then
				WB_VERDICT="release-short"
			elif [ "${WB_SWAPOFF_RC:-x}" != "0" ]; then
				WB_VERDICT="release-swapoff-failed"
			elif [ "${WB_SWAPOFF_ENTRIES:-0}" != "2048" ]; then
				WB_VERDICT="release-walk-mismatch"
			else
				WB_VERDICT="pass"
			fi
			;;
		race)
			# Draining under concurrent faults: the pages must all be
			# there afterwards, and the pass must have read them back.
			if [ "${WB_SETTLED:-0}" = "0" ]; then
				WB_VERDICT="race-no-writeback"
			elif [ "${WB_READBACK}" = "0" ]; then
				WB_VERDICT="race-no-readback"
			else
				WB_VERDICT="pass"
			fi
			;;
		leak)
			# A leaked slot reference shows up as -EBUSY here, and a
			# walk that finds entries means something stayed dangling.
			if [ "${WB_CHILD_EXIT:-x}" != "0" ]; then
				WB_VERDICT="leak-child-failed"
			elif [ "${WB_SWAPOFF_RC:-x}" != "0" ]; then
				WB_VERDICT="leak-swapoff-failed"
			elif [ "${WB_SWAPOFF_ENTRIES:-1}" != "0" ]; then
				WB_VERDICT="leak-walk-nonzero"
			elif [ "${WB_TRUNCATE_SWAPOFF_RC:-x}" != "0" ]; then
				WB_VERDICT="leak-truncate-swapoff-failed"
			elif [ "${WB_TRUNCATE_ENTRIES:-1}" != "${WB_SWAPOFF_ENTRIES:-0}" ]; then
				WB_VERDICT="leak-truncate-walk-nonzero"
			else
				WB_VERDICT="pass"
			fi
			;;
		mixed)
			# Every slot the pass asked for is settled, reverted or
			# skipped, exactly once, and the claimed ones add up too.
			if [ "${WB_SETTLED:-0}" = "0" ] || [ "${WB_REVERTED:-0}" = "0" ] ||
				[ "${WB_SKIPPED:-0}" = "0" ]; then
				WB_VERDICT="mixed-incomplete"
			elif [ "$(( ${WB_SETTLED:-0} + ${WB_REVERTED:-0} + ${WB_SKIPPED:-0} ))" != "4096" ]; then
				WB_VERDICT="mixed-unbalanced"
			elif [ "$(( ${WB_SETTLED:-0} + ${WB_REVERTED:-0} ))" != "${WB_STAGED:-0}" ]; then
				WB_VERDICT="mixed-staged-mismatch"
			elif [ "${WB_WRITE_ERRORS:-0}" = "0" ]; then
				WB_VERDICT="mixed-no-error"
			else
				WB_VERDICT="pass"
			fi
			;;
		isolate)
			# The ordinary device must be untouched (swapoff walks
			# nothing), and retargeting at runtime must not strand the
			# entries that already carry the old device's type.
			if [ "${WB_TYPE_STORE_RC:-x}" != "0" ]; then
				WB_VERDICT="isolate-retarget-failed"
			elif [ "${WB_SETTLED:-0}" = "0" ]; then
				WB_VERDICT="isolate-no-writeback"
			elif [ "${WB_ORDINARY_SWAPOFF_RC:-x}" != "0" ] ||
				[ "${WB_ORDINARY_ENTRIES:-1}" != "0" ]; then
				WB_VERDICT="isolate-ordinary-used"
			elif [ "${WB_DISABLE_RC:-x}" != "0" ]; then
				WB_VERDICT="isolate-disable-failed"
			elif [ "${WB_REENABLE_RC:-x}" != "0" ]; then
				WB_VERDICT="isolate-reenable-failed"
			else
				WB_VERDICT="pass"
			fi
			;;
		*)
			# basic: one forced pass must settle, leave memory, be read
			# back through the SWAPPED branch and hold every byte.
			if [ -z "${WB_SETTLED}" ] || [ "${WB_SETTLED}" = "0" ]; then
				WB_VERDICT="no-writeback"
			elif [ -n "${WB_WRITE_ERRORS}" ] && [ "${WB_WRITE_ERRORS}" != "0" ]; then
				WB_VERDICT="io-errors"
			elif [ "${WB_READBACK}" = "0" ]; then
				# Snapshot before, after and read counters together.
				WB_VERDICT="no-readback"
			elif [ "${WB_PSWPOUT_PRE:-x}" != "0" ]; then
				# Pages the plain swap path wrote out before the
				# forced pass: memcomp did not intercept everything.
				WB_VERDICT="plain-swap-io"
			elif [ "${WB_SWAPUSED_PRE:-x}" != "0" ]; then
				WB_VERDICT="swap-used-before-writeback"
			else
				WB_VERDICT="pass"
			fi
			;;
		esac
	fi
fi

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
	if [ "${QEMU_WRITEBACK}" = "true" ]; then
		echo "writeback test: ${WB_VERDICT} (scenario: ${QEMU_WB_SCENARIO})"
		echo "writeback device: ${WB_SECTORS_LINE:-<none>}"
		echo "writeback swapon: ${WB_SWAPON_LINE:-<none>}"
		echo "writeback pre-trigger: ${WB_PRETRIGGER_LINE:-<none>}"
		echo "writeback trigger: ${WB_TRIGGER_LINE:-<none>}"
		echo "writeback stats: ${WB_STATS_LINE:-<none>}"
		echo "writeback swapoff: ${WB_SWAPOFF_LINE:-<none>}"
		echo "writeback after swapoff: ${WB_SWAPOFF_STATS_LINE:-<none>}"
		echo "writeback after faults: ${WB_AFTER_LINE:-<none>}"
		echo "writeback verify: ${WB_VERIFY_LINE:-<none>}"
		echo "writeback swap vmstat: ${WB_VMSTAT_LINE:-<none>}"
		echo "writeback block stats: ${WB_DEVICE_LINE:-<none>}"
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
if [ "${QEMU_WRITEBACK}" = "true" ]; then
	report "  writeback test: ${WB_VERDICT}"
	report "  writeback scenario: ${QEMU_WB_SCENARIO}"
	report "  writeback device: ${WB_SECTORS_LINE:-<no swap block device in the log>}"
	report "  writeback swapon: ${WB_SWAPON_LINE:-<none>}"
	report "  writeback pre-trigger: ${WB_PRETRIGGER_LINE:-<none>}"
	report "  writeback stats: ${WB_STATS_LINE:-<none>}"
	report "  writeback swapoff: ${WB_SWAPOFF_LINE:-<none>} ${WB_SWAPOFF_STATS_LINE:-}"
	report "  writeback after faults: ${WB_AFTER_LINE:-<none>}"
	report "  writeback verify: ${WB_VERIFY_LINE:-<none>}"
	report "  writeback swap vmstat: ${WB_VMSTAT_LINE:-<none>}"
	report "  writeback block stats: ${WB_DEVICE_LINE:-<none>}"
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
		if [ "${QEMU_WRITEBACK}" = "true" ]; then
			echo "| writeback scenario | \`${QEMU_WB_SCENARIO}\` |"
			echo "| writeback test | \`${WB_VERDICT}\` |"
			echo "| writeback settled | ${WB_SETTLED:-?} |"
			echo "| writeback reverted | ${WB_REVERTED:-?} |"
			echo "| writeback write errors | ${WB_WRITE_ERRORS:-?} |"
			echo "| writeback pool bytes freed | ${WB_POOL_FREED:-?} |"
			echo "| writeback swapoff entries | ${WB_SWAPOFF_ENTRIES:-?} |"
			echo "| writeback device bytes | ${WB_WRITTEN:-?} |"
			echo "| writeback read back from device | ${WB_READ_IO:-?} |"
			echo "| writeback read back from swap cache | ${WB_READ_CACHED:-?} |"
			echo "| writeback page mismatches | ${WB_MISMATCHES:-?} |"
		fi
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

# The boot verdict is a result and never fails the harness; a requested
# writeback test that did not pass is a data-path defect, so it does.
if [ "${QEMU_WRITEBACK}" = "true" ] && [ "${WB_VERDICT}" != "pass" ]; then
	log "writeback test: ${WB_VERDICT} - see ${SUMMARY} and ${LOG}"
	exit 1
fi
