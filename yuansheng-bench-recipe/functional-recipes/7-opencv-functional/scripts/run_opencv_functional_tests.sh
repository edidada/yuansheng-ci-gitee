#!/usr/bin/env bash
set -euo pipefail

SOURCE_DIR="${SOURCE_DIR:-/workspace/source}"
BUILD_DIR="${BUILD_DIR:-/workspace/build}"
RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
SCRIPTS_DIR="${SCRIPTS_DIR:-$(dirname "$0")}"
TEST_DATA_DIR="${OPENCV_TEST_DATA_PATH:-/workspace/opencv_extra/testdata}"
THREADS="${OPENCV_FUNCTIONAL_THREADS:-16}"
TEST_TIMEOUT="${OPENCV_FUNCTIONAL_TEST_TIMEOUT:-3600}"
CORE_TIMEOUT="${OPENCV_FUNCTIONAL_CORE_TIMEOUT:-5400}"
ARCH="$(uname -m)"
SUITE_NAME="common-native-3-modules"
CASE_FILE="$SCRIPTS_DIR/opencv_functional_common_cases.txt"

STATUS_FILE="$RESULTS_DIR/opencv-functional-status.tsv"
TEST_LIST_FILE="$RESULTS_DIR/opencv-functional-test-list.txt"
PROGRESS_FILE="$RESULTS_DIR/opencv-functional-progress.txt"
CONFIG_LOG="$RESULTS_DIR/opencv-functional-config.log"

case "$ARCH" in
    riscv64|aarch64|arm64)
        ;;
    *)
        echo "ERROR: unsupported OpenCV functional test architecture: $ARCH" >&2
        exit 1
        ;;
esac

[[ "$THREADS" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: invalid OpenCV functional thread count: $THREADS"; exit 1; }
[[ "$TEST_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: invalid OpenCV functional timeout: $TEST_TIMEOUT"; exit 1; }
[[ "$CORE_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: invalid OpenCV core timeout: $CORE_TIMEOUT"; exit 1; }
[ -d "$BUILD_DIR/bin" ] || { echo "ERROR: OpenCV binary directory not found: $BUILD_DIR/bin"; exit 1; }
[ -d "$TEST_DATA_DIR" ] || { echo "ERROR: OpenCV test data not found: $TEST_DATA_DIR"; exit 1; }
[ -f "$CASE_FILE" ] || { echo "ERROR: OpenCV functional case list not found: $CASE_FILE"; exit 1; }

mkdir -p "$RESULTS_DIR"
# A reused workspace may contain XML from the old 14-module ARM64 suite.
# The report scans this pattern, so discard every previous module's XML.
rm -f -- "$RESULTS_DIR"/opencv-functional-*.xml
: > "$STATUS_FILE"
: > "$TEST_LIST_FILE"
: > "$PROGRESS_FILE"

while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    [ -n "${line//[[:space:]]/}" ] || continue
    [[ "$line" == *"|"* ]] || { echo "ERROR: malformed OpenCV functional case: $line"; exit 1; }
    module="${line%%|*}"
    [[ "$module" =~ ^[a-z0-9_]+$ ]] || { echo "ERROR: invalid OpenCV functional module: $module"; exit 1; }
    printf '%s\n' "$line" >> "$TEST_LIST_FILE"
done < "$CASE_FILE"

mapfile -t TEST_CASES < "$TEST_LIST_FILE"
[ "${#TEST_CASES[@]}" -gt 0 ] || { echo "ERROR: OpenCV functional case list is empty"; exit 1; }

# The GCC 15 image also contains an older system libgcc_s. Use the runtime
# selected by the compiler so C++ exception unwinding matches the build.
CXX_BIN="${CXX:-g++}"
command -v "$CXX_BIN" >/dev/null 2>&1 || { echo "ERROR: OpenCV C++ compiler not found: $CXX_BIN"; exit 1; }
GCC_RUNTIME_LIB="$("$CXX_BIN" -print-file-name=libgcc_s.so.1)"
if [ "$GCC_RUNTIME_LIB" = "libgcc_s.so.1" ] || [ ! -f "$GCC_RUNTIME_LIB" ]; then
    echo "ERROR: unable to locate the GCC runtime matching $CXX_BIN: $GCC_RUNTIME_LIB" >&2
    exit 1
fi
GCC_RUNTIME_DIR="$(dirname "$GCC_RUNTIME_LIB")"

export OPENCV_TEST_DATA_PATH="$TEST_DATA_DIR"
export LD_LIBRARY_PATH="$BUILD_DIR/lib:$GCC_RUNTIME_DIR:${LD_LIBRARY_PATH:-}"

# Use the same data policy on both architectures. REQUIRE_DATA=1 also makes
# missing optional model files fail; an opencv_extra checkout alone does not
# provide every external DNN model. Keep those failures visible.
export OPENCV_TEST_REQUIRE_DATA="${OPENCV_TEST_REQUIRE_DATA:-1}"
export OPENCV_TEST_CHECK_OPTIONAL_DATA="${OPENCV_TEST_CHECK_OPTIONAL_DATA:-0}"

{
    echo "OpenCV Common Native Functional Test Configuration"
    echo "SOURCE_DIR=$SOURCE_DIR"
    echo "BUILD_DIR=$BUILD_DIR"
    echo "RESULTS_DIR=$RESULTS_DIR"
    echo "ARCH=$ARCH"
    echo "SUITE_NAME=$SUITE_NAME"
    echo "CASE_FILE=$CASE_FILE"
    echo "CASE_COUNT=${#TEST_CASES[@]}"
    echo "THREADS=$THREADS"
    echo "TEST_TIMEOUT=$TEST_TIMEOUT"
    echo "CORE_TIMEOUT=$CORE_TIMEOUT"
    echo "CXX=$CXX_BIN"
    echo "GCC_RUNTIME_LIB=$GCC_RUNTIME_LIB"
    echo "OPENCV_TEST_DATA_PATH=$OPENCV_TEST_DATA_PATH"
    echo "OPENCV_TEST_REQUIRE_DATA=${OPENCV_TEST_REQUIRE_DATA:-<unset>}"
    echo "OPENCV_TEST_CHECK_OPTIONAL_DATA=${OPENCV_TEST_CHECK_OPTIONAL_DATA:-<unset>}"
    echo "LD_LIBRARY_PATH=$LD_LIBRARY_PATH"
    echo "EXECUTION=native (no emulator or synthetic vector-length configuration)"
    echo "TEST_LIST:"
    sed 's/^/  /' "$TEST_LIST_FILE"
} | tee "$CONFIG_LOG"

echo "Phase 1/1: running $SUITE_NAME OpenCV accuracy tests (${#TEST_CASES[@]} modules)" | tee -a "$PROGRESS_FILE"

failures=0
index=0
for test_case in "${TEST_CASES[@]}"; do
    index=$((index + 1))
    module="${test_case%%|*}"
    gtest_filter="${test_case#*|}"
    test_name="opencv_test_$module"
    test_bin="$BUILD_DIR/bin/$test_name"
    xml="$RESULTS_DIR/opencv-functional-$module.xml"
    log="$RESULTS_DIR/opencv-functional-$module.log"
    case_timeout="$TEST_TIMEOUT"
    rm -f -- "$xml"
    if [ "$module" = "core" ]; then
        case_timeout="$CORE_TIMEOUT"
    fi

    echo "[GTEST $index/${#TEST_CASES[@]}] $test_name timeout=${case_timeout}s filter=${gtest_filter:-<none>}" \
        | tee -a "$PROGRESS_FILE"
    started=$SECONDS

    if [ ! -x "$test_bin" ]; then
        status=127
        result=missing
        printf 'ERROR: required common-suite test binary is missing: %s\n' "$test_bin" | tee "$log"
    else
        cmd=("$test_bin")
        cmd+=("--test_threads=$THREADS")
        cmd+=("--skip_unstable=1" "--gtest_output=xml:$xml")
        if [ -n "$gtest_filter" ]; then
            cmd+=("--gtest_filter=$gtest_filter")
        fi
        printf 'command=' | tee "$log"
        printf '%q ' "${cmd[@]}" | tee -a "$log"
        printf '\n' | tee -a "$log"
        set +e
        timeout -k 60s "$case_timeout" "${cmd[@]}" 2>&1 \
            | tee -a "$log" \
            | sed -u "s/^/[GTEST $module] /"
        status=${PIPESTATUS[0]}
        set -e
        if [ "$status" -eq 0 ]; then
            result=success
        elif [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
            result=timeout
        else
            result=failed
        fi
    fi

    elapsed=$((SECONDS - started))
    printf '%s\t%s\t%s\t%s\t%s\n' "$module" "$result" "$status" "$elapsed" "$log" >> "$STATUS_FILE"
    echo "[GTEST DONE $index/${#TEST_CASES[@]}] $test_name status=$result exit_code=$status elapsed=${elapsed}s log=$log xml=$xml" \
        | tee -a "$PROGRESS_FILE"
    if [ "$status" -ne 0 ]; then
        failures=$((failures + 1))
    fi
done

REPORT_SCRIPT="$SCRIPTS_DIR/opencv_functional_report.py"
set +e
python3 "$REPORT_SCRIPT" \
    --xml-dir "$RESULTS_DIR" \
    --status "$STATUS_FILE" \
    --architecture "$ARCH" \
    --suite "$SUITE_NAME" \
    --json "$RESULTS_DIR/opencv-functional-test.json" \
    --md "$RESULTS_DIR/opencv-functional-test.md"
report_status=$?
set -e
if [ "$report_status" -ne 0 ]; then
    echo "ERROR: OpenCV functional report generation failed (exit_code=$report_status)" | tee -a "$PROGRESS_FILE"
    failures=$((failures + 1))
fi

echo "[FUNCTIONAL DONE] suite=$SUITE_NAME modules=${#TEST_CASES[@]} failures=$failures report_status=$report_status" \
    | tee -a "$PROGRESS_FILE"

if [ "$failures" -ne 0 ]; then
    exit 1
fi
