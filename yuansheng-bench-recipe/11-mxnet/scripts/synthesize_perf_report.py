#!/usr/bin/env python3
"""Synthesize a perf-report-style table when native perf report crashes."""

from __future__ import annotations

from collections import Counter
from pathlib import Path
import re
import sys


# perf script formats vary slightly between perf versions (some include a CPU
# field such as ``[003]``). Match the stable event and instruction pointer,
# then split the final parenthesized DSO with balanced-parenthesis handling.
# A regular expression for the complete symbol cannot safely parse demangled
# C++ names such as ``operator()(int)`` or a DSO ending in ``(deleted)``.
SAMPLE_PREFIX_RE = re.compile(
    r"^\s*(?P<command>\S+)\s+.*?\bcpu-clock(?::\S*)?:\s+"
    r"(?P<ip>[0-9a-fA-F]+)\s+(?P<tail>.+?)\s*$"
)
SYMBOL_OFFSET_RE = re.compile(r"\s*\+0x[0-9a-fA-F]+$")
UNANNOTATABLE_SYMBOLS = {"[unknown]", "unknown"}


def _split_symbol_and_dso(tail: str) -> tuple[str, str] | None:
    if not tail.endswith(")"):
        return None

    depth = 0
    dso_start = -1
    for index in range(len(tail) - 1, -1, -1):
        char = tail[index]
        if char == ")":
            depth += 1
        elif char == "(":
            depth -= 1
            if depth == 0:
                dso_start = index
                break
            if depth < 0:
                return None

    if dso_start <= 0 or not tail[dso_start - 1].isspace():
        return None

    symbol = tail[:dso_start].rstrip()
    dso = tail[dso_start + 1 : -1].strip()
    if not symbol or not dso:
        return None
    return symbol, dso


def parse_sample(line: str) -> tuple[str, str, str] | None:
    match = SAMPLE_PREFIX_RE.match(line)
    if match is None:
        return None
    parsed = _split_symbol_and_dso(match.group("tail"))
    if parsed is None:
        return None
    symbol, dso = parsed
    symbol = SYMBOL_OFFSET_RE.sub("", symbol).strip()
    if not symbol or symbol in UNANNOTATABLE_SYMBOLS:
        return None
    return match.group("command"), dso, symbol


def build_report(script: Path) -> str:
    counts: Counter[tuple[str, str, str]] = Counter()
    for line in script.read_text(encoding="utf-8", errors="replace").splitlines():
        sample = parse_sample(line)
        if sample is None:
            continue
        counts[sample] += 1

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
    for (command, dso, symbol), count in sorted(
        counts.items(), key=lambda item: (-item[1], item[0])
    ):
        level = "[k]" if dso == "[kernel.kallsyms]" else "[.]"
        rows.append(
            f"  {count / total * 100:6.2f}%  {command:<15}  "
            f"{dso:<29}  {level} {symbol}"
        )
    return "\n".join(rows) + "\n"


def main() -> int:
    if len(sys.argv) != 4:
        print(
            "usage: synthesize_perf_report.py PERF_SCRIPT REPORT NO_CHILDREN",
            file=sys.stderr,
        )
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
