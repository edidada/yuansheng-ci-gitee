#!/usr/bin/env python3
"""Turn the FATE per-test reports into the platform functional result files.

FATE writes one ``tests/data/fate/<test>.rep`` file per executed test, in the
format produced by tests/fate-run.sh:

    <test>:<exit code or signal>:<base64 cmp diff>:<base64 stderr>

That is the same data the official FATE client (tests/fate.sh) uploads to
fate.ffmpeg.org, so the per-test pass/fail state here is upstream's own.
"""

from __future__ import annotations

import argparse
import base64
import json
from pathlib import Path


DETAIL_LIMIT = 1500


def _decode(field: str) -> str:
    field = field.strip()
    if not field:
        return ""
    try:
        return base64.b64decode(field, validate=False).decode("utf-8", "replace").strip()
    except Exception:
        return field


def parse_report(path: Path) -> dict[str, str]:
    raw = path.read_text(encoding="utf-8", errors="replace").strip()
    parts = raw.split(":")
    name = parts[0] if parts and parts[0] else path.stem
    code = parts[1].strip() if len(parts) > 1 else ""
    diff = _decode(parts[2]) if len(parts) > 2 else ""
    stderr = _decode(parts[3]) if len(parts) > 3 else ""

    if code == "0":
        return {"case_name": name, "status": "success", "details": ""}

    detail_parts = [f"exit={code or 'unknown'}"]
    if diff:
        detail_parts.append(f"diff:\n{diff}")
    if stderr:
        detail_parts.append(f"stderr:\n{stderr}")
    return {
        "case_name": name,
        "status": "failed",
        "details": "\n".join(detail_parts)[:DETAIL_LIMIT],
    }


def load_results(reports_dir: Path, list_file: Path | None, log_path: Path,
                 exit_code: int, targets: str) -> list[dict[str, str]]:
    results: list[dict[str, str]] = []
    executed: set[str] = set()
    if reports_dir.is_dir():
        for path in sorted(reports_dir.glob("*.rep")):
            row = parse_report(path)
            executed.add(row["case_name"])
            results.append(row)

    if list_file and list_file.is_file():
        for line in list_file.read_text(encoding="utf-8", errors="replace").splitlines():
            name = line.strip()
            if not name.startswith("fate-"):
                continue
            name = name[len("fate-"):]
            if name in executed:
                continue
            results.append({
                "case_name": name,
                "status": "skipped",
                "details": "registered by 'make fate-list' but not executed in this run",
            })

    if not results:
        tail = ""
        if log_path.is_file():
            tail = "\n".join(log_path.read_text(encoding="utf-8", errors="replace").splitlines()[-40:])
        results.append({
            "case_name": targets or "fate",
            "status": "success" if exit_code == 0 else "failed",
            "details": "" if exit_code == 0 else tail[:DETAIL_LIMIT],
        })
        return results

    if exit_code != 0 and not any(row["status"] == "failed" for row in results):
        tail = ""
        if log_path.is_file():
            tail = "\n".join(log_path.read_text(encoding="utf-8", errors="replace").splitlines()[-40:])
        results.append({
            "case_name": f"{targets or 'fate'}-overall",
            "status": "failed",
            "details": f"make exited with code {exit_code}\n{tail}"[:DETAIL_LIMIT],
        })
    return results


def summarize(results: list[dict[str, str]]) -> dict[str, object]:
    total = len(results)
    success = sum(row["status"] == "success" for row in results)
    failed = sum(row["status"] == "failed" for row in results)
    skipped = sum(row["status"] == "skipped" for row in results)
    return {
        "total": total,
        "success": success,
        "failed": failed,
        "skipped": skipped,
        "pass_rate": f"{(success / total * 100.0) if total else 0.0:.2f}%",
    }


def md_cell(value: str) -> str:
    return value.replace("|", "\\|").replace("\n", "<br>")[:1200]


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--reports", type=Path, required=True, help="tests/data/fate directory")
    parser.add_argument("--list", dest="list_file", type=Path, default=None,
                        help="Optional 'make fate-list' output used to report tests that never ran")
    parser.add_argument("--log", type=Path, required=True)
    parser.add_argument("--exit-code", type=int, required=True)
    parser.add_argument("--targets", default="fate")
    parser.add_argument("--case", default="", help="Functional case key selected in the UI")
    parser.add_argument(
        "--sample-source",
        default="",
        help="Where the FATE samples came from; the pass rate is only comparable within one source",
    )
    parser.add_argument("--json", dest="json_path", type=Path, required=True)
    parser.add_argument("--md", dest="md_path", type=Path, required=True)
    args = parser.parse_args()

    results = load_results(args.reports, args.list_file, args.log, args.exit_code, args.targets)
    summary = summarize(results)
    # upstream-fate and -no-samples both run "fate fate-build" over different
    # test sets; without these fields an archived pass rate cannot be compared
    # against another run's.
    summary["case"] = args.case
    summary["targets"] = args.targets
    summary["sample_source"] = args.sample_source
    args.json_path.write_text(
        json.dumps({"summary": summary, "results": results}, ensure_ascii=False, indent=2),
        encoding="utf-8",
    )

    lines = [
        "# FFmpeg FATE functional test results",
        "",
        f"Case: `{args.case or 'unknown'}`",
        f"Targets: `make {args.targets}` (upstream .forgejo/workflows/test.yml run_fate)",
        f"FATE samples: {args.sample_source or 'unknown'}",
        "",
        "| Test Item | Result | Details |",
        "| --- | --- | --- |",
    ]
    lines.extend(
        f"| {md_cell(row['case_name'])} | {row['status']} | {md_cell(row['details'])} |"
        for row in results
    )
    lines.extend([
        "",
        "## Summary",
        "",
        "| Total | Success | Failed | Skipped | Pass rate |",
        "| ---: | ---: | ---: | ---: | ---: |",
        "| {total} | {success} | {failed} | {skipped} | {pass_rate} |".format(**summary),
        "",
    ])
    args.md_path.write_text("\n".join(lines), encoding="utf-8")
    print(f"FFmpeg FATE report: {summary}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
