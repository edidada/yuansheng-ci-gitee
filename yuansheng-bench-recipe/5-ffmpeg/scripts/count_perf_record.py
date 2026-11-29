#!/usr/bin/env python3
from __future__ import annotations

import csv
import os
import sys
from pathlib import Path


def load_metadata(path: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            result[key] = value
    return result


def main() -> int:
    if len(sys.argv) != 2:
        return 2
    root = Path(sys.argv[1]).resolve()
    rows: list[dict[str, str]] = []
    for path in sorted((root / "perf_record").glob("*/metadata.txt")):
        item = load_metadata(path)
        rows.append(
            {
                "TestName": item.get("test_name", path.parent.name),
                "Status": item.get("status", "UNKNOWN"),
                "Detail": item.get("detail", ""),
                "CaseKind": item.get("case_kind", ""),
                "FixedCount": item.get("fixed_count", ""),
                "RecordExitCode": item.get("record_exit_code", ""),
                "ReportOk": item.get("report_ok", ""),
                "FfmpegCrashed": item.get("ffmpeg_crashed", ""),
                "CallGraph": item.get("call_graph", ""),
                "PerfEvent": item.get("perf_event", ""),
                "PerfData": os.path.relpath(item["perf_data"], root) if item.get("perf_data") else "",
                "PerfReportNoChildren": (
                    os.path.relpath(item["perf_report_no_children"], root)
                    if item.get("perf_report_no_children")
                    else ""
                ),
            }
        )

    columns = [
        "TestName",
        "Status",
        "Detail",
        "CaseKind",
        "FixedCount",
        "RecordExitCode",
        "ReportOk",
        "FfmpegCrashed",
        "CallGraph",
        "PerfEvent",
        "PerfData",
        "PerfReportNoChildren",
    ]
    with (root / "perf_record_summary.csv").open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=columns)
        writer.writeheader()
        writer.writerows(rows)

    with (root / "perf_record_no_children.txt").open("w", encoding="utf-8") as out:
        out.write("FFmpeg perf record no-children report\n" + "=" * 80 + "\n")
        for row in rows:
            out.write(f"\nTestName: {row['TestName']}\nStatus: {row['Status']}\n" + "-" * 80 + "\n")
            report = root / row["PerfReportNoChildren"] if row["PerfReportNoChildren"] else None
            if report and report.is_file():
                out.write(report.read_text(encoding="utf-8", errors="replace"))
            else:
                out.write("report unavailable\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
