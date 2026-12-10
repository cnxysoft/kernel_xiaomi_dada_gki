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
#   QEMU_INIT_MODE  "idle" (default), "pressure", or "scudo_race".
#                 "pressure" makes /init touch QEMU_PRESSURE_MIB of anonymous
#                 memory and print a line every 256 MiB, which drives the
#                 reclaim/compression paths that an idle init never reaches.
#                 "scudo_race" runs an SMP freestanding data-integrity verifier
#                 reproducing the 2026-12-10 09:42 Scudo Secondary 2.41 MiB
#                 mixed-entropy layout (0xb68/0xb70/0xb80 header sandwich on a
#                 compressible page 0 + incompressible payload pages forcing
#                 -E2BIG -> zram0 fallback) under concurrent MADV_PAGEOUT +
#                 memory-pressure reclaim storms.
#   QEMU_PRESSURE_MIB  size of anonymous mapping in pressure mode (default: 6144)
#   QEMU_SCUDO_ARM  "coexist" (default: formats & swapons /dev/zram0 so
#                 SWP_MEMCOMP and zram0 swap coexist) or "memcomp_only" (no
#                 swapon, pure memcomp arm).  Used by scudo_race mode.
#   QEMU_SCUDO_SECONDS  runtime budget in seconds for scudo_race (default: 180)
#   QEMU_SCUDO_WORKERS  worker thread count for scudo_race (default: 3; plus 1
#                 reclaim-storm attacker thread = 4 active threads)
#   QEMU_SCUDO_ZRAM_MIB zram0 disksize in MiB for coexist arm (default: 512)
#   QEMU_SCUDO_PRESSURE_MIB background anonymous pressure MiB for scudo_race
#                 (default: 0 = auto, uses max(128, QEMU_MEM - 256))
#   QEMU_SCUDO_THP  value written to /sys/kernel/mm/transparent_hugepage/enabled
#                 in scudo_race mode (default: "always", matching device)
#   QEMU_CHECK_ZRAM  "true" makes /init additionally mount sysfs and devtmpfs
#                 and report whether /sys/block/zram0 and /dev/zram0 exist,
#                 asking zram-control for a device only when the built-in
#                 driver did not create zram0 itself (default: false).  That
#                 is the state the vendor Android userspace needs before it
#                 starts adbd, so the memcomp+zram variant checks it here.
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
QEMU_SCUDO_ARM="${QEMU_SCUDO_ARM:-coexist}"
QEMU_SCUDO_SECONDS="${QEMU_SCUDO_SECONDS:-180}"
QEMU_SCUDO_WORKERS="${QEMU_SCUDO_WORKERS:-3}"
QEMU_SCUDO_ZRAM_MIB="${QEMU_SCUDO_ZRAM_MIB:-512}"
QEMU_SCUDO_PRESSURE_MIB="${QEMU_SCUDO_PRESSURE_MIB:-0}"
QEMU_SCUDO_THP="${QEMU_SCUDO_THP:-always}"
QEMU_SCUDO_COMPACT="${QEMU_SCUDO_COMPACT:-false}"
case "${QEMU_CHECK_ZRAM}" in
true | false) ;;
*) die "QEMU_CHECK_ZRAM must be 'true' or 'false', not '${QEMU_CHECK_ZRAM}'" ;;
esac
case "${QEMU_INIT_MODE}" in
idle | pressure | scudo_race) ;;
*) die "QEMU_INIT_MODE must be 'idle', 'pressure', or 'scudo_race', not '${QEMU_INIT_MODE}'" ;;
esac
case "${QEMU_PRESSURE_MIB}" in
'' | *[!0-9]*) die "QEMU_PRESSURE_MIB must be a number of MiB" ;;
*) [ "${QEMU_PRESSURE_MIB}" -ge 256 ] || die "QEMU_PRESSURE_MIB must be at least 256" ;;
esac
case "${QEMU_SCUDO_ARM}" in
coexist | memcomp_only) ;;
*) die "QEMU_SCUDO_ARM must be 'coexist' or 'memcomp_only', not '${QEMU_SCUDO_ARM}'" ;;
esac
case "${QEMU_SCUDO_SECONDS}" in
'' | *[!0-9]*) die "QEMU_SCUDO_SECONDS must be a positive integer" ;;
*) [ "${QEMU_SCUDO_SECONDS}" -ge 5 ] || die "QEMU_SCUDO_SECONDS must be at least 5" ;;
esac
case "${QEMU_SCUDO_WORKERS}" in
'' | *[!0-9]*) die "QEMU_SCUDO_WORKERS must be an integer 1..8" ;;
*) [ "${QEMU_SCUDO_WORKERS}" -ge 1 ] && [ "${QEMU_SCUDO_WORKERS}" -le 8 ] \
	|| die "QEMU_SCUDO_WORKERS must be between 1 and 8" ;;
esac
case "${QEMU_SCUDO_ZRAM_MIB}" in
'' | *[!0-9]*) die "QEMU_SCUDO_ZRAM_MIB must be a number of MiB" ;;
*) [ "${QEMU_SCUDO_ZRAM_MIB}" -ge 64 ] || die "QEMU_SCUDO_ZRAM_MIB must be at least 64" ;;
esac
case "${QEMU_SCUDO_PRESSURE_MIB}" in
'' | *[!0-9]*) die "QEMU_SCUDO_PRESSURE_MIB must be a non-negative integer MiB" ;;
esac
case "${QEMU_SCUDO_THP}" in
always | madvise | never) ;;
*) die "QEMU_SCUDO_THP must be 'always', 'madvise', or 'never', not '${QEMU_SCUDO_THP}'" ;;
esac
case "${QEMU_SCUDO_COMPACT}" in
true | false) ;;
*) die "QEMU_SCUDO_COMPACT must be 'true' or 'false', not '${QEMU_SCUDO_COMPACT}'" ;;
esac
if [ "${QEMU_INIT_MODE}" = "scudo_race" ] && [ "${QEMU_SCUDO_PRESSURE_MIB}" -eq 0 ]; then
	if [ "${QEMU_MEM}" -gt 384 ]; then
		QEMU_SCUDO_PRESSURE_MIB=$((QEMU_MEM - 256))
	else
		QEMU_SCUDO_PRESSURE_MIB=128
	fi
fi

require_file "${IMAGE}" "the kernel image"
[ -s "${IMAGE}" ] || die "the kernel image is empty: ${IMAGE}"

# --------------------------------------------------------------- logging setup
# The label becomes part of a file name, so keep it to a safe alphabet.
KREL="$(kernel_release "${IMAGE}")"
LABEL="${QEMU_LABEL:-${KREL:-unknown}}${QEMU_INIT_MODE:+-${QEMU_INIT_MODE}}"
if [ "${QEMU_INIT_MODE}" = "scudo_race" ]; then
	LABEL="${LABEL}-${QEMU_SCUDO_ARM}"
	if [ "${QEMU_SCUDO_COMPACT}" = "true" ]; then
		LABEL="${LABEL}-compact"
	fi
fi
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
typedef unsigned long u64;
typedef unsigned int u32;
typedef unsigned char u8;
_Static_assert(sizeof(u64) == 8 && sizeof(u32) == 4, "aarch64 LP64 expected");

#define SYS_write 64
#define SYS_read 63
#define SYS_openat 56
#define SYS_close 57
#define SYS_dup3 24
#define SYS_mount 40
#define SYS_mkdirat 34
#define SYS_mknodat 33
#define SYS_fsync 82
#define SYS_exit 93
#define SYS_exit_group 94
#define SYS_nanosleep 101
#define SYS_clock_gettime 113
#define SYS_sched_yield 124
#define SYS_reboot 142
#define SYS_munmap 215
#define SYS_clone 220
#define SYS_mmap 222
#define SYS_swapon 224
#define SYS_madvise 233
#define SYS_wait4 260

#define AT_FDCWD (-100)
#define NULL ((void *)0)
#define SIGCHLD 17
#define WNOHANG 1
#define O_RDONLY 0
#define O_WRONLY 1
#define O_RDWR 2
#define O_NOCTTY 0400
#define S_IFCHR 0020000
#define S_IRUSR 0400
#define S_IWUSR 0200
#define PROT_NONE 0
#define PROT_READ 1
#define PROT_WRITE 2
#define MAP_PRIVATE 2
#define MAP_FIXED 0x10
#define MAP_ANONYMOUS 0x20
#define MAP_NORESERVE 0x4000
#define MADV_DONTNEED 4
#define MADV_HUGEPAGE 14
#define MADV_PAGEOUT 21
#define CLOCK_MONOTONIC 1
#define CLONE_THREAD_FLAGS 0x00010f00L /* VM|FS|FILES|SIGHAND|THREAD */
#define LINUX_REBOOT_MAGIC1 0xfee1deadL
#define LINUX_REBOOT_MAGIC2 0x28121969L
#define LINUX_REBOOT_CMD_POWER_OFF 0x4321fedcL

/* Provide freestanding memset/memcpy so -O2 -nostdlib never emits unresolved
 * libc calls on struct initializers or zero-fill loops. */
void *memset(void *dst, int c, unsigned long n)
{
	u8 *p = (u8 *)dst;

	while (n--)
		*p++ = (u8)c;
	return dst;
}

void *memcpy(void *dst, const void *src, unsigned long n)
{
	u8 *d = (u8 *)dst;
	const u8 *s = (const u8 *)src;

	while (n--)
		*d++ = *s++;
	return dst;
}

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

#ifdef SCUDO_RACE_TEST
/* Reproduces the 2026-12-10 09:42 composer/Scudo Secondary 2.41 MiB layout
 * under concurrent MADV_PAGEOUT + reclaim pressure on ARM64 SMP:
 *   - Page 0 of a 0x24e000 RW VMA (flanked by PROT_NONE guard pages, total
 *     0x250000) is ~95% zero with the exact 0xb68 (CommitSize) / 0xb70..0xb78
 *     (MemMap) / 0xb80 (Chunk::Header) sandwich -> compressible -> SWP_MEMCOMP.
 *   - Pages 1..589 alternate compressible patterns and high-entropy xorshift64*
 *     pages -> forces -E2BIG rollback on pass 1 and fallback to zram0 ordinary
 *     swap on pass 2 (in coexist arm), producing adjacent SWP_MEMCOMP and zram0
 *     PTEs inside the same VMA.
 *   - A persistent 16-page hot VMA per worker hammers monotonic 16-byte stores
 *     at 0xb70 against concurrent MADV_PAGEOUT to hit MC16_PENDING /
 *     mc16_load_resident / batched TLB flush windows.
 *   - Runs inside a forked child so SIGBUS/SIGSEGV is caught cleanly by pid 1.
 */
#define SCUDO_ALIGN_SPAN   0x460000UL
#define SCUDO_RESERVE_SIZE 0x250000UL
#define SCUDO_COMMIT_OFF   0x1000UL
#define SCUDO_COMMIT_SIZE  0x24e000UL
#define SCUDO_COMMIT_PAGES 590UL
#define SCUDO_THP_OFF      0x4a000UL /* commit at ...b6000 -> +0x4a000 is 2 MiB aligned! */
#define SCUDO_THP_SIZE     0x200000UL
#define SCUDO_HOT_PAGES    16UL
#define SCUDO_HOT_SIZE     (SCUDO_HOT_PAGES * 4096UL)
#define SCUDO_HDR_PREV     0xb50UL
#define SCUDO_HDR_NEXT     0xb58UL
#define SCUDO_HDR_CBASE    0xb60UL
#define SCUDO_HDR_CSIZE    0xb68UL
#define SCUDO_HDR_MMBASE   0xb70UL
#define SCUDO_HDR_MMCAP    0xb78UL
#define SCUDO_HDR_CHUNK    0xb80UL
#define SCUDO_HDR_CRC      0xb88UL
#define SCUDO_MAX_WORKERS  8

struct scudo_slot {
	volatile u64 transient_addr;
	volatile u64 transient_len;
	volatile u64 hot_addr;
	volatile u64 hot_len;
	volatile u64 scudo_iters;
	volatile u64 hot_iters;
	volatile u64 done;
};

static struct scudo_slot g_slots[SCUDO_MAX_WORKERS];
static volatile u64 g_stop;
static volatile u64 g_mismatches;
static volatile u64 g_madvise_ok;
static volatile u64 g_madvise_err;
static volatile u64 g_pressure_sweeps;
static volatile u64 g_compact_triggers;
static volatile u64 g_max_iter_ms;
static volatile u32 g_log_lock;

static void log_lock(void)
{
	while (__atomic_test_and_set(&g_log_lock, __ATOMIC_ACQUIRE))
		syscall6(SYS_sched_yield, 0, 0, 0, 0, 0, 0);
}

static void log_unlock(void)
{
	__atomic_clear(&g_log_lock, __ATOMIC_RELEASE);
}

static void write_hex(u64 v)
{
	static const char hex[] = "0123456789abcdef";
	char b[19];
	int i;

	b[0] = '0';
	b[1] = 'x';
	for (i = 0; i < 16; i++)
		b[2 + i] = hex[(v >> ((15 - i) * 4)) & 0xf];
	b[18] = 0;
	write_all(b);
}

static u64 now_secs(void)
{
	long ts[2];

	ts[0] = 0;
	ts[1] = 0;
	if (syscall6(SYS_clock_gettime, CLOCK_MONOTONIC, (long)ts, 0, 0, 0, 0) != 0)
		return 0;
	return (u64)ts[0];
}

static u64 now_ms(void)
{
	long ts[2];

	ts[0] = 0;
	ts[1] = 0;
	if (syscall6(SYS_clock_gettime, CLOCK_MONOTONIC, (long)ts, 0, 0, 0, 0) != 0)
		return 0;
	return (u64)ts[0] * 1000UL + (u64)ts[1] / 1000000UL;
}

static void record_max_u64(volatile u64 *dst, u64 v)
{
	u64 cur = __atomic_load_n(dst, __ATOMIC_RELAXED);

	while (v > cur && !__atomic_compare_exchange_n(dst, &cur, v, 1,
						       __ATOMIC_RELAXED,
						       __ATOMIC_RELAXED))
		;
}

static void write_fixed2(u64 x100)
{
	u64 frac = x100 % 100;

	write_num(x100 / 100);
	write_all(".");
	if (frac < 10)
		write_all("0");
	write_num(frac);
}

static long write_file_str(const char *path, const char *s)
{
	unsigned long len = 0;
	long fd = syscall6(SYS_openat, AT_FDCWD, (long)path, O_WRONLY, 0, 0, 0);
	long n;

	if (fd < 0)
		return fd;
	while (s[len])
		len++;
	n = syscall6(SYS_write, fd, (long)s, (long)len, 0, 0, 0);
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	return n;
}

static long read_file_buf(const char *path, char *buf, unsigned long cap)
{
	long fd = syscall6(SYS_openat, AT_FDCWD, (long)path, O_RDONLY, 0, 0, 0);
	long n;

	if (fd < 0)
		return fd;
	n = syscall6(SYS_read, fd, (long)buf, (long)(cap - 1), 0, 0, 0);
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	if (n < 0)
		return n;
	buf[n] = 0;
	return n;
}

static void dump_file_inline(const char *label, const char *path)
{
	char buf[4096];
	long n = read_file_buf(path, buf, sizeof(buf));

	write_all("SCUDO_RACE: ");
	write_all(label);
	if (n < 0) {
		write_all(": <unavailable>\n");
		return;
	}
	write_all(": ");
	if (n > 0 && buf[n - 1] == '\n')
		write_all(buf);
	else {
		write_all(buf);
		write_all("\n");
	}
}

static u64 parse_u64_at(const char *p)
{
	u64 v = 0;

	while (*p == ' ' || *p == '\t')
		p++;
	while (*p >= '0' && *p <= '9') {
		v = v * 10 + (u64)(*p - '0');
		p++;
	}
	return v;
}

static int parse_key_u64(const char *buf, const char *key, u64 *out)
{
	unsigned long klen = 0;
	const char *p = buf;

	while (key[klen])
		klen++;
	while (*p) {
		unsigned long i = 0;

		while (i < klen && p[i] == key[i])
			i++;
		if (i == klen && (p == buf || p[-1] == '\n')) {
			*out = parse_u64_at(p + klen);
			return 1;
		}
		while (*p && *p != '\n')
			p++;
		if (*p == '\n')
			p++;
	}
	return 0;
}

struct scudo_stats_snap {
	u64 mc_stored;
	u64 mc_compr;
	u64 evictions;
	u64 evictions_pages;
	u64 refaults;
	u64 refault_pages;
	u64 raw_reject;
	u64 incomp_marked;
	u64 incomp_skip;
	u64 anon_finish_fail;
	u64 zram_orig;
	u64 zram_max;
	u64 pswpout;
	u64 pswpin;
	u64 pgscan_anon;
	u64 pgsteal_anon;
	u64 pgsteal_kswapd;
	u64 pgsteal_direct;
	u64 compact_scanned;
	u64 pgmigrate_ok;
	u64 pgmigrate_fail;
	u64 psi_some_avg10_x100;
	u64 psi_some_total;
	u64 psi_full_avg10_x100;
	u64 psi_full_total;
};

static u64 parse_fixed2_at(const char *p)
{
	u64 whole = 0, frac = 0;
	int fdigits = 0;

	while (*p >= '0' && *p <= '9') {
		whole = whole * 10 + (u64)(*p - '0');
		p++;
	}
	if (*p == '.') {
		p++;
		while (*p >= '0' && *p <= '9' && fdigits < 2) {
			frac = frac * 10 + (u64)(*p - '0');
			fdigits++;
			p++;
		}
	}
	while (fdigits < 2) {
		frac *= 10;
		fdigits++;
	}
	return whole * 100 + frac;
}

static void parse_psi_line(const char *line, u64 *avg10_x100, u64 *total)
{
	const char *p = line;

	while (*p && *p != '\n') {
		if (p[0] == 'a' && p[1] == 'v' && p[2] == 'g' &&
		    p[3] == '1' && p[4] == '0' && p[5] == '=') {
			*avg10_x100 = parse_fixed2_at(p + 6);
		} else if (p[0] == 't' && p[1] == 'o' && p[2] == 't' &&
			   p[3] == 'a' && p[4] == 'l' && p[5] == '=') {
			*total = parse_u64_at(p + 6);
		}
		p++;
	}
}

static void read_psi_mem(struct scudo_stats_snap *st)
{
	char buf[512];
	const char *p = buf;

	if (read_file_buf("/proc/pressure/memory", buf, sizeof(buf)) <= 0)
		return;
	while (*p) {
		if (p[0] == 's' && p[1] == 'o' && p[2] == 'm' && p[3] == 'e' && p[4] == ' ')
			parse_psi_line(p + 5, &st->psi_some_avg10_x100, &st->psi_some_total);
		else if (p[0] == 'f' && p[1] == 'u' && p[2] == 'l' && p[3] == 'l' && p[4] == ' ')
			parse_psi_line(p + 5, &st->psi_full_avg10_x100, &st->psi_full_total);
		while (*p && *p != '\n')
			p++;
		if (*p == '\n')
			p++;
	}
}

static void read_vmstat_swap(struct scudo_stats_snap *st)
{
	char buf[4096];
	long fd = syscall6(SYS_openat, AT_FDCWD, (long)"/proc/vmstat", O_RDONLY, 0, 0, 0);
	unsigned long carry = 0;

	if (fd < 0)
		return;
	for (;;) {
		long n = syscall6(SYS_read, fd, (long)(buf + carry),
				  (long)(sizeof(buf) - 1 - carry), 0, 0, 0);
		unsigned long total, last_nl = 0, i;

		if (n <= 0)
			break;
		total = carry + (unsigned long)n;
		for (i = total; i > 0; i--) {
			if (buf[i - 1] == '\n') {
				last_nl = i;
				break;
			}
		}
		if (!last_nl)
			last_nl = total;
		buf[last_nl] = 0;
		parse_key_u64(buf, "pswpout ", &st->pswpout);
		parse_key_u64(buf, "pswpin ", &st->pswpin);
		parse_key_u64(buf, "pgscan_anon ", &st->pgscan_anon);
		parse_key_u64(buf, "pgsteal_anon ", &st->pgsteal_anon);
		parse_key_u64(buf, "pgsteal_kswapd ", &st->pgsteal_kswapd);
		parse_key_u64(buf, "pgsteal_direct ", &st->pgsteal_direct);
		parse_key_u64(buf, "compact_migrate_scanned ", &st->compact_scanned);
		parse_key_u64(buf, "pgmigrate_success ", &st->pgmigrate_ok);
		parse_key_u64(buf, "pgmigrate_fail ", &st->pgmigrate_fail);
		carry = total - last_nl;
		for (i = 0; i < carry; i++)
			buf[i] = buf[last_nl + i];
	}
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
}

static void read_stats_snap(struct scudo_stats_snap *st)
{
	char buf[4096];

	memset(st, 0, sizeof(*st));
	if (read_file_buf("/sys/kernel/mm/memcomp/stat", buf, sizeof(buf)) > 0) {
		const char *p = buf;

		st->mc_stored = parse_u64_at(p);
		while (*p == ' ' || *p == '\t')
			p++;
		while (*p && *p != ' ' && *p != '\t' && *p != '\n')
			p++;
		st->mc_compr = parse_u64_at(p);
	}
	if (read_file_buf("/sys/kernel/mm/memcomp/user_events", buf, sizeof(buf)) > 0) {
		parse_key_u64(buf, "evictions ", &st->evictions);
		parse_key_u64(buf, "evicted_pages ", &st->evictions_pages);
		parse_key_u64(buf, "refaults ", &st->refaults);
		parse_key_u64(buf, "refault_pages ", &st->refault_pages);
	}
	if (read_file_buf("/sys/kernel/mm/memcomp/events", buf, sizeof(buf)) > 0) {
		parse_key_u64(buf, "raw_reject ", &st->raw_reject);
		parse_key_u64(buf, "incompressible_marked_pages ", &st->incomp_marked);
		parse_key_u64(buf, "incompressible_folio_skip_pages ", &st->incomp_skip);
		parse_key_u64(buf, "anon_finish_fail_pages ", &st->anon_finish_fail);
	}
	if (read_file_buf("/sys/block/zram0/mm_stat", buf, sizeof(buf)) > 0) {
		const char *p = buf;
		int col;

		st->zram_orig = parse_u64_at(p);
		for (col = 0; col < 4; col++) {
			while (*p == ' ' || *p == '\t')
				p++;
			while (*p && *p != ' ' && *p != '\t' && *p != '\n')
				p++;
		}
		st->zram_max = parse_u64_at(p);
	}
	read_vmstat_swap(st);
	read_psi_mem(st);
}

static void dump_stats_snap(const char *tag, const struct scudo_stats_snap *st)
{
	write_all("SCUDO_RACE: ");
	write_all(tag);
	write_all(" evictions=");
	write_num(st->evictions);
	write_all(" evict_pages=");
	write_num(st->evictions_pages);
	write_all(" refaults=");
	write_num(st->refaults);
	write_all(" refault_pages=");
	write_num(st->refault_pages);
	write_all(" raw_reject=");
	write_num(st->raw_reject);
	write_all(" pswpout=");
	write_num(st->pswpout);
	write_all(" pswpin=");
	write_num(st->pswpin);
	write_all(" zram_orig=");
	write_num(st->zram_orig);
	write_all(" zram_max=");
	write_num(st->zram_max);
	write_all(" pgsteal_kswapd=");
	write_num(st->pgsteal_kswapd);
	write_all(" pgsteal_direct=");
	write_num(st->pgsteal_direct);
	write_all("\n");
}

#if SCUDO_COEXIST
static void format_u64_dec(char *out, u64 v)
{
	char tmp[24];
	int i = 0, j = 0;

	if (!v) {
		out[0] = '0';
		out[1] = '\n';
		out[2] = 0;
		return;
	}
	while (v && i < 22) {
		tmp[i++] = (char)('0' + (int)(v % 10));
		v /= 10;
	}
	while (i)
		out[j++] = tmp[--i];
	out[j++] = '\n';
	out[j] = 0;
}
#endif

static void setup_sys_dev_and_thp(void)
{
	syscall6(SYS_mkdirat, AT_FDCWD, (long)"/sys", 0755, 0, 0, 0);
	syscall6(SYS_mount, (long)"sysfs", (long)"/sys", (long)"sysfs", 0, 0, 0);
	syscall6(SYS_mount, (long)"devtmpfs", (long)"/dev", (long)"devtmpfs", 0, 0, 0);
	write_file_str("/sys/kernel/mm/transparent_hugepage/enabled", SCUDO_THP_STR "\n");
	dump_file_inline("thp_enabled", "/sys/kernel/mm/transparent_hugepage/enabled");
	dump_file_inline("memcomp_compressor", "/sys/kernel/mm/memcomp/compressor");
}

#if SCUDO_COEXIST
static int setup_zram_swap(u64 mib)
{
	u8 hdr[4096];
	char szbuf[32];
	long fd, r;
	u64 bytes = mib << 20;
	u32 last_page = (u32)((mib << 8) - 1);

	fd = syscall6(SYS_openat, AT_FDCWD, (long)"/sys/block/zram0/disksize",
		      O_RDONLY, 0, 0, 0);
	if (fd < 0) {
		write_file_str("/sys/class/zram-control/hot_add", "1\n");
	} else {
		syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	}
	format_u64_dec(szbuf, bytes);
	r = write_file_str("/sys/block/zram0/disksize", szbuf);
	if (r < 0) {
		write_all("SCUDO_RACE: zram0 disksize write failed rc=");
		write_num((u64)(-r));
		write_all("\n");
		return -1;
	}
	memset(hdr, 0, sizeof(hdr));
	/* Linux v1 swap_header: version=1 @ 1024, last_page @ 1028,
	 * nr_badpages=0 @ 1032, magic "SWAPSPACE2" @ 4086. */
	hdr[1024] = 1;
	hdr[1028] = (u8)(last_page & 0xff);
	hdr[1029] = (u8)((last_page >> 8) & 0xff);
	hdr[1030] = (u8)((last_page >> 16) & 0xff);
	hdr[1031] = (u8)((last_page >> 24) & 0xff);
	memcpy(hdr + 4086, "SWAPSPACE2", 10);

	fd = syscall6(SYS_openat, AT_FDCWD, (long)"/dev/zram0", O_RDWR, 0, 0, 0);
	if (fd < 0) {
		write_all("SCUDO_RACE: open /dev/zram0 failed rc=");
		write_num((u64)(-fd));
		write_all("\n");
		return -1;
	}
	r = syscall6(SYS_write, fd, (long)hdr, (long)sizeof(hdr), 0, 0, 0);
	syscall6(SYS_fsync, fd, 0, 0, 0, 0, 0);
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	if (r != (long)sizeof(hdr)) {
		write_all("SCUDO_RACE: mkswap header write failed\n");
		return -1;
	}
	r = syscall6(SYS_swapon, (long)"/dev/zram0", 0, 0, 0, 0, 0);
	if (r != 0) {
		write_all("SCUDO_RACE: swapon(/dev/zram0) failed rc=");
		write_num((u64)(-r));
		write_all("\n");
		return -1;
	}
	write_all("SCUDO_RACE: swapon /dev/zram0 OK (");
	write_num(mib);
	write_all(" MiB)\n");
	return 0;
}
#endif

static __attribute__((noinline)) long spawn_thread(void (*fn)(void *),
						   void *arg, void *stack_top)
{
	register long x0 __asm__("x0") = CLONE_THREAD_FLAGS;
	register long x1 __asm__("x1") = (long)stack_top;
	register long x2 __asm__("x2") = 0;
	register long x3 __asm__("x3") = 0;
	register long x4 __asm__("x4") = 0;
	register long x8 __asm__("x8") = SYS_clone;
	register void (*fn_reg)(void *) __asm__("x19") = fn;
	register void *arg_reg __asm__("x20") = arg;

	__asm__ volatile(
		"svc #0\n"
		"cbnz x0, 1f\n"
		"mov x29, xzr\n"
		"mov x0, x20\n"
		"blr x19\n"
		"mov x0, #0\n"
		"mov x8, #93\n"
		"svc #0\n"
		"1:\n"
		: "+r"(x0)
		: "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x8), "r"(fn_reg), "r"(arg_reg)
		: "memory", "x30");
	return x0;
}

static inline u64 mix64(u64 x)
{
	x ^= x >> 30;
	x *= 0xbf58476d1ce4e5b9UL;
	x ^= x >> 27;
	x *= 0x94d049bb133111ebUL;
	x ^= x >> 31;
	return x;
}

static inline u64 page_seed(u64 wid, u64 iter, u64 page_idx)
{
	return mix64((wid + 1UL) * 0x9e3779b97f4a7c15UL ^
		     (iter * 0x517cc1b727220a95UL) ^
		     (page_idx * 0x94d049bb133111ebUL) ^ 0x123456789abcdef1UL);
}

/* Fill a 4 KiB page with high-entropy pseudorandom data (incompressible ->
 * triggers memcomp -E2BIG rollback on pass 1 and zram0 fallback on pass 2). */
static void fill_incompressible_page(u8 *pg, u64 seed)
{
	u64 *q = (u64 *)pg;
	u64 s = seed ? seed : 0xdeadbeefcafebabeUL;
	int i;

	for (i = 0; i < 512; i++) {
		s ^= s >> 12;
		s ^= s << 25;
		s ^= s >> 27;
		q[i] = s * 0x2545f4914f6cdd1dUL;
	}
}

static int verify_incompressible_page(const u8 *pg, u64 seed, u64 *bad_off,
				      u64 *exp_out, u64 *got_out)
{
	const u64 *q = (const u64 *)pg;
	u64 s = seed ? seed : 0xdeadbeefcafebabeUL;
	int i;

	for (i = 0; i < 512; i++) {
		u64 exp, got;

		s ^= s >> 12;
		s ^= s << 25;
		s ^= s >> 27;
		exp = s * 0x2545f4914f6cdd1dUL;
		got = q[i];
		if (got != exp) {
			*bad_off = (u64)i * 8UL;
			*exp_out = exp;
			*got_out = got;
			return 0;
		}
	}
	return 1;
}

/* Compressible patterned page: mostly zeros with sparse tagged words so it
 * compresses tightly into SWP_MEMCOMP. */
static void fill_compressible_page(u8 *pg, u64 seed)
{
	u64 *q = (u64 *)pg;

	memset(pg, 0, 4096);
	q[0] = seed;
	q[63] = ~seed;
	q[256] = mix64(seed);
	q[511] = seed ^ 0xa5a55a5a01234567UL;
}

static int verify_compressible_page(const u8 *pg, u64 seed, u64 *bad_off,
				    u64 *exp_out, u64 *got_out)
{
	const u64 *q = (const u64 *)pg;
	u64 e0 = seed, e63 = ~seed, e256 = mix64(seed);
	u64 e511 = seed ^ 0xa5a55a5a01234567UL;

	if (q[0] != e0) {
		*bad_off = 0; *exp_out = e0; *got_out = q[0]; return 0;
	}
	if (q[63] != e63) {
		*bad_off = 63 * 8; *exp_out = e63; *got_out = q[63]; return 0;
	}
	if (q[256] != e256) {
		*bad_off = 256 * 8; *exp_out = e256; *got_out = q[256]; return 0;
	}
	if (q[511] != e511) {
		*bad_off = 511 * 8; *exp_out = e511; *got_out = q[511]; return 0;
	}
	return 1;
}

static void report_mismatch(const char *kind, const char *phase, u64 wid,
			    u64 iter, u64 addr, u64 off, u64 exp, u64 got)
{
	u64 cnt = __atomic_add_fetch(&g_mismatches, 1, __ATOMIC_RELAXED);

	__atomic_store_n(&g_stop, 1, __ATOMIC_RELEASE);
	if (cnt > 4)
		return;
	log_lock();
	write_all("SCUDO_RACE: MISMATCH kind=");
	write_all(kind);
	write_all(" phase=");
	write_all(phase);
	write_all(" wid=");
	write_num(wid);
	write_all(" iter=");
	write_num(iter);
	write_all(" addr=");
	write_hex(addr);
	write_all(" off=");
	write_hex(off);
	write_all(" exp=");
	write_hex(exp);
	write_all(" got=");
	write_hex(got);
	write_all("\n");
	log_unlock();
}

static void write_scudo_sandwich(u8 *pg0, u64 base, u64 commit, u64 csize,
				 u64 cap, u64 tag)
{
	u64 prev = 0x5072657600000000UL | (tag & 0xffffffffUL);
	u64 next = 0x4e65787400000000UL | ((~tag) & 0xffffffffUL);
	u64 chunk = mix64(commit ^ tag ^ 0x534355444f484452UL);
	u64 crc = mix64(prev ^ next ^ commit ^ csize ^ base ^ cap ^ chunk);

	/* Keep 0x000..0xb4f zeros so page 0 is highly compressible -> SWP_MEMCOMP.
	 * Mirror MapAllocator::allocate write order:
	 *   0xb60 CommitBase, 0xb68 CommitSize -> 0xb70 MemMap.Base,
	 *   0xb78 MemMap.Capacity -> 0xb50/0xb58 Prev/Next -> 0xb80 Chunk::Header. */
	*(volatile u64 *)(pg0 + SCUDO_HDR_CBASE) = commit;
	*(volatile u64 *)(pg0 + SCUDO_HDR_CSIZE) = csize;
	*(volatile u64 *)(pg0 + SCUDO_HDR_MMBASE) = base;
	*(volatile u64 *)(pg0 + SCUDO_HDR_MMCAP) = cap;
	*(volatile u64 *)(pg0 + SCUDO_HDR_PREV) = prev;
	*(volatile u64 *)(pg0 + SCUDO_HDR_NEXT) = next;
	*(volatile u64 *)(pg0 + SCUDO_HDR_CHUNK) = chunk;
	*(volatile u64 *)(pg0 + SCUDO_HDR_CRC) = crc;
}

static int verify_scudo_sandwich(const u8 *pg0, const char *phase, u64 wid,
				 u64 iter, u64 base, u64 commit, u64 csize,
				 u64 cap, u64 tag)
{
	u64 exp_prev = 0x5072657600000000UL | (tag & 0xffffffffUL);
	u64 exp_next = 0x4e65787400000000UL | ((~tag) & 0xffffffffUL);
	u64 exp_chunk = mix64(commit ^ tag ^ 0x534355444f484452UL);
	u64 exp_crc = mix64(exp_prev ^ exp_next ^ commit ^ csize ^ base ^ cap ^ exp_chunk);

	u64 g_cbase = *(const volatile u64 *)(pg0 + SCUDO_HDR_CBASE);
	u64 g_csize = *(const volatile u64 *)(pg0 + SCUDO_HDR_CSIZE);
	u64 g_mmbase = *(const volatile u64 *)(pg0 + SCUDO_HDR_MMBASE);
	u64 g_mmcap = *(const volatile u64 *)(pg0 + SCUDO_HDR_MMCAP);
	u64 g_prev = *(const volatile u64 *)(pg0 + SCUDO_HDR_PREV);
	u64 g_next = *(const volatile u64 *)(pg0 + SCUDO_HDR_NEXT);
	u64 g_chunk = *(const volatile u64 *)(pg0 + SCUDO_HDR_CHUNK);
	u64 g_crc = *(const volatile u64 *)(pg0 + SCUDO_HDR_CRC);

	if (g_cbase == commit && g_csize == csize && g_mmbase == base &&
	    g_mmcap == cap && g_prev == exp_prev && g_next == exp_next &&
	    g_chunk == exp_chunk && g_crc == exp_crc)
		return 1;

	/* Exact 2026-12-10 09:42 signature: CommitSize & Chunk::Header intact,
	 * only MemMap {Base, Capacity} in between zeroed! */
	if (g_csize == csize && g_chunk == exp_chunk &&
	    (g_mmbase == 0 || g_mmcap == 0)) {
		report_mismatch("SANDWICH_ZERO_MEMMAP", phase, wid, iter,
				commit, SCUDO_HDR_MMBASE, base, g_mmbase);
	} else if (g_cbase == 0 && g_csize == 0 && g_mmbase == 0 &&
		   g_mmcap == 0 && g_chunk == 0) {
		report_mismatch("WHOLE_PAGE_ZERO", phase, wid, iter,
				commit, SCUDO_HDR_CBASE, commit, 0);
	} else if (g_mmbase != base) {
		report_mismatch("HEADER_MEMMAP_BASE", phase, wid, iter,
				commit, SCUDO_HDR_MMBASE, base, g_mmbase);
	} else if (g_mmcap != cap) {
		report_mismatch("HEADER_MEMMAP_CAP", phase, wid, iter,
				commit, SCUDO_HDR_MMCAP, cap, g_mmcap);
	} else if (g_chunk != exp_chunk) {
		report_mismatch("HEADER_STALE_OR_CORRUPT", phase, wid, iter,
				commit, SCUDO_HDR_CHUNK, exp_chunk, g_chunk);
	} else {
		report_mismatch("HEADER_FIELD_CORRUPT", phase, wid, iter,
				commit, SCUDO_HDR_CSIZE, csize, g_csize);
	}
	if (__atomic_load_n(&g_mismatches, __ATOMIC_RELAXED) <= 4) {
		log_lock();
		write_all("SCUDO_RACE: MISMATCH_HDR phase=");
		write_all(phase);
		write_all(" prev="); write_hex(g_prev); write_all("/"); write_hex(exp_prev);
		write_all(" next="); write_hex(g_next); write_all("/"); write_hex(exp_next);
		write_all(" cbase="); write_hex(g_cbase); write_all("/"); write_hex(commit);
		write_all(" csize="); write_hex(g_csize); write_all("/"); write_hex(csize);
		write_all(" mmbase="); write_hex(g_mmbase); write_all("/"); write_hex(base);
		write_all(" mmcap="); write_hex(g_mmcap); write_all("/"); write_hex(cap);
		write_all(" chunk="); write_hex(g_chunk); write_all("/"); write_hex(exp_chunk);
		write_all(" crc="); write_hex(g_crc); write_all("/"); write_hex(exp_crc);
		write_all("\n");
		log_unlock();
	}
	return 0;
}

/* Map a 0x24e000 RW VMA flanked by PROT_NONE guards, aligned so commit lands
 * at ...b6000 (exact 0x70a09b6000 geometry from the 09:42 crash):
 *   pages   0..73  (0x00000..0x49fff): order-0 (incl. Scudo header page 0) -> SWP_MEMCOMP
 *   pages  74..585 (0x4a000..0x249fff): exact 2 MiB THP (>16 pages) -> zram0 swap
 *   pages 586..589 (0x24a000..0x24dfff): order-0 -> SWP_MEMCOMP. */
static int map_scudo_2m_straddling(u8 **raw_out, u8 **base_out, u8 **commit_out)
{
	u8 *raw, *base, *commit;
	u64 aligned_2m;

	raw = (u8 *)syscall6(SYS_mmap, 0, (long)SCUDO_ALIGN_SPAN,
			     PROT_NONE,
			     MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE,
			     -1, 0);
	if ((long)raw < 0)
		return -1;
	aligned_2m = ((u64)raw + (SCUDO_COMMIT_OFF + SCUDO_THP_OFF) + 0x1fffffUL) &
		     ~0x1fffffUL;
	base = (u8 *)(aligned_2m - (SCUDO_COMMIT_OFF + SCUDO_THP_OFF));
	commit = (u8 *)syscall6(SYS_mmap, (long)(base + SCUDO_COMMIT_OFF),
				(long)SCUDO_COMMIT_SIZE,
				PROT_READ | PROT_WRITE,
				MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED,
				-1, 0);
	if ((long)commit < 0 || commit != base + SCUDO_COMMIT_OFF) {
		syscall6(SYS_munmap, (long)raw, (long)SCUDO_ALIGN_SPAN, 0, 0, 0, 0);
		return -1;
	}
	syscall6(SYS_madvise, (long)(commit + SCUDO_THP_OFF),
		 (long)SCUDO_THP_SIZE, MADV_HUGEPAGE, 0, 0, 0);
	*raw_out = raw;
	*base_out = base;
	*commit_out = commit;
	return 0;
}

static void scudo_worker_fn(void *arg)
{
	u64 wid = (u64)arg;
	struct scudo_slot *slot = &g_slots[wid];
	u8 *hot;
	u64 iter = 0, hot_ver = 1, scudo_ver = 1;
	u64 p;

	hot = (u8 *)syscall6(SYS_mmap, 0, (long)SCUDO_HOT_SIZE,
			     PROT_READ | PROT_WRITE,
			     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if ((long)hot < 0) {
		report_mismatch("MMAP_HOT_FAIL", "init", wid, 0, 0, 0, 0, (u64)hot);
		__atomic_store_n(&slot->done, 1, __ATOMIC_RELEASE);
		return;
	}
	memset(hot, 0, 4096);
	for (p = 1; p < SCUDO_HOT_PAGES; p++) {
		u64 sd = page_seed(wid, 0, p);

		if (p & 1)
			fill_incompressible_page(hot + (p << 12), sd);
		else
			fill_compressible_page(hot + (p << 12), sd);
	}
	write_scudo_sandwich(hot, (u64)hot, (u64)hot, SCUDO_HOT_SIZE,
			     SCUDO_HOT_SIZE, hot_ver);
	slot->hot_len = SCUDO_HOT_SIZE;
	__atomic_store_n(&slot->hot_addr, (u64)hot, __ATOMIC_RELEASE);

	while (!__atomic_load_n(&g_stop, __ATOMIC_ACQUIRE)) {
		u64 b;
		u8 *raw, *base, *commit;
		u64 sub;
		u64 iter_t0 = now_ms();

		iter++;
		/* Phase A: persistent hot-page pending-window / torn-write race. */
		for (b = 0; b < 32 && !__atomic_load_n(&g_stop, __ATOMIC_ACQUIRE); b++) {
			u64 bad_off = 0, exp = 0, got = 0;
			u64 check_p = 1 + ((hot_ver + b) % (SCUDO_HOT_PAGES - 1));

			if (!verify_scudo_sandwich(hot, "hot_pre", wid, hot_ver,
						   (u64)hot, (u64)hot,
						   SCUDO_HOT_SIZE, SCUDO_HOT_SIZE, hot_ver))
				goto out;
			hot_ver++;
			write_scudo_sandwich(hot, (u64)hot, (u64)hot,
					     SCUDO_HOT_SIZE, SCUDO_HOT_SIZE, hot_ver);
			if ((b & 3) == 3)
				syscall6(SYS_sched_yield, 0, 0, 0, 0, 0, 0);
			if (!verify_scudo_sandwich(hot, "hot_post", wid, hot_ver,
						   (u64)hot, (u64)hot,
						   SCUDO_HOT_SIZE, SCUDO_HOT_SIZE, hot_ver))
				goto out;
			if (check_p & 1) {
				if (!verify_incompressible_page(hot + (check_p << 12),
								page_seed(wid, 0, check_p),
								&bad_off, &exp, &got)) {
					report_mismatch("HOT_INCOMP_CORRUPT", "hot",
							wid, hot_ver, (u64)hot + (check_p << 12),
							bad_off, exp, got);
					goto out;
				}
			} else {
				if (!verify_compressible_page(hot + (check_p << 12),
							      page_seed(wid, 0, check_p),
							      &bad_off, &exp, &got)) {
					report_mismatch("HOT_COMP_CORRUPT", "hot",
							wid, hot_ver, (u64)hot + (check_p << 12),
							bad_off, exp, got);
					goto out;
				}
			}
			__atomic_add_fetch(&slot->hot_iters, 1, __ATOMIC_RELAXED);
		}

		/* Phase B: exact 2.41 MiB Scudo Secondary (...b6000 THP-straddling) cycle. */
		if (map_scudo_2m_straddling(&raw, &base, &commit) != 0) {
			syscall6(SYS_sched_yield, 0, 0, 0, 0, 0, 0);
			continue;
		}

		/* Publish BEFORE header write so attacker can race allocation stores. */
		slot->transient_len = SCUDO_COMMIT_SIZE;
		__atomic_store_n(&slot->transient_addr, (u64)commit, __ATOMIC_RELEASE);

		scudo_ver++;
		write_scudo_sandwich(commit, (u64)base, (u64)commit,
				     SCUDO_COMMIT_SIZE, SCUDO_RESERVE_SIZE, scudo_ver);

		/* Fill mixed-entropy payload: odd pages incompressible (-E2BIG ->
		 * zram0 fallback), even pages compressible (-> SWP_MEMCOMP). */
		for (p = 1; p < SCUDO_COMMIT_PAGES; p++) {
			u64 sd = page_seed(wid, iter, p);

			if (p & 1)
				fill_incompressible_page(commit + (p << 12), sd);
			else
				fill_compressible_page(commit + (p << 12), sd);
			/* Periodically check & bump header page mid-fill. */
			if ((p & 63) == 0) {
				if (!verify_scudo_sandwich(commit, "scudo_mid", wid, iter,
							   (u64)base, (u64)commit,
							   SCUDO_COMMIT_SIZE,
							   SCUDO_RESERVE_SIZE, scudo_ver)) {
					__atomic_store_n(&slot->transient_addr, 0, __ATOMIC_RELEASE);
					syscall6(SYS_munmap, (long)raw, (long)SCUDO_ALIGN_SPAN, 0, 0, 0, 0);
					goto out;
				}
			}
		}

		/* Keep the 2.41 MiB VMA across 4 sub-rounds so attacker's
		 * MADV_PAGEOUT puts order-0 pages into SWP_MEMCOMP and the
		 * 2 MiB interior (plus lease-saturated pages) into zram0. */
		for (sub = 0; sub < 4 && !__atomic_load_n(&g_stop, __ATOMIC_ACQUIRE); sub++) {
			u64 bad_off = 0, exp = 0, got = 0;
			u64 k;

			syscall6(SYS_sched_yield, 0, 0, 0, 0, 0, 0);
			if (!verify_scudo_sandwich(commit, "scudo_sub", wid, iter,
						   (u64)base, (u64)commit,
						   SCUDO_COMMIT_SIZE,
						   SCUDO_RESERVE_SIZE, scudo_ver)) {
				__atomic_store_n(&slot->transient_addr, 0, __ATOMIC_RELEASE);
				syscall6(SYS_munmap, (long)raw, (long)SCUDO_ALIGN_SPAN, 0, 0, 0, 0);
				goto out;
			}
			for (k = 1 + sub; k < SCUDO_COMMIT_PAGES; k += 17) {
				u64 sd = page_seed(wid, iter, k);

				if (k & 1) {
					if (!verify_incompressible_page(commit + (k << 12), sd,
									&bad_off, &exp, &got)) {
						report_mismatch("SCUDO_INCOMP_CORRUPT", "scudo_sub",
								wid, iter, (u64)commit + (k << 12),
								bad_off, exp, got);
						__atomic_store_n(&slot->transient_addr, 0, __ATOMIC_RELEASE);
						syscall6(SYS_munmap, (long)raw, (long)SCUDO_ALIGN_SPAN, 0, 0, 0, 0);
						goto out;
					}
				} else {
					if (!verify_compressible_page(commit + (k << 12), sd,
								      &bad_off, &exp, &got)) {
						report_mismatch("SCUDO_COMP_CORRUPT", "scudo_sub",
								wid, iter, (u64)commit + (k << 12),
								bad_off, exp, got);
						__atomic_store_n(&slot->transient_addr, 0, __ATOMIC_RELEASE);
						syscall6(SYS_munmap, (long)raw, (long)SCUDO_ALIGN_SPAN, 0, 0, 0, 0);
						goto out;
					}
				}
			}
			scudo_ver++;
			write_scudo_sandwich(commit, (u64)base, (u64)commit,
					     SCUDO_COMMIT_SIZE, SCUDO_RESERVE_SIZE, scudo_ver);
		}

		/* Final check right before unmap (mirrors MapAllocator::deallocate). */
		verify_scudo_sandwich(commit, "scudo_pre_unmap", wid, iter,
				      (u64)base, (u64)commit,
				      SCUDO_COMMIT_SIZE, SCUDO_RESERVE_SIZE, scudo_ver);

		__atomic_store_n(&slot->transient_addr, 0, __ATOMIC_RELEASE);
		syscall6(SYS_munmap, (long)raw, (long)SCUDO_ALIGN_SPAN, 0, 0, 0, 0);
		{
			u64 iter_dt = now_ms() - iter_t0;

			record_max_u64(&g_max_iter_ms, iter_dt);
		}
		__atomic_add_fetch(&slot->scudo_iters, 1, __ATOMIC_RELAXED);
	}

out:
	__atomic_store_n(&slot->hot_addr, 0, __ATOMIC_RELEASE);
	syscall6(SYS_munmap, (long)hot, (long)SCUDO_HOT_SIZE, 0, 0, 0, 0);
	__atomic_store_n(&slot->done, 1, __ATOMIC_RELEASE);
}

#ifndef SCUDO_COMPACT
#define SCUDO_COMPACT 0
#endif

static void reclaim_attacker_fn(void *arg)
{
	u64 packed = (u64)arg;
	u64 aid = packed >> 8;
	u64 nworkers = packed & 0xffUL;
	u64 pbytes = (aid == 0) ? (((u64)SCUDO_PRESSURE_MIB & ~1UL) << 20) : 0;
	u8 *pbuf = NULL;
#if SCUDO_COMPACT
	u64 fbytes = (aid == 1) ? (48UL << 20) : 0;
	u8 *fbuf = NULL;
#endif
	u64 pcursor = 0, round = 0;

	if (pbytes) {
		pbuf = (u8 *)syscall6(SYS_mmap, 0, (long)pbytes,
				      PROT_READ | PROT_WRITE,
				      MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE,
				      -1, 0);
		if ((long)pbuf < 0)
			pbuf = NULL;
	}
#if SCUDO_COMPACT
	if (fbytes) {
		fbuf = (u8 *)syscall6(SYS_mmap, 0, (long)fbytes,
				      PROT_READ | PROT_WRITE,
				      MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE,
				      -1, 0);
		if ((long)fbuf < 0)
			fbuf = NULL;
	}
#endif

	while (!__atomic_load_n(&g_stop, __ATOMIC_ACQUIRE)) {
		u64 wi;

		for (wi = 0; wi < nworkers; wi++) {
			u64 w = (aid & 1) ? (nworkers - 1 - wi) : wi;
			u64 h = __atomic_load_n(&g_slots[w].hot_addr, __ATOMIC_ACQUIRE);
			u64 t = __atomic_load_n(&g_slots[w].transient_addr, __ATOMIC_ACQUIRE);

			if (h) {
				/* Two back-to-back MADV_PAGEOUT calls drive
				 * incompressible pages through pass 1 (-E2BIG
				 * rollback) and pass 2 (zram0 swapout). */
				long r1 = syscall6(SYS_madvise, (long)h, (long)SCUDO_HOT_SIZE,
						   MADV_PAGEOUT, 0, 0, 0);
				long r2 = syscall6(SYS_madvise, (long)h, (long)SCUDO_HOT_SIZE,
						   MADV_PAGEOUT, 0, 0, 0);

				if (r1 == 0)
					__atomic_add_fetch(&g_madvise_ok, 1, __ATOMIC_RELAXED);
				else
					__atomic_add_fetch(&g_madvise_err, 1, __ATOMIC_RELAXED);
				if (r2 == 0)
					__atomic_add_fetch(&g_madvise_ok, 1, __ATOMIC_RELAXED);
			}
			if (t) {
				/* Hammer page 0 + its 15 adjacent mixed-entropy
				 * neighbors (64 KiB, same L3 PTE page) twice so
				 * SWP_MEMCOMP and zram0 PTEs sit side-by-side
				 * fast; sweep the full 2.41 MiB VMA every 2nd
				 * round. */
				long r0 = syscall6(SYS_madvise, (long)t, 16UL * 4096UL,
						   MADV_PAGEOUT, 0, 0, 0);
				long r1 = syscall6(SYS_madvise, (long)t, 16UL * 4096UL,
						   MADV_PAGEOUT, 0, 0, 0);
				long r2 = -1;

				if ((round & 1) == 0) {
					r2 = syscall6(SYS_madvise, (long)t,
						      (long)SCUDO_COMMIT_SIZE,
						      MADV_PAGEOUT, 0, 0, 0);
					syscall6(SYS_madvise, (long)t,
						 (long)SCUDO_COMMIT_SIZE,
						 MADV_PAGEOUT, 0, 0, 0);
				}

				if (r0 == 0 || r1 == 0 || r2 == 0)
					__atomic_add_fetch(&g_madvise_ok, 1, __ATOMIC_RELAXED);
				else
					__atomic_add_fetch(&g_madvise_err, 1, __ATOMIC_RELAXED);
			}
		}

		/* Periodically sweep a 2 MiB slice of the background pressure
		 * mapping to sustain real kswapd0 / direct reclaim pressure. */
		if (pbuf && (round & 7) == 0) {
			u64 i;

			for (i = 0; i < 512; i++) {
				u64 off = (pcursor + (i << 12)) % pbytes;

				if ((i & 3) == 0)
					fill_incompressible_page(pbuf + off, round + i + 1);
				else
					pbuf[off] = (u8)(round + i);
			}
			syscall6(SYS_madvise, (long)(pbuf + (pcursor % pbytes)),
				 2UL << 20, MADV_PAGEOUT, 0, 0, 0);
			pcursor = (pcursor + (2UL << 20)) % pbytes;
			__atomic_add_fetch(&g_pressure_sweeps, 1, __ATOMIC_RELAXED);
		}
#if SCUDO_COMPACT
		/* Checkerboard fragmentation + synchronous /proc/sys/vm/compact_memory
		 * to drive real migrate_folio_extra() -> memcomp_migrate_folio() (0010)
		 * concurrently against Scudo Secondary VMAs and memcomp reclaim. */
		if (fbuf && (round & 31) == 0) {
			u64 npg = fbytes >> 12, i;

			for (i = 0; i < npg; i++) {
				if ((i & 7) == 0)
					fill_incompressible_page(fbuf + (i << 12), round + i + 1);
				else
					fbuf[i << 12] = (u8)(round + i);
			}
			/* One MADV_PAGEOUT pass marks incompressible pages before compaction. */
			syscall6(SYS_madvise, (long)fbuf, (long)(8UL << 20),
				 MADV_PAGEOUT, 0, 0, 0);
			/* Punch alternating 4 KiB holes to fragment physical memory. */
			for (i = 1; i < npg; i += 2)
				syscall6(SYS_madvise, (long)(fbuf + (i << 12)),
					 4096, MADV_DONTNEED, 0, 0, 0);
		}
		if (aid == 1 && (round & 7) == 3) {
			if (write_file_str("/proc/sys/vm/compact_memory", "1\n") > 0)
				__atomic_add_fetch(&g_compact_triggers, 1, __ATOMIC_RELAXED);
		}
#endif
		round++;
	}

#if SCUDO_COMPACT
	if (fbuf)
		syscall6(SYS_munmap, (long)fbuf, (long)fbytes, 0, 0, 0, 0);
#endif
	if (pbuf)
		syscall6(SYS_munmap, (long)pbuf, (long)pbytes, 0, 0, 0, 0);
}

/* Deterministic single-VMA proof before background pressure starts:
 * maps ONE exact 2.41 MiB Scudo Secondary VMA (page 0 + even pages compressible,
 * odd pages high-entropy incompressible), runs 2 back-to-back MADV_PAGEOUT
 * passes, and checks that BOTH memcomp/stat (stored + compressed bytes) AND
 * zram0/mm_stat (orig_data_size, in coexist arm) grow simultaneously from this
 * single VMA, then verifies all 590 pages across refault. */
static int probe_mixed_vma_coexistence(int has_memcomp)
{
	struct scudo_stats_snap b, a;
	u8 *raw, *base, *commit;
	u64 p, d_mc_stored, d_mc_compr, d_zram_orig, d_pswpout, d_evict_pg;
	u64 bad_off = 0, exp = 0, got = 0;
	int ok = 1;

	if (map_scudo_2m_straddling(&raw, &base, &commit) != 0)
		return 0;

	memset(commit, 0, 4096);
	write_scudo_sandwich(commit, (u64)base, (u64)commit,
			     SCUDO_COMMIT_SIZE, SCUDO_RESERVE_SIZE, 0x7777UL);
	for (p = 1; p < SCUDO_COMMIT_PAGES; p++) {
		u64 sd = page_seed(99, 1, p);

		if (p & 1)
			fill_incompressible_page(commit + (p << 12), sd);
		else
			fill_compressible_page(commit + (p << 12), sd);
	}

	read_stats_snap(&b);
	syscall6(SYS_madvise, (long)commit, (long)SCUDO_COMMIT_SIZE,
		 MADV_PAGEOUT, 0, 0, 0);
	syscall6(SYS_madvise, (long)commit, (long)SCUDO_COMMIT_SIZE,
		 MADV_PAGEOUT, 0, 0, 0);
	read_stats_snap(&a);

	d_mc_stored = (a.mc_stored >= b.mc_stored) ? (a.mc_stored - b.mc_stored) : 0;
	d_mc_compr = (a.mc_compr >= b.mc_compr) ? (a.mc_compr - b.mc_compr) : 0;
	d_zram_orig = (a.zram_orig >= b.zram_orig) ? (a.zram_orig - b.zram_orig) : 0;
	d_pswpout = (a.pswpout >= b.pswpout) ? (a.pswpout - b.pswpout) : 0;
	d_evict_pg = (a.evictions_pages >= b.evictions_pages) ?
		     (a.evictions_pages - b.evictions_pages) : 0;

	write_all("SCUDO_RACE: MIXED_VMA_PROBE commit=");
	write_hex((u64)commit);
	write_all(" mc_stored_delta=");
	write_num(d_mc_stored);
	write_all(" mc_compr_delta=");
	write_num(d_mc_compr);
	write_all(" zram_orig_delta=");
	write_num(d_zram_orig);
	write_all(" pswpout_delta=");
	write_num(d_pswpout);
	write_all(" evict_pages_delta=");
	write_num(d_evict_pg);
	write_all("\n");

	if (!verify_scudo_sandwich(commit, "probe_refault", 99, 1,
				   (u64)base, (u64)commit,
				   SCUDO_COMMIT_SIZE, SCUDO_RESERVE_SIZE,
				   0x7777UL))
		ok = 0;
	for (p = 1; ok && p < SCUDO_COMMIT_PAGES; p++) {
		u64 sd = page_seed(99, 1, p);

		if (p & 1) {
			if (!verify_incompressible_page(commit + (p << 12), sd,
							&bad_off, &exp, &got)) {
				report_mismatch("PROBE_INCOMP_CORRUPT", "probe",
						99, 1, (u64)commit + (p << 12),
						bad_off, exp, got);
				ok = 0;
			}
		} else {
			if (!verify_compressible_page(commit + (p << 12), sd,
						      &bad_off, &exp, &got)) {
				report_mismatch("PROBE_COMP_CORRUPT", "probe",
						99, 1, (u64)commit + (p << 12),
						bad_off, exp, got);
				ok = 0;
			}
		}
	}

	syscall6(SYS_munmap, (long)raw, (long)SCUDO_ALIGN_SPAN, 0, 0, 0, 0);
	if (!ok)
		return 0;
	if (!has_memcomp) {
#if SCUDO_COEXIST
		return (d_zram_orig > 0) ? 1 : 0;
#else
		return 1;
#endif
	}
#if SCUDO_COEXIST
	return (d_mc_stored > 0 && d_mc_compr > 0 && d_zram_orig > 0) ? 1 : 0;
#else
	return (d_mc_stored > 0 && d_mc_compr > 0) ? 1 : 0;
#endif
}

static void scudo_race_child(void)
{
	u64 nworkers = SCUDO_WORKERS;
	u64 w, aid, start, last_hb;
	u8 *stacks[SCUDO_MAX_WORKERS + 2];
	struct scudo_stats_snap st_before, st_cur;
	char comp_buf[64];
	int has_memcomp, probe_ok;

	has_memcomp = (read_file_buf("/sys/kernel/mm/memcomp/compressor",
				     comp_buf, sizeof(comp_buf)) > 0);
	probe_ok = probe_mixed_vma_coexistence(has_memcomp);
	if (__atomic_load_n(&g_mismatches, __ATOMIC_ACQUIRE) > 0) {
		write_all("SCUDO_RACE: VERDICT FAIL_MISMATCH\n");
		syscall6(SYS_exit_group, 10, 0, 0, 0, 0, 0);
	}
	read_stats_snap(&st_before);
	dump_stats_snap("start", &st_before);
	dump_file_inline("memcomp_stat_start", "/sys/kernel/mm/memcomp/stat");

	for (w = 0; w < nworkers; w++) {
		stacks[w] = (u8 *)syscall6(SYS_mmap, 0, 65536, PROT_READ | PROT_WRITE,
					   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
		if ((long)stacks[w] < 0) {
			write_all("SCUDO_RACE: worker stack mmap failed\n");
			syscall6(SYS_exit_group, 2, 0, 0, 0, 0, 0);
		}
		if (spawn_thread(scudo_worker_fn, (void *)w,
				 (void *)((u64)(stacks[w] + 65536) & ~15UL)) < 0) {
			write_all("SCUDO_RACE: spawn worker failed\n");
			syscall6(SYS_exit_group, 2, 0, 0, 0, 0, 0);
		}
	}
	for (aid = 0; aid < 2; aid++) {
		stacks[nworkers + aid] = (u8 *)syscall6(SYS_mmap, 0, 65536,
							PROT_READ | PROT_WRITE,
							MAP_PRIVATE | MAP_ANONYMOUS,
							-1, 0);
		if ((long)stacks[nworkers + aid] < 0 ||
		    spawn_thread(reclaim_attacker_fn,
				 (void *)((aid << 8) | nworkers),
				 (void *)((u64)(stacks[nworkers + aid] + 65536) & ~15UL)) < 0) {
			write_all("SCUDO_RACE: spawn attacker failed\n");
			syscall6(SYS_exit_group, 2, 0, 0, 0, 0, 0);
		}
	}

	start = now_secs();
	last_hb = start;
	{
		u64 peak_some_x100 = 0, peak_full_x100 = 0;

	for (;;) {
		u64 now = now_secs();
		u64 elapsed = (now >= start) ? (now - start) : 0;

		if (__atomic_load_n(&g_mismatches, __ATOMIC_ACQUIRE) > 0)
			break;
		if (elapsed >= (u64)SCUDO_SECONDS)
			break;
		{
			struct scudo_stats_snap psi_s;

			memset(&psi_s, 0, sizeof(psi_s));
			read_psi_mem(&psi_s);
			if (psi_s.psi_some_avg10_x100 > peak_some_x100)
				peak_some_x100 = psi_s.psi_some_avg10_x100;
			if (psi_s.psi_full_avg10_x100 > peak_full_x100)
				peak_full_x100 = psi_s.psi_full_avg10_x100;
		}
		if (now - last_hb >= 15) {
			u64 siters = 0, hiters = 0;

			last_hb = now;
			for (w = 0; w < nworkers; w++) {
				siters += __atomic_load_n(&g_slots[w].scudo_iters, __ATOMIC_RELAXED);
				hiters += __atomic_load_n(&g_slots[w].hot_iters, __ATOMIC_RELAXED);
			}
			read_stats_snap(&st_cur);
			log_lock();
			write_all("SCUDO_RACE: heartbeat ");
			write_num(elapsed);
			write_all("s/");
			write_num(SCUDO_SECONDS);
			write_all("s scudo_iters=");
			write_num(siters);
			write_all(" hot_iters=");
			write_num(hiters);
			write_all(" madvise_ok=");
			write_num(__atomic_load_n(&g_madvise_ok, __ATOMIC_RELAXED));
			write_all(" sweeps=");
			write_num(__atomic_load_n(&g_pressure_sweeps, __ATOMIC_RELAXED));
			write_all(" psi_some=");
			write_fixed2(st_cur.psi_some_avg10_x100);
			write_all(" peak_some=");
			write_fixed2(peak_some_x100);
			write_all(" max_iter_ms=");
			write_num(__atomic_load_n(&g_max_iter_ms, __ATOMIC_RELAXED));
			write_all(" mismatches=");
			write_num(__atomic_load_n(&g_mismatches, __ATOMIC_ACQUIRE));
			write_all("\n");
			dump_stats_snap("hb", &st_cur);
			log_unlock();
		}
		sleep_secs(1);
	}

	__atomic_store_n(&g_stop, 1, __ATOMIC_RELEASE);
	for (w = 0; w < nworkers; w++) {
		u64 wait_s = 0;

		while (!__atomic_load_n(&g_slots[w].done, __ATOMIC_ACQUIRE) && wait_s < 15) {
			sleep_secs(1);
			wait_s++;
		}
	}

	{
		u64 siters = 0, hiters = 0;
		u64 d_evict, d_evict_pg, d_refault, d_refault_pg;
		u64 d_reject, d_incomp_skip, d_pswpout, d_pswpin;
		u64 d_compact_scan, d_pgmig_ok, d_pgmig_fail, mis;
		u64 d_psi_some_us, d_psi_full_us, d_finish_fail;
		u64 d_pgscan_anon, d_pgsteal_anon, d_pgsteal_dir, d_pgsteal_ksw;

		for (w = 0; w < nworkers; w++) {
			siters += __atomic_load_n(&g_slots[w].scudo_iters, __ATOMIC_RELAXED);
			hiters += __atomic_load_n(&g_slots[w].hot_iters, __ATOMIC_RELAXED);
		}
		read_stats_snap(&st_cur);
		if (st_cur.psi_some_avg10_x100 > peak_some_x100)
			peak_some_x100 = st_cur.psi_some_avg10_x100;
		if (st_cur.psi_full_avg10_x100 > peak_full_x100)
			peak_full_x100 = st_cur.psi_full_avg10_x100;
		d_evict = (st_cur.evictions >= st_before.evictions) ?
			  (st_cur.evictions - st_before.evictions) : st_cur.evictions;
		d_evict_pg = (st_cur.evictions_pages >= st_before.evictions_pages) ?
			     (st_cur.evictions_pages - st_before.evictions_pages) : st_cur.evictions_pages;
		d_refault = (st_cur.refaults >= st_before.refaults) ?
			    (st_cur.refaults - st_before.refaults) : st_cur.refaults;
		d_refault_pg = (st_cur.refault_pages >= st_before.refault_pages) ?
			       (st_cur.refault_pages - st_before.refault_pages) : st_cur.refault_pages;
		d_reject = (st_cur.raw_reject >= st_before.raw_reject) ?
			   (st_cur.raw_reject - st_before.raw_reject) : st_cur.raw_reject;
		d_incomp_skip = (st_cur.incomp_skip >= st_before.incomp_skip) ?
				(st_cur.incomp_skip - st_before.incomp_skip) : st_cur.incomp_skip;
		d_pswpout = (st_cur.pswpout >= st_before.pswpout) ?
			    (st_cur.pswpout - st_before.pswpout) : st_cur.pswpout;
		d_pswpin = (st_cur.pswpin >= st_before.pswpin) ?
			   (st_cur.pswpin - st_before.pswpin) : st_cur.pswpin;
		d_compact_scan = (st_cur.compact_scanned >= st_before.compact_scanned) ?
				 (st_cur.compact_scanned - st_before.compact_scanned) : st_cur.compact_scanned;
		d_pgmig_ok = (st_cur.pgmigrate_ok >= st_before.pgmigrate_ok) ?
			     (st_cur.pgmigrate_ok - st_before.pgmigrate_ok) : st_cur.pgmigrate_ok;
		d_pgmig_fail = (st_cur.pgmigrate_fail >= st_before.pgmigrate_fail) ?
			       (st_cur.pgmigrate_fail - st_before.pgmigrate_fail) : st_cur.pgmigrate_fail;
		d_psi_some_us = (st_cur.psi_some_total >= st_before.psi_some_total) ?
				(st_cur.psi_some_total - st_before.psi_some_total) : st_cur.psi_some_total;
		d_psi_full_us = (st_cur.psi_full_total >= st_before.psi_full_total) ?
				(st_cur.psi_full_total - st_before.psi_full_total) : st_cur.psi_full_total;
		d_finish_fail = (st_cur.anon_finish_fail >= st_before.anon_finish_fail) ?
				(st_cur.anon_finish_fail - st_before.anon_finish_fail) : st_cur.anon_finish_fail;
		d_pgscan_anon = (st_cur.pgscan_anon >= st_before.pgscan_anon) ?
				(st_cur.pgscan_anon - st_before.pgscan_anon) : st_cur.pgscan_anon;
		d_pgsteal_anon = (st_cur.pgsteal_anon >= st_before.pgsteal_anon) ?
				 (st_cur.pgsteal_anon - st_before.pgsteal_anon) : st_cur.pgsteal_anon;
		d_pgsteal_dir = (st_cur.pgsteal_direct >= st_before.pgsteal_direct) ?
				(st_cur.pgsteal_direct - st_before.pgsteal_direct) : st_cur.pgsteal_direct;
		d_pgsteal_ksw = (st_cur.pgsteal_kswapd >= st_before.pgsteal_kswapd) ?
				(st_cur.pgsteal_kswapd - st_before.pgsteal_kswapd) : st_cur.pgsteal_kswapd;
		mis = __atomic_load_n(&g_mismatches, __ATOMIC_ACQUIRE);

		log_lock();
		write_all("SCUDO_RACE: PSI peak_some_avg10=");
		write_fixed2(peak_some_x100);
		write_all(" peak_full_avg10=");
		write_fixed2(peak_full_x100);
		write_all(" delta_some_total_us=");
		write_num(d_psi_some_us);
		write_all(" delta_full_total_us=");
		write_num(d_psi_full_us);
		write_all(" max_iter_ms=");
		write_num(__atomic_load_n(&g_max_iter_ms, __ATOMIC_RELAXED));
		write_all(" delta_pgscan_anon=");
		write_num(d_pgscan_anon);
		write_all(" delta_pgsteal_anon=");
		write_num(d_pgsteal_anon);
		write_all(" delta_pgsteal_direct=");
		write_num(d_pgsteal_dir);
		write_all(" delta_pgsteal_kswapd=");
		write_num(d_pgsteal_ksw);
		write_all(" delta_anon_finish_fail=");
		write_num(d_finish_fail);
		write_all(" delta_evictions=");
		write_num(d_evict);
		write_all(" delta_refaults=");
		write_num(d_refault);
		write_all(" delta_pswpout=");
		write_num(d_pswpout);
		write_all("\n");
		dump_file_inline("psi_memory", "/proc/pressure/memory");
		write_all("SCUDO_RACE: FINAL scudo_iters=");
		write_num(siters);
		write_all(" hot_iters=");
		write_num(hiters);
		write_all(" madvise_ok=");
		write_num(__atomic_load_n(&g_madvise_ok, __ATOMIC_RELAXED));
		write_all(" madvise_err=");
		write_num(__atomic_load_n(&g_madvise_err, __ATOMIC_RELAXED));
		write_all(" delta_evictions=");
		write_num(d_evict);
		write_all(" delta_evict_pages=");
		write_num(d_evict_pg);
		write_all(" delta_refaults=");
		write_num(d_refault);
		write_all(" delta_refault_pages=");
		write_num(d_refault_pg);
		write_all(" delta_raw_reject=");
		write_num(d_reject);
		write_all(" delta_incomp_skip=");
		write_num(d_incomp_skip);
		write_all(" delta_pswpout=");
		write_num(d_pswpout);
		write_all(" delta_pswpin=");
		write_num(d_pswpin);
		write_all(" zram_orig=");
		write_num(st_cur.zram_orig);
		write_all(" zram_max=");
		write_num(st_cur.zram_max);
		write_all(" compact_triggers=");
		write_num(__atomic_load_n(&g_compact_triggers, __ATOMIC_RELAXED));
		write_all(" delta_compact_scanned=");
		write_num(d_compact_scan);
		write_all(" delta_pgmigrate_ok=");
		write_num(d_pgmig_ok);
		write_all(" delta_pgmigrate_fail=");
		write_num(d_pgmig_fail);
		write_all(" has_memcomp=");
		write_num((u64)has_memcomp);
		write_all(" mixed_vma_probe=");
		write_num((u64)probe_ok);
		write_all(" mismatches=");
		write_num(mis);
		write_all("\n");
		dump_file_inline("memcomp_stat", "/sys/kernel/mm/memcomp/stat");
		dump_file_inline("memcomp_user_events", "/sys/kernel/mm/memcomp/user_events");
		dump_file_inline("memcomp_events", "/sys/kernel/mm/memcomp/events");
		dump_file_inline("zram0_mm_stat", "/sys/block/zram0/mm_stat");
		log_unlock();

		if (mis > 0) {
			write_all("SCUDO_RACE: VERDICT FAIL_MISMATCH\n");
			syscall6(SYS_exit_group, 10, 0, 0, 0, 0, 0);
		}
		if (!has_memcomp) {
#if SCUDO_COEXIST
			if (!probe_ok || (d_pswpout == 0 && st_cur.zram_max == 0)) {
				write_all("SCUDO_RACE: VERDICT FAIL_NO_COVERAGE (no-memcomp control needs zram0 swap activity)\n");
				syscall6(SYS_exit_group, 11, 0, 0, 0, 0, 0);
			}
#endif
			write_all("SCUDO_RACE: VERDICT PASS_NO_MEMCOMP_CONTROL\n");
			syscall6(SYS_exit_group, 0, 0, 0, 0, 0, 0);
		}
#if SCUDO_COEXIST
		if (!probe_ok || d_evict == 0 || d_refault == 0 ||
		    (d_pswpout == 0 && st_cur.zram_max == 0)) {
			write_all("SCUDO_RACE: VERDICT FAIL_NO_COVERAGE (need single-VMA mixed memcomp+zram0 probe AND ongoing evictions/refaults/zram0)\n");
			syscall6(SYS_exit_group, 11, 0, 0, 0, 0, 0);
		}
#else
		if (!probe_ok || d_evict == 0 || d_refault == 0) {
			write_all("SCUDO_RACE: VERDICT FAIL_NO_COVERAGE (need memcomp probe AND ongoing evictions/refaults)\n");
			syscall6(SYS_exit_group, 11, 0, 0, 0, 0, 0);
		}
#endif
#if SCUDO_COMPACT
		if (d_pgmig_ok == 0) {
			write_all("SCUDO_RACE: VERDICT FAIL_NO_COVERAGE (compact arm needs pgmigrate_success > 0)\n");
			syscall6(SYS_exit_group, 11, 0, 0, 0, 0, 0);
		}
#endif
		write_all("SCUDO_RACE: VERDICT PASS\n");
		syscall6(SYS_exit_group, 0, 0, 0, 0, 0, 0);
	}
	}
}

static void scudo_race_test(void)
{
	long pid, st = 0;

	setup_sys_dev_and_thp();
#if SCUDO_COEXIST
	write_all("SCUDO_RACE: arm=coexist (memcomp + zram0 swapon)\n");
	if (setup_zram_swap(SCUDO_ZRAM_MIB) != 0) {
		write_all("SCUDO_RACE: VERDICT FAIL_SETUP (zram0 swapon failed)\n");
		return;
	}
#else
	write_all("SCUDO_RACE: arm=memcomp_only (no swapon)\n");
#endif
	write_all("SCUDO_RACE: workers=");
	write_num(SCUDO_WORKERS);
	write_all(" seconds=");
	write_num(SCUDO_SECONDS);
	write_all(" pressure_mib=");
	write_num(SCUDO_PRESSURE_MIB);
	write_all("\n");

	pid = syscall6(SYS_clone, SIGCHLD, 0, 0, 0, 0, 0);
	if (pid == 0) {
		scudo_race_child();
		syscall6(SYS_exit_group, 99, 0, 0, 0, 0, 0);
	}
	if (pid < 0) {
		write_all("SCUDO_RACE: VERDICT FAIL_SETUP (fork failed)\n");
		return;
	}
	for (;;) {
		long r = syscall6(SYS_wait4, pid, (long)&st, WNOHANG, 0, 0, 0);

		if (r != 0)
			break;
		sleep_secs(2);
	}
	write_all("SCUDO_RACE: child exited status=");
	if ((st & 0x7f) == 0) {
		write_num((u64)((st >> 8) & 0xff));
		write_all("\n");
	} else {
		write_all("signal_");
		write_num((u64)(st & 0x7f));
		write_all("\nSCUDO_RACE: VERDICT FAIL_SIGNAL\n");
	}
	write_all("SCUDO_RACE: DONE\n");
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

#ifdef PRESSURE_TEST
	write_all("QEMU-BOOT: pressure mode, touching ");
	write_num(PRESSURE_MIB);
	write_all(" MiB of anonymous memory\n");
	dump_meminfo_head();
	pressure_test();
	dump_meminfo_head();
#endif

#ifdef SCUDO_RACE_TEST
	dump_meminfo_head();
	scudo_race_test();
	dump_meminfo_head();
	write_all("QEMU-BOOT: scudo_race complete, powering off guest\n");
	syscall6(SYS_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2,
		 LINUX_REBOOT_CMD_POWER_OFF, 0, 0, 0);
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
	-mno-outline-atomics -fno-asynchronous-unwind-tables -fno-unwind-tables
	-Wl,-e,_start)
if [ "${QEMU_INIT_MODE}" = "pressure" ]; then
	CFLAGS+=(-DPRESSURE_TEST -DPRESSURE_MIB="${QEMU_PRESSURE_MIB}")
elif [ "${QEMU_INIT_MODE}" = "scudo_race" ]; then
	SCUDO_COEXIST=1
	[ "${QEMU_SCUDO_ARM}" = "memcomp_only" ] && SCUDO_COEXIST=0
	SCUDO_COMPACT=0
	[ "${QEMU_SCUDO_COMPACT}" = "true" ] && SCUDO_COMPACT=1
	CFLAGS+=(
		-DSCUDO_RACE_TEST
		-DSCUDO_COEXIST="${SCUDO_COEXIST}"
		-DSCUDO_COMPACT="${SCUDO_COMPACT}"
		-DSCUDO_SECONDS="${QEMU_SCUDO_SECONDS}"
		-DSCUDO_WORKERS="${QEMU_SCUDO_WORKERS}"
		-DSCUDO_ZRAM_MIB="${QEMU_SCUDO_ZRAM_MIB}"
		-DSCUDO_PRESSURE_MIB="${QEMU_SCUDO_PRESSURE_MIB}"
		-DSCUDO_THP_STR="\"${QEMU_SCUDO_THP}\""
	)
fi
if [ "${QEMU_CHECK_ZRAM}" = "true" ]; then
	CFLAGS+=(-DCHECK_ZRAM)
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
SCUDO_VERDICT_LINE="$(grep -E 'SCUDO_RACE: VERDICT ' "${LOG}" | tail -n1 || true)"
SCUDO_PROBE_LINE="$(grep -m1 -E 'SCUDO_RACE: MIXED_VMA_PROBE ' "${LOG}" || true)"
SCUDO_PSI_LINE="$(grep -E 'SCUDO_RACE: PSI ' "${LOG}" | tail -n1 || true)"
SCUDO_FINAL_LINE="$(grep -E 'SCUDO_RACE: FINAL ' "${LOG}" | tail -n1 || true)"
SCUDO_MISMATCH_LINE="$(grep -m1 -E 'SCUDO_RACE: MISMATCH ' "${LOG}" || true)"
KERNEL_WARN_LINE="$(grep -m1 -E 'WARNING: CPU:|kernel BUG at |BUG: ' "${LOG}" || true)"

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
	if [ "${QEMU_INIT_MODE}" = "scudo_race" ]; then
		echo "scudo_race arm: ${QEMU_SCUDO_ARM} (workers=${QEMU_SCUDO_WORKERS}, seconds=${QEMU_SCUDO_SECONDS}, zram_mib=${QEMU_SCUDO_ZRAM_MIB}, pressure_mib=${QEMU_SCUDO_PRESSURE_MIB}, thp=${QEMU_SCUDO_THP})"
		echo "scudo_race verdict: ${SCUDO_VERDICT_LINE:-<incomplete/timeout>}"
		echo "scudo_race probe: ${SCUDO_PROBE_LINE:-<none>}"
		echo "scudo_race psi: ${SCUDO_PSI_LINE:-<none>}"
		echo "scudo_race final: ${SCUDO_FINAL_LINE:-<none>}"
		if [ -n "${SCUDO_MISMATCH_LINE}" ]; then
			echo "scudo_race first mismatch: ${SCUDO_MISMATCH_LINE}"
		fi
		if [ -n "${KERNEL_WARN_LINE}" ]; then
			echo "kernel warning/BUG: ${KERNEL_WARN_LINE}"
		fi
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
if [ "${QEMU_INIT_MODE}" = "scudo_race" ]; then
	report "  scudo_race: arm=${QEMU_SCUDO_ARM} verdict=${SCUDO_VERDICT_LINE:-<incomplete>}"
	if [ -n "${SCUDO_PROBE_LINE}" ]; then
		report "  ${SCUDO_PROBE_LINE}"
	fi
	if [ -n "${SCUDO_FINAL_LINE}" ]; then
		report "  ${SCUDO_FINAL_LINE}"
	fi
	if [ -n "${SCUDO_MISMATCH_LINE}" ]; then
		report "  ${SCUDO_MISMATCH_LINE}"
	fi
	if [ -n "${KERNEL_WARN_LINE}" ]; then
		report "  kernel warning/BUG: ${KERNEL_WARN_LINE}"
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
		if [ "${QEMU_INIT_MODE}" = "scudo_race" ]; then
			echo "| scudo_race arm | \`${QEMU_SCUDO_ARM}\` |"
			echo "| scudo_race verdict | \`${SCUDO_VERDICT_LINE:-incomplete}\` |"
			if [ -n "${SCUDO_PROBE_LINE}" ]; then
				echo "| scudo_race probe | \`${SCUDO_PROBE_LINE}\` |"
			fi
			if [ -n "${SCUDO_FINAL_LINE}" ]; then
				echo "| scudo_race final | \`${SCUDO_FINAL_LINE}\` |"
			fi
			if [ -n "${SCUDO_MISMATCH_LINE}" ]; then
				echo "| scudo_race mismatch | \`${SCUDO_MISMATCH_LINE}\` |"
			fi
			if [ -n "${KERNEL_WARN_LINE}" ]; then
				echo "| kernel warning/BUG | \`${KERNEL_WARN_LINE}\` |"
			fi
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
