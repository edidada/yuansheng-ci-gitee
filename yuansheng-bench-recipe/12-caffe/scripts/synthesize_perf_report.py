#!/usr/bin/env python3
"""Build a small perf-report-compatible summary when perf report crashes."""

from __future__ import annotations

from collections import Counter
from pathlib import Path
import re
import sys


# Default `perf script` output ends with: `symbol (dso)`.
SAMPLE_RE = re.compile(
    r"^\s*(?P<command>\S+)\s+\d+\s+[0-9.]+:\s+\d+\s+cpu-clock:\s+"
    r"\S+\s+(?P<symbol>.*?)\s+\((?P<dso>.*)\)\s*$"
)


def build_report(script: Path) -> str:
    counts: Counter[tuple[str, str, str]] = Counter()
    for line in script.read_text(encoding="utf-8", errors="replace").splitlines():
        match = SAMPLE_RE.match(line)
        if match:
            counts[(match.group("command"), match.group("dso"), match.group("symbol"))] += 1
    total = sum(counts.values())
    if not total:
        raise ValueError("perf script contained no parseable samples")

    rows = [
        "# Fallback report synthesized from perf script after native perf report failure.",
        "#",
        f"# Samples: {total} of event 'cpu-clock'",
        f"# Event count (approx.): {total}",
        "#",
        "# Overhead  Command          Shared Object                  Symbol",
        "# ........  ...............  .............................  ................................",
        "#",
    ]
    for (command, dso, symbol), count in sorted(counts.items(), key=lambda item: (-item[1], item[0])):
        level = "[k]" if dso == "[kernel.kallsyms]" else "[.]"
        rows.append(f"  {count / total * 100:6.2f}%  {command[:15]:15}  {dso[:29]:29}  {level} {symbol}")
    return "\n".join(rows) + "\n"


def main() -> int:
    if len(sys.argv) != 4:
        print("usage: synthesize_perf_report.py PERF_SCRIPT REPORT NO_CHILDREN", file=sys.stderr)
        return 2
    try:
        payload = build_report(Path(sys.argv[1]))
    except (OSError, ValueError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    for target in sys.argv[2:]:
        Path(target).write_text(payload, encoding="utf-8", newline="\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
