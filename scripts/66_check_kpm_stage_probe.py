#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""
Static check for the M4 KPM load stage probe.

The probe is added by patches/kernelpatch/0002-stage-panic.patch and is the only
way to bisect a KPM load that hangs the device: kp_abort_stage/kp_abort_action
make kp_load_module() return -EINTR after a numbered stage instead of hanging.
This script verifies, against the *patched* source, the invariants the probe
relies on:

  * KP_STAGE_TABLE(X) lists the nine expected stages, numbered 0..8 in order,
    and every stage mark in kp_load_module() uses the table symbol (not a raw
    number), so the log name can never disagree with the stage number;
  * every abort leaves through the cleanup label the table promises:
      out  - stages 0..2 (nothing allocated yet),
      free - stages 3..7 (mod/mod->args/mod->start released by the one shared
             cleanup site),
      exit - stage 8 (the KPM's own exit() runs first, then the image is freed);
  * stage 7 is marked before kp_loading_mod is published, stage 8 after
    kp_call_init() returned;
  * the loader keeps exactly one cleanup site, so no stage can double free or
    leak module_alloc memory;
  * the statement that follows a stage guard is indented one level, so clang's
    -Wmisleading-indentation (which the kernel builds with -Werror) cannot
    fire on code that only *looks* like it belongs to the guard;
  * with --cc, the X-macro table really expands to those nine stages (the table
    is compiled by the host compiler and the names/numbers are asserted).

Usage:
  scripts/66_check_kpm_stage_probe.py [--cc gcc] <path/to/lkm/kpm/module.c>

Exit code 0 = every check passed, 1 = a check failed (message on stderr).
"""

import argparse
import os
import re
import subprocess
import sys
import tempfile

EXPECTED = [
    ("KP_STAGE_ENTER", 0, "enter_load", "out"),
    ("KP_STAGE_ELF", 1, "elf_header_check", "out"),
    ("KP_STAGE_INFO", 2, "setup_load_info", "out"),
    ("KP_STAGE_MOVE", 3, "move_module", "free"),
    ("KP_STAGE_SET_X", 4, "set_memory_x", "free"),
    ("KP_STAGE_BTI", 5, "clear_bti_gp", "free"),
    ("KP_STAGE_ICACHE", 6, "icache_flush", "free"),
    ("KP_STAGE_INIT", 7, "before_init", "free"),
    ("KP_STAGE_RET", 8, "init_returned", "exit"),
]

TABLE_ROW = re.compile(r'X\((\w+),\s*(\d+),\s*"([^"]+)",\s*(\w+)\)')
LOAD_START = "long kp_load_module(const void *data, int len, const char *args"
LOAD_END = "long kp_unload_module(const char *name"

errors = []


def fail(message):
    errors.append(message)


def check(condition, message):
    if not condition:
        fail(message)
    return condition


def table_rows(src):
    return [(sym, int(num), name, cleanup)
            for sym, num, name, cleanup in TABLE_ROW.findall(src)]


def loader_body(src):
    start = src.find(LOAD_START)
    end = src.find(LOAD_END)
    if start < 0 or end < 0 or end <= start:
        fail("cannot locate kp_load_module() in the source")
        return "", -1
    return src[start:end], start


def check_table(rows):
    if not check(len(rows) == len(EXPECTED),
                 "KP_STAGE_TABLE has %d rows, expected %d" % (len(rows), len(EXPECTED))):
        return
    for got, want in zip(rows, EXPECTED):
        if got != want:
            fail("KP_STAGE_TABLE row %r, expected %r" % (got, want))


def check_helper(src):
    checks = [
        ('module_param_named(kp_abort_stage, kp_abort_stage, int, 0644)',
         "kp_abort_stage is not an int 0644 module parameter"),
        ('module_param_named(kp_abort_action, kp_abort_action, int, 0644)',
         "kp_abort_action is not an int 0644 module parameter"),
        ('MODULE_PARM_DESC(kp_abort_stage', "kp_abort_stage has no MODULE_PARM_DESC"),
        ('MODULE_PARM_DESC(kp_abort_action', "kp_abort_action has no MODULE_PARM_DESC"),
        ('if (n > 0 && READ_ONCE(kp_abort_stage) == n)',
         "the helper lost its 'n > 0' guard, stage 0 would become an abort point"),
        ('panic("KPLKM_STAGE_%d_%s", n, kp_stage_names[n]);',
         "the panic formatter is missing or no longer uses kp_stage_names[n]"),
        ('set_load_error(info, message);',
         "the simulated abort no longer sets the load error message"),
        ('pr_emerg(KPLKM_TAG ": aborted at stage %d (simulated)\\n", n);',
         'the "aborted at stage N (simulated)" pr_emerg line is missing'),
        ('return -EINTR;', "the simulated abort does not return -EINTR"),
        ('#define KP_STAGE_ENUM(sym, num, name, cleanup) sym = num,',
         "the stage enum is not generated from KP_STAGE_TABLE"),
        ('#define KP_STAGE_NAME(sym, num, name, cleanup) [num] = name,',
         "the stage names are not generated from KP_STAGE_TABLE"),
    ]
    for needle, message in checks:
        check(src.count(needle) == 1,
              "%s (%d occurrences of %r)" % (message, src.count(needle), needle))


def check_call_sites(body, base):
    marks = [(m.group(1), m.start()) for m in re.finditer(
        r'kp_stage_mark\((KP_STAGE_\w+),\s*info\)', body)]
    expected_syms = [row[0] for row in EXPECTED]
    if not check([sym for sym, _ in marks] == expected_syms,
                 "stage marks use %r, expected %r in this order"
                 % ([sym for sym, _ in marks], expected_syms)):
        return []

    result = []
    for sym, num, name, cleanup in EXPECTED:
        offset = body.find("kp_stage_mark(%s, info)" % sym)
        result.append((num, name, cleanup, offset + base))

    # Stage 0 is only a log line: it never aborts and must not be assigned.
    pattern0 = "\tkp_stage_mark(KP_STAGE_ENTER, info);\n"
    check(body.count(pattern0) == 1,
          "stage 0 must be a plain kp_stage_mark(KP_STAGE_ENTER, info) statement")

    for sym, num, name, cleanup in EXPECTED[1:-1]:
        if cleanup == "out":
            pattern = ("if ((rc = kp_stage_mark(%s, info)))\n\t\tgoto out;\n" % sym)
        else:
            pattern = ("if ((rc = kp_stage_mark(%s, info)))\n\t\tgoto free;\n" % sym)
        check(body.count(pattern) == 1,
              "stage %d (%s) must abort with '%s', found %d matching site(s) - "
              "a stage that frees on its own would double free or leak"
              % (num, name, pattern.strip().replace("\n", " "), body.count(pattern)))

    # Stage 8: routed through the init-failure path, never to plain cleanup.
    check("rc = kp_stage_mark(KP_STAGE_RET, info);\n\t\tif (!rc) {" in body,
          "stage 8 must be 'rc = kp_stage_mark(KP_STAGE_RET, info)' followed by "
          "'if (!rc)', i.e. an abort is reported as a failed init")
    check("logkfi(\"[%s] init ok but aborted at stage 8, try exit ...\\n\"" in body,
          "the stage 8 abort path does not log that it is unwinding through exit()")
    exit_call = body.find("kp_call_exit(mod->exit, reserved);")
    check(exit_call > 0, "the init-failure path no longer calls kp_call_exit()")
    check(exit_call > body.find("logkfi(\"[%s] init ok but aborted at stage 8"),
          "kp_call_exit() must run after the stage 8 abort log")

    # Ordering: 7 before kp_loading_mod is published, 8 after kp_call_init().
    mark7 = body.find("kp_stage_mark(KP_STAGE_INIT, info)")
    publish = body.find("WRITE_ONCE(kp_loading_mod, mod);")
    init_call = body.find("rc = kp_call_init(")
    mark8 = body.find("kp_stage_mark(KP_STAGE_RET, info)")
    check(0 < mark7 < publish,
          "stage 7 must be marked before kp_loading_mod is published "
          "(otherwise an abort frees a module that the CFI bypass still sees)")
    check(publish < init_call < mark8,
          "stage 8 must be marked after kp_call_init()")
    return result


def check_cleanup(body):
    counts = {
        "kfree(mod);": 1,
        "kvfree(mod->args)": 1,
        "kp_free_exec(mod->start)": 1,
        "kfree(": 1,
        "kvfree(": 1,
        "kp_free_exec(": 1,
    }
    for needle, want in counts.items():
        got = body.count(needle)
        check(got == want,
              "%r appears %d time(s) in kp_load_module(), expected %d - the "
              "loader must keep a single cleanup site" % (needle, got, want))
    check("\nfree:\n" in body and "\nfree1:\n" in body and "\nout:\n" in body,
          "the out/free/free1 cleanup labels are missing")
    # The three filesystems/labels must stay guarded, or a partially built
    # module would crash in the cleanup path itself.
    check("if (mod->args)\n\t\tkvfree(mod->args);" in body,
          "mod->args is freed without its NULL guard")
    check("if (mod->start)\n\t\tkp_free_exec(mod->start);" in body,
          "mod->start is freed without its NULL guard")


def check_indentation(body):
    """A stage guard is an unbraced `if`, so the statement after its `goto`
    must not sit at the body indentation: clang warns about that
    (-Wmisleading-indentation) and the LKM is built with -Werror.  The kernel
    patch fixed exactly this once: an upstream statement indented two tabs deep
    followed the new guard and the build failed."""
    lines = body.split("\n")
    guard = re.compile(r'^\tif \(\(rc = kp_stage_mark\(KP_STAGE_\w+, info\)\)\)$')
    body_line = re.compile(r'^\t\tgoto (?:free|out);$')
    for index, line in enumerate(lines):
        if not guard.match(line):
            continue
        if index + 1 >= len(lines) or not body_line.match(lines[index + 1]):
            continue
        follow = index + 2
        while follow < len(lines):
            stripped = lines[follow].strip()
            # Blank lines, whole-line comments and their continuations do not
            # take part in the misleading-indentation decision.
            if (stripped == "" or stripped.startswith("/*")
                    or stripped.startswith("*") or stripped.startswith("*/")):
                follow += 1
                continue
            break
        if follow >= len(lines):
            continue
        stripped = lines[follow].strip()
        if stripped.startswith("}") or stripped.endswith(":"):
            continue
        indent = len(lines[follow]) - len(lines[follow].lstrip("\t"))
        check(indent == 1,
              "the statement after the stage guard at %r is indented %d tab(s); "
              "clang -Wmisleading-indentation rejects that (the guard's body is "
              "indented two tabs) - found %r"
              % (lines[index].strip(), indent, stripped))


def extract_table(src):
    start = src.find("#define KP_STAGE_TABLE(X)")
    if start < 0:
        return None
    end = src.find('X(KP_STAGE_RET, 8, "init_returned", exit)', start)
    if end < 0:
        return None
    end = src.find("\n", end)
    return src[start:end + 1]


def check_cc(src, compiler):
    table = extract_table(src)
    if not check(table is not None, "cannot extract KP_STAGE_TABLE for --cc"):
        return
    names = ", ".join('"%s"' % row[2] for row in EXPECTED)
    program = table + """
#define KP_STAGE_ENUM(sym, num, name, cleanup) sym = num,
enum { KP_STAGE_TABLE(KP_STAGE_ENUM) KP_STAGE_COUNT };
#undef KP_STAGE_ENUM
static const char *const kp_stage_names[] = {
#define KP_STAGE_NAME(sym, num, name, cleanup) [num] = name,
	KP_STAGE_TABLE(KP_STAGE_NAME)
#undef KP_STAGE_NAME
};
static const char *const expected[] = { %s };
int main(void)
{
	int i;
	if (KP_STAGE_COUNT != 9) {
		printf("FAIL: KP_STAGE_COUNT = %%d, expected 9\\n", (int)KP_STAGE_COUNT);
		return 1;
	}
	if (sizeof(kp_stage_names) / sizeof(kp_stage_names[0]) != 9) {
		printf("FAIL: kp_stage_names has %%zu entries\\n",
		       sizeof(kp_stage_names) / sizeof(kp_stage_names[0]));
		return 1;
	}
	for (i = 0; i < 9; i++) {
		if (strcmp(kp_stage_names[i], expected[i])) {
			printf("FAIL: stage %%d is %%s, expected %%s\\n",
			       i, kp_stage_names[i], expected[i]);
			return 1;
		}
	}
	if (KP_STAGE_ENTER != 0 || KP_STAGE_MOVE != 3 || KP_STAGE_RET != 8) {
		printf("FAIL: enum does not match the stage numbers\\n");
		return 1;
	}
	printf("X-macro table: 9 stages, names and numbers match the check table\\n");
	return 0;
}
""" % names
    with tempfile.TemporaryDirectory() as tmp:
        cpath = os.path.join(tmp, "stage_table.c")
        exe = os.path.join(tmp, "stage_table")
        with open(cpath, "w", encoding="utf-8", newline="") as fh:
            fh.write("#include <stdio.h>\n#include <string.h>\n\n" + program)
        cc = compiler.split()
        ret = subprocess.run(cc + ["-std=gnu11", "-Wall", "-Wextra", "-Werror",
                                   "-o", exe, cpath],
                             capture_output=True, text=True)
        if ret.returncode != 0:
            fail("%s failed on the X-macro table:\n%s%s"
                 % (compiler, ret.stdout, ret.stderr))
            return
        ret = subprocess.run([exe], capture_output=True, text=True)
        if ret.returncode != 0:
            fail("%s/X-macro check failed: %s" % (compiler, ret.stdout.strip()))
        else:
            print("compiler check (%s): %s" % (compiler, ret.stdout.strip()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", help="path to the patched lkm/kpm/module.c")
    parser.add_argument("--cc", metavar="COMPILER",
                        help="also compile the X-macro table with COMPILER (e.g. gcc)")
    args = parser.parse_args()

    if not os.path.isfile(args.source):
        sys.stderr.write("error: %s does not exist\n" % args.source)
        return 1
    with open(args.source, "r", encoding="utf-8", newline="") as fh:
        src = fh.read()

    check_table(table_rows(src))
    check_helper(src)
    body, base = loader_body(src)
    marks = check_call_sites(body, base) if body else []
    if body:
        check_cleanup(body)
        check_indentation(body)
    if args.cc:
        check_cc(src, args.cc)

    if errors:
        sys.stderr.write("KPM stage probe check FAILED (%d problem(s)):\n" % len(errors))
        for message in errors:
            sys.stderr.write("  - %s\n" % message)
        return 1

    print("stage | name              | on abort | resource state")
    print("------+-------------------+----------+------------------------------------")
    resources = {
        "out": "nothing allocated yet",
        "free": "mod/mod->args/mod->start freed by the shared cleanup site",
        "exit": "KPM exit() runs first, then the shared cleanup site",
    }
    for num, name, cleanup, _ in marks:
        print("%5d | %-17s | %-8s | %s" % (num, name, cleanup, resources[cleanup]))
    print("KPM stage probe check PASSED: 9 stages, single cleanup site, "
          "abort targets out(0..2)/free(3..7)/exit(8)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
