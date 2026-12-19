#!/usr/bin/env python3
"""A RUSTC_WRAPPER that records the max RSS of every rustc call.

    RUSTC_WRAPPER=spike/rustc_peak.py SPIKE_PEAKS=peaks.csv cargo build ...

Cargo calls it as `rustc_peak.py RUSTC ARGS...`. With SPIKE_PEAKS unset it replaces itself with the real rustc.
Otherwise it runs rustc, reaps it with wait4 and appends one line

    t_start,t_end,crate_name,crate_type,max_rss_kib,exit

through one write on an O_APPEND descriptor, so parallel jobs do not interleave lines. The times come from
/proc/uptime, the clock of every other spike file. crate_name is `-` for probe calls (`-vV`, `--print`, no
`--crate-name`). crate_type is the --crate-type values joined with `+`, or `bin` when none is given.

max_rss_kib is the max RSS of the rustc process and of the children it waited for (the linker), from wait4. It is
not a memory.peak value. Standard library only.
"""

import os
import subprocess
import sys


def uptime() -> str:
    with open("/proc/uptime", encoding="ascii") as handle:
        return handle.read().split()[0]


def values(args: list[str], flag: str) -> list[str]:
    """Every value of `flag VALUE` or `flag=VALUE` in args."""
    found = []
    for index, arg in enumerate(args):
        if arg == flag and index + 1 < len(args):
            found.append(args[index + 1])
        elif arg.startswith(flag + "="):
            found.append(arg[len(flag) + 1 :])
    return found


def is_probe(args: list[str]) -> bool:
    return any(a in ("-vV", "-V", "--version") or a == "--print" or a.startswith("--print=") for a in args)


def describe(args: list[str]) -> tuple[str, str]:
    names = values(args, "--crate-name")
    types = values(args, "--crate-type")
    if is_probe(args) or not names:
        return "-", "+".join(types) if types else "-"
    return names[0], "+".join(types) if types else "bin"


def exit_code(status: int) -> int:
    if os.WIFSIGNALED(status):
        return 128 + os.WTERMSIG(status)
    return os.WEXITSTATUS(status)


def main() -> int:
    argv = sys.argv[1:]
    if not argv:
        print("usage: rustc_peak.py RUSTC [ARGS...]", file=sys.stderr)
        return 2
    peaks = os.environ.get("SPIKE_PEAKS")
    if not peaks:
        os.execvp(argv[0], argv)
    name, kind = describe(argv[1:])
    started = uptime()
    child = subprocess.Popen(argv)
    _, status, usage = os.wait4(child.pid, 0)
    child.returncode = exit_code(status)  # reaped here, so Popen must not wait again
    line = f"{started},{uptime()},{name},{kind},{usage.ru_maxrss},{child.returncode}\n"
    descriptor = os.open(peaks, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
    try:
        os.write(descriptor, line.encode("ascii", "replace"))
    finally:
        os.close(descriptor)
    return child.returncode


if __name__ == "__main__":
    sys.exit(main())
