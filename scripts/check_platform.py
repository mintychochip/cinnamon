#!/usr/bin/env python3
"""Find Linux-only code the macOS compiler wouldn't object to.

Raw `std.os.linux` syscalls build for macOS and then do something else there,
and a /proc path or a GNU-only flag just fails at run time. src/core/platform.zig
is the place for them. Run by `zig build check-macos`. Standard library only.
"""

import re
import sys
from pathlib import Path

SRC = Path(__file__).resolve().parent.parent / "src"
PLATFORM = {"core/platform.zig", "core/platform_darwin.zig", "core/platform_windows.zig"}

# Refused on macOS as a whole, before any of it runs.
LINUX_ONLY = {"tools/vfs.bash", "tools/vfs_review.bash", "tools/vfs_review.zig", "tools/vfs_baseline.zig",
              "tools/attempts.bash", "tools/batch.bash", "tools/mcp/broker.zig", "sairen_vfs.zig", "tools/sandbox.zig"}

# Raw syscalls std has no name for: how many, and why macOS never makes them.
RAW_LINES = {"tools/sandbox.zig": (2, "launch returns first on macOS")}

# Where /proc may appear: how many lines, and why macOS never uses them.
PROC = {
    "tools/tools.zig": (1, "killTree has a macOS branch"),
    "tools/attempts.zig": (1, "vfs.run refuses macOS first"),
    "tools/term.zig": (2, "shellHasTerminal returns first on macOS"),
    "tools/delegate.bash": (2, "chosen only where /proc/self/exe exists"),
    "tools/fast/pipeline.zig": (2, "matches text in scripts"),
    "tools/fast/find.zig": (1, "declines volatile /proc tree"),
    "browser/browser_install.zig": (1, "refused on macOS"),
    "ui/image.zig": (3, "a test macOS skips"),
    "tools/memguard.zig": (1, "a test macOS skips"),
}

RAW = re.compile(r"\bos\.linux\b|std\.posix\.(system|errno|memfd_create|signalfd|prctl)\b|\bsyscall\d\b|asm volatile \(")
GNU = re.compile(
    r"\bstat (-c|--)|\brealpath -|\breadlink -[ef]|\bsed -i|\bdate -d|\bxargs -r|--reflink|\bgrep -\w*P"
    r"|\b(tail|head|mktemp|rm|du) --\w|\btimeout \d|\bflock\b|\bsetsid\b|\btac\b|\bnproc\b"
)


def main():
    problems = []
    for path in sorted(SRC.rglob("*")):
        name = path.relative_to(SRC).as_posix()
        if path.suffix not in (".zig", ".bash") or name in PLATFORM:
            continue
        shell = path.suffix == ".bash"
        proc = []
        raw = []
        for number, line in enumerate(path.read_text().splitlines(), 1):
            where = f"src/{name}:{number}"
            code = line.lstrip()
            if code.startswith("#" if shell else "//"):
                continue
            if not shell and RAW.search(line):
                raw.append(f'{where}: use @import("platform") instead: {code}')
            if name in LINUX_ONLY:
                continue
            if "/proc" in line:
                proc.append(where)
            # In Zig, shell code lives in multiline strings.
            if (shell or (code.startswith("\\\\") and name in ("tools/script.zig", "tools/lsp.zig"))) and GNU.search(line):
                problems.append(f"{where}: not in macOS's own tools: {code}")
        if len(raw) > RAW_LINES.get(name, (0, ""))[0]:
            problems += raw
        allowed = PROC.get(name, (0, ""))[0]
        if len(proc) > allowed:
            problems.append(f"{', '.join(proc)}: /proc doesn't exist on macOS; {allowed} such lines are accounted for in {Path(__file__).name}")
    for problem in problems:
        print(problem, file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
