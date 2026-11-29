#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import xml.etree.ElementTree as ET
from pathlib import Path

SKIPPED_MODULE_OVERALL = {"core", "dnn", "imgproc"}


def _detail(node: ET.Element | None) -> str:
    if node is None:
        return ""
    message = (node.get("message") or "").strip()
    text = (node.text or "").strip()
    if message and text and text != message:
        return f"{message}\n{text}"
    return message or text


def result_from_case(case: ET.Element, module: str, suite_name: str) -> dict[str, str]:
    name = case.get("name") or "unnamed"
    class_name = case.get("classname") or suite_name
    qualified = f"{class_name}.{name}" if class_name and not name.startswith(f"{class_name}.") else name
    case_name = f"opencv_test_{module}:{qualified}"

    failure = case.find("failure")
    if failure is None:
        failure = case.find("error")
    skipped = case.find("skipped")
    if failure is not None:
        return {"case_name": case_name, "status": "failed", "details": _detail(failure)}
    if skipped is not None or case.get("status") == "notrun" or case.get("result") == "suppressed":
        return {"case_name": case_name, "status": "skipped", "details": _detail(skipped)}
    return {"case_name": case_name, "status": "success", "details": ""}


def read_status(status_path: Path) -> list[dict[str, str]]:
    rows: list[dict[str, str]] = []
    for line in status_path.read_text(encoding="utf-8", errors="replace").splitlines():
        parts = line.split("\t", 4)
        if len(parts) != 5:
            continue
        module, result, exit_code, elapsed, log = parts
        rows.append({
            "module": module,
            "result": result,
            "exit_code": exit_code,
            "elapsed": elapsed,
            "log": log,
        })
    return rows


def load_results(xml_dir: Path, status_path: Path) -> list[dict[str, str]]:
    results: list[dict[str, str]] = []
    for module_status in read_status(status_path):
        module = module_status["module"]
        xml_path = xml_dir / f"opencv-functional-{module}.xml"
        module_results: list[dict[str, str]] = []
        parse_error = ""
        if xml_path.is_file():
            try:
                root = ET.parse(xml_path).getroot()
                for suite in root.iter("testsuite"):
                    suite_name = suite.get("name") or ""
                    module_results.extend(
                        result_from_case(case, module, suite_name)
                        for case in suite.findall("testcase")
                    )
            except ET.ParseError as exc:
                parse_error = f"invalid gtest XML: {exc}"
        else:
            parse_error = "gtest XML was not generated"

        results.extend(module_results)
        needs_overall_failure = module_status["result"] != "success" and not any(
            row["status"] == "failed" for row in module_results
        )
        if module not in SKIPPED_MODULE_OVERALL and (
            parse_error or needs_overall_failure or not module_results
        ):
            details = [
                f"module_status={module_status['result']}",
                f"exit_code={module_status['exit_code']}",
                f"elapsed={module_status['elapsed']}s",
                f"log={module_status['log']}",
            ]
            if parse_error:
                details.append(parse_error)
            results.append({
                "case_name": f"opencv_test_{module}:module-overall",
                "status": "failed",
                "details": "; ".join(details),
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
    parser.add_argument("--xml-dir", type=Path, required=True)
    parser.add_argument("--status", type=Path, required=True)
    parser.add_argument("--architecture", required=True)
    parser.add_argument("--suite", required=True)
    parser.add_argument("--json", type=Path, required=True)
    parser.add_argument("--md", type=Path, required=True)
    args = parser.parse_args()

    results = load_results(args.xml_dir, args.status)
    summary = summarize(results)
    payload = {
        "architecture": args.architecture,
        "suite": args.suite,
        "summary": summary,
        "results": results,
    }
    args.json.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")

    lines = [
        "# OpenCV functional test results",
        "",
        f"Architecture: {args.architecture}",
        f"Suite: {args.suite}",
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
        (
            f"Total: {summary['total']}; success: {summary['success']}; "
            f"failed: {summary['failed']}; skipped: {summary['skipped']}; "
            f"pass rate: {summary['pass_rate']}"
        ),
        "",
    ])
    args.md.write_text("\n".join(lines), encoding="utf-8")
    print(f"OpenCV functional report: {summary}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
