#!/usr/bin/env bash
set -euo pipefail

CAFFE_BIN="${CAFFE_BIN:-/workspace/build/tools/caffe}"
PERF_LIB_DIR="${CAFFE_PERF_LIB_DIR:-/workspace/perf-libs}"
RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
METADATA="$RESULTS_DIR/caffe-openblas-runtime.txt"
copy_tmp=""
metadata_tmp=""

cleanup() {
    [ -z "$copy_tmp" ] || rm -f "$copy_tmp"
    [ -z "$metadata_tmp" ] || rm -f "$metadata_tmp"
}
trap cleanup EXIT

mkdir -p "$RESULTS_DIR"
rm -f "$METADATA"
test -x "$CAFFE_BIN" || { echo "ERROR: Caffe binary is not executable: $CAFFE_BIN" >&2; exit 1; }
mkdir -p "$PERF_LIB_DIR"

ldd_output=$(ldd "$CAFFE_BIN") || { echo "ERROR: failed to inspect Caffe runtime dependencies" >&2; exit 1; }
openblas_link=$(printf '%s\n' "$ldd_output" | awk '
    $1 ~ /^libopenblas/ && $2 == "=>" {
        soname=$1
        line=$0
        sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+=>[[:space:]]+/, "", line)
        sub(/[[:space:]]+\(0x[[:xdigit:]]+\)[[:space:]]*$/, "", line)
        print soname "\t" line
        exit
    }
')
[ -n "$openblas_link" ] || { echo "ERROR: Caffe is not linked to OpenBLAS" >&2; exit 1; }
IFS=$'\t' read -r soname source_path <<< "$openblas_link"
test -f "$source_path" || { echo "ERROR: OpenBLAS source is not a regular file: $source_path" >&2; exit 1; }

readelf_output=$(readelf -d "$source_path") || { echo "ERROR: failed to inspect OpenBLAS SONAME" >&2; exit 1; }
actual_soname=$(printf '%s\n' "$readelf_output" | awk '/\(SONAME\)/ { line=$0; sub(/^.*\[/, "", line); sub(/\].*$/, "", line); print line; exit }')
[ "$actual_soname" = "$soname" ] || {
    echo "ERROR: OpenBLAS SONAME mismatch: linked $soname, file declares ${actual_soname:-none}" >&2
    exit 1
}

staged_path="$PERF_LIB_DIR/$soname"
copy_tmp=$(mktemp "$PERF_LIB_DIR/.${soname}.tmp.XXXXXX")
cp -Lf "$source_path" "$copy_tmp"
mv -f "$copy_tmp" "$staged_path"
copy_tmp=""

staged_ldd=$(LD_LIBRARY_PATH="$PERF_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ldd "$CAFFE_BIN") || {
    echo "ERROR: failed to verify staged OpenBLAS resolution" >&2
    exit 1
}
resolved_path=$(printf '%s\n' "$staged_ldd" | awk -v soname="$soname" '
    $1 == soname && $2 == "=>" {
        line=$0
        sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+=>[[:space:]]+/, "", line)
        sub(/[[:space:]]+\(0x[[:xdigit:]]+\)[[:space:]]*$/, "", line)
        print line
        exit
    }
')
[ "$resolved_path" = "$staged_path" ] || {
    echo "ERROR: staged OpenBLAS was not selected: expected $staged_path, got ${resolved_path:-none}" >&2
    exit 1
}
test -f "$staged_path" || { echo "ERROR: staged OpenBLAS missing: $staged_path" >&2; exit 1; }

metadata_tmp=$(mktemp "$RESULTS_DIR/.caffe-openblas-runtime.txt.tmp.XXXXXX")
{
    echo "soname=$soname"
    echo "source=$source_path"
    echo "staged=$staged_path"
} > "$metadata_tmp"
mv -f "$metadata_tmp" "$METADATA"
metadata_tmp=""
echo "Staged OpenBLAS runtime: $staged_path"
