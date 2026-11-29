#!/usr/bin/env bash
# OpenCV perf benchmark profiler: runs perf stat and perf record over
# opencv_perf_* module binaries in two distinct phases.
set -euo pipefail

RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
BUILD_DIR="${BUILD_DIR:-/workspace/build}"
SOURCE_DIR="${SOURCE_DIR:-/workspace/source}"
PROJECT="${PROJECT_NAME:-opencv-perf-benchmark}"
PERF_RECORD_DIR="$RESULTS_DIR/perf_record"
OUTPUT_DIR="$RESULTS_DIR/opencv_outputs"

STAT_ENABLED="${PROFILE_STAT_ENABLED:-1}"
RECORD_ENABLED="${PERF_RECORD_ENABLED:-1}"
KEEP_RAW="${PERF_RECORD_KEEP_RAW:-1}"
TEST_LIST_COMMAND="${PROFILE_TEST_LIST_COMMAND:-cat opencv_perf_cases.txt}"
DEV_ENABLED="${PROFILE_DEV_ENABLED:-0}"
DEV_TEST_LIST_COMMAND="${PROFILE_DEV_TEST_LIST_COMMAND:-}"
CASE_TIMEOUT="${PROFILE_CASE_TIMEOUT_SECONDS:-900}"
PERF_STAT_REPETITIONS="${PERF_STAT_REPETITIONS:-1}"

PERF_RECORD_FREQ="${PERF_RECORD_FREQ:-99}"
PERF_RECORD_EVENT="${PERF_RECORD_EVENT:-cpu-clock}"
PERF_RECORD_CALL_GRAPH="${PERF_RECORD_CALL_GRAPH:-fp}"
PERF_EVENTS="duration_time,task-clock,cycles,instructions,cache-references,cache-misses,branches,branch-misses,L1-dcache-loads,L1-dcache-load-misses,LLC-load-misses,LLC-loads"

# Maximum time allowed for perf report/script post-processing (seconds).
# ARM can be significantly slower processing large perf.data files.
PERF_REPORT_TIMEOUT="${PERF_REPORT_TIMEOUT:-600}"

OPENCV_TEST_DATA_DIR="${OPENCV_TEST_DATA_DIR:-/workspace/opencv_extra}"
export OPENCV_TEST_DATA_PATH="${OPENCV_TEST_DATA_PATH:-$OPENCV_TEST_DATA_DIR/testdata}"
export OPENCV_PERF_VALIDATION_DIR="$OPENCV_TEST_DATA_PATH"

LD_LIBRARY_PATH="$BUILD_DIR/lib:${LD_LIBRARY_PATH:-}"
export LD_LIBRARY_PATH

# Source shared perf record helpers (perf_data_present, perf_relax_sysctl, perf_kcore_flag).
. "$(dirname "$0")/perf_record_common.sh" 2>/dev/null || true

mkdir -p "$RESULTS_DIR" "$PERF_RECORD_DIR" "$OUTPUT_DIR"
chmod +x ./opencv_perf_tocsv.py ./count_perf_record.py 2>/dev/null || true

timestamp=$(date +"%Y-%m-%d_%H-%M-%S")
ts_compact=$(date +"%Y%m%d_%H%M%S")
run_log="$RESULTS_DIR/${PROJECT}_${timestamp}.log"

echo "============================================" | tee -a "$run_log"
echo "OpenCV Perf Benchmark Configuration" | tee -a "$run_log"
echo "============================================" | tee -a "$run_log"
echo "BUILD_DIR:            $BUILD_DIR" | tee -a "$run_log"
echo "RESULTS_DIR:          $RESULTS_DIR" | tee -a "$run_log"
echo "PROJECT:              $PROJECT" | tee -a "$run_log"
echo "STAT_ENABLED:         $STAT_ENABLED" | tee -a "$run_log"
echo "RECORD_ENABLED:       $RECORD_ENABLED" | tee -a "$run_log"
echo "KEEP_RAW:             $KEEP_RAW" | tee -a "$run_log"
echo "CASE_TIMEOUT:         $CASE_TIMEOUT" | tee -a "$run_log"
echo "RECORD_EVENT:         $PERF_RECORD_EVENT" | tee -a "$run_log"
echo "RECORD_FREQ:          $PERF_RECORD_FREQ" | tee -a "$run_log"
echo "RECORD_CALL_GRAPH:    $PERF_RECORD_CALL_GRAPH" | tee -a "$run_log"
echo "PERF_REPORT_TIMEOUT:  $PERF_REPORT_TIMEOUT" | tee -a "$run_log"
echo "OPENCV_TEST_DATA_PATH: $OPENCV_TEST_DATA_PATH" | tee -a "$run_log"
echo "LD_LIBRARY_PATH:      $LD_LIBRARY_PATH" | tee -a "$run_log"
echo "============================================" | tee -a "$run_log"

# ------------------------------------------------------------------
# Pre-check: detect available perf events.
# RISC-V platforms often lack hardware PMU events (cache-references,
# L1-dcache-loads, LLC-load-misses, etc.).  Asking perf to open
# unsupported events can cause the kernel PMU driver to hang in D
# state, where even SIGKILL cannot kill the process.
# We check once up front and fall back to basic events.
# ------------------------------------------------------------------
_precheck_perf_events() {
    local full_events="$1"
    if perf stat -e "$full_events" true >/dev/null 2>&1; then
        echo "All perf events available; using full event set" >&2
        echo "$full_events"
    else
        echo "Some perf events not supported - falling back to basic events (cycles, instructions)" >&2
        echo "duration_time,task-clock,cycles,instructions"
    fi
}
PERF_EVENTS=$(_precheck_perf_events "$PERF_EVENTS")
echo "Effective PERF_EVENTS: $PERF_EVENTS" | tee -a "$run_log"

stream_case_output() {
    local raw_case="$1"
    sed -u "s/^/[case-output] $raw_case | /" | tee -a "$run_log"
}

# Detect CPU architecture and adjust perf call-graph mode.
# Frame-pointer (fp) unwinding is unreliable on ARM — dwarf or none is safer.
ARCH=$(uname -m)
if [ "$ARCH" = "aarch64" ] || [ "$ARCH" = "arm64" ]; then
    if [ "$PERF_RECORD_CALL_GRAPH" = "fp" ]; then
        echo "[perf] ARM detected; switching call-graph from 'fp' to 'dwarf' (fp unwinding unreliable on ARM)" | tee -a "$run_log"
        PERF_RECORD_CALL_GRAPH="dwarf"
    fi
    echo "[perf] ARM architecture detected ($ARCH); perf report timeout=${PERF_REPORT_TIMEOUT}s" | tee -a "$run_log"
fi

if [ ! -d "$BUILD_DIR/bin" ]; then
    echo "ERROR: OpenCV build directory not found at $BUILD_DIR" | tee -a "$run_log"
    exit 1
fi

if [ ! -d "$OPENCV_TEST_DATA_PATH" ]; then
    echo "ERROR: OPENCV_TEST_DATA_PATH not found: $OPENCV_TEST_DATA_PATH" | tee -a "$run_log"
    exit 1
fi

# ------------------------------------------------------------------
# Generate case list once — stat and record phases share the same list.
# ------------------------------------------------------------------
if [ "$DEV_ENABLED" = "1" ] && [ -n "$DEV_TEST_LIST_COMMAND" ]; then
    echo "Dev mode enabled; using dev case list." | tee -a "$run_log"
    bash -lc "$DEV_TEST_LIST_COMMAND" \
        | sed 's/[[:space:]]*#.*$//' \
        | sed '/^[[:space:]]*$/d' \
        | grep -E '^[a-z0-9_]+$' > "$RESULTS_DIR/test_list.txt" || true
else
    bash -lc "$TEST_LIST_COMMAND" \
        | sed 's/[[:space:]]*#.*$//' \
        | sed '/^[[:space:]]*$/d' \
        | grep -E '^[a-z0-9_]+$' > "$RESULTS_DIR/test_list.txt" || true
fi

if [ ! -s "$RESULTS_DIR/test_list.txt" ]; then
    echo "ERROR: Failed to generate OpenCV case list" | tee -a "$run_log"
    exit 1
fi

safe_name() {
    printf '%s' "$1" | sed 's/[^A-Za-z0-9_.-]/_/g'
}

metric_value() {
    local key="$1"
    local file="$2"
    awk -v key="$key" '
        $1 ~ /^[0-9,.]+$/ {
            for (i = 2; i <= NF; i++) {
                if ($i == key) {
                    gsub(/,/, "", $1)
                    print $1
                    exit
                }
            }
        }
    ' "$file" 2>/dev/null
}

write_metrics_file() {
    local case_name="$1"
    local perf_file="$2"
    local output_file="$3"
    local metrics_file="$4"
    local perf_ok="$5"

    local duration_time="NA"
    local task_clock="NA"
    local cpu_cycle="NA"
    local instruction="NA"
    local cache_references="NA"
    local cache_misses="NA"
    local branches="NA"
    local branch_misses="NA"
    local l1_loads="NA"
    local l1_misses="NA"
    local llc_misses="NA"
    local llc_loads="NA"
    local ipc="NA"

    if [ "$perf_ok" = "1" ] && [ -s "$perf_file" ]; then
        duration_time=$(metric_value "duration_time" "$perf_file")
        task_clock=$(metric_value "task-clock" "$perf_file")
        cpu_cycle=$(metric_value "cycles" "$perf_file")
        instruction=$(metric_value "instructions" "$perf_file")
        cache_references=$(metric_value "cache-references" "$perf_file")
        cache_misses=$(metric_value "cache-misses" "$perf_file")
        branches=$(metric_value "branches" "$perf_file")
        branch_misses=$(metric_value "branch-misses" "$perf_file")
        l1_loads=$(metric_value "L1-dcache-loads" "$perf_file")
        l1_misses=$(metric_value "L1-dcache-load-misses" "$perf_file")
        llc_misses=$(metric_value "LLC-load-misses" "$perf_file")
        llc_loads=$(metric_value "LLC-loads" "$perf_file")
        duration_time=${duration_time:-NA}
        task_clock=${task_clock:-NA}
        cpu_cycle=${cpu_cycle:-NA}
        instruction=${instruction:-NA}
        cache_references=${cache_references:-NA}
        cache_misses=${cache_misses:-NA}
        branches=${branches:-NA}
        branch_misses=${branch_misses:-NA}
        l1_loads=${l1_loads:-NA}
        l1_misses=${l1_misses:-NA}
        llc_misses=${llc_misses:-NA}
        llc_loads=${llc_loads:-NA}
        if [[ "$cpu_cycle" =~ ^[0-9]+([.][0-9]+)?$ ]] && [[ "$instruction" =~ ^[0-9]+([.][0-9]+)?$ ]] && [ "$cpu_cycle" != "0" ]; then
            ipc=$(echo "scale=6; $instruction / $cpu_cycle" | bc 2>/dev/null || echo "NA")
        fi
    fi

    {
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"duration_time\":$duration_time"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"task_clock\":$task_clock"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"cpu_cycle\":$cpu_cycle"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"instruction\":$instruction"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"cache_references\":$cache_references"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"cache_misses\":$cache_misses"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"branches\":$branches"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"branch_misses\":$branch_misses"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"L1_dcache_loads\":$l1_loads"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"L1_dcache_load_misses\":$l1_misses"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"LLC_load_misses\":$llc_misses"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"LLC_loads\":$llc_loads"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"IPC\":$ipc"
    } > "$metrics_file"
}

# ------------------------------------------------------------------
# Phase 1 helper: perf stat a single module.
# ------------------------------------------------------------------
run_perf_stat() {
    local module_name="$1"
    local index="$2"
    local total="$3"
    local safe
    safe=$(safe_name "$module_name")
    local case_dir="$OUTPUT_DIR/$safe"
    local perf_bin="$BUILD_DIR/bin/opencv_perf_$module_name"
    local perf_file="$RESULTS_DIR/perf_stat_${safe}.txt"
    local output_file="$OUTPUT_DIR/${safe}.log"
    local metrics_file="$RESULTS_DIR/${safe}.txt"

    if [ ! -x "$perf_bin" ]; then
        echo "[$index/$total] SKIP $module_name (binary not found: $perf_bin)" | tee -a "$run_log"
        return 0
    fi

    mkdir -p "$case_dir"
    echo "[$index/$total] perf stat: $module_name" | tee -a "$run_log"
    echo "Binary: $perf_bin" | tee -a "$run_log"

    set +e
    timeout -k 30s "$CASE_TIMEOUT" perf stat \
        -e "$PERF_EVENTS" \
        -r "$PERF_STAT_REPETITIONS" \
        -o "$perf_file" \
        "$perf_bin" --gtest_filter='-OCL_*:*_Acc*:*_Fixture*' --perf_min_samples=10 --perf_force_samples=10 2>&1 \
        | tee "$output_file" | stream_case_output "$module_name"
    local perf_exit=${PIPESTATUS[0]}
    set -e

    local perf_ok="1"
    if [ "$perf_exit" -eq 124 ] || [ "$perf_exit" -eq 137 ]; then
        echo "[TIMEOUT] $module_name after ${CASE_TIMEOUT}s" | tee -a "$run_log"
        perf_ok="0"
    elif [ "$perf_exit" -ne 0 ]; then
        echo "[WARN] $module_name exited with code $perf_exit under perf stat" | tee -a "$run_log"
        perf_ok="0"
    elif [ ! -s "$perf_file" ]; then
        echo "[WARN] $module_name did not produce perf stat output" | tee -a "$run_log"
        perf_ok="0"
    fi

    write_metrics_file "$module_name" "$perf_file" "$output_file" "$metrics_file" "$perf_ok"

    local perfstat_count=$(grep -c '\[ PERFSTAT \]' "$output_file" 2>/dev/null || echo 0)
    echo "Captured $perfstat_count PERFSTAT lines for $module_name" | tee -a "$run_log"
}

# ------------------------------------------------------------------
# Phase 2 helper: perf record a single module.
# ------------------------------------------------------------------
run_perf_record() {
    local module_name="$1"
    local safe
    safe=$(safe_name "$module_name")
    local case_dir="$PERF_RECORD_DIR/$safe"
    local perf_bin="$BUILD_DIR/bin/opencv_perf_$module_name"
    local perf_data="$case_dir/perf.data"
    local perf_report="$case_dir/perf_report.txt"
    local perf_report_no_children="$case_dir/perf_report_no_children.txt"
    local test_output="$case_dir/test_output.txt"
    local metadata="$case_dir/metadata.txt"

    if [ ! -x "$perf_bin" ]; then
        return 0
    fi

    if [ -s "$metadata" ] && grep -q '^status=' "$metadata"; then
        echo "[skip] perf record $module_name (metadata exists)" | tee -a "$run_log"
        return 0
    fi

    mkdir -p "$case_dir"
    rm -rf "$perf_data" "$perf_report" "$perf_report_no_children" "$test_output" "$metadata"

    # Relax sysctl for kernel symbol resolution.
    perf_relax_sysctl
    local _kcore
    _kcore=$(perf_kcore_flag)

    echo "perf record: $module_name" | tee -a "$run_log"
    set +e
    if [ "$PERF_RECORD_CALL_GRAPH" = "none" ]; then
        timeout -k 30s "$CASE_TIMEOUT" perf record $_kcore -F "$PERF_RECORD_FREQ" -e "$PERF_RECORD_EVENT" \
            -o "$perf_data" \
            -- "$perf_bin" --gtest_filter='-OCL_*:*_Acc*:*_Fixture*' --perf_min_samples=10 --perf_force_samples=10 2>&1 \
            | tee "$test_output" | stream_case_output "$module_name"
    else
        timeout -k 30s "$CASE_TIMEOUT" perf record $_kcore -F "$PERF_RECORD_FREQ" -e "$PERF_RECORD_EVENT" \
            --call-graph "$PERF_RECORD_CALL_GRAPH" -g \
            -o "$perf_data" \
            -- "$perf_bin" --gtest_filter='-OCL_*:*_Acc*:*_Fixture*' --perf_min_samples=10 --perf_force_samples=10 2>&1 \
            | tee "$test_output" | stream_case_output "$module_name"
    fi
    local rec_exit=${PIPESTATUS[0]}
    local call_graph_mode="$PERF_RECORD_CALL_GRAPH"

    # Fallback 1: --kcore failed → retry without --kcore.
    if [ -n "$_kcore" ] && [ "$rec_exit" -ne 124 ] && [ "$rec_exit" -ne 137 ] && ! perf_data_present "$perf_data"; then
        echo "perf record --kcore failed for $module_name; retrying without --kcore." | tee -a "$run_log"
        rm -rf "$perf_data"
        timeout -k 30s "$CASE_TIMEOUT" perf record -F "$PERF_RECORD_FREQ" -e "$PERF_RECORD_EVENT" \
            -o "$perf_data" \
            -- "$perf_bin" --gtest_filter='-OCL_*:*_Acc*:*_Fixture*' --perf_min_samples=10 --perf_force_samples=10 2>&1 \
            | tee "$test_output" | stream_case_output "$module_name"
        rec_exit=${PIPESTATUS[0]}
        _kcore=""
    fi

    # Fallback 2: call-graph failed → retry without call graph.
    if [ "$PERF_RECORD_CALL_GRAPH" != "none" ] && [ "$rec_exit" -ne 124 ] && [ "$rec_exit" -ne 137 ] && ! perf_data_present "$perf_data"; then
        echo "perf record with call graph '$PERF_RECORD_CALL_GRAPH' failed for $module_name; retrying without call graph." | tee -a "$run_log"
        rm -rf "$perf_data"
        timeout -k 30s "$CASE_TIMEOUT" perf record -F "$PERF_RECORD_FREQ" -e "$PERF_RECORD_EVENT" \
            -o "$perf_data" \
            -- "$perf_bin" --gtest_filter='-OCL_*:*_Acc*:*_Fixture*' --perf_min_samples=10 --perf_force_samples=10 2>&1 \
            | tee "$test_output" | stream_case_output "$module_name"
        rec_exit=${PIPESTATUS[0]}
        call_graph_mode="none"
    fi
    set -e

    local status="PASSED"
    local detail="OpenCV perf tests completed"
    if [ "$rec_exit" -eq 124 ] || [ "$rec_exit" -eq 137 ]; then
        status="TIMEOUT"
        detail="case timed out after ${CASE_TIMEOUT}s"
    elif [ "$rec_exit" -ne 0 ]; then
        status="FAILED"
        detail="perf record exit code: $rec_exit"
    elif ! perf_data_present "$perf_data"; then
        status="FAILED"
        detail="perf.data not generated"
    fi

    if perf_data_present "$perf_data"; then
        # perf report can hang or take extremely long on ARM with large
        # perf.data files.  Guard each post-processing step with a timeout
        # so a single slow report doesn't block the entire test stage.
        local perf_data_size
        perf_data_size=$(stat -c %s "$perf_data" 2>/dev/null || echo 0)
        echo "perf.data size: ${perf_data_size} bytes for $module_name" | tee -a "$run_log"
        timeout -k 30s "$PERF_REPORT_TIMEOUT" perf report -i "$perf_data" --stdio > "$perf_report" 2>&1 || {
            echo "[WARN] perf report --stdio timed out or failed for $module_name" | tee -a "$run_log"
            echo "perf report timed out after ${PERF_REPORT_TIMEOUT}s" > "$perf_report"
        }
        timeout -k 30s "$PERF_REPORT_TIMEOUT" perf report -i "$perf_data" --no-children -G --stdio > "$perf_report_no_children" 2>&1 || {
            echo "[WARN] perf report --no-children timed out or failed for $module_name" | tee -a "$run_log"
            echo "perf report (no-children) timed out after ${PERF_REPORT_TIMEOUT}s" > "$perf_report_no_children"
        }
    else
        echo "$detail" > "$perf_report"
        echo "$detail" > "$perf_report_no_children"
    fi

    {
        echo "test_name=$module_name"
        echo "safe_test_name=$safe"
        echo "status=$status"
        echo "detail=$detail"
        echo "record_exit_code=$rec_exit"
        echo "call_graph=$call_graph_mode"
        echo "perf_freq=$PERF_RECORD_FREQ"
        echo "perf_event=$PERF_RECORD_EVENT"
        echo "case_timeout_seconds=$CASE_TIMEOUT"
        echo "perf_data=$perf_data"
        echo "perf_report=$perf_report"
        echo "perf_report_no_children=$perf_report_no_children"
        echo "perf_script="
        echo "test_output=$test_output"
    } > "$metadata"
}

# ==================================================================
# Phase 1: perf stat for all cases.
# ==================================================================
total=$(wc -l < "$RESULTS_DIR/test_list.txt" | tr -d ' ')
index=0
failures=0
echo "Phase 1/2: running perf stat for all OpenCV cases" | tee -a "$run_log"
while IFS= read -r module_name; do
    [ -n "$module_name" ] || continue
    index=$((index + 1))
    if [ "$STAT_ENABLED" = "1" ]; then
        if ! run_perf_stat "$module_name" "$index" "$total"; then
            failures=$((failures + 1))
        fi
    fi
done < "$RESULTS_DIR/test_list.txt"

# ==================================================================
# Phase 2: perf record for all cases.
# ==================================================================
if [ "$RECORD_ENABLED" = "1" ]; then
    echo "Phase 2/2: running perf record for all OpenCV cases" | tee -a "$run_log"
    index=0
    while IFS= read -r module_name; do
        [ -n "$module_name" ] || continue
        index=$((index + 1))
        run_perf_record "$module_name" || true
    done < "$RESULTS_DIR/test_list.txt"
fi

# ------------------------------------------------------------------
# Post-processing: CSV generation, perf_stat_txt, record summary.
# ------------------------------------------------------------------
if [ "$STAT_ENABLED" = "1" ]; then
    csv_results="${PROJECT}_results.csv"
    python3 ./opencv_perf_tocsv.py "$RESULTS_DIR" "$RESULTS_DIR/$csv_results" "$RESULTS_DIR/test_list.txt" 2>&1 | tee -a "$run_log"

    if [ -f ./perf_stat_txt.py ] && [ -f "$RESULTS_DIR/$csv_results" ]; then
        python3 ./perf_stat_txt.py "$RESULTS_DIR/$csv_results" "$RESULTS_DIR" --project "$PROJECT" --arch "$ARCH" 2>&1 | tee -a "$run_log" || true
    fi
fi

if [ "$RECORD_ENABLED" = "1" ]; then
    python3 ./count_perf_record.py "$RESULTS_DIR" 2>&1 | tee -a "$run_log"
    if [ "$KEEP_RAW" = "1" ]; then
        tar -czf "$RESULTS_DIR/perf_record_raw.tar.gz" -C "$RESULTS_DIR" perf_record 2>/dev/null || true
    else
        find "$PERF_RECORD_DIR" -type f \( -name 'perf.data' -o -name 'perf_script.txt' \) -delete 2>/dev/null || true
    fi
fi

if [ "$STAT_ENABLED" = "1" ]; then
    RESULTS_ARCHIVE="$RESULTS_DIR/${PROJECT}_results.tar.gz"
    tar -czf "$RESULTS_ARCHIVE" -C "$RESULTS_DIR" \
        --exclude="$(basename "$RESULTS_ARCHIVE")" \
        --exclude="$csv_results" \
        --exclude='perf_record*' \
        --exclude='perf_stat_txt' \
        --exclude='opencv_outputs' \
        --exclude='*.log' \
        . 2>/dev/null || true
fi

if [ "$failures" -ne 0 ]; then
    echo "OpenCV profiling completed with $failures perf stat failure(s)." | tee -a "$run_log"
    exit 1
fi

echo "OpenCV profiling completed. Results in $RESULTS_DIR" | tee -a "$run_log"
