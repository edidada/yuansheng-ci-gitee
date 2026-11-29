#!/usr/bin/env python3
from __future__ import annotations

import argparse
import csv
import math
import re
from collections.abc import Iterable
from pathlib import Path

NA = "NA"
PERF_COUNTER_SENTINEL = float(2**63)
NUMBER = r"[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?"
LAYER_RE = re.compile(rf"]\s+(.+?)\s+(forward|backward):\s*({NUMBER})\s*ms\.?")
AGGREGATE_PATTERNS = [
    ("average_forward_ms", re.compile(rf"Average Forward pass:\s*({NUMBER})\s*ms", re.IGNORECASE)),
    ("average_backward_ms", re.compile(rf"Average Backward pass:\s*({NUMBER})\s*ms", re.IGNORECASE)),
    (
        "average_forward_backward_ms",
        re.compile(rf"Average Forward-Backward:\s*({NUMBER})\s*ms", re.IGNORECASE),
    ),
    ("total_time_ms", re.compile(rf"Total Time:\s*({NUMBER})\s*ms", re.IGNORECASE)),
]
PERF_METRICS = (
    "duration_time",
    "task-clock",
    "cycles",
    "instructions",
    "cache-references",
    "cache-misses",
    "branches",
    "branch-misses",
    "L1-dcache-loads",
    "L1-dcache-load-misses",
    "LLC-loads",
    "LLC-load-misses",
)


def safe_name(value: str) -> str:
    return re.sub(r"[^A-Za-z0-9_.-]+", "_", value).strip("._") or "case"


def _number(value: str) -> float | str:
    cleaned = value.replace(",", "").strip()
    try:
        result = float(cleaned)
    except ValueError:
        return NA
    return result if math.isfinite(result) else NA


def parse_caffe_time(text: str) -> dict[str, float | str]:
    metrics: dict[str, float | str] = {}
    for match in LAYER_RE.finditer(text):
        layer = safe_name(match.group(1).strip())
        direction = match.group(2).lower()
        metrics[f"layer_{layer}_{direction}_ms"] = _number(match.group(3))
    for name, pattern in AGGREGATE_PATTERNS:
        match = pattern.search(text)
        metrics[name] = _number(match.group(1)) if match else NA
    return metrics


def parse_perf_stat(text: str) -> dict[str, float | str]:
    metrics: dict[str, float | str] = {}
    for metric in PERF_METRICS:
        normalized = metric.replace("-", "_")
        metrics[normalized] = NA
        for raw_line in text.splitlines():
            line = raw_line.strip()
            if not line or metric not in line.split():
                continue
            first = line.split()[0]
            if first.startswith("<") or "not supported" in line.lower() or "not counted" in line.lower():
                metrics[normalized] = NA
            else:
                value = _number(first)
                metrics[normalized] = (
                    NA
                    if isinstance(value, float) and value >= PERF_COUNTER_SENTINEL
                    else value
                )
            break
    return metrics


def build_rows(
    test_name: str,
    perf: dict[str, float | str],
) -> list[dict[str, object]]:
    return [
        {
            "TestName": safe_name(test_name),
            "PerformanceName": name,
            "PerformanceValue": value if value != "" else NA,
        }
        for name, value in perf.items()
    ]


def write_csv(path: str | Path, rows: Iterable[dict[str, object]]) -> None:
    with Path(path).open("w", encoding="utf-8", newline="") as handle:
        writer = csv.DictWriter(
            handle,
            fieldnames=["TestName", "PerformanceName", "PerformanceValue"],
        )
        writer.writeheader()
        writer.writerows(rows)


def _case_labels(path: Path) -> list[str]:
    labels: list[str] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        labels.append(line.split("|", 1)[0])
    return labels


def main() -> int:
    parser = argparse.ArgumentParser(description="Convert Caffe perf stat logs to CSV")
    parser.add_argument("results_dir", type=Path)
    parser.add_argument("output_csv", type=Path)
    parser.add_argument("test_list", type=Path)
    args = parser.parse_args()

    rows: list[dict[str, object]] = []
    for label in _case_labels(args.test_list):
        safe = safe_name(label)
        perf_path = args.results_dir / f"perf_stat_{safe}.txt"
        perf_text = perf_path.read_text(encoding="utf-8", errors="replace") if perf_path.is_file() else ""
        rows.extend(build_rows(safe, parse_perf_stat(perf_text)))
    write_csv(args.output_csv, rows)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
