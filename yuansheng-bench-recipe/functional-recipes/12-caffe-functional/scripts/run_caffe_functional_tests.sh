#!/usr/bin/env bash
set -euo pipefail

SOURCE_DIR="${SOURCE_DIR:-/workspace/source}"
BUILD_DIR="${BUILD_DIR:-/workspace/build}"
RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
SELECTOR="${CAFFE_FUNCTIONAL_SELECTOR:-upstream-all}"
CASE_LIST="${CAFFE_FUNCTIONAL_CASE_LIST:-caffe_functional_cases.txt}"
CASE_TIMEOUT="${CAFFE_FUNCTIONAL_CASE_TIMEOUT:-3600}"
FULL_TIMEOUT="${CAFFE_FUNCTIONAL_FULL_TIMEOUT:-21600}"
CAFFE_MAKE_JOBS="${CAFFE_MAKE_JOBS:-8}"
TEST_BIN="${CAFFE_TEST_BIN:-$BUILD_DIR/test/test.testbin}"
RAW_JSONL="$RESULTS_DIR/caffe-functional-raw.jsonl"
MAIN_LOG="$RESULTS_DIR/caffe-functional-test.log"
REPORT_SCRIPT="${SCRIPTS_DIR:-$(dirname "$0")}/caffe_functional_report.py"

mkdir -p "$RESULTS_DIR"
: > "$RAW_JSONL"
: > "$MAIN_LOG"
ARCH=$(uname -m)
case "$ARCH" in
    riscv64|aarch64) ;;
    *) echo "ERROR: native riscv64 or aarch64 required, got $ARCH" | tee -a "$MAIN_LOG" >&2; exit 1 ;;
esac
test -d "$SOURCE_DIR" || { echo "ERROR: Caffe source missing" | tee -a "$MAIN_LOG"; exit 1; }
test -d "$BUILD_DIR" || { echo "ERROR: shared Caffe build missing" | tee -a "$MAIN_LOG"; exit 1; }
test -x "$TEST_BIN" || { echo "ERROR: test.testbin missing: $TEST_BIN" | tee -a "$MAIN_LOG"; exit 1; }
test -f "$CASE_LIST" || { echo "ERROR: functional case list missing: $CASE_LIST" | tee -a "$MAIN_LOG"; exit 1; }
test -f "$REPORT_SCRIPT" || { echo "ERROR: report script missing: $REPORT_SCRIPT" | tee -a "$MAIN_LOG"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 missing" | tee -a "$MAIN_LOG"; exit 1; }
command -v make >/dev/null 2>&1 || { echo "ERROR: make missing" | tee -a "$MAIN_LOG"; exit 1; }

export PYTHONPATH="$BUILD_DIR/python:$SOURCE_DIR/python:$SOURCE_DIR/python/caffe/test:${PYTHONPATH:-}"

safe_name() {
    printf '%s' "$1" | sed 's/[^A-Za-z0-9_.-]/_/g'
}

classify_exit() {
    local code="$1"
    if [ "$code" -eq 124 ] || [ "$code" -eq 137 ]; then echo TIMEOUT
    elif [ "$code" -eq 132 ] || [ "$code" -eq 134 ] || [ "$code" -eq 136 ] || [ "$code" -eq 139 ]; then echo CRASHED
    elif [ "$code" -ne 0 ]; then echo FAILED
    else echo PASSED
    fi
}

append_result() {
    local selector="$1" logical_case="$2" test_name="$3" command="$4"
    local duration="$5" exit_code="$6" status="$7" log_path="$8"
    python3 - "$RAW_JSONL" "$selector" "$logical_case" "$test_name" "$command" \
        "$duration" "$exit_code" "$status" "$log_path" <<'PY'
import json
import sys

path, selector, logical_case, test_name, command, duration, exit_code, status, log_path = sys.argv[1:]
record = {
    "selector": selector,
    "logical_case": logical_case,
    "test_name": test_name,
    "command": command,
    "duration_seconds": float(duration),
    "exit_code": int(exit_code),
    "status": status,
    "log_path": log_path,
}
with open(path, "a", encoding="utf-8") as handle:
    handle.write(json.dumps(record, ensure_ascii=False) + "\n")
PY
}

write_progress() {
    local phase="$1" index="$2" total="$3" logical_case="$4" status="$5"
    {
        echo "phase=$phase"
        echo "status=$status"
        echo "index=$index"
        echo "total=$total"
        echo "case=$logical_case"
        echo "updated_at=$(date -Iseconds)"
    } > "$RESULTS_DIR/progress.txt"
}

generate_reports() {
    python3 "$REPORT_SCRIPT" \
        --raw "$RAW_JSONL" \
        --json "$RESULTS_DIR/caffe-functional-test.json" \
        --md "$RESULTS_DIR/caffe-functional-test.md" \
        --csv "$RESULTS_DIR/caffe-functional-test.csv" \
        --xlsx "$RESULTS_DIR/caffe-functional-test.xlsx"
}

write_metadata() {
    python3 - "$RESULTS_DIR/caffe-functional-metadata.json" "$SELECTOR" <<'PY'
import json
import platform
import subprocess
import sys

import caffe
import google.protobuf
import numpy

path, selector = sys.argv[1:]

def command(*args):
    result = subprocess.run(args, text=True, capture_output=True, check=False)
    return (result.stdout or result.stderr).strip()

payload = {
    "selector": selector,
    "architecture": platform.machine(),
    "caffe_version": getattr(caffe, "__version__", "BVLC/Caffe 1.0"),
    "source_commit": command("git", "-C", "/workspace/source", "rev-parse", "HEAD"),
    "compiler": command("g++-15", "--version").splitlines()[0],
    "boost_python": command("rpm", "-qa", "boost*").splitlines(),
    "python": sys.version.replace("\n", " "),
    "numpy": numpy.__version__,
    "protobuf": google.protobuf.__version__,
    "caffe_module": getattr(caffe, "__file__", ""),
}
with open(path, "w", encoding="utf-8") as handle:
    json.dump(payload, handle, indent=2)
PY
}

expand_gtest_filter() {
    local list_file="$1" filter="$2" output_file="$3"
    python3 - "$list_file" "$filter" "$output_file" <<'PY'
import fnmatch
import sys

list_path, expression, output_path = sys.argv[1:]
positive_text, separator, negative_text = expression.partition("-")
positives = [item for item in positive_text.split(":") if item] or ["*"]
negatives = [item for item in negative_text.split(":") if item] if separator else []
suite = ""
tests = []
with open(list_path, encoding="utf-8", errors="replace") as handle:
    for raw in handle:
        line = raw.rstrip()
        if not line or line.startswith("Running main()"):
            continue
        if not line[0].isspace() and line.split("#", 1)[0].rstrip().endswith("."):
            suite = line.split("#", 1)[0].strip()
            continue
        if suite and line[0].isspace():
            test = line.split("#", 1)[0].strip()
            if test:
                tests.append(suite + test)
selected = [
    name for name in tests
    if any(fnmatch.fnmatchcase(name, pattern) for pattern in positives)
    and not any(fnmatch.fnmatchcase(name, pattern) for pattern in negatives)
]
with open(output_path, "w", encoding="utf-8") as handle:
    handle.write("\n".join(selected) + ("\n" if selected else ""))
print(len(selected))
PY
}

run_representative() {
    local list_log="$RESULTS_DIR/caffe-functional-gtest-list.log"
    set +e
    "$TEST_BIN" --gtest_list_tests > "$list_log" 2>&1
    local list_exit=$?
    set -e
    if [ "$list_exit" -ne 0 ]; then
        echo "ERROR: --gtest_list_tests failed" | tee -a "$MAIN_LOG"
        append_result "$SELECTOR" gtest_list gtest_list_tests "$TEST_BIN --gtest_list_tests" 0 "$list_exit" FAILED "$list_log"
        return 1
    fi

    local total index failures kind logical test_spec safe selected_file selected_count log_file
    local started elapsed exit_code status command_string
    total=$(grep -Ec '^(cpp|python)\|' "$CASE_LIST")
    index=0
    failures=0
    while IFS='|' read -r kind logical test_spec extra; do
        [ "$kind" = cpp ] || [ "$kind" = python ] || continue
        if [ -n "${extra:-}" ] || [ -z "$logical" ] || [ -z "$test_spec" ]; then
            echo "ERROR: malformed functional case line for $logical" | tee -a "$MAIN_LOG"
            failures=$((failures + 1))
            continue
        fi
        index=$((index + 1))
        selected_count=""
        safe=$(safe_name "$logical")
        log_file="$RESULTS_DIR/caffe-functional-${safe}.log"
        started=$(date +%s)
        write_progress representative "$index" "$total" "$logical" running
        if [ "$kind" = cpp ]; then
            selected_file="$RESULTS_DIR/caffe-functional-selected-${safe}.txt"
            selected_count=$(expand_gtest_filter "$list_log" "$test_spec" "$selected_file")
            if [ "$selected_count" -eq 0 ]; then
                echo "ERROR: required filter selected zero tests: $test_spec" | tee "$log_file" | tee -a "$MAIN_LOG"
                append_result "$SELECTOR" "$logical" "$test_spec" "$TEST_BIN --gtest_filter=$test_spec" 0 2 FAILED "$log_file"
                write_progress representative "$index" "$total" "$logical" FAILED
                failures=$((failures + 1))
                continue
            fi
            cmd=("$TEST_BIN" "--gtest_filter=$test_spec")
        else
            cmd=(python3 -m unittest "$test_spec")
        fi
        printf -v command_string '%q ' "${cmd[@]}"
        echo "[REPRESENTATIVE $index/$total] $logical selected=${selected_count:-module}" | tee -a "$MAIN_LOG"
        set +e
        (
            cd "$SOURCE_DIR"
            timeout -k 30s "$CASE_TIMEOUT" "${cmd[@]}"
        ) 2>&1 | tee "$log_file" | tee -a "$MAIN_LOG"
        exit_code=${PIPESTATUS[0]}
        set -e
        status=$(classify_exit "$exit_code")
        elapsed=$(($(date +%s) - started))
        append_result "$SELECTOR" "$logical" "$test_spec" "$command_string" "$elapsed" "$exit_code" "$status" "$log_file"
        write_progress representative "$index" "$total" "$logical" "$status"
        [ "$status" = PASSED ] || failures=$((failures + 1))
    done < "$CASE_LIST"
    [ "$failures" -eq 0 ]
}

run_full_cpp() {
    local selector="$1"
    local log_file="$RESULTS_DIR/caffe-functional-${selector}-runtest.log"
    local started exit_code status elapsed command_string
    cmd=(make -C "$BUILD_DIR" -j"$CAFFE_MAKE_JOBS" runtest)
    printf -v command_string '%q ' "${cmd[@]}"
    started=$(date +%s)
    write_progress "$selector" 1 1 runtest running
    set +e
    timeout -k 60s "$FULL_TIMEOUT" "${cmd[@]}" 2>&1 | tee "$log_file" | tee -a "$MAIN_LOG"
    exit_code=${PIPESTATUS[0]}
    set -e
    status=$(classify_exit "$exit_code")
    elapsed=$(($(date +%s) - started))
    append_result "$selector" runtest-full runtest "$command_string" "$elapsed" "$exit_code" "$status" "$log_file"
    write_progress "$selector" 1 1 runtest "$status"
    [ "$status" = PASSED ]
}

run_full_python() {
    local selector="$1"
    local log_file="$RESULTS_DIR/caffe-functional-${selector}-pytest.log"
    local started exit_code status elapsed command_string
    cmd=(make -C "$BUILD_DIR" -j"$CAFFE_MAKE_JOBS" pytest)
    printf -v command_string '%q ' "${cmd[@]}"
    started=$(date +%s)
    write_progress "$selector" 1 1 pytest running
    set +e
    timeout -k 60s "$FULL_TIMEOUT" "${cmd[@]}" 2>&1 | tee "$log_file" | tee -a "$MAIN_LOG"
    exit_code=${PIPESTATUS[0]}
    set -e
    status=$(classify_exit "$exit_code")
    elapsed=$(($(date +%s) - started))
    append_result "$selector" pytest-full pytest "$command_string" "$elapsed" "$exit_code" "$status" "$log_file"
    write_progress "$selector" 1 1 pytest "$status"
    [ "$status" = PASSED ]
}

echo "Caffe functional selector=$SELECTOR source=$SOURCE_DIR build=$BUILD_DIR" | tee -a "$MAIN_LOG"
write_metadata
failures=0
case "$SELECTOR" in
    representative)
        run_representative || failures=$((failures + 1))
        ;;
    runtest-full)
        run_full_cpp "runtest-full" || failures=$((failures + 1))
        ;;
    pytest-full)
        run_full_python "pytest-full" || failures=$((failures + 1))
        ;;
    upstream-all)
        if ! run_full_cpp "upstream-all"; then
            failures=$((failures + 1))
            generate_reports
            echo "upstream-all stopped after failed C++ aggregate" | tee -a "$MAIN_LOG"
            exit 1
        fi
        run_full_python "upstream-all" || failures=$((failures + 1))
        ;;
    *)
        echo "ERROR: unknown Caffe functional selector: $SELECTOR" | tee -a "$MAIN_LOG"
        exit 1
        ;;
esac

generate_reports
if [ "$failures" -ne 0 ]; then
    echo "Caffe functional selector completed with failures" | tee -a "$MAIN_LOG"
    exit 1
fi
echo "Caffe functional selector completed" | tee -a "$MAIN_LOG"
