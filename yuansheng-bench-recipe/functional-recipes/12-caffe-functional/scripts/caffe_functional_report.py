#!/usr/bin/env python3
from __future__ import annotations

import argparse
import csv
import json
import re
import zipfile
from collections.abc import Iterable
from pathlib import Path

STATUSES = ("PASSED", "FAILED", "TIMEOUT", "CRASHED", "SKIPPED")
INGESTION_STATUS = {
    "PASSED": "success",
    "SKIPPED": "skipped",
    "FAILED": "failed",
    "TIMEOUT": "failed",
    "CRASHED": "failed",
}
FIELDS = (
    "selector",
    "logical_case",
    "test_name",
    "command",
    "duration_seconds",
    "exit_code",
    "status",
    "log_path",
)


def parse_raw_jsonl(text: str) -> list[dict[str, object]]:
    records: list[dict[str, object]] = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line:
            continue
        try:
            row = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(row, dict) or str(row.get("status", "")).upper() not in STATUSES:
            continue
        if not all(key in row for key in FIELDS):
            continue
        record = {key: row[key] for key in FIELDS}
        record["status"] = str(record["status"]).upper()
        records.append(record)
    return records


def summarize(records: Iterable[dict[str, object]]) -> dict[str, object]:
    rows = list(records)
    summary: dict[str, object] = {status: 0 for status in STATUSES}
    for row in rows:
        status = str(row["status"])
        summary[status] = int(summary[status]) + 1
    summary["total"] = len(rows)
    summary["pass_rate"] = f"{(int(summary['PASSED']) / len(rows) * 100.0) if rows else 0.0:.2f}%"
    return summary


def to_ingestion_record(record: dict[str, object]) -> dict[str, object]:
    caffe_status = str(record["status"]).upper()
    normalized = dict(record)
    normalized["case_name"] = str(record["test_name"])
    normalized["caffe_status"] = caffe_status
    normalized["status"] = INGESTION_STATUS[caffe_status]
    normalized["details"] = (
        f"selector={record['selector']}; logical_case={record['logical_case']}; "
        f"exit_code={record['exit_code']}; log_path={record['log_path']}"
    )
    return normalized


def write_json(path: str | Path, records: list[dict[str, object]], summary: dict[str, object]) -> None:
    Path(path).write_text(
        json.dumps(
            {
                "summary": summary,
                "results": [to_ingestion_record(row) for row in records],
            },
            ensure_ascii=False,
            indent=2,
        ),
        encoding="utf-8",
    )


def _md(value: object) -> str:
    return str(value).replace("\r", "").replace("\\", "\\\\").replace("|", "\\|").replace("\n", "<br>")


def write_markdown(
    path: str | Path,
    records: list[dict[str, object]],
    summary: dict[str, object],
) -> None:
    lines = [
        "# Caffe functional test results",
        "",
        "| Selector | Logical case | Test name | Status | Duration (s) | Exit code | Command | Log |",
        "| --- | --- | --- | --- | ---: | ---: | --- | --- |",
    ]
    for row in records:
        lines.append(
            "| {selector} | {logical_case} | {test_name} | {status} | {duration_seconds} | "
            "{exit_code} | {command} | {log_path} |".format(**{key: _md(value) for key, value in row.items()})
        )
    lines.extend(
        [
            "",
            "## Summary",
            "",
            "| Total | Passed | Failed | Timeout | Crashed | Skipped | Pass rate |",
            "| ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
            (
                f"| {summary['total']} | {summary['PASSED']} | {summary['FAILED']} | "
                f"{summary['TIMEOUT']} | {summary['CRASHED']} | {summary['SKIPPED']} | "
                f"{summary['pass_rate']} |"
            ),
            "",
        ]
    )
    Path(path).write_text("\n".join(lines), encoding="utf-8")


def write_csv(path: str | Path, records: list[dict[str, object]]) -> None:
    with Path(path).open("w", encoding="utf-8", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=list(FIELDS))
        writer.writeheader()
        writer.writerows(records)


ILLEGAL_XML = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f]")


def _xml(value: object) -> str:
    text = ILLEGAL_XML.sub("", str(value))
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def _column(index: int) -> str:
    output = ""
    while index:
        index, remainder = divmod(index - 1, 26)
        output = chr(65 + remainder) + output
    return output


def _sheet(rows: list[list[object]]) -> str:
    parts = ['<?xml version="1.0" encoding="UTF-8" standalone="yes"?>']
    parts.append('<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>')
    for row_index, row in enumerate(rows, start=1):
        parts.append(f'<row r="{row_index}">')
        for column_index, value in enumerate(row, start=1):
            ref = f"{_column(column_index)}{row_index}"
            if isinstance(value, (int, float)) and not isinstance(value, bool):
                parts.append(f'<c r="{ref}"><v>{value}</v></c>')
            else:
                parts.append(f'<c r="{ref}" t="inlineStr"><is><t xml:space="preserve">{_xml(value)}</t></is></c>')
        parts.append("</row>")
    parts.append("</sheetData></worksheet>")
    return "".join(parts)


def write_xlsx(
    path: str | Path,
    records: list[dict[str, object]],
    summary: dict[str, object],
) -> None:
    rows: list[list[object]] = [list(FIELDS)]
    rows.extend([[row[field] for field in FIELDS] for row in records])
    rows.extend(
        [
            [],
            ["Total", *STATUSES, "Pass rate"],
            [summary["total"], *[summary[status] for status in STATUSES], summary["pass_rate"]],
        ]
    )
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr(
            "[Content_Types].xml",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
            '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
            "</Types>",
        )
        archive.writestr(
            "_rels/.rels",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
            "</Relationships>",
        )
        archive.writestr(
            "xl/workbook.xml",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
            'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
            '<sheets><sheet name="Caffe Functional" sheetId="1" r:id="rId1"/></sheets></workbook>',
        )
        archive.writestr(
            "xl/_rels/workbook.xml.rels",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
            "</Relationships>",
        )
        archive.writestr("xl/worksheets/sheet1.xml", _sheet(rows))


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--raw", type=Path, required=True)
    parser.add_argument("--json", type=Path, required=True)
    parser.add_argument("--md", type=Path, required=True)
    parser.add_argument("--csv", type=Path, required=True)
    parser.add_argument("--xlsx", type=Path, required=True)
    args = parser.parse_args()
    records = parse_raw_jsonl(args.raw.read_text(encoding="utf-8", errors="replace"))
    summary = summarize(records)
    write_json(args.json, records, summary)
    write_markdown(args.md, records, summary)
    write_csv(args.csv, records)
    write_xlsx(args.xlsx, records, summary)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
