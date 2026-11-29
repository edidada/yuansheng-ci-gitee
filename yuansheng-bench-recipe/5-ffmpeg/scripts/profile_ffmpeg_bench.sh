#!/usr/bin/env bash
set -euo pipefail

RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
BUILD_DIR="${BUILD_DIR:-/workspace/build}"
PROJECT="${PROJECT_NAME:-5-ffmpeg-codec-benchmark}"
PERF_RECORD_DIR="$RESULTS_DIR/perf_record"
OUTPUT_DIR="$RESULTS_DIR/ffmpeg_outputs"

STAT_ENABLED="${PROFILE_STAT_ENABLED:-1}"
RECORD_ENABLED="${PERF_RECORD_ENABLED:-1}"
KEEP_RAW="${PERF_RECORD_KEEP_RAW:-1}"
TEST_LIST_COMMAND="${PROFILE_TEST_LIST_COMMAND:-bash ffmpeg_case_list.sh}"
DEV_ENABLED="${PROFILE_DEV_ENABLED:-0}"
DEV_TEST_LIST_COMMAND="${PROFILE_DEV_TEST_LIST_COMMAND:-bash ffmpeg_case_list.sh dev}"
CASE_TIMEOUT="${PROFILE_CASE_TIMEOUT_SECONDS:-900}"
PERF_STAT_REPETITIONS="${PERF_STAT_REPETITIONS:-1}"

PERF_RECORD_FREQ="${PERF_RECORD_FREQ:-99}"
PERF_RECORD_EVENT="${PERF_RECORD_EVENT:-cpu-clock}"
PERF_RECORD_CALL_GRAPH="${PERF_RECORD_CALL_GRAPH:-fp}"
PERF_REPORT_TIMEOUT="${PERF_REPORT_TIMEOUT:-600}"
PERF_EVENTS="duration_time,task-clock,cycles,instructions,cache-references,cache-misses,branches,branch-misses,L1-dcache-loads,L1-dcache-load-misses,LLC-load-misses,LLC-loads"

[ -f "$BUILD_DIR/ffmpeg_build.env" ] || { echo "ERROR: FFmpeg build environment missing: $BUILD_DIR/ffmpeg_build.env"; exit 1; }
. "$BUILD_DIR/ffmpeg_build.env"
. "$(dirname "$0")/ffmpeg_case_cmd.sh"
. "$(dirname "$0")/perf_record_common.sh" 2>/dev/null || true

export FFMPEG_BIN CHECKASM_BIN FFMPEG_MEDIA_DIR FFMPEG_RAW_FILE FFMPEG_RAW_SIZE CHECKASM_HAS_DURATION

mkdir -p "$RESULTS_DIR" "$PERF_RECORD_DIR" "$OUTPUT_DIR"
run_log="$RESULTS_DIR/${PROJECT}_$(date +%Y-%m-%d_%H-%M-%S).log"

for value in "$CASE_TIMEOUT" "$PERF_RECORD_FREQ" "$PERF_STAT_REPETITIONS"; do
    [[ "$value" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: invalid positive integer: $value"; exit 1; }
done
test -x "$FFMPEG_BIN" || { echo "ERROR: built ffmpeg missing: $FFMPEG_BIN"; exit 1; }
test -x "$CHECKASM_BIN" || { echo "ERROR: built checkasm missing: $CHECKASM_BIN"; exit 1; }
test -s "$FFMPEG_RAW_FILE" || { echo "ERROR: generated raw clip missing: $FFMPEG_RAW_FILE"; exit 1; }
STATUS_FILE="${FFMPEG_CASE_STATUS_FILE:-$BUILD_DIR/ffmpeg_case_status.txt}"
test -f "$STATUS_FILE" || { echo "ERROR: case preflight status missing: $STATUS_FILE"; exit 1; }

ARCH=$(uname -m)
if { [ "$ARCH" = aarch64 ] || [ "$ARCH" = arm64 ]; } && [ "$PERF_RECORD_CALL_GRAPH" = fp ]; then
    PERF_RECORD_CALL_GRAPH=dwarf
fi
if ! perf stat -e "$PERF_EVENTS" true >/dev/null 2>&1; then
    PERF_EVENTS="duration_time,task-clock,cycles,instructions"
fi

if [ "$DEV_ENABLED" = 1 ] && [ -n "$DEV_TEST_LIST_COMMAND" ]; then
    list_command="$DEV_TEST_LIST_COMMAND"
else
    list_command="$TEST_LIST_COMMAND"
fi

# Expand the case list exactly once; every later phase reads test_list.txt.
raw_list="$RESULTS_DIR/ffmpeg-case-list-raw.txt"
skip_list="$RESULTS_DIR/ffmpeg-skipped-cases.txt"
bash -lc "$list_command" | sed 's/[[:space:]]*#.*$//' | sed '/^[[:space:]]*$/d' > "$raw_list" || true
test -s "$raw_list" || { echo "ERROR: case list command produced no cases: $list_command"; exit 1; }

: > "$skip_list"
: > "$RESULTS_DIR/test_list.txt"
while IFS= read -r raw_line; do
    IFS='|' read -r case_name kind input count extra <<< "$raw_line"
    [[ "$case_name" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "ERROR: invalid case name: $case_name"; exit 1; }
    case "$kind" in
        sample|audio|raw|checkasm) ;;
        *) echo "ERROR: invalid case kind for $case_name: $kind"; exit 1 ;;
    esac
    [[ "$count" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: invalid fixed count for $case_name: $count"; exit 1; }
    for token in ${extra:-}; do
        ffmpeg_case_token_ok "$token" || { echo "ERROR: unsafe argument for $case_name: $token"; exit 1; }
    done
    status_line=$(sed -n "s/^${case_name}=//p" "$STATUS_FILE" | tail -1)
    if [ "$status_line" != ok ]; then
        printf '%s|%s\n' "$case_name" "${status_line:-skip:case missing from build preflight}" >> "$skip_list"
        continue
    fi
    printf '%s\n' "$raw_line" >> "$RESULTS_DIR/test_list.txt"
done < "$raw_list"
test -s "$RESULTS_DIR/test_list.txt" || { echo "ERROR: every case was skipped by the build preflight; see ffmpeg-skipped-cases.txt"; exit 1; }

total=$(wc -l < "$RESULTS_DIR/test_list.txt" | tr -d ' ')
skipped=$(wc -l < "$skip_list" | tr -d ' ')
{
    echo "FFmpeg fixed-work benchmark (upstream tooling: ffmpeg -benchmark and checkasm --bench)"
    echo "BUILD_DIR=$BUILD_DIR"
    echo "RESULTS_DIR=$RESULTS_DIR"
    echo "FFMPEG_BIN=$FFMPEG_BIN"
    echo "CHECKASM_BIN=$CHECKASM_BIN"
    echo "FFMPEG_GIT_COMMIT=${FFMPEG_GIT_COMMIT:-unknown}"
    echo "FFMPEG_BENCH_SUITE=${FFMPEG_BENCH_SUITE:-media}"
    echo "CASE_LIST_COMMAND=$list_command"
    echo "CASE_COUNT=$total"
    echo "SKIPPED_CASES=$skipped"
    echo "FFMPEG_THREADS=${FFMPEG_THREADS:-1} (decode; encode is pinned to 1 like upstream ENC_OPTS)"
    echo "FFMPEG_CPUFLAGS=${FFMPEG_CPUFLAGS:-<runtime dispatch>}"
    echo "FFMPEG_RAW_SIZE=$FFMPEG_RAW_SIZE"
    echo "FFMPEG_RAW_FILE=$FFMPEG_RAW_FILE"
    echo "CHECKASM_HAS_DURATION=${CHECKASM_HAS_DURATION:-0}"
    echo "CASE_TIMEOUT=$CASE_TIMEOUT"
    echo "STAT_ENABLED=$STAT_ENABLED"
    echo "RECORD_ENABLED=$RECORD_ENABLED"
    echo "PERF_STAT_REPETITIONS=$PERF_STAT_REPETITIONS"
    echo "PERF_EVENTS=$PERF_EVENTS"
    echo "PERF_RECORD_EVENT=$PERF_RECORD_EVENT"
    echo "PERF_RECORD_FREQ=$PERF_RECORD_FREQ"
    echo "PERF_RECORD_CALL_GRAPH=$PERF_RECORD_CALL_GRAPH"
    echo "Media cases are fixed-frame workloads; checkasm cases spend a fixed measurement budget per"
    echo "function, so only their checkasm_* cycle metrics are comparable across architectures."
    if [ "$skipped" -gt 0 ]; then
        echo "--- skipped cases ---"
        cat "$skip_list"
    fi
} | tee -a "$run_log"

safe_name() { printf '%s' "$1" | sed 's/[^A-Za-z0-9_.-]/_/g'; }
metric_value() {
    awk -v key="$1" '{ for (i=2;i<=NF;i++) if ($i==key) { if ($1 ~ /^</) exit; value=$1; gsub(/,/,"",value); print value; exit } }' "$2" 2>/dev/null || true
}
summary_value() {
    sed -n "s/^$1=//p" "$2" 2>/dev/null | tail -1
}
progress() {
    printf '[%s %s/%s] %s\n' "$1" "$2" "$total" "$3" | tee -a "$run_log" "$RESULTS_DIR/progress.txt"
}

# Sets CMD for the case described by the current line.
prepare_command() {
    local kind="$1" input="$2" count="$3" extra="$4"
    local extra_args=()
    local token
    for token in ${extra:-}; do
        extra_args+=("$token")
    done
    ffmpeg_build_case_command "$kind" "$input" "$count" "${extra_args[@]}"
}

parse_case_output() {
    local kind="$1" case_name="$2" count="$3" output="$4" summary="$5" csv_out="$6"
    if [ "$kind" = checkasm ]; then
        python3 ./ffmpeg_bench_tocsv.py checkasm "$output" --summary "$summary" --csv "$csv_out"
    else
        local expected=("--expected-frames" "$count")
        if [ "$kind" = audio ]; then
            expected=()
        fi
        python3 ./ffmpeg_bench_tocsv.py benchmark "$output" --summary "$summary" "${expected[@]}"
    fi
}

write_metrics() {
    local case_name="$1" kind="$2" count="$3" perf_file="$4" summary_file="$5" dest="$6"
    local duration task cycles instructions cache_refs cache_miss branches branch_miss l1 l1_miss llc llc_miss ipc
    duration=$(metric_value duration_time "$perf_file"); task=$(metric_value task-clock "$perf_file")
    cycles=$(metric_value cycles "$perf_file"); instructions=$(metric_value instructions "$perf_file")
    cache_refs=$(metric_value cache-references "$perf_file"); cache_miss=$(metric_value cache-misses "$perf_file")
    branches=$(metric_value branches "$perf_file"); branch_miss=$(metric_value branch-misses "$perf_file")
    l1=$(metric_value L1-dcache-loads "$perf_file"); l1_miss=$(metric_value L1-dcache-load-misses "$perf_file")
    llc=$(metric_value LLC-loads "$perf_file"); llc_miss=$(metric_value LLC-load-misses "$perf_file")
    ipc=NA
    if [[ "${cycles:-}" =~ ^[0-9.eE+-]+$ ]] && [[ "${instructions:-}" =~ ^[0-9.eE+-]+$ ]] && [ "$cycles" != 0 ]; then
        ipc=$(awk -v i="$instructions" -v c="$cycles" 'BEGIN {printf "%.6f", i/c}')
    fi
    {
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"duration_time\":${duration:-NA}"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"task_clock\":${task:-NA}"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"cpu_cycle\":${cycles:-NA}"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"instruction\":${instructions:-NA}"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"cache_references\":${cache_refs:-NA}"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"cache_misses\":${cache_miss:-NA}"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"branches\":${branches:-NA}"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"branch_misses\":${branch_miss:-NA}"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"L1_dcache_loads\":${l1:-NA}"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"L1_dcache_load_misses\":${l1_miss:-NA}"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"LLC_loads\":${llc:-NA}"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"LLC_load_misses\":${llc_miss:-NA}"
        echo "\"landscape\":\"basic_software\":\"$case_name\":\"IPC\":$ipc"
        if [ "$kind" = checkasm ]; then
            local functions compared geomean total_ratio c_cycles opt_cycles
            functions=$(summary_value checkasm_functions "$summary_file")
            compared=$(summary_value checkasm_compared_functions "$summary_file")
            geomean=$(summary_value checkasm_speedup_geomean "$summary_file")
            total_ratio=$(summary_value checkasm_speedup_total "$summary_file")
            c_cycles=$(summary_value checkasm_c_cycles_total "$summary_file")
            opt_cycles=$(summary_value checkasm_opt_cycles_total "$summary_file")
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"checkasm_functions\":${functions:-NA}"
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"checkasm_compared_functions\":${compared:-NA}"
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"checkasm_c_cycles_total\":${c_cycles:-NA}"
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"checkasm_opt_cycles_total\":${opt_cycles:-NA}"
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"checkasm_speedup_total\":${total_ratio:-NA}"
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"checkasm_speedup_geomean\":${geomean:-NA}"
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"checkasm_bench_duration_us\":$count"
        else
            local utime stime rtime maxrss frames fps
            utime=$(summary_value ffmpeg_utime_seconds "$summary_file")
            stime=$(summary_value ffmpeg_stime_seconds "$summary_file")
            rtime=$(summary_value ffmpeg_rtime_seconds "$summary_file")
            maxrss=$(summary_value ffmpeg_maxrss_kib "$summary_file")
            frames=$(summary_value ffmpeg_frames "$summary_file")
            fps=$(summary_value ffmpeg_fps "$summary_file")
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"ffmpeg_utime_seconds\":${utime:-NA}"
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"ffmpeg_stime_seconds\":${stime:-NA}"
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"ffmpeg_rtime_seconds\":${rtime:-NA}"
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"ffmpeg_maxrss_kib\":${maxrss:-NA}"
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"ffmpeg_frames\":${frames:-NA}"
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"ffmpeg_fps\":${fps:-NA}"
            echo "\"landscape\":\"basic_software\":\"$case_name\":\"fixed_frames\":$count"
        fi
    } > "$dest"
}

crash_status() {
    # perf and timeout report a signalled child as 128+signal; 124/137 are the
    # timeout kills.  perf record does not always forward the signal status, so
    # the workload output is checked for the usual crash markers as well.
    local status="$1" output="${2:-}"
    case "$status" in
        132|133|134|135|136|139) return 0 ;;
    esac
    if [ "$status" -ne 0 ] && [ -n "$output" ] && [ -f "$output" ] \
        && grep -Eiq 'segmentation fault|core dumped|bus error|illegal instruction|Assertion .* failed' "$output" 2>/dev/null; then
        return 0
    fi
    return 1
}

run_stat() {
    local raw="$1" index="$2"
    local case_name kind input count extra safe perf_file output summary csv_out status result started
    IFS='|' read -r case_name kind input count extra <<< "$raw"
    safe=$(safe_name "$case_name")
    perf_file="$RESULTS_DIR/perf_stat_${safe}.txt"
    output="$OUTPUT_DIR/${safe}-stat.log"
    summary="$OUTPUT_DIR/${safe}-stat.summary"
    csv_out="$OUTPUT_DIR/${safe}-stat-checkasm.csv"
    started=$SECONDS
    rm -f "$perf_file" "$output" "$summary" "$csv_out"
    prepare_command "$kind" "$input" "$count" "${extra:-}"
    progress STAT "$index" "$case_name start kind=$kind fixed_count=$count"
    printf '[STAT %s] command: ' "$case_name" | tee -a "$run_log"
    printf '%q ' "${CMD[@]}" | tee -a "$run_log"
    echo | tee -a "$run_log"
    set +e
    timeout -k 30s "$CASE_TIMEOUT" perf stat -r "$PERF_STAT_REPETITIONS" -e "$PERF_EVENTS" -o "$perf_file" -- "${CMD[@]}" \
        < /dev/null 2>&1 | tee "$output" | sed -u "s/^/[STAT $case_name] /" | tee -a "$run_log"
    status=${PIPESTATUS[0]}
    set -e
    if [ "$status" -eq 0 ]; then
        if ! parse_case_output "$kind" "$case_name" "$count" "$output" "$summary" "$csv_out" 2>&1 | tee -a "$output" "$run_log"; then
            status=1
        fi
    else
        parse_case_output "$kind" "$case_name" "$count" "$output" "$summary" "$csv_out" >/dev/null 2>&1 || true
    fi
    result=success
    if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then result=timeout
    elif crash_status "$status" "$output"; then result=crashed
    elif [ "$status" -ne 0 ]; then result=failed; fi
    write_metrics "$case_name" "$kind" "$count" "$perf_file" "$summary" "$RESULTS_DIR/${safe}.txt"
    progress STAT "$index" "$case_name done status=$result exit_code=$status elapsed=$((SECONDS - started))s log=$output perf=$perf_file"
    return "$status"
}

run_record_command() {
    local data="$1" output="$2" kcore="$3"
    shift 3
    local graph_args=("$@")
    timeout -k 30s "$CASE_TIMEOUT" perf record $kcore -F "$PERF_RECORD_FREQ" -e "$PERF_RECORD_EVENT" \
        "${graph_args[@]}" -o "$data" -- "${CMD[@]}" \
        < /dev/null 2>&1 | tee -a "$output" | tee -a "$run_log"
}

run_record() {
    local raw="$1" index="$2"
    local case_name kind input count extra safe dir data report report_nc output metadata summary csv_out
    IFS='|' read -r case_name kind input count extra <<< "$raw"
    safe=$(safe_name "$case_name")
    dir="$PERF_RECORD_DIR/$safe"
    data="$dir/perf.data"
    report="$dir/perf_report.txt"
    report_nc="$dir/perf_report_no_children.txt"
    output="$dir/test_output.txt"
    metadata="$dir/metadata.txt"
    summary="$dir/case_summary.txt"
    csv_out="$dir/checkasm_bench.csv"
    local started=$SECONDS
    mkdir -p "$dir"
    rm -rf "$data"
    rm -f "$report" "$report_nc" "$output" "$metadata" "$summary" "$csv_out"
    prepare_command "$kind" "$input" "$count" "${extra:-}"
    perf_relax_sysctl
    local kcore call_graph status
    kcore=$(perf_kcore_flag)
    call_graph="$PERF_RECORD_CALL_GRAPH"
    local graph_args=()
    [ "$call_graph" = none ] || graph_args=(--call-graph "$call_graph" -g)
    progress RECORD "$index" "$case_name start kind=$kind fixed_count=$count"
    {
        printf 'command: '
        printf '%q ' "${CMD[@]}"
        echo
    } >> "$output"

    set +e
    run_record_command "$data" "$output" "$kcore" "${graph_args[@]}"
    status=$?
    if [ -n "$kcore" ] && [ "$status" -ne 124 ] && [ "$status" -ne 137 ] && ! perf_data_present "$data"; then
        echo "Retrying without --kcore" | tee -a "$output" "$run_log"
        rm -rf "$data"
        run_record_command "$data" "$output" "" "${graph_args[@]}"
        status=$?
        kcore=""
    fi
    if [ "$call_graph" != none ] && [ "$status" -ne 124 ] && [ "$status" -ne 137 ] && ! perf_data_present "$data"; then
        echo "Retrying without call graph" | tee -a "$output" "$run_log"
        rm -rf "$data"
        graph_args=()
        run_record_command "$data" "$output" ""
        status=$?
        call_graph=none
    fi
    set -e

    local workload_ok=1 ffmpeg_crashed=0
    if crash_status "$status" "$output"; then
        ffmpeg_crashed=1
        workload_ok=0
    elif [ "$status" -ne 0 ]; then
        workload_ok=0
    elif ! parse_case_output "$kind" "$case_name" "$count" "$output" "$summary" "$csv_out" 2>&1 | tee -a "$output" "$run_log"; then
        workload_ok=0
    fi

    local result=PASSED detail="fixed workload completed"
    if [ "$ffmpeg_crashed" = 1 ]; then result=CRASHED; detail="workload terminated by a signal (exit $status); perf data is not usable for annotate"
    elif [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then result=TIMEOUT; detail="case timed out after ${CASE_TIMEOUT}s"
    elif [ "$status" -ne 0 ]; then result=FAILED; detail="perf record exit code: $status"
    elif [ "$workload_ok" -ne 1 ]; then result=FAILED; detail="output did not match the declared fixed workload"
    elif ! perf_data_present "$data"; then result=FAILED; detail="perf.data not generated"; fi

    local report_status=0 report_nc_status=0 report_ok=0
    if perf_data_present "$data"; then
        set +e
        timeout -k 30s "$PERF_REPORT_TIMEOUT" perf report -i "$data" --stdio > "$report" 2>&1
        report_status=$?
        timeout -k 30s "$PERF_REPORT_TIMEOUT" perf report -i "$data" --stdio --no-children > "$report_nc" 2>&1
        report_nc_status=$?
        set -e
        if [ "$result" = PASSED ] && grep -Eiq 'has no samples|no samples' "$report_nc" 2>/dev/null; then
            result=NO_SAMPLES; detail="perf report contains no samples"
        elif [ "$result" = PASSED ] && { [ "$report_status" -ne 0 ] || [ "$report_nc_status" -ne 0 ] || grep -Eiq 'failed to open|unknown file' "$report" "$report_nc" 2>/dev/null; }; then
            result=FAILED; detail="perf report failed: report_exit=$report_status no_children_exit=$report_nc_status"
        fi
        if [ "$result" = PASSED ] && [ "$report_nc_status" -eq 0 ] && [ -s "$report_nc" ]; then
            report_ok=1
        fi
    else
        echo "$detail" > "$report"
        echo "$detail" > "$report_nc"
    fi

    {
        echo "test_name=$case_name"
        echo "safe_test_name=$safe"
        echo "status=$result"
        echo "detail=$detail"
        echo "case_kind=$kind"
        echo "case_input=$input"
        echo "fixed_count=$count"
        echo "ffmpeg_bin=$FFMPEG_BIN"
        echo "checkasm_bin=$CHECKASM_BIN"
        echo "record_exit_code=$status"
        echo "report_ok=$report_ok"
        echo "ffmpeg_crashed=$ffmpeg_crashed"
        echo "call_graph=$call_graph"
        echo "perf_freq=$PERF_RECORD_FREQ"
        echo "perf_event=$PERF_RECORD_EVENT"
        echo "report_exit_code=$report_status"
        echo "report_no_children_exit_code=$report_nc_status"
        echo "perf_data=$data"
        echo "perf_report=$report"
        echo "perf_report_no_children=$report_nc"
        echo "test_output=$output"
    } > "$metadata"
    [ "$KEEP_RAW" = 1 ] || rm -rf "$data"
    progress RECORD "$index" "$case_name done status=$result elapsed=$((SECONDS - started))s log=$output report=$report_nc"
    [ "$result" = PASSED ]
}

failures=0
index=0
if [ "$STAT_ENABLED" = 1 ]; then
    echo "Phase 1/2: running perf stat for all FFmpeg cases" | tee -a "$run_log"
    while IFS= read -r raw; do
        index=$((index + 1))
        run_stat "$raw" "$index" || failures=$((failures + 1))
    done < "$RESULTS_DIR/test_list.txt"
    # A post-processing failure must not skip the record phase; it is counted
    # and reported at the end instead.
    python3 ./ffmpeg_bench_tocsv.py csv "$RESULTS_DIR" "$RESULTS_DIR/${PROJECT}_results.csv" "$RESULTS_DIR/test_list.txt" \
        || failures=$((failures + 1))
    python3 ./perf_stat_txt.py "$RESULTS_DIR/${PROJECT}_results.csv" "$RESULTS_DIR" --project "$PROJECT" --arch "$ARCH" \
        || failures=$((failures + 1))
fi

if [ "$RECORD_ENABLED" = 1 ]; then
    echo "Phase 2/2: running perf record for all FFmpeg cases" | tee -a "$run_log"
    index=0
    while IFS= read -r raw; do
        index=$((index + 1))
        run_record "$raw" "$index" || failures=$((failures + 1))
    done < "$RESULTS_DIR/test_list.txt"
    python3 ./count_perf_record.py "$RESULTS_DIR" || failures=$((failures + 1))
fi

[ "$failures" -eq 0 ] || { echo "FFmpeg profiling completed with $failures failure(s)"; exit 1; }
echo "FFmpeg profiling completed successfully."
