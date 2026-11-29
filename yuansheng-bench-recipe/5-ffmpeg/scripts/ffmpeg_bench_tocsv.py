#!/usr/bin/env python3
"""Parse FFmpeg benchmark output and consolidate the recipe result CSV.

Three sub-commands are used by profile_ffmpeg_bench.sh:

``benchmark``  parse the ``-benchmark`` block printed by the official ffmpeg CLI
               plus the final ``frame=`` progress line into a key=value summary.
``checkasm``   parse ``checkasm --bench`` output into a per-function CSV and a
               key=value summary (cycles per call, C vs SIMD ratio).
``csv``        merge the per-case landscape files into the consolidated
               ``TestName,PerformanceName,PerformanceValue`` CSV.
"""

from __future__ import annotations

import argparse
import csv
import math
import re
from collections import OrderedDict
from pathlib import Path


LANDSCAPE_RE = re.compile(
    r'"landscape"\s*:\s*"basic_software"\s*:\s*"([^"]+)"\s*:\s*"([^"]+)"\s*:\s*(.+)$'
)
CASE_RE = re.compile(r"^[A-Za-z0-9_.-]+$")
KIND_VALUES = ("sample", "audio", "raw", "checkasm")

# "bench: utime=1.234s stime=0.567s rtime=1.890s" and "bench: maxrss=12345kB"
BENCH_TIME_RE = re.compile(
    r"bench:\s*utime=(?P<utime>[0-9.]+)s\s+stime=(?P<stime>[0-9.]+)s\s+rtime=(?P<rtime>[0-9.]+)s"
)
BENCH_MAXRSS_RE = re.compile(r"bench:\s*maxrss=(?P<maxrss>[0-9]+)\s*[kK]i?B")
FRAME_RE = re.compile(r"frame=\s*(?P<frames>[0-9]+)")
FPS_RE = re.compile(r"\bfps=\s*(?P<fps>[0-9.]+)")

# checkasm prints "<function>_<cpu suffix>:   <cycles>" in its default format and
# "<function>,<suffix>,<cycles>,<stddev>,<ns>" with --csv.  The suffixes come
# from the cpuflags table in tests/checkasm/checkasm.c; "c" is the reference.
CHECKASM_SUFFIXES = {
    "c",
    # RISC-V
    "rvi", "misaligned", "rvb_b", "rvb", "rvv_i32", "rvv_f32", "rvv_i64",
    "rvv_f64", "rv_zvbb",
    # AArch64 / ARM
    "armv8", "neon", "dotprod", "i8mm", "sve", "sve2", "sme", "sme_i16i64",
    "sme2", "crc", "pmull_eor3", "armv5te", "armv6", "armv6t2", "vfp",
    "vfp_vm", "vfp3",
}
CHECKASM_PRETTY_RE = re.compile(
    r"^\s*(?P<token>[A-Za-z0-9_.]+):\s+(?P<cycles>[0-9]+(?:\.[0-9]+)?)\b"
)
CHECKASM_CSV_RE = re.compile(
    r"^(?P<name>[A-Za-z0-9_.]+),(?P<suffix>[A-Za-z0-9_]+),(?P<cycles>[0-9]+(?:\.[0-9]+)?),"
)


def safe_name(value: str) -> str:
    return re.sub(r"[^A-Za-z0-9_.-]", "_", value)


def load_cases(path: Path) -> list[str]:
    """Return the case labels of a recipe case list, validating the schema."""
    cases: list[str] = []
    for line_number, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        parts = line.split("|")
        if len(parts) < 4:
            raise ValueError(f"{path}:{line_number}: expected <case>|<kind>|<input>|<count>[|args]")
        case, kind, _, count = (part.strip() for part in parts[:4])
        if not CASE_RE.fullmatch(case):
            raise ValueError(f"{path}:{line_number}: invalid case name: {case}")
        if kind not in KIND_VALUES:
            raise ValueError(f"{path}:{line_number}: invalid kind: {kind}")
        if not count.isdigit() or int(count) <= 0:
            raise ValueError(f"{path}:{line_number}: count must be a positive integer: {count}")
        if case in cases:
            raise ValueError(f"{path}:{line_number}: duplicate case name: {case}")
        cases.append(case)
    return cases


def write_summary(path: Path, summary: dict[str, object]) -> None:
    path.write_text(
        "\n".join(f"{key}={value}" for key, value in summary.items()) + "\n",
        encoding="utf-8",
    )


# ----------------------------------------------------------------------
# ffmpeg -benchmark
# ----------------------------------------------------------------------


def parse_benchmark(path: Path, expected_frames: int | None) -> dict[str, object]:
    text = path.read_text(encoding="utf-8", errors="replace") if path.is_file() else ""
    summary: dict[str, object] = {}

    time_match = None
    for time_match in BENCH_TIME_RE.finditer(text):
        pass
    if time_match:
        summary["ffmpeg_utime_seconds"] = time_match.group("utime")
        summary["ffmpeg_stime_seconds"] = time_match.group("stime")
        summary["ffmpeg_rtime_seconds"] = time_match.group("rtime")

    rss_match = None
    for rss_match in BENCH_MAXRSS_RE.finditer(text):
        pass
    if rss_match:
        summary["ffmpeg_maxrss_kib"] = rss_match.group("maxrss")

    frame_match = None
    for frame_match in FRAME_RE.finditer(text):
        pass
    if frame_match:
        summary["ffmpeg_frames"] = frame_match.group("frames")

    fps_match = None
    for fps_match in FPS_RE.finditer(text):
        pass
    if fps_match:
        summary["ffmpeg_fps"] = fps_match.group("fps")

    if expected_frames is not None:
        summary["expected_frames"] = expected_frames
        produced = summary.get("ffmpeg_frames")
        # Audio-only cases never print a video frame counter; only enforce the
        # fixed workload when ffmpeg actually reported video frames.
        summary["fixed_workload_ok"] = (
            1 if produced is None or int(produced) == expected_frames else 0
        )
    return summary


# ----------------------------------------------------------------------
# checkasm --bench
# ----------------------------------------------------------------------


def _split_checkasm_token(token: str) -> tuple[str, str] | None:
    for suffix in sorted(CHECKASM_SUFFIXES, key=len, reverse=True):
        tail = f"_{suffix}"
        if token.endswith(tail) and len(token) > len(tail):
            return token[: -len(tail)], suffix
    return None


def parse_checkasm(path: Path) -> list[tuple[str, str, float]]:
    """Return (function, cpu suffix, cycles) rows from checkasm bench output."""
    rows: list[tuple[str, str, float]] = []
    if not path.is_file():
        return rows
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.rstrip()
        csv_match = CHECKASM_CSV_RE.match(line)
        if csv_match and csv_match.group("suffix") in CHECKASM_SUFFIXES:
            rows.append(
                (csv_match.group("name"), csv_match.group("suffix"), float(csv_match.group("cycles")))
            )
            continue
        pretty = CHECKASM_PRETTY_RE.match(line)
        if not pretty:
            continue
        split = _split_checkasm_token(pretty.group("token"))
        if not split:
            continue
        rows.append((split[0], split[1], float(pretty.group("cycles"))))
    return rows


def summarize_checkasm(rows: list[tuple[str, str, float]]) -> dict[str, object]:
    by_function: OrderedDict[str, dict[str, float]] = OrderedDict()
    for function, suffix, cycles in rows:
        by_function.setdefault(function, {})[suffix] = cycles

    reference_total = 0.0
    optimized_total = 0.0
    ratios: list[float] = []
    optimized_versions = 0
    for versions in by_function.values():
        reference = versions.get("c")
        best = None
        for suffix, cycles in versions.items():
            if suffix == "c":
                continue
            optimized_versions += 1
            if cycles > 0 and (best is None or cycles < best):
                best = cycles
        if reference is None or best is None or best <= 0 or reference <= 0:
            continue
        reference_total += reference
        optimized_total += best
        ratios.append(reference / best)

    summary: dict[str, object] = {
        "checkasm_functions": len(by_function),
        "checkasm_measurements": len(rows),
        "checkasm_optimized_versions": optimized_versions,
        "checkasm_compared_functions": len(ratios),
    }
    if ratios:
        geomean = math.exp(sum(math.log(value) for value in ratios) / len(ratios))
        summary["checkasm_c_cycles_total"] = f"{reference_total:.3f}"
        summary["checkasm_opt_cycles_total"] = f"{optimized_total:.3f}"
        summary["checkasm_speedup_total"] = f"{reference_total / optimized_total:.6f}"
        summary["checkasm_speedup_geomean"] = f"{geomean:.6f}"
    return summary


def write_checkasm_csv(path: Path, rows: list[tuple[str, str, float]]) -> None:
    with path.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle)
        writer.writerow(["Function", "CpuVariant", "CyclesPerCall"])
        for function, suffix, cycles in rows:
            writer.writerow([function, suffix, f"{cycles:.3f}"])


# ----------------------------------------------------------------------
# consolidated CSV
# ----------------------------------------------------------------------


def parse_landscape(path: Path) -> OrderedDict[str, str]:
    values: OrderedDict[str, str] = OrderedDict()
    if not path.is_file():
        return values
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        match = LANDSCAPE_RE.match(raw.strip())
        if match:
            _, metric, value = match.groups()
            values[metric] = value.strip().strip('"')
    return values


def write_csv(results_dir: Path, output: Path, case_list: Path) -> int:
    rows = OrderedDict(
        (case, parse_landscape(results_dir / f"{safe_name(case)}.txt"))
        for case in load_cases(case_list)
    )
    with output.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle)
        writer.writerow(["TestName", "PerformanceName", "PerformanceValue"])
        for case, metrics in rows.items():
            for metric, value in metrics.items():
                writer.writerow([case, metric, value])
    return sum(len(metrics) for metrics in rows.values())


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Parse FFmpeg benchmark output into recipe results")
    subparsers = parser.add_subparsers(dest="command", required=True)

    benchmark = subparsers.add_parser("benchmark")
    benchmark.add_argument("log", type=Path)
    benchmark.add_argument("--summary", type=Path, required=True)
    benchmark.add_argument("--expected-frames", type=int, default=None)

    checkasm = subparsers.add_parser("checkasm")
    checkasm.add_argument("log", type=Path)
    checkasm.add_argument("--summary", type=Path, required=True)
    checkasm.add_argument("--csv", dest="csv_path", type=Path, required=True)

    consolidate = subparsers.add_parser("csv")
    consolidate.add_argument("results_dir", type=Path)
    consolidate.add_argument("output", type=Path)
    consolidate.add_argument("case_list", type=Path)
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    if args.command == "benchmark":
        summary = parse_benchmark(args.log, args.expected_frames)
        write_summary(args.summary, summary)
        print(f"{args.log}: ffmpeg benchmark summary {summary}")
        return 0 if summary.get("fixed_workload_ok", 1) == 1 else 1

    if args.command == "checkasm":
        rows = parse_checkasm(args.log)
        write_checkasm_csv(args.csv_path, rows)
        summary = summarize_checkasm(rows)
        write_summary(args.summary, summary)
        print(f"{args.log}: checkasm summary {summary}")
        return 0 if rows else 1

    rows = write_csv(args.results_dir, args.output, args.case_list)
    print(f"{args.output}: wrote {rows} metric row(s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
