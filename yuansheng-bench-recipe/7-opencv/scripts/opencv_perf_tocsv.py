#!/usr/bin/env python3
"""Generate OpenCV perf benchmark consolidated CSV from known case list.

Reads per-case landscape-format metrics files driven by a case list,
producing a three-column CSV: TestName, PerformanceName, PerformanceValue.
"""

import csv
import os
import sys


def safe_name(name):
    """Mirrors the bash safe_name() in profile_opencv_perf.sh."""
    result = []
    for ch in name:
        if ch.isalnum() or ch in "_.-":
            result.append(ch)
        else:
            result.append("_")
    return "".join(result)


def parse_landscape_file(filepath):
    """Parse a landscape-format metrics file into a dict of metric->value."""
    data = {}
    if not os.path.isfile(filepath):
        return data
    with open(filepath, "r") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            parts = line.split(":")
            if len(parts) < 5:
                continue
            key = parts[3].strip('"')
            value = parts[-1].strip()
            data[key] = value
    return data


def read_case_list(case_list_path):
    """Read case names from a file, stripping comments and blank lines."""
    cases = []
    with open(case_list_path, "r") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            cases.append(line)
    return cases


def normalize_value(value):
    """Normalize a metric value: strip commas, try int/float formatting."""
    cleaned = value.strip().replace(",", "")
    try:
        num = int(cleaned)
        return num
    except ValueError:
        try:
            num = float(cleaned)
            return f"{num:.10f}"
        except ValueError:
            return cleaned


def generate_csv(results_dir, output_csv, case_list_path):
    """Generate consolidated CSV from known case list."""
    cases = read_case_list(case_list_path)
    all_data = {}  # (test_name, metric) -> value

    for case_name in cases:
        safe = safe_name(case_name)
        metrics_file = os.path.join(results_dir, f"{safe}.txt")
        if not os.path.isfile(metrics_file):
            print(f"WARNING: metrics file not found for case '{case_name}' ({metrics_file}), skipping")
            continue
        data = parse_landscape_file(metrics_file)
        if not data:
            print(f"WARNING: no metrics parsed for case '{case_name}'")
            continue
        for key, value in data.items():
            all_data[(case_name, key)] = [case_name, key, normalize_value(value)]

    csv_dir = os.path.dirname(output_csv)
    if csv_dir:
        os.makedirs(csv_dir, exist_ok=True)

    rows = [["TestName", "PerformanceName", "PerformanceValue"]]
    # Sort by (TestName, PerformanceName) for stable output.
    rows.extend(
        row for (_, _), row in sorted(all_data.items(), key=lambda x: (x[0][0], x[0][1]))
    )

    with open(output_csv, "w", newline="") as f:
        writer = csv.writer(f)
        writer.writerows(rows)

    print(f"{output_csv}: wrote {len(cases)} module(s), {len(all_data)} metric(s)")


if __name__ == "__main__":
    if len(sys.argv) < 3:
        print("Usage: opencv_perf_tocsv.py <results_dir> <output_csv> [case_list_file]")
        print("  case_list_file defaults to <results_dir>/test_list.txt")
        sys.exit(1)

    results_dir = sys.argv[1]
    output_csv = sys.argv[2]
    case_list_path = sys.argv[3] if len(sys.argv) >= 4 else os.path.join(results_dir, "test_list.txt")

    if not os.path.isfile(case_list_path):
        print(f"ERROR: case list file not found: {case_list_path}")
        sys.exit(1)

    generate_csv(results_dir, output_csv, case_list_path)
