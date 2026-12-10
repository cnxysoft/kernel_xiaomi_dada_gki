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
case "${QEMU_INIT_MODE}" in
idle | pressure | a4_a2) ;;
*) die "QEMU_INIT_MODE must be 'idle', 'pressure', or 'a4_a2', not '${QEMU_INIT_MODE}'" ;;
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
typedef unsigned long u64;
typedef unsigned int u32;
typedef unsigned char u8;

#define SYS_ioctl 29
#define SYS_write 64
#define SYS_read 63
#define SYS_openat 56
#define SYS_close 57
#define SYS_dup3 24
#define SYS_mount 40
#define SYS_mkdirat 34
#define SYS_mknodat 33
#define SYS_reboot 142
#define SYS_munmap 215
#define SYS_clone 220
#define SYS_mmap 222
#define SYS_swapon 224
#define SYS_madvise 233
#define SYS_wait4 260
#define SYS_nanosleep 101
#define SYS_exit_group 94

#define AT_FDCWD (-100)
#define NULL ((void *)0)
#define SIGCHLD 17
#define WNOHANG 1
#define O_RDONLY 0
#define O_WRONLY 1
#define O_RDWR 2
#define O_CREAT 0100
#define O_NOCTTY 0400
#define S_IFCHR 0020000
#define S_IFBLK 0060000
#define S_IRUSR 0400
#define S_IWUSR 0200
#define PROT_READ 1
#define PROT_WRITE 2
#define MAP_PRIVATE 2
#define MAP_ANONYMOUS 0x20
#define MAP_NORESERVE 0x4000
#define MADV_PAGEOUT 21
#define LOOP_SET_FD 0x4C00
#define LOOP0_DEV ((7L << 8) | 0L)
#define EEXIST 17
#define LINUX_REBOOT_MAGIC1 0xfee1deadL
#define LINUX_REBOOT_MAGIC2 0x28121969L
#define LINUX_REBOOT_CMD_POWER_OFF 0x4321fedcL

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

#ifdef A4_A2_TEST
#define A42_PAGE_SHIFT 12
#define A42_PAGE_SIZE (1UL << A42_PAGE_SHIFT)
#define A42_SWAP_IMG_SIZE (16UL * 1024UL * 1024UL)

static u8 a42_copy_buf[65536];
static char a42_file_buf[16384];

struct a42_snap {
	u64 stored_pages;
	u64 evictions;
	u64 evicted_pages;
	u64 refaults;
	u64 refault_pages;
	u64 anon_finish_fail;
	u64 incomp_marked;
	u64 incomp_changed;
	u64 incomp_skip;
	u64 pgsteal_anon;
	u64 pgscan_anon;
	u64 pgsteal_direct;
	u64 pswpout;
	u64 pswpin;
};

static long a42_read_file(const char *path, char *buf, unsigned long cap)
{
	long fd, total = 0;

	fd = syscall6(SYS_openat, AT_FDCWD, (long)path, O_RDONLY, 0, 0, 0);
	if (fd < 0)
		return -1;
	while ((unsigned long)total + 1 < cap) {
		long n = syscall6(SYS_read, fd, (long)(buf + total),
				  (long)(cap - 1 - (unsigned long)total), 0, 0, 0);
		if (n <= 0)
			break;
		total += n;
	}
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	buf[total] = 0;
	return total;
}

static long a42_write_str(const char *path, const char *s)
{
	long fd, len = 0, off = 0;

	while (s[len])
		len++;
	fd = syscall6(SYS_openat, AT_FDCWD, (long)path, O_WRONLY, 0, 0, 0);
	if (fd < 0)
		return fd;
	while (off < len) {
		long n = syscall6(SYS_write, fd, (long)(s + off), len - off, 0, 0, 0);
		if (n <= 0) {
			syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
			return n < 0 ? n : -1;
		}
		off += n;
	}
	syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
	return 0;
}

static u64 a42_lookup_u64(const char *buf, const char *key)
{
	unsigned long i, k;

	for (i = 0; buf[i]; i++) {
		if (i > 0 && buf[i - 1] != '\n')
			continue;
		for (k = 0; key[k]; k++) {
			if (buf[i + k] != key[k])
				break;
		}
		if (key[k] == 0 && (buf[i + k] == ' ' || buf[i + k] == '\t' || buf[i + k] == ':')) {
			unsigned long d = i + k;
			u64 v = 0;

			while (buf[d] == ' ' || buf[d] == '\t' || buf[d] == ':')
				d++;
			while (buf[d] >= '0' && buf[d] <= '9') {
				v = v * 10 + (u64)(buf[d] - '0');
				d++;
			}
			return v;
		}
	}
	return 0;
}

static u64 a42_read_first_u64(const char *path)
{
	char b[128];
	unsigned long i = 0;
	u64 v = 0;

	if (a42_read_file(path, b, sizeof(b)) < 0)
		return 0;
	while (b[i] && (b[i] < '0' || b[i] > '9'))
		i++;
	while (b[i] >= '0' && b[i] <= '9') {
		v = v * 10 + (u64)(b[i] - '0');
		i++;
	}
	return v;
}

static void a42_take_snap(struct a42_snap *s)
{
	memset(s, 0, sizeof(*s));
	s->stored_pages = a42_read_first_u64("/sys/kernel/mm/memcomp/stat") >> A42_PAGE_SHIFT;
	if (a42_read_file("/sys/kernel/mm/memcomp/user_events", a42_file_buf, sizeof(a42_file_buf)) > 0) {
		s->evictions = a42_lookup_u64(a42_file_buf, "evictions");
		s->evicted_pages = a42_lookup_u64(a42_file_buf, "evicted_pages");
		s->refaults = a42_lookup_u64(a42_file_buf, "refaults");
		s->refault_pages = a42_lookup_u64(a42_file_buf, "refault_pages");
	}
	if (a42_read_file("/sys/kernel/mm/memcomp/events", a42_file_buf, sizeof(a42_file_buf)) > 0) {
		s->anon_finish_fail = a42_lookup_u64(a42_file_buf, "anon_finish_fail_pages");
		s->incomp_marked = a42_lookup_u64(a42_file_buf, "incompressible_marked_pages");
		s->incomp_changed = a42_lookup_u64(a42_file_buf, "incompressible_changed_pages");
		s->incomp_skip = a42_lookup_u64(a42_file_buf, "incompressible_folio_skip_pages");
	}
	if (a42_read_file("/proc/vmstat", a42_file_buf, sizeof(a42_file_buf)) > 0) {
		s->pgsteal_anon = a42_lookup_u64(a42_file_buf, "pgsteal_anon");
		s->pgscan_anon = a42_lookup_u64(a42_file_buf, "pgscan_anon");
		s->pgsteal_direct = a42_lookup_u64(a42_file_buf, "pgsteal_direct");
		s->pswpout = a42_lookup_u64(a42_file_buf, "pswpout");
		s->pswpin = a42_lookup_u64(a42_file_buf, "pswpin");
	}
}

static u64 a42_diff(u64 b, u64 a)
{
	return (b >= a) ? (b - a) : 0;
}

static u64 a42_mix64(u64 x)
{
	x ^= x >> 30;
	x *= 0xbf58476d1ce4e5b9UL;
	x ^= x >> 27;
	x *= 0x94d049bb133111ebUL;
	x ^= x >> 31;
	return x;
}

static void a42_fill_comp(u8 *pg, u64 idx)
{
	u8 t[64];
	u64 w = a42_mix64(idx + 0x2468UL);
	unsigned long off;
	int i;

	for (i = 0; i < 64; i += 8) {
		w = a42_mix64(w);
		t[i + 0] = (u8)(w);
		t[i + 1] = (u8)(w >> 8);
		t[i + 2] = (u8)(w >> 16);
		t[i + 3] = (u8)(w >> 24);
		t[i + 4] = (u8)(w >> 32);
		t[i + 5] = (u8)(w >> 40);
		t[i + 6] = (u8)(w >> 48);
		t[i + 7] = (u8)(w >> 56);
	}
	for (off = 0; off < A42_PAGE_SIZE; off += 64)
		memcpy(pg + off, t, 64);
}

static int a42_verify_comp(const volatile u8 *pg, u64 idx)
{
	u8 t[64];
	u64 w = a42_mix64(idx + 0x2468UL);
	unsigned long off;
	int i;

	for (i = 0; i < 64; i += 8) {
		w = a42_mix64(w);
		t[i + 0] = (u8)(w);
		t[i + 1] = (u8)(w >> 8);
		t[i + 2] = (u8)(w >> 16);
		t[i + 3] = (u8)(w >> 24);
		t[i + 4] = (u8)(w >> 32);
		t[i + 5] = (u8)(w >> 40);
		t[i + 6] = (u8)(w >> 48);
		t[i + 7] = (u8)(w >> 56);
	}
	for (off = 0; off < A42_PAGE_SIZE; off++) {
		if (pg[off] != t[off & 63])
			return 0;
	}
	return 1;
}

static void a42_fill_incomp(u8 *pg, u64 idx)
{
	u64 s = a42_mix64(idx ^ 0x9e3779b97f4a7c15UL);
	u64 *p = (u64 *)pg;
	unsigned long i;

	for (i = 0; i < A42_PAGE_SIZE / 8; i++) {
		s ^= s >> 12;
		s ^= s << 25;
		s ^= s >> 27;
		p[i] = s * 0x2545f4914f6cdd1dUL;
	}
}

static void a42_case_a4_madvise(void)
{
	const unsigned long npages = 1024;
	const unsigned long sz = npages * A42_PAGE_SIZE;
	struct a42_snap s0, s1, s2;
	long m, rc;
	u8 *base;
	unsigned long i, bad = 0;

	m = syscall6(SYS_mmap, 0, (long)sz, PROT_READ | PROT_WRITE,
		     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (m < 0) {
		write_all("A4_A2: CASE=a4_madvise ERROR mmap\n");
		return;
	}
	base = (u8 *)m;
	for (i = 0; i < npages; i++)
		a42_fill_comp(base + i * A42_PAGE_SIZE, i);

	a42_take_snap(&s0);
	rc = syscall6(SYS_madvise, (long)base, (long)sz, MADV_PAGEOUT, 0, 0, 0);
	sleep_secs(1);
	a42_take_snap(&s1);

	for (i = 0; i < npages; i++) {
		if (!a42_verify_comp(base + i * A42_PAGE_SIZE, i))
			bad++;
	}
	a42_take_snap(&s2);
	syscall6(SYS_munmap, (long)base, (long)sz, 0, 0, 0, 0);

	write_all("A4_A2: CASE=a4_madvise madvise_rc=");
	write_num((unsigned long)(rc < 0 ? -rc : rc));
	write_all(" stored_delta=");
	write_num(a42_diff(s1.stored_pages, s0.stored_pages));
	write_all(" evictions_delta=");
	write_num(a42_diff(s1.evictions, s0.evictions));
	write_all(" evicted_pages_delta=");
	write_num(a42_diff(s1.evicted_pages, s0.evicted_pages));
	write_all(" refaults_delta=");
	write_num(a42_diff(s2.refaults, s1.refaults));
	write_all(" pswpout_delta=");
	write_num(a42_diff(s1.pswpout, s0.pswpout));
	write_all(" anon_finish_fail_delta=");
	write_num(a42_diff(s1.anon_finish_fail, s0.anon_finish_fail));
	write_all(" mismatch=");
	write_num(bad);
	write_all("\n");
}

static void a42_case_a4_memcg(void)
{
	struct a42_snap s0, s1;
	long mrc, scrc, mmrc, pid, st = 0;

	syscall6(SYS_mkdirat, AT_FDCWD, (long)"/sys/fs", 0755, 0, 0, 0);
	syscall6(SYS_mkdirat, AT_FDCWD, (long)"/sys/fs/cgroup", 0755, 0, 0, 0);
	mrc = syscall6(SYS_mount, (long)"cgroup2", (long)"/sys/fs/cgroup",
		       (long)"cgroup2", 0, 0, 0);
	scrc = a42_write_str("/sys/fs/cgroup/cgroup.subtree_control", "+memory\n");
	syscall6(SYS_mkdirat, AT_FDCWD, (long)"/sys/fs/cgroup/t", 0755, 0, 0, 0);
	mmrc = a42_write_str("/sys/fs/cgroup/t/memory.max", "16777216\n");
	write_all("A4_A2: MEMCG_SETUP mount_rc=");
	write_num((unsigned long)(mrc < 0 ? -mrc : mrc));
	write_all(" subtree_rc=");
	write_num((unsigned long)(scrc < 0 ? -scrc : scrc));
	write_all(" max_rc=");
	write_num((unsigned long)(mmrc < 0 ? -mmrc : mmrc));
	write_all("\n");
	if (mmrc < 0)
		return;

	a42_take_snap(&s0);
	pid = syscall6(SYS_clone, SIGCHLD, 0, 0, 0, 0, 0);
	if (pid == 0) {
		const unsigned long npages = 8192; /* 32 MiB inside 16 MiB memcg */
		const unsigned long sz = npages * A42_PAGE_SIZE;
		long m;
		u8 *base;
		unsigned long i, bad = 0;

		if (a42_write_str("/sys/fs/cgroup/t/cgroup.procs", "0\n") < 0)
			syscall6(SYS_exit_group, 2, 0, 0, 0, 0, 0);
		m = syscall6(SYS_mmap, 0, (long)sz, PROT_READ | PROT_WRITE,
			     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
		if (m < 0)
			syscall6(SYS_exit_group, 3, 0, 0, 0, 0, 0);
		base = (u8 *)m;
		for (i = 0; i < npages; i++)
			a42_fill_comp(base + i * A42_PAGE_SIZE, i + 10000UL);
		for (i = 0; i < npages; i++) {
			if (!a42_verify_comp(base + i * A42_PAGE_SIZE, i + 10000UL))
				bad++;
		}
		syscall6(SYS_exit_group, bad ? 4 : 0, 0, 0, 0, 0, 0);
	}
	for (;;) {
		long r = syscall6(SYS_wait4, pid, (long)&st, WNOHANG, 0, 0, 0);
		if (r != 0)
			break;
		sleep_secs(1);
	}
	a42_take_snap(&s1);

	write_all("A4_A2: CASE=a4_memcg_reclaim child_st=");
	write_num((unsigned long)((st & 0x7f) == 0 ? ((st >> 8) & 0xff) : (128 + (st & 0x7f))));
	write_all(" evictions_delta=");
	write_num(a42_diff(s1.evictions, s0.evictions));
	write_all(" evicted_pages_delta=");
	write_num(a42_diff(s1.evicted_pages, s0.evicted_pages));
	write_all(" refaults_delta=");
	write_num(a42_diff(s1.refaults, s0.refaults));
	write_all(" pswpout_delta=");
	write_num(a42_diff(s1.pswpout, s0.pswpout));
	write_all(" pgscan_anon_delta=");
	write_num(a42_diff(s1.pgscan_anon, s0.pgscan_anon));
	write_all(" pgsteal_anon_delta=");
	write_num(a42_diff(s1.pgsteal_anon, s0.pgsteal_anon));
	write_all(" pgsteal_direct_delta=");
	write_num(a42_diff(s1.pgsteal_direct, s0.pgsteal_direct));
	write_all(" anon_finish_fail_delta=");
	write_num(a42_diff(s1.anon_finish_fail, s0.anon_finish_fail));
	write_all("\n");
}

static int a42_setup_loop_swap(void)
{
	long sfd, dfd, lfd, ifd, ret;

	syscall6(SYS_mkdirat, AT_FDCWD, (long)"/qsw", 0755, 0, 0, 0);
	ret = syscall6(SYS_mount, (long)"tmpfs", (long)"/qsw", (long)"tmpfs",
		       0, (long)"size=32m", 0);
	if (ret != 0)
		return -1;
	sfd = syscall6(SYS_openat, AT_FDCWD, (long)"/swap.img", O_RDONLY, 0, 0, 0);
	if (sfd < 0)
		return -2;
	dfd = syscall6(SYS_openat, AT_FDCWD, (long)"/qsw/swap.img", O_RDWR | O_CREAT, 0600, 0, 0);
	if (dfd < 0)
		return -3;
	for (;;) {
		long n = syscall6(SYS_read, sfd, (long)a42_copy_buf, (long)sizeof(a42_copy_buf), 0, 0, 0);
		long off = 0;

		if (n <= 0)
			break;
		while (off < n) {
			long w = syscall6(SYS_write, dfd, (long)(a42_copy_buf + off), n - off, 0, 0, 0);
			if (w <= 0)
				return -4;
			off += w;
		}
	}
	syscall6(SYS_close, sfd, 0, 0, 0, 0, 0);
	syscall6(SYS_close, dfd, 0, 0, 0, 0, 0);

	ret = syscall6(SYS_mknodat, AT_FDCWD, (long)"/dev/loop0", S_IFBLK | 0600, LOOP0_DEV, 0, 0);
	if (ret < 0 && ret != -EEXIST)
		return -5;
	lfd = syscall6(SYS_openat, AT_FDCWD, (long)"/dev/loop0", O_RDWR, 0, 0, 0);
	if (lfd < 0)
		return -6;
	ifd = syscall6(SYS_openat, AT_FDCWD, (long)"/qsw/swap.img", O_RDWR, 0, 0, 0);
	if (ifd < 0)
		return -7;
	ret = syscall6(SYS_ioctl, lfd, LOOP_SET_FD, ifd, 0, 0, 0);
	syscall6(SYS_close, ifd, 0, 0, 0, 0, 0);
	syscall6(SYS_close, lfd, 0, 0, 0, 0, 0);
	if (ret != 0)
		return -8;
	ret = syscall6(SYS_swapon, (long)"/dev/loop0", 0, 0, 0, 0, 0);
	if (ret != 0)
		return -9;
	return 0;
}

static void a42_case_a2_dirty_swapcache(void)
{
	const unsigned long npages = 512;
	const unsigned long sz = npages * A42_PAGE_SIZE;
	struct a42_snap s0, s1, s2, s3;
	long swrc, m;
	u8 *base;
	unsigned long i, bad = 0;
	u64 acc = 0;

	swrc = a42_setup_loop_swap();
	write_all("A4_A2: A2_SWAP_SETUP rc=");
	write_num((unsigned long)(swrc < 0 ? -swrc : swrc));
	write_all("\n");
	if (swrc != 0)
		return;

	m = syscall6(SYS_mmap, 0, (long)sz, PROT_READ | PROT_WRITE,
		     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (m < 0) {
		write_all("A4_A2: CASE=a2_dirty_swapcache ERROR mmap\n");
		return;
	}
	base = (u8 *)m;
	for (i = 0; i < npages; i++)
		a42_fill_incomp(base + i * A42_PAGE_SIZE, i);

	/* Pass 1 marks incompressible; pass 2 falls back via 0007 to /dev/loop0 swap. */
	a42_take_snap(&s0);
	syscall6(SYS_madvise, (long)base, (long)sz, MADV_PAGEOUT, 0, 0, 0);
	sleep_secs(1);
	syscall6(SYS_madvise, (long)base, (long)sz, MADV_PAGEOUT, 0, 0, 0);
	sleep_secs(1);
	a42_take_snap(&s1);

	write_all("A4_A2: A2_SEED pswpout_delta=");
	write_num(a42_diff(s1.pswpout, s0.pswpout));
	write_all(" stored_delta=");
	write_num(a42_diff(s1.stored_pages, s0.stored_pages));
	write_all(" incomp_marked_delta=");
	write_num(a42_diff(s1.incomp_marked, s0.incomp_marked));
	write_all(" incomp_skip_delta=");
	write_num(a42_diff(s1.incomp_skip, s0.incomp_skip));
	write_all("\n");

	/* Read-fault first: on non-SWP_SYNCHRONOUS_IO /dev/loop0, do_swap_page()
	 * brings every page into swapcache and maps the exclusive PTE writable
	 * WITHOUT calling folio_free_swap(). */
	for (i = 0; i < npages; i++)
		acc += ((const volatile u8 *)base)[i * A42_PAGE_SIZE];
	if (acc == 0xdeadbeefUL)
		write_all("");

	/* Now overwrite every page with compressible data: PTE becomes dirty
	 * while folio_test_swapcache(folio) remains true! */
	for (i = 0; i < npages; i++)
		a42_fill_comp(base + i * A42_PAGE_SIZE, i + 50000UL);

	a42_take_snap(&s1);
	syscall6(SYS_madvise, (long)base, (long)sz, MADV_PAGEOUT, 0, 0, 0);
	sleep_secs(1);
	a42_take_snap(&s2);

	for (i = 0; i < npages; i++) {
		if (!a42_verify_comp(base + i * A42_PAGE_SIZE, i + 50000UL))
			bad++;
	}
	a42_take_snap(&s3);
	syscall6(SYS_munmap, (long)base, (long)sz, 0, 0, 0, 0);

	write_all("A4_A2: CASE=a2_dirty_swapcache stored_delta=");
	write_num(a42_diff(s2.stored_pages, s1.stored_pages));
	write_all(" evictions_delta=");
	write_num(a42_diff(s2.evictions, s1.evictions));
	write_all(" refaults_delta=");
	write_num(a42_diff(s3.refaults, s2.refaults));
	write_all(" pswpout_delta=");
	write_num(a42_diff(s2.pswpout, s1.pswpout));
	write_all(" incomp_changed_delta=");
	write_num(a42_diff(s2.incomp_changed, s1.incomp_changed));
	write_all(" anon_finish_fail_delta=");
	write_num(a42_diff(s2.anon_finish_fail, s1.anon_finish_fail));
	write_all(" mismatch=");
	write_num(bad);
	write_all("\n");
}

static void a4_a2_test(void)
{
	syscall6(SYS_mkdirat, AT_FDCWD, (long)"/sys", 0755, 0, 0, 0);
	syscall6(SYS_mount, (long)"sysfs", (long)"/sys", (long)"sysfs", 0, 0, 0);
	a42_write_str("/sys/kernel/mm/transparent_hugepage/enabled", "never\n");
	a42_write_str("/sys/kernel/mm/transparent_hugepage/shmem_enabled", "never\n");

	write_all("A4_A2: start (a4_madvise + a4_memcg_reclaim + a2_dirty_swapcache)\n");
	a42_case_a4_madvise();
	a42_case_a4_memcg();
	a42_case_a2_dirty_swapcache();
	write_all("A4_A2: DONE\n");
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

#ifdef A4_A2_TEST
	dump_meminfo_head();
	a4_a2_test();
	dump_meminfo_head();
	write_all("QEMU-BOOT: a4_a2 complete, powering off guest\n");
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
elif [ "${QEMU_INIT_MODE}" = "a4_a2" ]; then
	CFLAGS+=(-DA4_A2_TEST)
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
if [ "${QEMU_INIT_MODE}" = "a4_a2" ]; then
	MKSWAP_BIN="$(command -v mkswap || command -v /sbin/mkswap || command -v /usr/sbin/mkswap || true)"
	if [ -z "${MKSWAP_BIN}" ]; then
		die "mkswap not found - install util-linux to build the swap image for a4_a2"
	fi
	truncate -s 16M "${ROOTFS}/swap.img"
	"${MKSWAP_BIN}" -q "${ROOTFS}/swap.img" \
		|| die "mkswap failed on ${ROOTFS}/swap.img"
	log "swap image for a4_a2: $(stat -c %s "${ROOTFS}/swap.img") bytes"
fi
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
	if [ "${QEMU_INIT_MODE}" = "a4_a2" ]; then
		echo "a4_a2 lines:"
		grep -E 'A4_A2:' "${LOG}" || true
		KERNEL_WARN_LINE="$(grep -m1 -E 'WARNING: CPU:|kernel BUG at |BUG: ' "${LOG}" || true)"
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
