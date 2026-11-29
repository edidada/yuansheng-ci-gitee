#!/usr/bin/env bash
# Run MXNet OpPerf cases under global perf stat and perf record phases.
set -euo pipefail

RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
SOURCE_DIR="${SOURCE_DIR:-/workspace/source}"
BUILD_DIR="${BUILD_DIR:-/workspace/build}"
PROJECT="${PROJECT_NAME:-11-mxnet-opperf-benchmark}"
OUTPUT_DIR="$RESULTS_DIR/mxnet_outputs"
PERF_RECORD_DIR="$RESULTS_DIR/perf_record"
PERF_DSO_ROOT="$RESULTS_DIR/perf_dso_root"

STAT_ENABLED="${PROFILE_STAT_ENABLED:-1}"
RECORD_ENABLED="${PERF_RECORD_ENABLED:-1}"
RECORD_REQUIRED="${PERF_RECORD_REQUIRED:-1}"
TEST_LIST_COMMAND="${PROFILE_TEST_LIST_COMMAND:-cat mxnet_opperf_full_cases.txt}"
DEV_ENABLED="${PROFILE_DEV_ENABLED:-0}"
DEV_TEST_LIST_COMMAND="${PROFILE_DEV_TEST_LIST_COMMAND:-cat mxnet_opperf_dev_cases.txt}"
CASE_TIMEOUT="${PROFILE_CASE_TIMEOUT_SECONDS:-7200}"
MXNET_OPPERF_WARMUP="${MXNET_OPPERF_WARMUP:-25}"
MXNET_OPPERF_RUNS="${MXNET_OPPERF_RUNS:-100}"
MXNET_OPPERF_DTYPE="${MXNET_OPPERF_DTYPE:-float32}"
MXNET_NUM_THREADS="${MXNET_NUM_THREADS:-4}"
PERF_RECORD_EVENT="${PERF_RECORD_EVENT:-cpu-clock}"
PERF_RECORD_FREQ="${PERF_RECORD_FREQ:-99}"
PERF_RECORD_CALL_GRAPH="${PERF_RECORD_CALL_GRAPH:-none}"
PERF_RECORD_KEEP_RAW="${PERF_RECORD_KEEP_RAW:-1}"
PERF_RECORD_ARCHIVE_RAW="${PERF_RECORD_ARCHIVE_RAW:-0}"
PERF_SCRIPT_ENABLED="${PERF_SCRIPT_ENABLED:-0}"
PERF_REPORT_TIMEOUT="${PERF_REPORT_TIMEOUT:-600}"
PERF_REPORT_SYNTHESIZER="${PERF_REPORT_SYNTHESIZER:-/workspace/synthesize_perf_report.py}"
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
DSO_ARCHIVER="${DSO_ARCHIVER:-$SCRIPT_DIR/archive_perf_dsos.py}"
PERF_EVENTS="${MXNET_PERF_EVENTS:-duration_time,task-clock,cycles,instructions,cache-references,cache-misses,branches,branch-misses,L1-dcache-loads,L1-dcache-load-misses,LLC-load-misses,LLC-loads}"
BASIC_PERF_EVENTS="duration_time,task-clock,cycles,instructions"

export OMP_NUM_THREADS="$MXNET_NUM_THREADS"
export OPENBLAS_NUM_THREADS="$MXNET_NUM_THREADS"
export MXNET_LIBRARY_PATH="$BUILD_DIR/libmxnet.so"
export PYTHONPATH="$(pwd):$SOURCE_DIR/python:$SOURCE_DIR${PYTHONPATH:+:$PYTHONPATH}"

. "$(dirname "$0")/perf_record_common.sh" 2>/dev/null || true

mkdir -p "$RESULTS_DIR" "$OUTPUT_DIR" "$PERF_RECORD_DIR" "$PERF_DSO_ROOT"
timestamp=$(date +"%Y-%m-%d_%H-%M-%S")
run_log="$RESULTS_DIR/${PROJECT}_${timestamp}.log"

die() {
    echo "ERROR: $*" | tee -a "$run_log" >&2
    exit 1
}

require_positive_integer() {
    local name="$1" value="$2"
    [[ "$value" =~ ^[1-9][0-9]*$ ]] || die "$name must be a positive integer, got: $value"
}

require_bool() {
    local name="$1" value="$2"
    [[ "$value" =~ ^[01]$ ]] || die "$name must be 0 or 1, got: $value"
}

for pair in \
    "PROFILE_CASE_TIMEOUT_SECONDS:$CASE_TIMEOUT" \
    "MXNET_OPPERF_WARMUP:$MXNET_OPPERF_WARMUP" \
    "MXNET_OPPERF_RUNS:$MXNET_OPPERF_RUNS" \
    "MXNET_NUM_THREADS:$MXNET_NUM_THREADS" \
    "PERF_RECORD_FREQ:$PERF_RECORD_FREQ" \
    "PERF_REPORT_TIMEOUT:$PERF_REPORT_TIMEOUT"; do
    require_positive_integer "${pair%%:*}" "${pair#*:}"
done
for pair in \
    "PROFILE_STAT_ENABLED:$STAT_ENABLED" \
    "PERF_RECORD_ENABLED:$RECORD_ENABLED" \
    "PERF_RECORD_REQUIRED:$RECORD_REQUIRED" \
    "PROFILE_DEV_ENABLED:$DEV_ENABLED" \
    "PERF_RECORD_KEEP_RAW:$PERF_RECORD_KEEP_RAW" \
    "PERF_RECORD_ARCHIVE_RAW:$PERF_RECORD_ARCHIVE_RAW" \
    "PERF_SCRIPT_ENABLED:$PERF_SCRIPT_ENABLED"; do
    require_bool "${pair%%:*}" "${pair#*:}"
done
[[ "$MXNET_OPPERF_DTYPE" =~ ^(float32|float64)$ ]] || die "unsupported dtype: $MXNET_OPPERF_DTYPE"
[[ "$PERF_RECORD_CALL_GRAPH" =~ ^(none|fp|dwarf)$ ]] || die "unsupported call graph: $PERF_RECORD_CALL_GRAPH"

command -v python3 >/dev/null 2>&1 || die "python3 is required"
command -v perf >/dev/null 2>&1 || die "perf is required"
command -v timeout >/dev/null 2>&1 || die "timeout is required"
for path in \
    "$BUILD_DIR/libmxnet.so" \
    "./mxnet_opperf_runner.py" \
    "./mxnet_opperf_tocsv.py" \
    "./perf_stat_txt.py" \
    "./count_perf_record.py" \
    "./perf_record_common.sh"; do
    [ -f "$path" ] || die "required file missing: $path"
done
[ -f "$PERF_REPORT_SYNTHESIZER" ] || die "required file missing: $PERF_REPORT_SYNTHESIZER"
[ -f "$DSO_ARCHIVER" ] || die "required file missing: $DSO_ARCHIVER"
declare -F perf_data_present >/dev/null || die "perf_data_present helper is unavailable"
declare -F perf_relax_sysctl >/dev/null || die "perf_relax_sysctl helper is unavailable"
declare -F perf_kcore_flag >/dev/null || die "perf_kcore_flag helper is unavailable"

safe_name() {
    printf '%s' "$1" | sed 's/[^A-Za-z0-9_.-]/_/g'
}

metric_value() {
    local key="$1" file="$2"
    awk -v key="$key" '
        {
            for (i = 2; i <= NF; i++) {
                if ($i == key) {
                    value = $1
                    gsub(/,/, "", value)
                    if (value !~ /^[0-9]+([.][0-9]+)?$/) {
                        print "NA"
                        exit
                    }
                    print value
                    exit
                }
            }
        }
    ' "$file" 2>/dev/null
}

write_metrics_file() {
    local label="$1" perf_file="$2" metrics_file="$3" perf_ok="$4"
    local duration_time="NA" task_clock="NA" cycles="NA" instructions="NA"
    local cache_references="NA" cache_misses="NA" branches="NA" branch_misses="NA"
    local l1_loads="NA" l1_misses="NA" llc_misses="NA" llc_loads="NA" ipc="NA"
    if [ "$perf_ok" = "1" ] && [ -s "$perf_file" ]; then
        duration_time=$(metric_value duration_time "$perf_file"); duration_time=${duration_time:-NA}
        task_clock=$(metric_value task-clock "$perf_file"); task_clock=${task_clock:-NA}
        cycles=$(metric_value cycles "$perf_file"); cycles=${cycles:-NA}
        instructions=$(metric_value instructions "$perf_file"); instructions=${instructions:-NA}
        cache_references=$(metric_value cache-references "$perf_file"); cache_references=${cache_references:-NA}
        cache_misses=$(metric_value cache-misses "$perf_file"); cache_misses=${cache_misses:-NA}
        branches=$(metric_value branches "$perf_file"); branches=${branches:-NA}
        branch_misses=$(metric_value branch-misses "$perf_file"); branch_misses=${branch_misses:-NA}
        l1_loads=$(metric_value L1-dcache-loads "$perf_file"); l1_loads=${l1_loads:-NA}
        l1_misses=$(metric_value L1-dcache-load-misses "$perf_file"); l1_misses=${l1_misses:-NA}
        llc_misses=$(metric_value LLC-load-misses "$perf_file"); llc_misses=${llc_misses:-NA}
        llc_loads=$(metric_value LLC-loads "$perf_file"); llc_loads=${llc_loads:-NA}
        if [[ "$cycles" =~ ^[0-9]+([.][0-9]+)?$ ]] && \
           [[ "$instructions" =~ ^[0-9]+([.][0-9]+)?$ ]] && [ "$cycles" != "0" ]; then
            ipc=$(awk -v ins="$instructions" -v cyc="$cycles" 'BEGIN { printf "%.6f", ins / cyc }')
        fi
    fi
    {
        echo "\"landscape\":\"basic_software\":\"$label\":\"duration_time\":$duration_time"
        echo "\"landscape\":\"basic_software\":\"$label\":\"task_clock\":$task_clock"
        echo "\"landscape\":\"basic_software\":\"$label\":\"cpu_cycle\":$cycles"
        echo "\"landscape\":\"basic_software\":\"$label\":\"instruction\":$instructions"
        echo "\"landscape\":\"basic_software\":\"$label\":\"cache_references\":$cache_references"
        echo "\"landscape\":\"basic_software\":\"$label\":\"cache_misses\":$cache_misses"
        echo "\"landscape\":\"basic_software\":\"$label\":\"branches\":$branches"
        echo "\"landscape\":\"basic_software\":\"$label\":\"branch_misses\":$branch_misses"
        echo "\"landscape\":\"basic_software\":\"$label\":\"L1_dcache_loads\":$l1_loads"
        echo "\"landscape\":\"basic_software\":\"$label\":\"L1_dcache_load_misses\":$l1_misses"
        echo "\"landscape\":\"basic_software\":\"$label\":\"LLC_load_misses\":$llc_misses"
        echo "\"landscape\":\"basic_software\":\"$label\":\"LLC_loads\":$llc_loads"
        echo "\"landscape\":\"basic_software\":\"$label\":\"IPC\":$ipc"
    } > "$metrics_file"
}

write_progress() {
    local phase="$1" index="$2" total="$3" label="$4" status="$5" elapsed="$6"
    {
        echo "phase=$phase"
        echo "status=$status"
        echo "index=$index"
        echo "total=$total"
        echo "case=$label"
        echo "elapsed_seconds=$elapsed"
        echo "updated_at=$(date -Iseconds)"
    } > "$RESULTS_DIR/progress.txt"
}

run_with_heartbeat() {
    local phase="$1" label="$2" output="$3"
    shift 3
    "$@" > "$output" 2>&1 &
    local command_pid=$!
    (
        local ticks=0
        while kill -0 "$command_pid" 2>/dev/null; do
            sleep 1
            ticks=$((ticks + 1))
            if [ $((ticks % 30)) -eq 0 ] && kill -0 "$command_pid" 2>/dev/null; then
                echo "[$phase heartbeat] $label is still running at $(date -Iseconds)" | tee -a "$run_log"
            fi
        done
    ) &
    local heartbeat_pid=$!
    local status=0
    wait "$command_pid" || status=$?
    wait "$heartbeat_pid" 2>/dev/null || true
    if [ -s "$output" ]; then
        sed "s/^/[$phase output] $label | /" "$output" | tee -a "$run_log"
    fi
    return "$status"
}

prepare_case_command() {
    local label="$1" phase="$2" safe
    safe=$(safe_name "$label")
    CMD=(
        python3 ./mxnet_opperf_runner.py
        --case "$label"
        --output "$OUTPUT_DIR/${safe}.${phase}.json"
        --warmup "$MXNET_OPPERF_WARMUP"
        --runs "$MXNET_OPPERF_RUNS"
        --dtype "$MXNET_OPPERF_DTYPE"
    )
}

preflight_perf_events() {
    if perf stat -e "$PERF_EVENTS" true >/dev/null 2>&1; then
        echo "PMU preflight passed; using full event set: $PERF_EVENTS" | tee -a "$run_log"
    else
        echo "PMU preflight failed; falling back to basic events: $BASIC_PERF_EVENTS" | tee -a "$run_log"
        PERF_EVENTS="$BASIC_PERF_EVENTS"
    fi
}

run_stat() {
    local label="$1" index="$2" total="$3" safe perf_file output_file metrics_file start elapsed status
    safe=$(safe_name "$label")
    perf_file="$RESULTS_DIR/perf_stat_${safe}.txt"
    output_file="$OUTPUT_DIR/${safe}.stat.log"
    metrics_file="$RESULTS_DIR/${safe}.txt"
    prepare_case_command "$label" stat
    start=$(date +%s)
    write_progress STAT "$index" "$total" "$label" running 0
    echo "[STAT $index/$total] $label" | tee -a "$run_log"
    printf 'command=' | tee -a "$run_log"; printf '%q ' "${CMD[@]}" | tee -a "$run_log"; echo | tee -a "$run_log"
    status=0
    run_with_heartbeat STAT "$label" "$output_file" \
        timeout -k 30s "$CASE_TIMEOUT" perf stat -e "$PERF_EVENTS" -o "$perf_file" -- "${CMD[@]}" || status=$?
    local perf_ok=1 result=success
    if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
        perf_ok=0; result=TIMEOUT
    elif [ "$status" -ne 0 ] || [ ! -s "$perf_file" ]; then
        perf_ok=0; result=FAILED
    fi
    write_metrics_file "$label" "$perf_file" "$metrics_file" "$perf_ok"
    elapsed=$(($(date +%s) - start))
    write_progress STAT "$index" "$total" "$label" "$result" "$elapsed"
    echo "[STAT DONE $index/$total] $label status=$result elapsed=${elapsed}s" | tee -a "$run_log"
    [ "$perf_ok" = "1" ]
}

record_once() {
    local label="$1" output="$2" use_kcore="$3" call_graph="$4"
    local -a record_cmd=(perf record)
    if [ "$use_kcore" = "1" ]; then record_cmd+=(--kcore); fi
    record_cmd+=(-F "$PERF_RECORD_FREQ" -e "$PERF_RECORD_EVENT")
    if [ "$call_graph" != "none" ]; then record_cmd+=(--call-graph "$call_graph" -g); fi
    record_cmd+=(-o "$CURRENT_PERF_DATA" -- "${CMD[@]}")
    run_with_heartbeat RECORD "$label" "$output" \
        timeout -k 30s "$CASE_TIMEOUT" "${record_cmd[@]}"
}

run_record() {
    local label="$1" index="$2" total="$3" safe case_dir test_output metadata start elapsed
    local perf_report perf_report_no_children perf_script raw_json status detail rec_exit report_exit no_children_exit
    local report_fallback
    safe=$(safe_name "$label")
    case_dir="$PERF_RECORD_DIR/$safe"
    CURRENT_PERF_DATA="$case_dir/perf.data"
    perf_report="$case_dir/perf_report.txt"
    perf_report_no_children="$case_dir/perf_report_no_children.txt"
    perf_script="$case_dir/perf_script.txt"
    test_output="$case_dir/test_output.txt"
    metadata="$case_dir/metadata.txt"
    dso_coverage="$case_dir/dso-coverage.json"
    dso_archive_log="$case_dir/dso-archive.log"
    raw_json="$OUTPUT_DIR/${safe}.record.json"
    mkdir -p "$case_dir"
    rm -rf "$CURRENT_PERF_DATA" "$perf_report" "$perf_report_no_children" "$perf_script" "$test_output" "$metadata" "$dso_coverage" "$dso_archive_log"
    prepare_case_command "$label" record
    perf_relax_sysctl
    local kcore_enabled=0 call_graph="$PERF_RECORD_CALL_GRAPH"
    [ -n "$(perf_kcore_flag)" ] && kcore_enabled=1
    start=$(date +%s)
    write_progress RECORD "$index" "$total" "$label" running 0
    echo "[RECORD $index/$total] $label" | tee -a "$run_log"
    rec_exit=0
    record_once "$label" "$test_output" "$kcore_enabled" "$call_graph" || rec_exit=$?
    if [ "$kcore_enabled" = "1" ] && [ "$rec_exit" -ne 124 ] && [ "$rec_exit" -ne 137 ] && ! perf_data_present "$CURRENT_PERF_DATA"; then
        echo "[RECORD retry] $label without --kcore" | tee -a "$run_log"
        rm -rf "$CURRENT_PERF_DATA"
        kcore_enabled=0; rec_exit=0
        record_once "$label" "$test_output" 0 "$call_graph" || rec_exit=$?
    fi
    if [ "$call_graph" != "none" ] && [ "$rec_exit" -ne 124 ] && [ "$rec_exit" -ne 137 ] && ! perf_data_present "$CURRENT_PERF_DATA"; then
        echo "[RECORD retry] $label without call graph" | tee -a "$run_log"
        rm -rf "$CURRENT_PERF_DATA"
        call_graph=none; rec_exit=0
        record_once "$label" "$test_output" 0 none || rec_exit=$?
    fi
    if [ -f "$CURRENT_PERF_DATA" ]; then
        chmod a+r "$CURRENT_PERF_DATA" || echo "[RECORD warning] could not make $CURRENT_PERF_DATA readable by artifact collection"
    fi

    status=PASSED; detail="MXNet OpPerf benchmark completed"
    if [ "$rec_exit" -eq 124 ] || [ "$rec_exit" -eq 137 ]; then
        status=TIMEOUT; detail="case timed out after ${CASE_TIMEOUT}s"
    elif [ "$rec_exit" -ne 0 ]; then
        status=FAILED; detail="perf record exit code: $rec_exit"
    elif ! perf_data_present "$CURRENT_PERF_DATA"; then
        status=NO_SAMPLES; detail="perf record produced no perf.data"
    fi

    report_exit=0; no_children_exit=0; report_fallback=""
    dso_archive_exit=0; dso_archive_status=not-requested
    if perf_data_present "$CURRENT_PERF_DATA"; then
        timeout -k 30s "$PERF_REPORT_TIMEOUT" perf report -i "$CURRENT_PERF_DATA" --stdio \
            > "$perf_report" 2>&1 || report_exit=$?
        timeout -k 30s "$PERF_REPORT_TIMEOUT" perf report -i "$CURRENT_PERF_DATA" --stdio --no-children \
            > "$perf_report_no_children" 2>&1 || no_children_exit=$?
        # Native perf report can segfault/abort on riscv64 while perf record
        # produced valid data. Generate perf script on demand for that case;
        # PERF_SCRIPT_ENABLED=1 still keeps the script for successful reports.
        if [ "$PERF_SCRIPT_ENABLED" = "1" ] || [ "$report_exit" -ne 0 ] || [ "$no_children_exit" -ne 0 ]; then
            timeout -k 30s "$PERF_REPORT_TIMEOUT" perf script -i "$CURRENT_PERF_DATA" \
                > "$perf_script" 2>&1 || true
        fi
        if [ "$status" = "PASSED" ] && { [ "$report_exit" -ne 0 ] || [ "$no_children_exit" -ne 0 ]; } \
            && [ -s "$perf_script" ] \
            && python3 "$PERF_REPORT_SYNTHESIZER" "$perf_script" "$perf_report" "$perf_report_no_children"; then
            report_fallback="perf-script"
            report_exit=0
            no_children_exit=0
            detail="perf report synthesized from retained perf script after native perf report crash"
        fi
        if [ "$status" = "PASSED" ] && { [ "$report_exit" -ne 0 ] || [ "$no_children_exit" -ne 0 ]; }; then
            status=FAILED; detail="perf report failed: report=$report_exit no_children=$no_children_exit"
        fi
        if timeout -k 30s "$PERF_REPORT_TIMEOUT" python3 "$DSO_ARCHIVER" \
            "$CURRENT_PERF_DATA" "$PERF_DSO_ROOT" --coverage "$dso_coverage" \
            > "$dso_archive_log" 2>&1; then
            dso_archive_status=archived
        else
            dso_archive_exit=$?
            dso_archive_status=incomplete
            if [ "$status" = "PASSED" ]; then
                status=FAILED
                detail="DSO archive incomplete; see dso-archive.log"
            fi
        fi
    else
        echo "$detail" > "$perf_report"
        echo "$detail" > "$perf_report_no_children"
    fi

    {
        echo "test_name=$label"
        echo "safe_test_name=$safe"
        echo "status=$status"
        echo "detail=$detail"
        echo "record_exit_code=$rec_exit"
        echo "report_exit_code=$report_exit"
        echo "no_children_report_exit_code=$no_children_exit"
        if [ -n "$report_fallback" ]; then echo "report_fallback=$report_fallback"; fi
        echo "call_graph=$call_graph"
        echo "perf_freq=$PERF_RECORD_FREQ"
        echo "perf_event=$PERF_RECORD_EVENT"
        echo "case_timeout_seconds=$CASE_TIMEOUT"
        echo "warmup=$MXNET_OPPERF_WARMUP"
        echo "runs=$MXNET_OPPERF_RUNS"
        echo "dtype=$MXNET_OPPERF_DTYPE"
        echo "library_path=$MXNET_LIBRARY_PATH"
        echo "raw_json=$raw_json"
        echo "perf_data=$CURRENT_PERF_DATA"
        echo "perf_report=$perf_report"
        echo "perf_report_no_children=$perf_report_no_children"
        echo "perf_script=$perf_script"
        echo "test_output=$test_output"
        echo "dso_archive_status=$dso_archive_status"
        echo "dso_archive_exit_code=$dso_archive_exit"
        echo "dso_coverage=$dso_coverage"
        echo "dso_manifest=$case_dir/dso-manifest.tsv"
        echo "perf_dso_root=$PERF_DSO_ROOT"
        echo "perf_dso_manifest=$PERF_DSO_ROOT/manifest.tsv"
    } > "$metadata"
    elapsed=$(($(date +%s) - start))
    write_progress RECORD "$index" "$total" "$label" "$status" "$elapsed"
    echo "[RECORD DONE $index/$total] $label status=$status elapsed=${elapsed}s" | tee -a "$run_log"
    [ "$status" = "PASSED" ]
}

{
    echo "project=$PROJECT"
    echo "source_dir=$SOURCE_DIR"
    echo "build_dir=$BUILD_DIR"
    echo "results_dir=$RESULTS_DIR"
    echo "library=$MXNET_LIBRARY_PATH"
    echo "dev_enabled=$DEV_ENABLED"
    echo "stat_enabled=$STAT_ENABLED"
    echo "record_enabled=$RECORD_ENABLED"
    echo "warmup=$MXNET_OPPERF_WARMUP"
    echo "runs=$MXNET_OPPERF_RUNS"
    echo "dtype=$MXNET_OPPERF_DTYPE"
    echo "threads=$MXNET_NUM_THREADS"
    echo "case_timeout=$CASE_TIMEOUT"
    echo "record_event=$PERF_RECORD_EVENT"
    echo "record_freq=$PERF_RECORD_FREQ"
    echo "record_call_graph=$PERF_RECORD_CALL_GRAPH"
    echo "numpy_compatibility=sitecustomize-legacy-aliases"
} | tee "$RESULTS_DIR/mxnet_opperf_config.txt" | tee -a "$run_log"

raw_list="$RESULTS_DIR/test_list.raw.txt"
if [ "$DEV_ENABLED" = "1" ]; then
    bash -lc "$DEV_TEST_LIST_COMMAND" > "$raw_list" || die "failed to resolve dev test list"
else
    bash -lc "$TEST_LIST_COMMAND" > "$raw_list" || die "failed to resolve test list"
fi
: > "$RESULTS_DIR/test_list.txt"
declare -A seen_cases=()
while IFS= read -r raw_case; do
    case_name="${raw_case%%#*}"
    case_name=$(printf '%s' "$case_name" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -n "$case_name" ] || continue
    [[ "$case_name" =~ ^[A-Za-z0-9_.+-]+$ ]] || die "invalid case selector: $case_name"
    [ -z "${seen_cases[$case_name]+x}" ] || die "duplicate case selector: $case_name"
    seen_cases[$case_name]=1
    echo "$case_name" >> "$RESULTS_DIR/test_list.txt"
done < "$raw_list"
[ -s "$RESULTS_DIR/test_list.txt" ] || die "resolved test list is empty"

total=$(wc -l < "$RESULTS_DIR/test_list.txt" | tr -d ' ')
echo "Resolved $total MXNet OpPerf case(s)" | tee -a "$run_log"
preflight_perf_events

stat_failures=0
record_failures=0
echo "Phase 1/2: running perf stat for all cases" | tee -a "$run_log"
index=0
while IFS= read -r case_name; do
    index=$((index + 1))
    if [ "$STAT_ENABLED" = "1" ] && ! run_stat "$case_name" "$index" "$total"; then
        stat_failures=$((stat_failures + 1))
    fi
done < "$RESULTS_DIR/test_list.txt"

echo "Phase 2/2: running perf record for all cases" | tee -a "$run_log"
index=0
while IFS= read -r case_name; do
    index=$((index + 1))
    if [ "$RECORD_ENABLED" = "1" ] && ! run_record "$case_name" "$index" "$total"; then
        record_failures=$((record_failures + 1))
    fi
done < "$RESULTS_DIR/test_list.txt"

arch=$(uname -m)
csv_results="${PROJECT}_results.csv"
if [ "$STAT_ENABLED" = "1" ]; then
    python3 ./mxnet_opperf_tocsv.py "$RESULTS_DIR" "$RESULTS_DIR/$csv_results" \
        "$RESULTS_DIR/test_list.txt" 2>&1 | tee -a "$run_log"
    python3 ./perf_stat_txt.py "$RESULTS_DIR/$csv_results" "$RESULTS_DIR" \
        --project "$PROJECT" --arch "$arch" 2>&1 | tee -a "$run_log"
fi
if [ "$RECORD_ENABLED" = "1" ]; then
    python3 ./count_perf_record.py "$RESULTS_DIR" 2>&1 | tee -a "$run_log"
    if [ "$PERF_RECORD_KEEP_RAW" = "1" ] && [ "$PERF_RECORD_ARCHIVE_RAW" = "1" ]; then
        tar -czf "$RESULTS_DIR/perf_record_raw.tar.gz" -C "$RESULTS_DIR" perf_record perf_dso_root
    elif [ "$PERF_RECORD_KEEP_RAW" = "0" ]; then
        find "$PERF_RECORD_DIR" -name perf.data -exec rm -rf {} + 2>/dev/null || true
        find "$PERF_RECORD_DIR" -name perf_script.txt -delete 2>/dev/null || true
    fi
fi

if [ "$stat_failures" -ne 0 ]; then
    die "perf stat completed with $stat_failures failure(s)"
fi
if [ "$RECORD_REQUIRED" = "1" ] && [ "$record_failures" -ne 0 ]; then
    die "perf record completed with $record_failures failure(s)"
fi
echo "MXNet OpPerf profiling completed. Results: $RESULTS_DIR" | tee -a "$run_log"
