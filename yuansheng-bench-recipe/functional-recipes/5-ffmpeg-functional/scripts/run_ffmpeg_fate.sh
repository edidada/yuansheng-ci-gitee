#!/usr/bin/env bash
set -euo pipefail

# Upstream FFmpeg functional test (FATE), ported from the "run_fate" job of
# .forgejo/workflows/test.yml.  Everything QEMU-specific in upstream's
# run_fate_full matrix (--target-exec=qemu-riscv64, cross toolchain images) is
# dropped: this runs natively on real RISC-V and ARM hardware.

SOURCE_DIR="${SOURCE_DIR:-/workspace/source}"
FATE_BUILD_DIR="${FFMPEG_FATE_BUILD_DIR:-/workspace/fate-build}"
RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
SAMPLES_DIR="${FFMPEG_FATE_SAMPLES_DIR:-/workspace/fate-suite}"
WORKSPACE_DIR="${FFMPEG_FATE_WORKSPACE_DIR:-${RESULTS_DIR%/*}}"
CONFIGURE_OPTIONS="${FFMPEG_FATE_CONFIGURE:---enable-gpl --enable-nonfree --enable-memory-poisoning --assert-level=2 --disable-doc}"
FATE_TARGETS="${FFMPEG_FATE_TARGETS:-fate fate-build}"
BUILD_JOBS="${FFMPEG_FATE_BUILD_JOBS:-16}"
FATE_JOBS="${FFMPEG_FATE_JOBS:-16}"
USE_SAMPLES="${FFMPEG_FATE_USE_SAMPLES:-1}"
MIN_SAMPLE_FILES="${FFMPEG_FATE_MIN_SAMPLE_FILES:-1000}"
FATE_TIMEOUT="${FFMPEG_FATE_TIMEOUT:-18000}"
KEEP_GOING="${FFMPEG_FATE_KEEP_GOING:-1}"
CC="${CC:-gcc}"
CXX="${CXX:-g++}"
ARCH_CFLAGS="${ARCH_CFLAGS:-}"
FATE_CFLAGS="${FFMPEG_FATE_CFLAGS:--g -fno-omit-frame-pointer}"
FATE_LDFLAGS="${LDFLAGS:--Wl,--build-id}"
PROGRESS_EVERY="${FFMPEG_FATE_PROGRESS_EVERY:-25}"

CONFIG_LOG="$RESULTS_DIR/ffmpeg-fate-config.txt"
BUILD_LOG="$RESULTS_DIR/ffmpeg-fate-build.log"
TEST_LOG="$RESULTS_DIR/ffmpeg-fate-test.log"
LIST_FILE="$RESULTS_DIR/ffmpeg-fate-test-list.txt"
FAILURE_LOG="$RESULTS_DIR/ffmpeg-fate-failures.txt"
PROGRESS="$RESULTS_DIR/ffmpeg-fate-progress.txt"

mkdir -p "$FATE_BUILD_DIR" "$RESULTS_DIR"
: > "$PROGRESS"
: > "$FAILURE_LOG"

# FFmpeg's configure runs a thousand silent compile probes and prints nothing
# until its final summary. This can stay quiet for many minutes on native
# RISC-V hardware, which is indistinguishable from a hang in the stage log, so
# long steps get a heartbeat.
HEARTBEAT_PID=""
heartbeat_stop() {
    if [ -n "${HEARTBEAT_PID:-}" ]; then
        kill "$HEARTBEAT_PID" 2>/dev/null || true
        wait "$HEARTBEAT_PID" 2>/dev/null || true
        HEARTBEAT_PID=""
    fi
}
heartbeat_start() {
    local label="$1" interval="${2:-30}"
    heartbeat_stop
    (
        waited=0
        # 1s granularity: bash does not act on the kill from heartbeat_stop
        # while it is waiting for a long foreground sleep, so a "sleep
        # $interval" here would make every stop block for up to $interval.
        while sleep 1; do
            waited=$((waited + 1))
            [ $((waited % interval)) -eq 0 ] || continue
            printf '[HEARTBEAT] %s: running, %ss elapsed\n' "$label" "$waited"
        done
    ) &
    HEARTBEAT_PID=$!
}
trap heartbeat_stop EXIT

test -x "$SOURCE_DIR/configure" || { echo "ERROR: FFmpeg configure script missing: $SOURCE_DIR/configure"; exit 1; }
for tool in make python3 perl diff "$CC"; do
    command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: required tool missing: $tool"; exit 1; }
done
for value in "$BUILD_JOBS" "$FATE_JOBS" "$MIN_SAMPLE_FILES" "$FATE_TIMEOUT" "$PROGRESS_EVERY"; do
    [[ "$value" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: invalid positive integer: $value"; exit 1; }
done
case "$USE_SAMPLES" in
    0|1) ;;
    *) echo "ERROR: FFMPEG_FATE_USE_SAMPLES must be 0 or 1: $USE_SAMPLES"; exit 1 ;;
esac
if [ "$USE_SAMPLES" = 1 ]; then
    # Checkout exposes the read-only shared host mirror through this workspace
    # path before the functional container starts.
    case "$SAMPLES_DIR" in
        "$WORKSPACE_DIR"/*) ;;
        *) echo "ERROR: FATE samples directory must live below $WORKSPACE_DIR: $SAMPLES_DIR"; exit 1 ;;
    esac
fi

configure_options=()
for option in $CONFIGURE_OPTIONS; do
    [[ "$option" =~ ^--[a-z0-9][a-z0-9-]*(=[A-Za-z0-9_.,:=/+-]+)?$ ]] \
        || { echo "ERROR: unsupported FFmpeg configure option: $option"; exit 1; }
    configure_options+=("$option")
done
fate_targets=()
for target in $FATE_TARGETS; do
    [[ "$target" =~ ^fate[A-Za-z0-9_-]*$ ]] || { echo "ERROR: unsupported FATE target: $target"; exit 1; }
    fate_targets+=("$target")
done
[ "${#fate_targets[@]}" -gt 0 ] || { echo "ERROR: no FATE target selected"; exit 1; }

FFMPEG_GIT_COMMIT=$(git -C "$SOURCE_DIR" rev-parse HEAD 2>/dev/null || echo unknown)
SELECTED_CASE="${FUNCTIONAL_SELECTED_CASE:-unknown}"
# upstream-fate and upstream-fate-no-samples both run "fate fate-build", but
# over very different test sets, so the archived report records whether the
# shared sample use was enabled.
if [ "$USE_SAMPLES" = 1 ]; then
    SAMPLE_SOURCE="shared Checkout mirror ($SAMPLES_DIR)"
else
    SAMPLE_SOURCE="none (upstream sample-free subset)"
fi
{
    echo "FFmpeg FATE functional test (upstream .forgejo/workflows/test.yml run_fate)"
    echo "SOURCE_DIR=$SOURCE_DIR"
    echo "FFMPEG_GIT_COMMIT=$FFMPEG_GIT_COMMIT"
    echo "FUNCTIONAL_SELECTED_CASE=$SELECTED_CASE"
    echo "SAMPLE_SOURCE=$SAMPLE_SOURCE"
    echo "FATE_BUILD_DIR=$FATE_BUILD_DIR"
    echo "SAMPLES_DIR=$SAMPLES_DIR"
    echo "USE_SAMPLES=$USE_SAMPLES"
    echo "CONFIGURE_OPTIONS=$CONFIGURE_OPTIONS"
    echo "FATE_TARGETS=$FATE_TARGETS"
    echo "BUILD_JOBS=$BUILD_JOBS"
    echo "FATE_JOBS=$FATE_JOBS"
    echo "KEEP_GOING=$KEEP_GOING"
    echo "FATE_TIMEOUT=$FATE_TIMEOUT"
    echo "ARCH=$(uname -m)"
    echo "CC=$CC"
    echo "FATE_CFLAGS=$FATE_CFLAGS"
    echo "ARCH_CFLAGS=${ARCH_CFLAGS:-<none>}"
    echo "Native run: no QEMU, no --target-exec, no VLEN matrix."
    "$CC" --version | head -1
} | tee "$CONFIG_LOG"

make_args=()
if [ "$USE_SAMPLES" = 1 ]; then
    echo "[1/5] Using the shared fate-suite prepared by Checkout at $SAMPLES_DIR" | tee -a "$PROGRESS"
    if [ ! -d "$SAMPLES_DIR" ]; then
        {
            echo "ERROR: shared fate-suite is missing: $SAMPLES_DIR"
            echo "Checkout must sync the host mirror before upstream-fate starts."
        } | tee -a "$PROGRESS"
        exit 1
    fi
    sample_count=$(find -L "$SAMPLES_DIR" -type f | wc -l | tr -d ' ')
    if [ "$sample_count" -lt "$MIN_SAMPLE_FILES" ]; then
        echo "ERROR: shared fate-suite has $sample_count file(s), expected at least $MIN_SAMPLE_FILES." \
            | tee -a "$PROGRESS"
        exit 1
    fi
    sample_bytes=$(du -L -sb "$SAMPLES_DIR" 2>/dev/null | cut -f1 || echo unknown)
    echo "shared fate-suite ready: $sample_count file(s), $sample_bytes byte(s)" | tee -a "$PROGRESS"
    make_args+=("SAMPLES=$SAMPLES_DIR")
else
    echo "[1/5] Skipping shared fate-suite for $SELECTED_CASE" | tee -a "$PROGRESS"
fi

echo "[2/5] Configuring FFmpeg with the upstream FATE options (this step prints nothing until it finishes)" | tee -a "$PROGRESS"
heartbeat_start "configure" 30
set +e
(
    cd "$FATE_BUILD_DIR"
    "$SOURCE_DIR/configure" \
        --cc="$CC" \
        --cxx="$CXX" \
        --extra-cflags="$FATE_CFLAGS $ARCH_CFLAGS" \
        --extra-ldflags="$FATE_LDFLAGS" \
        "${configure_options[@]}"
) 2>&1 | tee "$BUILD_LOG" | tee -a "$CONFIG_LOG"
configure_status=${PIPESTATUS[0]}
set -e
heartbeat_stop
if [ "$configure_status" -ne 0 ]; then
    echo "ERROR: configure failed with exit code $configure_status" | tee -a "$PROGRESS"
    exit "$configure_status"
fi

echo "[3/5] Building FFmpeg with $BUILD_JOBS jobs" | tee -a "$PROGRESS"
set +e
make -C "$FATE_BUILD_DIR" -j"$BUILD_JOBS" 2>&1 | tee -a "$BUILD_LOG" | sed -u 's/^/[BUILD] /'
build_status=${PIPESTATUS[0]}
set -e
if [ "$build_status" -ne 0 ]; then
    echo "ERROR: build failed with exit code $build_status" | tee -a "$PROGRESS"
    exit "$build_status"
fi

echo "[4/5] Expanding the FATE test list" | tee -a "$PROGRESS"
make -C "$FATE_BUILD_DIR" fate-list "${make_args[@]}" 2>/dev/null | grep -E '^fate-' > "$LIST_FILE" || true
total=0
if [ -s "$LIST_FILE" ]; then
    if [ "$FATE_TARGETS" = "fate-checkasm" ]; then
        total=$(grep -c '^fate-checkasm-' "$LIST_FILE" || true)
    else
        total=$(wc -l < "$LIST_FILE" | tr -d ' ')
    fi
fi
echo "FATE tests registered: $total" | tee -a "$PROGRESS"

make -C "$FATE_BUILD_DIR" fate-clear-reports >/dev/null 2>&1 || true

echo "[5/5] Running: make ${fate_targets[*]} ${make_args[*]} -j$FATE_JOBS" | tee -a "$PROGRESS"
keep_going_args=()
if [ "$KEEP_GOING" = 1 ]; then
    # tests/fate.sh (the official FATE client) also runs the suite with -k so a
    # single failure does not hide the rest of the results.
    keep_going_args+=("-k")
fi

FATE_STARTED=$SECONDS
set +e
(
    cd "$FATE_BUILD_DIR"
    timeout -k 60s "$FATE_TIMEOUT" make "${fate_targets[@]}" "${make_args[@]}" \
        -j"$FATE_JOBS" "${keep_going_args[@]}"
) 2>&1 | tee "$TEST_LOG" | awk -v total="$total" -v every="$PROGRESS_EVERY" -v progress="$PROGRESS" '
    /^TEST[ \t]/ {
        count++
        if (every > 0 && (count % every == 0)) {
            line = sprintf("[FATE %d/%s] %s", count, (total > 0 ? total : "?"), $2)
            print line
            print line >> progress
            fflush(progress)
        }
        print
        fflush()
        next
    }
    { print; fflush() }
    END {
        line = sprintf("[FATE DONE] executed %d test invocation(s)", count)
        print line
        print line >> progress
        fflush(progress)
    }'
FATE_STATUS=${PIPESTATUS[0]}
set -e

if [ "$FATE_STATUS" -eq 124 ] || [ "$FATE_STATUS" -eq 137 ]; then
    FATE_RESULT=timeout
    echo "FATE run timed out after ${FATE_TIMEOUT}s" | tee -a "$PROGRESS"
elif [ "$FATE_STATUS" -ne 0 ]; then
    FATE_RESULT=failed
    echo "FATE run reported failures (exit_code=$FATE_STATUS)" | tee -a "$PROGRESS"
else
    FATE_RESULT=success
    echo "FATE run completed successfully" | tee -a "$PROGRESS"
fi

# Upstream dumps every *.err file after the run; keep the same evidence.
find "$FATE_BUILD_DIR/tests" -name '*.err' -print -exec cat {} \; >> "$FAILURE_LOG" 2>/dev/null || true

REPORT_SCRIPT="${SCRIPTS_DIR:-$(dirname "$0")}/ffmpeg_fate_report.py"
set +e
python3 "$REPORT_SCRIPT" \
    --reports "$FATE_BUILD_DIR/tests/data/fate" \
    --list "$LIST_FILE" \
    --log "$TEST_LOG" \
    --exit-code "$FATE_STATUS" \
    --targets "$FATE_TARGETS" \
    --case "$SELECTED_CASE" \
    --sample-source "$SAMPLE_SOURCE" \
    --json "$RESULTS_DIR/ffmpeg-functional-test.json" \
    --md "$RESULTS_DIR/ffmpeg-functional-test.md"
REPORT_STATUS=$?
set -e
if [ "$REPORT_STATUS" -ne 0 ]; then
    echo "WARN: FFmpeg FATE report generation failed with exit code $REPORT_STATUS"
fi

echo "[FATE DONE] status=$FATE_RESULT exit_code=$FATE_STATUS report_status=$REPORT_STATUS elapsed=$((SECONDS - FATE_STARTED))s log=$TEST_LOG" \
    | tee -a "$PROGRESS"

exit "$FATE_STATUS"
