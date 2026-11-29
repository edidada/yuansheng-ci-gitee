#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import re
import xml.etree.ElementTree as ET
import zipfile
from collections import Counter
from pathlib import Path


def child_detail(child: ET.Element | None) -> str:
    if child is None:
        return ""
    parts = [child.attrib.get("message", "").strip(), (child.text or "").strip()]
    return "\n".join(part for part in parts if part)


def load_results(
    xml_paths: list[Path], exit_code: int, selected_case: str
) -> list[dict[str, str]]:
    rows: list[dict[str, str]] = []
    counts: Counter[str] = Counter()
    for path in xml_paths:
        try:
            root = ET.parse(path).getroot()
        except (OSError, ET.ParseError) as exc:
            rows.append(
                {
                    "case_name": f"{path.name}-parse",
                    "status": "failed",
                    "details": str(exc),
                }
            )
            continue
        for testcase in root.iter("testcase"):
            classname = testcase.attrib.get("classname", "").strip()
            name = testcase.attrib.get("name", "unnamed").strip()
            base = f"{classname}.{name}" if classname else name
            counts[base] += 1
            case_name = base if counts[base] == 1 else f"{base}#{counts[base]}"
            failure = testcase.find("failure")
            error = testcase.find("error")
            skipped = testcase.find("skipped")
            if failure is not None or error is not None:
                status = "failed"
                details = child_detail(failure if failure is not None else error)
            elif skipped is not None:
                status = "skipped"
                details = child_detail(skipped)
            else:
                status = "success"
                details = ""
            rows.append({"case_name": case_name, "status": status, "details": details})
    if exit_code != 0 and not any(row["status"] == "failed" for row in rows):
        rows.append(
            {
                "case_name": f"{selected_case}-overall",
                "status": "failed",
                "details": f"pytest exited with exit code {exit_code}",
            }
        )
    return rows


def summarize(rows: list[dict[str, str]]) -> dict[str, object]:
    total = len(rows)
    success = sum(row["status"] == "success" for row in rows)
    failed = sum(row["status"] == "failed" for row in rows)
    skipped = sum(row["status"] == "skipped" for row in rows)
    return {
        "total": total,
        "success": success,
        "failed": failed,
        "skipped": skipped,
        "pass_rate": f"{(success / total * 100.0) if total else 0.0:.2f}%",
    }


def write_json(path: Path, rows: list[dict[str, str]], stats: dict[str, object]) -> None:
    path.write_text(
        json.dumps({"summary": stats, "results": rows}, ensure_ascii=False, indent=2),
        encoding="utf-8",
    )


def markdown_cell(value: str) -> str:
    clean = value.replace("\r", "")
    if len(clean) > 1200:
        clean = clean[:1200] + " (truncated; see MXNet functional logs)"
    return clean.replace("\\", "\\\\").replace("|", "\\|").replace("\n", "<br>")


def write_markdown(
    path: Path, rows: list[dict[str, str]], stats: dict[str, object]
) -> None:
    lines = [
        "# MXNet functional test results",
        "",
        "| Test Item | Result | Details |",
        "| --- | --- | --- |",
    ]
    for row in rows:
        lines.append(
            f"| {markdown_cell(row['case_name'])} | {row['status']} | "
            f"{markdown_cell(row['details'])} |"
        )
    lines.extend(
        [
            "",
            "## Summary",
            "",
            "| Total | Success | Failed | Skipped | Pass rate |",
            "| ---: | ---: | ---: | ---: | ---: |",
            "| {total} | {success} | {failed} | {skipped} | {pass_rate} |".format(**stats),
            "",
        ]
    )
    path.write_text("\n".join(lines), encoding="utf-8")


ILLEGAL_XML = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f]")


def xml_escape(value: object) -> str:
    text = ILLEGAL_XML.sub("", str(value))
    return (
        text.replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace('"', "&quot;")
    )


def col_letter(index: int) -> str:
    output = ""
    while index > 0:
        index, remainder = divmod(index - 1, 26)
        output = chr(65 + remainder) + output
    return output


def sheet_xml(rows: list[list[object]]) -> str:
    parts = [
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>',
        '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>',
    ]
    for row_index, row in enumerate(rows, start=1):
        parts.append(f'<row r="{row_index}">')
        for col_index, value in enumerate(row, start=1):
            ref = f"{col_letter(col_index)}{row_index}"
            if isinstance(value, (int, float)) and not isinstance(value, bool):
                parts.append(f'<c r="{ref}"><v>{value}</v></c>')
            else:
                parts.append(
                    f'<c r="{ref}" t="inlineStr"><is><t xml:space="preserve">'
                    f"{xml_escape(value)}</t></is></c>"
                )
        parts.append("</row>")
    parts.append("</sheetData></worksheet>")
    return "".join(parts)


def write_xlsx(path: Path, rows: list[dict[str, str]], stats: dict[str, object]) -> None:
    table: list[list[object]] = [["Test Item", "Result"]]
    table.extend([[row["case_name"], row["status"]] for row in rows])
    table.extend([[], ["Total", "Success", "Failed", "Skipped", "Pass rate"]])
    table.append(
        [
            stats["total"],
            stats["success"],
            stats["failed"],
            stats["skipped"],
            stats["pass_rate"],
        ]
    )
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr(
            "[Content_Types].xml",
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
            '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
            "</Types>",
        )
        archive.writestr(
            "_rels/.rels",
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
            "</Relationships>",
        )
        archive.writestr(
            "xl/workbook.xml",
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
            'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
            '<sheets><sheet name="Results" sheetId="1" r:id="rId1"/></sheets></workbook>',
        )
        archive.writestr(
            "xl/_rels/workbook.xml.rels",
            '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
            "</Relationships>",
        )
        archive.writestr("xl/worksheets/sheet1.xml", sheet_xml(table))


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--xml", action="append", type=Path, default=[])
    parser.add_argument("--exit-code", required=True, type=int)
    parser.add_argument("--selected-case", required=True)
    parser.add_argument("--json", required=True, type=Path)
    parser.add_argument("--xlsx", required=True, type=Path)
    parser.add_argument("--md", required=True, type=Path)
    args = parser.parse_args()
    rows = load_results(args.xml, args.exit_code, args.selected_case)
    stats = summarize(rows)
    write_json(args.json, rows, stats)
    write_markdown(args.md, rows, stats)
    write_xlsx(args.xlsx, rows, stats)
    print(
        "mxnet_functional_report: {total} items "
        "({success} success / {failed} failed / {skipped} skipped, "
        "pass rate {pass_rate})".format(**stats)
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
