#!/usr/bin/env python3
"""Convert declared MXNet perf/stat and OpPerf JSON results to recipe CSV."""

from __future__ import annotations

import csv
import json
import re
import sys
from collections import Counter
from pathlib import Path

CASE_RE = re.compile(r"^[A-Za-z0-9_.+-]+$")
LANDSCAPE_RE = re.compile(
    r'"landscape"\s*:\s*"basic_software"\s*:\s*"([^"]+)"\s*:\s*"([^"]+)"\s*:\s*(.+)$'
)


def safe(value: str) -> str:
    return re.sub(r"[^A-Za-z0-9_.-]", "_", value)


def metric_value(value: object) -> str:
    if value is None:
        return "NA"
    text = str(value).strip().strip('"')
    if not text or text.upper() in {"NA", "N/A"}:
        return "NA"
    try:
        number = float(text)
    except ValueError:
        return text
    if number.is_integer():
        return str(int(number))
    return f"{number:.10f}"


def load_cases(path: Path) -> list[str]:
    cases: list[str] = []
    seen: set[str] = set()
    with path.open(encoding="utf-8", errors="strict") as handle:
        for line_number, raw in enumerate(handle, start=1):
            case = raw.split("#", 1)[0].strip()
            if not case:
                continue
            if not CASE_RE.fullmatch(case):
                raise ValueError(f"invalid case at {path}:{line_number}: {case}")
            if case in seen:
                raise ValueError(f"duplicate case at {path}:{line_number}: {case}")
            seen.add(case)
            cases.append(case)
    if not cases:
        raise ValueError(f"no cases declared in {path}")
    return cases


def parse_landscape(path: Path, case: str) -> list[dict[str, str]]:
    rows: list[dict[str, str]] = []
    if not path.is_file():
        return rows
    with path.open(encoding="utf-8", errors="replace") as handle:
        for raw in handle:
            match = LANDSCAPE_RE.match(raw.strip())
            if not match:
                continue
            test_name, metric_name, value = match.groups()
            if test_name != case:
                continue
            rows.append(
                {
                    "TestName": case,
                    "PerformanceName": metric_name,
                    "PerformanceValue": metric_value(value),
                }
            )
    return rows


def flatten_opperf(payload: dict[str, object], case: str) -> list[dict[str, str]]:
    rows: list[dict[str, str]] = []
    counts: Counter[str] = Counter()

    def emit(operator: str, input_index: int, metric: str, value: object) -> None:
        base = f"opperf_{safe(operator)}_input_{input_index}_{safe(metric)}"
        if metric.startswith("avg_time_"):
            base += "_us"
        counts[base] += 1
        name = base if counts[base] == 1 else f"{base}_entry_{counts[base]}"
        rows.append(
            {
                "TestName": case,
                "PerformanceName": name,
                "PerformanceValue": metric_value(value),
            }
        )

    def visit_record(operator: str, input_index: int, prefix: str, value: object) -> None:
        if isinstance(value, dict):
            for key, child in value.items():
                if key == "inputs":
                    continue
                child_prefix = f"{prefix}_{key}" if prefix else str(key)
                visit_record(operator, input_index, child_prefix, child)
        elif isinstance(value, list):
            for nested_index, child in enumerate(value):
                nested_prefix = f"{prefix}_{nested_index}" if prefix else str(nested_index)
                visit_record(operator, input_index, nested_prefix, child)
        elif isinstance(value, (int, float)) and not isinstance(value, bool):
            emit(operator, input_index, prefix, value)

    def visit_group(value: object, inherited_operator: str = "result") -> None:
        if isinstance(value, list):
            for child in value:
                visit_group(child, inherited_operator)
            return
        if not isinstance(value, dict):
            return
        for operator, entries in value.items():
            if isinstance(entries, list):
                for input_index, entry in enumerate(entries):
                    visit_record(str(operator), input_index, "", entry)
            elif isinstance(entries, dict):
                if any(isinstance(child, (dict, list)) for child in entries.values()):
                    visit_group(entries, str(operator))
                else:
                    visit_record(str(operator), 0, "", entries)
            else:
                visit_record(inherited_operator, 0, str(operator), entries)

    visit_group(payload.get("results", []))
    return rows


def convert(results_dir: Path, output: Path, case_list: Path) -> int:
    rows: list[dict[str, str]] = []
    for case in load_cases(case_list):
        rows.extend(parse_landscape(results_dir / f"{case}.txt", case))
        opperf_path = results_dir / "mxnet_outputs" / f"{case}.stat.json"
        if opperf_path.is_file():
            payload = json.loads(opperf_path.read_text(encoding="utf-8"))
            if not isinstance(payload, dict):
                raise ValueError(f"OpPerf result is not an object: {opperf_path}")
            rows.extend(flatten_opperf(payload, case))
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(
            handle,
            fieldnames=["TestName", "PerformanceName", "PerformanceValue"],
        )
        writer.writeheader()
        writer.writerows(rows)
    return len(rows)


def main() -> int:
    if len(sys.argv) != 4:
        print(f"Usage: {sys.argv[0]} RESULTS_DIR OUTPUT_CSV TEST_LIST", file=sys.stderr)
        return 2
    count = convert(Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]))
    print(f"{sys.argv[2]}: wrote {count} MXNet metric row(s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
