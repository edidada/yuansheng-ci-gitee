#!/usr/bin/env bash
# Emit the FFmpeg benchmark case list for the selected suite.
#
# Usage: ffmpeg_case_list.sh [dev]
#
# FFMPEG_BENCH_SUITE selects which upstream-derived workloads run:
#   media    - fixed-frame "ffmpeg -benchmark" cases over FATE suite bitstreams
#   checkasm - upstream "checkasm --bench" per DSP module
#   all      - both, media first
#
# The list is expanded exactly once per run; profile_ffmpeg_bench.sh writes the
# expansion to $RESULTS_DIR/test_list.txt and drives perf stat, perf record, the
# CSV and the artifacts from that single file.
set -euo pipefail

SUITE="${FFMPEG_BENCH_SUITE:-media}"
MODE="${1:-full}"
CASE_DIR="${FFMPEG_CASE_DIR:-$(dirname "$0")}"

case "$MODE" in
    full|dev) ;;
    *) echo "ERROR: invalid case list mode: $MODE" >&2; exit 1 ;;
esac

media_file="$CASE_DIR/ffmpeg_media_cases.txt"
checkasm_file="$CASE_DIR/ffmpeg_checkasm_cases.txt"
if [ "$MODE" = dev ]; then
    media_file="$CASE_DIR/ffmpeg_media_dev_cases.txt"
    checkasm_file="$CASE_DIR/ffmpeg_checkasm_dev_cases.txt"
fi

files=()
case "$SUITE" in
    media) files=("$media_file") ;;
    checkasm) files=("$checkasm_file") ;;
    all) files=("$media_file" "$checkasm_file") ;;
    *) echo "ERROR: invalid FFMPEG_BENCH_SUITE: $SUITE" >&2; exit 1 ;;
esac

for file in "${files[@]}"; do
    [ -f "$file" ] || { echo "ERROR: case list missing: $file" >&2; exit 1; }
    cat "$file"
done
