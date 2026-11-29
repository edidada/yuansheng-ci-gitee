#!/usr/bin/env python3
"""Archive the user-space DSOs and VDSO referenced by an MXNet perf run."""

from __future__ import annotations

import argparse
import ctypes
import json
import os
import re
import shutil
import struct
import subprocess
import tempfile
from pathlib import Path


AT_SYSINFO_EHDR = 33
PT_LOAD = 1
PT_NOTE = 4
NT_GNU_BUILD_ID = 3
_BUILD_ID_RE = re.compile(r"Build ID:\s*([0-9a-fA-F]+)")
_KERNEL_MODULE_RE = re.compile(r"\.ko(?:\.(?:xz|gz|zst))?$")
_PSEUDO_FILESYSTEM_PREFIXES = ("/proc/", "/sys/", "/dev/")


def _elf64_layout(data: bytes) -> tuple[str, int, int, int]:
    if data[:4] != b"\x7fELF" or len(data) < 64 or data[4] != 2:
        raise ValueError("expected an ELF64 image")
    endian = "<" if data[5] == 1 else ">"
    fields = struct.unpack(endian + "16sHHIQQQIHHHHHH", data[:64])
    return endian, fields[5], fields[9], fields[10]


def elf_build_id(data: bytes) -> str | None:
    endian, phoff, phentsize, phnum = _elf64_layout(data)
    for index in range(phnum):
        offset = phoff + index * phentsize
        entry = data[offset : offset + phentsize]
        if len(entry) < 56:
            continue
        p_type, _, p_offset, _, _, p_filesz, _, _ = struct.unpack(
            endian + "IIQQQQQQ", entry[:56]
        )
        if p_type != PT_NOTE:
            continue
        cursor = p_offset
        end = min(len(data), p_offset + p_filesz)
        while cursor + 12 <= end:
            namesz, descsz, note_type = struct.unpack(
                endian + "III", data[cursor : cursor + 12]
            )
            cursor += 12
            name = data[cursor : cursor + namesz].rstrip(b"\0")
            cursor += (namesz + 3) & ~3
            desc = data[cursor : cursor + descsz]
            cursor += (descsz + 3) & ~3
            if name == b"GNU" and note_type == NT_GNU_BUILD_ID:
                return desc.hex()
    return None


def capture_vdso() -> bytes:
    libc = ctypes.CDLL(None)
    libc.getauxval.argtypes = [ctypes.c_ulong]
    libc.getauxval.restype = ctypes.c_ulong
    base = int(libc.getauxval(AT_SYSINFO_EHDR))
    if not base:
        raise RuntimeError("AT_SYSINFO_EHDR is unavailable")

    fd = os.open("/proc/self/mem", os.O_RDONLY)
    try:
        header = os.pread(fd, 64, base)
        endian, phoff, phentsize, phnum = _elf64_layout(header)
        phdrs = os.pread(fd, phentsize * phnum, base + phoff)
        image_end = 0
        for index in range(phnum):
            entry = phdrs[index * phentsize : (index + 1) * phentsize]
            p_type, _, _, p_vaddr, _, _, p_memsz, _ = struct.unpack(
                endian + "IIQQQQQQ", entry[:56]
            )
            if p_type == PT_LOAD:
                image_end = max(image_end, p_vaddr + p_memsz)
        if image_end <= 0 or image_end > 16 * 1024 * 1024:
            raise RuntimeError(f"invalid VDSO image size: {image_end}")
        page_size = os.sysconf("SC_PAGE_SIZE")
        image_end = (image_end + page_size - 1) // page_size * page_size
        return os.pread(fd, image_end, base)
    finally:
        os.close(fd)


def recorded_dsos(perf_data: Path) -> list[tuple[str, str]]:
    if perf_data.is_dir():
        perf_data = perf_data / "data"
    result = subprocess.run(
        ["perf", "buildid-list", "--with-hits", "-f", "-i", str(perf_data)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=60,
        check=False,
    )
    if result.returncode != 0:
        raise RuntimeError(
            "perf buildid-list failed: " + (result.stderr.strip() or "no output")
        )

    rows: list[tuple[str, str]] = []
    for line in result.stdout.splitlines():
        parts = line.strip().split(maxsplit=1)
        if len(parts) == 2 and re.fullmatch(r"[0-9a-fA-F]{8,128}", parts[0]):
            rows.append((parts[0].lower(), parts[1]))
        elif line.lstrip().startswith("/"):
            rows.append(("", line.strip()))
    rows = list(dict.fromkeys(rows))
    if not rows:
        raise RuntimeError("perf buildid-list returned no DSO rows")
    return rows


def file_build_id(path: Path) -> str | None:
    result = subprocess.run(
        ["readelf", "-n", str(path)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=60,
        check=False,
    )
    if result.returncode != 0:
        return None
    match = _BUILD_ID_RE.search(result.stdout)
    return match.group(1).lower() if match else None


def _atomic_write(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        stream.write(data)
        temporary = Path(stream.name)
    try:
        temporary.chmod(0o755)
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def _atomic_copy(source: Path, destination: Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=destination.parent, delete=False) as stream:
        temporary = Path(stream.name)
    try:
        shutil.copy2(source, temporary, follow_symlinks=True)
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)


def _is_kernel_path(path: str) -> bool:
    return (
        path == "/proc/kcore"
        or path.startswith("[kernel.")
        # perf prints kernel modules as [ip_tables], [overlay], etc.
        or (
            bool(re.fullmatch(r"\[[A-Za-z0-9_-]+\]", path))
            and path not in {"[vdso]", "[unknown]", "[anon]"}
        )
        or bool(_KERNEL_MODULE_RE.search(path))
    )


def _object_path(output_root: Path, build_id: str) -> Path:
    if not re.fullmatch(r"[0-9a-f]{8,128}", build_id):
        raise ValueError(f"invalid build ID: {build_id!r}")
    return output_root / ".build-id" / build_id[:2] / build_id[2:] / "elf"


def _write_manifest(
    manifest: Path, rows: list[tuple[str, str, str]], *, merge: bool
) -> None:
    merged = set(rows)
    if merge and manifest.is_file():
        for line in manifest.read_text(encoding="utf-8").splitlines()[1:]:
            parts = line.split("\t")
            if len(parts) == 3:
                merged.add(tuple(parts))
    manifest.parent.mkdir(parents=True, exist_ok=True)
    manifest.write_text(
        "build_id\toriginal_path\tstored_path\n"
        + "".join("\t".join(row) + "\n" for row in sorted(merged)),
        encoding="utf-8",
    )


def _merge_manifest(output_root: Path, rows: list[tuple[str, str, str]]) -> None:
    _write_manifest(output_root / "manifest.tsv", rows, merge=True)


def archive_perf_dsos(
    perf_data: Path, output_root: Path, coverage_path: Path
) -> list[tuple[str, str, str]]:
    output_root.mkdir(parents=True, exist_ok=True)
    archived: list[tuple[str, str, str]] = []
    accessible: list[dict[str, str]] = []
    missing: list[dict[str, str]] = []
    kernel_build_ids: list[str] = []

    for build_id, recorded_path in recorded_dsos(perf_data):
        if _is_kernel_path(recorded_path):
            kernel_build_ids.append(build_id)
            continue

        if recorded_path == "[vdso]":
            try:
                image = capture_vdso()
                captured_id = elf_build_id(image)
                if captured_id != build_id:
                    raise RuntimeError(
                        f"captured VDSO build-id mismatch: {captured_id or '<missing>'}"
                    )
                destination = output_root / "vdso" / "vdso.so"
                _atomic_write(destination, image)
                stored = "vdso/vdso.so"
                archived.append((build_id, recorded_path, stored))
                accessible.append(
                    {"build_id": build_id, "original_path": recorded_path, "stored_path": stored}
                )
            except Exception as exc:
                missing.append(
                    {"build_id": build_id, "original_path": recorded_path, "reason": str(exc)}
                )
            continue

        normalized = recorded_path.removesuffix(" (deleted)")
        source = Path(normalized)
        if not source.is_absolute() or normalized.startswith(_PSEUDO_FILESYSTEM_PREFIXES):
            missing.append(
                {"build_id": build_id, "original_path": recorded_path, "reason": "unsupported path"}
            )
            continue

        if not build_id:
            missing.append(
                {
                    "build_id": build_id,
                    "original_path": recorded_path,
                    "reason": "missing build ID",
                }
            )
            continue

        if not source.is_file():
            missing.append(
                {"build_id": build_id, "original_path": recorded_path, "reason": "source missing"}
            )
            continue

        actual_build_id = file_build_id(source) if build_id else None
        if build_id and actual_build_id != build_id:
            missing.append(
                {
                    "build_id": build_id,
                    "original_path": recorded_path,
                    "reason": f"build-id mismatch: {actual_build_id or '<missing>'}",
                }
            )
            continue

        destination = _object_path(output_root, build_id)
        _atomic_copy(source, destination)
        if build_id and file_build_id(destination) != build_id:
            destination.unlink(missing_ok=True)
            missing.append(
                {"build_id": build_id, "original_path": recorded_path, "reason": "copied build-id mismatch"}
            )
            continue
        stored = destination.relative_to(output_root).as_posix()
        archived.append((build_id, recorded_path, stored))
        accessible.append(
            {"build_id": build_id, "original_path": recorded_path, "stored_path": stored}
        )

    _merge_manifest(output_root, archived)
    case_manifest = coverage_path.parent / "dso-manifest.tsv"
    _write_manifest(case_manifest, archived, merge=False)
    coverage = {
        "dso_archive_status": "archived" if not missing else "incomplete",
        "dso_required_count": len(accessible) + len(missing),
        "dso_archived_count": len(accessible),
        "dso_missing_count": len(missing),
        "dso_missing": missing,
        "kernel_build_ids": sorted(set(kernel_build_ids)),
        "dso_manifest": str(case_manifest),
    }
    coverage_path.parent.mkdir(parents=True, exist_ok=True)
    coverage_path.write_text(
        json.dumps(coverage, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    return archived


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("perf_data", type=Path)
    parser.add_argument("output_root", type=Path)
    parser.add_argument("--coverage", required=True, type=Path)
    args = parser.parse_args()
    archived = archive_perf_dsos(args.perf_data, args.output_root, args.coverage)
    for build_id, original, stored in archived:
        print(f"[dso] archived {original} -> {stored} (build-id={build_id})")
    coverage = json.loads(args.coverage.read_text(encoding="utf-8"))
    for item in coverage["dso_missing"]:
        print(
            f"[dso] missing {item['original_path']} "
            f"(build-id={item['build_id'] or '<missing>'}): {item['reason']}"
        )
    if coverage["dso_archive_status"] != "archived":
        raise SystemExit(1)


if __name__ == "__main__":
    main()
