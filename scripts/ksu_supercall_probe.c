/*
 * A freestanding aarch64 probe for the KernelSU supercall of this kernel.
 *
 * It talks to the kernel the same way the SukiSU-Nova manager does:
 *   reboot(0xDEADBEEF, 0xCAFEBABE, 0, &fd)  ->  installs the ksu driver fd
 *   ioctl(fd, KSU_IOCTL_*)                   ->  the supercall commands
 *
 * It needs no libc and no linker script, only svc #0, so it can be built
 * with the same clang the kernel is built with and pushed to the device
 * as a single static binary.
 *
 * Build (any clang with an aarch64 target works, e.g. the CI toolchain):
 *   clang --target=aarch64-linux-android -O2 -fno-stack-protector \
 *         -ffreestanding -nostdlib -static -fuse-ld=lld \
 *         scripts/ksu_supercall_probe.c -o ksu_probe
 *
 * Run on the device (as root, so that the manager-only commands are
 * allowed - the permission check is manager_or_root):
 *   adb push ksu_probe /data/local/tmp/
 *   adb shell su -c 'chmod 755 /data/local/tmp/ksu_probe'
 *   adb shell su -c '/data/local/tmp/ksu_probe'
 *
 * What the output means:
 *   fd=<n>                 the supercall fd was installed
 *   info.uapi_version=6    the kernel speaks UAPI 6 (the manager's ksud
 *                          compares the version for *equality*)
 *   ext_abi.api_version=2  the SukiSU-Nova extension ABI answers
 *   enum.desc.name=KPM     the KPM handler is registered
 *   ext_kpm_num_result=-95 the KPM call reached the implementation and
 *                          KernelPatch (KP) is not installed on the device
 *   manager_appid=10136    the manager (com.sukisu.nova) is crowned; 4294967295
 *                          means -1, i.e. the kernel did not crown it
 */
#include <stdint.h>

#define __NR_ioctl   29
#define __NR_write   64
#define __NR_exit    93
#define __NR_reboot  142

#define KSU_IOCTL_GET_INFO          0x80104B02u /* _IOR('K', 2, struct ksu_get_info_cmd) */
#define KSU_IOCTL_GET_MANAGER_APPID 0x80004B0Au /* _IOC(READ,'K',10,0) */
#define KSU_IOCTL_EXTENSION         0xC0204B2Cu /* _IOC(RW,'K',300,32) */
#define KSU_IOCTL_KPM               0xC0004BC8u /* _IOC(RW,'K',200,0) */
#define KSU_IOCTL_LOOKUP_SYMBOLS    0x40184B16u /* _IOW('K',22,24) */

#define EXT_ABI   5u
#define EXT_ENUM  6u
#define EXT_IO    3u
#define EXT_GET   1u
#define EXT_KPM   0u
#define PROBE_ID  0xFFFFFFFFu

#define KPM_NUM 3u

struct ksu_get_info_cmd {
	uint32_t version, flags, features, uapi_version;
};

struct ksu_extension_cmd {
	uint32_t id, op, supported, api_version;
	uint64_t value, user_ptr;
};

struct ksu_extension_desc {
	uint32_t id, caps, min_api_version, forced;
	char name[32];
};

struct ksu_kpm_cmd {
	uint64_t control_code, arg1, arg2, result_code;
};

struct ksu_lookup_symbols_cmd {
	uint64_t names, addrs;
	uint32_t count, flags;
};

static inline long sc(long n, long a0, long a1, long a2, long a3, long a4, long a5)
{
	register long x8 __asm__("x8") = n;
	register long x0 __asm__("x0") = a0;
	register long x1 __asm__("x1") = a1;
	register long x2 __asm__("x2") = a2;
	register long x3 __asm__("x3") = a3;
	register long x4 __asm__("x4") = a4;
	register long x5 __asm__("x5") = a5;
	__asm__ volatile("svc 0"
			 : "+r"(x0)
			 : "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5), "r"(x8)
			 : "memory", "cc");
	return x0;
}

static void wr(const char *s, unsigned long n)
{
	sc(__NR_write, 1, (long)s, (long)n, 0, 0, 0);
}

static void *memset(void *d, int c, unsigned long n)
{
	unsigned char *p = (unsigned char *)d;
	while (n--)
		*p++ = (unsigned char)c;
	return d;
}

static void puts_(const char *s)
{
	unsigned long n = 0;
	while (s[n])
		n++;
	wr(s, n);
}

static void putu(unsigned long v)
{
	char buf[24];
	int i = 23;
	buf[i--] = 0;
	if (!v) {
		buf[i--] = '0';
	} else {
		while (v) {
			buf[i--] = (char)('0' + (v % 10));
			v /= 10;
		}
	}
	wr(&buf[i + 1], (unsigned long)(23 - i));
}

static void puthex(unsigned long v)
{
	static const char d[] = "0123456789abcdef";
	char buf[20];
	int i = 19;
	buf[i--] = 0;
	if (!v) {
		buf[i--] = '0';
	} else {
		while (v) {
			buf[i--] = d[v & 0xf];
			v >>= 4;
		}
	}
	wr("0x", 2);
	wr(&buf[i + 1], (unsigned long)(19 - i));
}

static void line(const char *k, long v)
{
	puts_(k);
	puts_("=");
	if (v < 0) {
		puts_("-");
		putu((unsigned long)(-v));
	} else {
		putu((unsigned long)v);
	}
	puts_("\n");
}

void main(void)
{
	int fd = -1;
	long r;

	struct ksu_get_info_cmd info;
	struct ksu_extension_cmd ec;
	struct ksu_extension_desc desc;
	struct ksu_kpm_cmd kpm;
	struct ksu_lookup_symbols_cmd ls;
	uint64_t addr;
	char symname[] = "do_kpm";
	int result = 0;

	puts_("=== KernelSU supercall probe ===\n");

	/* 1. ask the kernel for the driver fd */
	r = sc(__NR_reboot, 0xDEADBEEF, 0xCAFEBABE, 0, (long)&fd, 0, 0);
	line("reboot_magic_ret", r);
	line("fd", fd);
	if (r != 0 || fd < 0) {
		puts_("FATAL: no driver fd\n");
		goto out;
	}

	/* 2. the UAPI version the manager compares exactly */
	memset(&info, 0, sizeof(info));
	r = sc(__NR_ioctl, fd, KSU_IOCTL_GET_INFO, (long)&info, 0, 0, 0);
	line("get_info_ret", r);
	puts_("info.version=");
	putu(info.version);
	puts_(" info.flags=");
	putu(info.flags);
	puts_(" info.features=");
	putu(info.features);
	puts_(" info.uapi_version=");
	putu(info.uapi_version);
	puts_("\n");

	/* 3. the extension ABI probe */
	memset(&ec, 0, sizeof(ec));
	ec.id = PROBE_ID;
	ec.op = EXT_ABI;
	r = sc(__NR_ioctl, fd, KSU_IOCTL_EXTENSION, (long)&ec, 0, 0, 0);
	line("ext_abi_ret", r);
	puts_("ext_abi.supported=");
	putu(ec.supported);
	puts_(" ext_abi.api_version=");
	putu(ec.api_version);
	puts_("\n");

	/* 4. enumerate the handlers: the KPM one must be there */
	memset(&ec, 0, sizeof(ec));
	memset(&desc, 0, sizeof(desc));
	ec.id = PROBE_ID;
	ec.op = EXT_ENUM;
	ec.value = 0;
	ec.user_ptr = (uint64_t)(long)&desc;
	r = sc(__NR_ioctl, fd, KSU_IOCTL_EXTENSION, (long)&ec, 0, 0, 0);
	line("ext_enum_ret", r);
	puts_("enum.desc.id=");
	putu(desc.id);
	puts_(" enum.desc.name=");
	puts_(desc.name);
	puts_(" enum.desc.caps=");
	putu(desc.caps);
	puts_(" enum.cmd.id=");
	putu(ec.id);
	puts_(" enum.cmd.api_version=");
	putu(ec.api_version);
	puts_("\n");

	/* 5. a real KPM operation through the extension ioctl */
	memset(&ec, 0, sizeof(ec));
	memset(&kpm, 0, sizeof(kpm));
	ec.id = EXT_KPM;
	ec.op = EXT_IO;
	ec.user_ptr = (uint64_t)(long)&kpm;
	kpm.control_code = KPM_NUM;
	kpm.result_code = (uint64_t)(long)&result;
	r = sc(__NR_ioctl, fd, KSU_IOCTL_EXTENSION, (long)&ec, 0, 0, 0);
	line("ext_kpm_num_ret", r);
	line("ext_kpm_num_result", result);

	/* 6. the legacy KPM ioctl must reach the same implementation */
	memset(&kpm, 0, sizeof(kpm));
	kpm.control_code = KPM_NUM;
	kpm.result_code = (uint64_t)(long)&result;
	result = 0;
	r = sc(__NR_ioctl, fd, KSU_IOCTL_KPM, (long)&kpm, 0, 0, 0);
	line("legacy_kpm_num_ret", r);
	line("legacy_kpm_num_result", result);

	/* 7. the symbol resolver must find the KPM entry point */
	memset(&ls, 0, sizeof(ls));
	{
		static char *names[1];
		names[0] = symname;
		ls.names = (uint64_t)(long)names;
	}
	ls.addrs = (uint64_t)(long)&addr;
	ls.count = 1;
	ls.flags = 0;
	r = sc(__NR_ioctl, fd, KSU_IOCTL_LOOKUP_SYMBOLS, (long)&ls, 0, 0, 0);
	line("lookup_ret", r);
	puts_("lookup_addr=");
	puthex(addr);
	puts_("\n");

	/* 8. the KPM handler must report itself as supported */
	memset(&ec, 0, sizeof(ec));
	memset(&kpm, 0, sizeof(kpm));
	ec.id = EXT_KPM;
	ec.op = EXT_GET;
	ec.user_ptr = (uint64_t)(long)&kpm;
	r = sc(__NR_ioctl, fd, KSU_IOCTL_EXTENSION, (long)&ec, 0, 0, 0);
	line("ext_kpm_get_ret", r);
	puts_("ext_kpm_get.supported=");
	putu(ec.supported);
	puts_("\n");

	/* 9. which app is the crowned manager */
	{
		uint32_t appid = 0;
		r = sc(__NR_ioctl, fd, KSU_IOCTL_GET_MANAGER_APPID, (long)&appid, 0, 0, 0);
		line("manager_appid_ret", r);
		puts_("manager_appid=");
		putu(appid);
		puts_("\n");
	}

out:
	puts_("=== done ===\n");
	sc(__NR_exit, 0, 0, 0, 0, 0, 0);
}

void _start(void)
{
	main();
	sc(__NR_exit, 0, 0, 0, 0, 0, 0);
	__builtin_unreachable();
}
