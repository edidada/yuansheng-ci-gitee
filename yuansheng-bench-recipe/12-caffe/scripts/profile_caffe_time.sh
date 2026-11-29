#!/usr/bin/env bash
set -euo pipefail
LC_ALL=C
export LC_ALL

SOURCE_DIR="${SOURCE_DIR:-/workspace/source}"
BUILD_DIR="${BUILD_DIR:-/workspace/build}"
WORKSPACE_DIR="${WORKSPACE_DIR:-/workspace}"
RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
CAFFE_BIN="${CAFFE_BIN:-$BUILD_DIR/tools/caffe}"
CAFFE_PERF_LIB_DIR="${CAFFE_PERF_LIB_DIR:-/workspace/perf-libs}"
PROJECT="${PROJECT_NAME:-12-caffe-benchmark}"
OUTPUT_DIR="$RESULTS_DIR/caffe_outputs"
PERF_RECORD_DIR="$RESULTS_DIR/perf_record"
CHECKPOINT_ROOT="${CAFFE_CHECKPOINT_ROOT:-/workspace/.caffe-perf-checkpoints}"
STAT_ENABLED="${PROFILE_STAT_ENABLED:-1}"
RECORD_ENABLED="${PERF_RECORD_ENABLED:-1}"
DEV_ENABLED="${PROFILE_DEV_ENABLED:-0}"
TEST_LIST_COMMAND="${PROFILE_TEST_LIST_COMMAND:-cat caffe_time_cases.txt}"
DEV_TEST_LIST_COMMAND="${PROFILE_DEV_TEST_LIST_COMMAND:-cat caffe_time_dev_cases.txt}"
CASE_TIMEOUT="${PROFILE_CASE_TIMEOUT_SECONDS:-900}"
PERF_RECORD_EVENT="${PERF_RECORD_EVENT:-cpu-clock}"
PERF_RECORD_FREQ="${PERF_RECORD_FREQ:-99}"
PERF_RECORD_CALL_GRAPH="${PERF_RECORD_CALL_GRAPH:-none}"
PERF_RECORD_KEEP_RAW="${PERF_RECORD_KEEP_RAW:-1}"
PERF_RECORD_ARCHIVE_RAW="${PERF_RECORD_ARCHIVE_RAW:-0}"
PERF_SCRIPT_ENABLED="${PERF_SCRIPT_ENABLED:-0}"
PERF_REPORT_TIMEOUT="${PERF_REPORT_TIMEOUT:-300}"
PERF_REPORT_SYNTHESIZER="${PERF_REPORT_SYNTHESIZER:-$WORKSPACE_DIR/synthesize_perf_report.py}"
PERF_EVENTS="${CAFFE_PERF_EVENTS:-duration_time,task-clock,cycles,instructions,cache-references,cache-misses,branches,branch-misses,L1-dcache-loads,L1-dcache-load-misses,LLC-loads,LLC-load-misses}"

PERF_COMMON="$(dirname "$0")/perf_record_common.sh"
. <(sed 's/\r$//' "$PERF_COMMON") 2>/dev/null || true
CAFFE_CHECKPOINT_COMMON="$(dirname "$0")/caffe_checkpoint_common.sh"
if [ "$RECORD_ENABLED" = "1" ]; then
    [ -f "$CAFFE_CHECKPOINT_COMMON" ] || { echo "ERROR: Caffe checkpoint helpers missing: $CAFFE_CHECKPOINT_COMMON" >&2; exit 1; }
    . <(sed 's/\r$//' "$CAFFE_CHECKPOINT_COMMON")
fi

mkdir -p "$RESULTS_DIR" "$OUTPUT_DIR" "$PERF_RECORD_DIR"
if [ "$RECORD_ENABLED" = "1" ]; then
    mkdir -p "$CHECKPOINT_ROOT"
fi
ARCH=$(uname -m)
case "$ARCH" in
    riscv64|aarch64) ;;
    *) echo "ERROR: native riscv64 or aarch64 required, got $ARCH" >&2; exit 1 ;;
esac
test -x "$CAFFE_BIN" || { echo "ERROR: Caffe binary missing: $CAFFE_BIN"; exit 1; }
LD_LIBRARY_PATH="$CAFFE_PERF_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export LD_LIBRARY_PATH
openblas_link=$(ldd "$CAFFE_BIN" | awk '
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
IFS=$'\t' read -r openblas_soname openblas_path <<< "$openblas_link"
expected_openblas_path="$CAFFE_PERF_LIB_DIR/$openblas_soname"
[ "$openblas_path" = "$expected_openblas_path" ] || {
    echo "ERROR: staged OpenBLAS was not selected: expected $expected_openblas_path, got $openblas_path" >&2
    exit 1
}
test -f "$openblas_path" || { echo "ERROR: staged OpenBLAS missing: $openblas_path" >&2; exit 1; }

THREADS=$(nproc)
[[ "$THREADS" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: nproc returned invalid CPU count: $THREADS"; exit 1; }
export OPENBLAS_NUM_THREADS="$THREADS"
export OMP_NUM_THREADS="$THREADS"
export GOTO_NUM_THREADS="$THREADS"
export MKL_NUM_THREADS="$THREADS"
export PYTHONPATH="$BUILD_DIR/python:$SOURCE_DIR/python:${PYTHONPATH:-}"

RUN_LOG="$RESULTS_DIR/caffe-time-$(date +'%Y-%m-%d_%H-%M-%S').log"
RAW_LIST="$RESULTS_DIR/test_list.raw.txt"
EXPANDED_LIST="$RESULTS_DIR/test_list.txt"

safe_name() {
    printf '%s' "$1" | sed 's/[^A-Za-z0-9_.-]/_/g'
}

write_progress() {
    local phase="$1" index="$2" total="$3" label="$4" status="$5"
    {
        echo "phase=$phase"
        echo "status=$status"
        echo "index=$index"
        echo "total=$total"
        echo "case=$label"
        echo "updated_at=$(date -Iseconds)"
    } > "$RESULTS_DIR/progress.txt"
}

resolve_model_path() {
    local label="$1" model="$2"
    case "$label|$model" in
        conv\|examples/net_surgery/conv.prototxt|\
        lenet\|examples/mnist/lenet.prototxt|\
        bvlc_alexnet\|models/bvlc_alexnet/deploy.prototxt|\
        bvlc_googlenet\|models/bvlc_googlenet/deploy.prototxt)
            printf '%s/%s\n' "$SOURCE_DIR" "$model"
            ;;
        *)
            [[ "$label" =~ ^[0-9]{2}-[A-Za-z0-9_.-]+$ ]] || return 1
            [[ "$model" =~ ^[0-9]{2}-[A-Za-z0-9_.-]+\.prototxt$ ]] || return 1
            [ "$model" = "$label.prototxt" ] || return 1
            printf '%s/%s\n' "$WORKSPACE_DIR" "$model"
            ;;
    esac
}

validate_and_expand_cases() {
    local source_list="$1" output_list="$2" line label model iterations model_path
    : > "$output_list"
    while IFS= read -r line; do
        line="${line%%#*}"
        line=$(printf '%s' "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ -n "$line" ] || continue
        IFS='|' read -r label model iterations extra <<< "$line"
        if [ -n "${extra:-}" ]; then
            echo "ERROR: invalid Caffe case: $line"
            return 1
        fi
        if ! model_path=$(resolve_model_path "$label" "$model"); then
            echo "ERROR: invalid Caffe case: $line"
            return 1
        fi
        [ "$iterations" = "3" ] || { echo "ERROR: fixed iterations must equal 3"; return 1; }
        test -f "$model_path" || { echo "ERROR: Caffe model missing: $model_path"; return 1; }
        printf '%s|%s|%s\n' "$label" "$model" "$iterations" >> "$output_list"
    done < "$source_list"
    test -s "$output_list" || { echo "ERROR: Caffe case list expanded to zero cases"; return 1; }
    if [ "$(cut -d'|' -f1 "$output_list" | sort -u | wc -l)" -ne "$(wc -l < "$output_list")" ]; then
        echo "ERROR: duplicate Caffe case labels"
        return 1
    fi
}

if [ "$DEV_ENABLED" = "1" ]; then
    bash -lc "$DEV_TEST_LIST_COMMAND" > "$RAW_LIST"
else
    bash -lc "$TEST_LIST_COMMAND" > "$RAW_LIST"
fi
validate_and_expand_cases "$RAW_LIST" "$EXPANDED_LIST"

TOTAL=$(wc -l < "$EXPANDED_LIST" | tr -d ' ')
echo "Caffe time configuration" | tee -a "$RUN_LOG"
echo "source=$SOURCE_DIR build=$BUILD_DIR results=$RESULTS_DIR" | tee -a "$RUN_LOG"
echo "cases=$TOTAL stat=$STAT_ENABLED record=$RECORD_ENABLED timeout=$CASE_TIMEOUT" | tee -a "$RUN_LOG"
echo "effective_nproc=$THREADS" | tee -a "$RUN_LOG"
echo "OPENBLAS_NUM_THREADS=$OPENBLAS_NUM_THREADS OMP_NUM_THREADS=$OMP_NUM_THREADS" | tee -a "$RUN_LOG"
cat "$EXPANDED_LIST" | tee -a "$RUN_LOG"

if ! perf stat -e "$PERF_EVENTS" true >/dev/null 2>&1; then
    PERF_EVENTS="duration_time,task-clock,cycles,instructions"
    echo "Full PMU set unavailable; using $PERF_EVENTS" | tee -a "$RUN_LOG"
fi

prepare_command() {
    local label="$1" model="$2" iterations="$3" model_path
    model_path=$(resolve_model_path "$label" "$model")
    CMD=(
        "$CAFFE_BIN" time
        "--model=$model_path"
        "--iterations=$iterations"
        "--gpu="
        "--phase=TRAIN"
    )
}

classify_exit() {
    local code="$1"
    if [ "$code" -eq 124 ] || [ "$code" -eq 137 ]; then echo TIMEOUT
    elif [ "$code" -eq 132 ] || [ "$code" -eq 134 ] || [ "$code" -eq 136 ] || [ "$code" -eq 139 ]; then echo CRASHED
    elif [ "$code" -ne 0 ]; then echo FAILED
    else echo PASSED
    fi
}

generate_perf_report() {
    local perf_data_file="$1" output_file="$2"
    shift 2
    local primary_file="${output_file}.primary.tmp"
    local fallback_file="${output_file}.filtered.tmp"
    local primary_exit fallback_exit primary_usable=0 fallback_usable=0
    local primary_no_samples=0 fallback_no_samples=0

    PERF_REPORT_SELECTED_EXIT=0
    PERF_REPORT_SELECTED_USABLE=0
    PERF_REPORT_RETRIED=0
    PERF_REPORT_USED_FILTERED=0
    PERF_REPORT_RETAINED_NONZERO=0
    PERF_REPORT_EXPLICIT_NO_SAMPLES=0
    rm -f "$primary_file" || return 1
    rm -f "$fallback_file" || return 1

    if timeout -k 30s "$PERF_REPORT_TIMEOUT" perf report -i "$perf_data_file" --stdio "$@" \
        > "$primary_file" 2>&1; then
        primary_exit=0
    else
        primary_exit=$?
    fi
    report_has_usable_samples "$primary_file" && primary_usable=1
    report_explicitly_has_no_samples "$primary_file" && primary_no_samples=1

    if [ "$primary_usable" -eq 1 ]; then
        if ! mv -f "$primary_file" "$output_file"; then
            rm -f "$primary_file" || true
            rm -f "$fallback_file" || true
            return 1
        fi
        PERF_REPORT_SELECTED_EXIT="$primary_exit"
        PERF_REPORT_SELECTED_USABLE=1
        PERF_REPORT_EXPLICIT_NO_SAMPLES="$primary_no_samples"
        if [ "$primary_exit" -ne 0 ]; then
            PERF_REPORT_RETAINED_NONZERO=1
        fi
        return
    fi

    PERF_REPORT_RETRIED=1
    if timeout -k 30s "$PERF_REPORT_TIMEOUT" perf report -i "$perf_data_file" --stdio "$@" \
        --percent-limit 0 > "$fallback_file" 2>&1; then
        fallback_exit=0
    else
        fallback_exit=$?
    fi
    report_has_usable_samples "$fallback_file" && fallback_usable=1
    report_explicitly_has_no_samples "$fallback_file" && fallback_no_samples=1

    if ! mv -f "$fallback_file" "$output_file"; then
        rm -f "$primary_file" || true
        rm -f "$fallback_file" || true
        return 1
    fi
    rm -f "$primary_file" || return 1
    PERF_REPORT_SELECTED_EXIT="$fallback_exit"
    PERF_REPORT_SELECTED_USABLE="$fallback_usable"
    PERF_REPORT_USED_FILTERED=1
    if [ "$primary_no_samples" -eq 1 ] || [ "$fallback_no_samples" -eq 1 ]; then
        PERF_REPORT_EXPLICIT_NO_SAMPLES=1
    fi
    if [ "$fallback_usable" -eq 1 ] && [ "$fallback_exit" -ne 0 ]; then
        PERF_REPORT_RETAINED_NONZERO=1
    fi
}

unique_temp_dir() {
    local parent="$1" stem="$2" candidate attempt=0
    while [ "$attempt" -lt 100 ]; do
        candidate="$parent/.${stem}.tmp.$$.$RANDOM.$attempt"
        if mkdir "$candidate" 2>/dev/null; then
            printf '%s\n' "$candidate"
            return 0
        fi
        attempt=$((attempt + 1))
    done
    return 1
}

restore_caffe_checkpoint() {
    local label="$1" model="$2" iterations="$3" index="$4" safe="$5"
    local model_sha="$6" case_sha="$7" case_dir="$PERF_RECORD_DIR/$safe"
    local cache_dir="$CHECKPOINT_ROOT/$safe" restore_dir
    caffe_checkpoint_is_reusable "$cache_dir" "$case_dir" "$label" "$safe" "$model" \
        "$iterations" "$model_sha" "$case_sha" "$PERF_RECORD_EVENT" "$PERF_RECORD_FREQ" \
        "$PERF_RECORD_CALL_GRAPH" || return 1
    restore_dir=$(unique_temp_dir "$PERF_RECORD_DIR" "$safe.restore") || return 1
    if ! cp -al "$cache_dir/." "$restore_dir/" 2>/dev/null; then
        rm -rf "$restore_dir" || return 1
        restore_dir=$(unique_temp_dir "$PERF_RECORD_DIR" "$safe.restore") || return 1
        if ! cp -a "$cache_dir/." "$restore_dir/"; then
            rm -rf "$restore_dir" || true
            return 1
        fi
    fi
    if ! caffe_checkpoint_is_reusable "$restore_dir" "$case_dir" "$label" "$safe" "$model" \
        "$iterations" "$model_sha" "$case_sha" "$PERF_RECORD_EVENT" "$PERF_RECORD_FREQ" \
        "$PERF_RECORD_CALL_GRAPH"; then
        rm -rf "$restore_dir" || true
        return 1
    fi
    if ! mv "$restore_dir" "$case_dir"; then
        rm -rf "$restore_dir" || true
        return 1
    fi
    write_progress RECORD "$index" "$TOTAL" "$label" PASSED
    echo "[RECORD SKIP $index/$TOTAL] $label reason=checkpoint" | tee -a "$RUN_LOG"
}

publish_caffe_checkpoint() {
    local label="$1" model="$2" iterations="$3" safe="$4" model_sha="$5" case_sha="$6"
    local case_dir="$PERF_RECORD_DIR/$safe" final_dir="$CHECKPOINT_ROOT/$safe"
    local temp_dir old_dir="" name
    temp_dir=$(unique_temp_dir "$CHECKPOINT_ROOT" "$safe") || return 1
    for name in perf.data perf_report.txt perf_report_no_children.txt test_output.txt; do
        if ! cp -a "$case_dir/$name" "$temp_dir/$name"; then
            rm -rf "$temp_dir" || true
            return 1
        fi
    done
    if [ -f "$case_dir/perf_script.txt" ] && ! cp -a "$case_dir/perf_script.txt" "$temp_dir/perf_script.txt"; then
        rm -rf "$temp_dir" || true
        return 1
    fi
    if ! cp -a "$case_dir/metadata.txt" "$temp_dir/metadata.txt.tmp"; then
        rm -rf "$temp_dir" || true
        return 1
    fi
    if ! mv "$temp_dir/metadata.txt.tmp" "$temp_dir/metadata.txt"; then
        rm -rf "$temp_dir" || true
        return 1
    fi
    if ! caffe_checkpoint_is_reusable "$temp_dir" "$case_dir" "$label" "$safe" "$model" \
        "$iterations" "$model_sha" "$case_sha" "$PERF_RECORD_EVENT" "$PERF_RECORD_FREQ" \
        "$PERF_RECORD_CALL_GRAPH"; then
        rm -rf "$temp_dir" || true
        return 1
    fi
    if [ -e "$final_dir" ] || [ -L "$final_dir" ]; then
        old_dir="$CHECKPOINT_ROOT/.${safe}.old.$$.$RANDOM"
        if ! mv "$final_dir" "$old_dir"; then
            rm -rf "$temp_dir" || true
            return 1
        fi
    fi
    if ! mv "$temp_dir" "$final_dir"; then
        rm -rf "$temp_dir" || true
        if [ -n "$old_dir" ]; then
            mv "$old_dir" "$final_dir" || true
        fi
        return 1
    fi
    if [ -n "$old_dir" ]; then
        if ! rm -rf "$old_dir"; then
            if ! mv "$final_dir/metadata.txt" "$final_dir/metadata.txt.failed"; then
                rm -f "$final_dir/metadata.txt" || true
            fi
            if mv "$final_dir" "$temp_dir"; then
                if mv "$old_dir" "$final_dir"; then
                    rm -rf "$temp_dir" || true
                else
                    mv "$temp_dir" "$final_dir" || true
                fi
            fi
            return 1
        fi
    fi
}

run_stat_case() {
    local label="$1" model="$2" iterations="$3" index="$4"
    local safe perf_file output_file exit_code status started elapsed
    safe=$(safe_name "$label")
    perf_file="$RESULTS_DIR/perf_stat_${safe}.txt"
    output_file="$OUTPUT_DIR/${safe}.stat.log"
    prepare_command "$label" "$model" "$iterations"
    started=$(date +%s)
    write_progress STAT "$index" "$TOTAL" "$label" running
    echo "[STAT $index/$TOTAL] $label" | tee -a "$RUN_LOG"
    printf 'command=' | tee -a "$RUN_LOG"; printf '%q ' "${CMD[@]}" | tee -a "$RUN_LOG"; echo | tee -a "$RUN_LOG"
    set +e
    timeout -k 30s "$CASE_TIMEOUT" perf stat -e "$PERF_EVENTS" -r 1 -o "$perf_file" -- \
        "${CMD[@]}" 2>&1 | tee "$output_file" | tee -a "$RUN_LOG"
    exit_code=${PIPESTATUS[0]}
    set -e
    status=$(classify_exit "$exit_code")
    elapsed=$(($(date +%s) - started))
    printf 'status=%s\nexit_code=%s\nelapsed_seconds=%s\n' "$status" "$exit_code" "$elapsed" \
        > "$RESULTS_DIR/stat_status_${safe}.txt"
    write_progress STAT "$index" "$TOTAL" "$label" "$status"
    echo "[STAT DONE $index/$TOTAL] $label status=$status elapsed=${elapsed}s" | tee -a "$RUN_LOG"
    [ "$status" = PASSED ] && [ -s "$perf_file" ]
}

run_record_case() {
    local label="$1" model="$2" iterations="$3" index="$4"
    local safe case_dir perf_data report report_no_children test_output metadata metadata_tmp
    local record_exit report_exit report_no_children_exit status detail call_graph kcore started elapsed
    local report_usable report_retried report_used_filtered report_retained_nonzero
    local report_explicit_no_samples report_fallback=""
    local report_no_children_usable report_no_children_retried
    local report_no_children_used_filtered report_no_children_retained_nonzero
    local report_no_children_explicit_no_samples cleanup_failed model_path model_sha case_sha
    safe=$(safe_name "$label")
    case_dir="$PERF_RECORD_DIR/$safe"
    perf_data="$case_dir/perf.data"
    report="$case_dir/perf_report.txt"
    report_no_children="$case_dir/perf_report_no_children.txt"
    test_output="$case_dir/test_output.txt"
    metadata="$case_dir/metadata.txt"
    metadata_tmp="${metadata}.tmp"
    model_path=$(resolve_model_path "$label" "$model") || return 1
    model_sha=$(sha256_file "$model_path") || return 1
    case_sha=$(case_sha256 "$label" "$model" "$iterations") || return 1
    if restore_caffe_checkpoint "$label" "$model" "$iterations" "$index" "$safe" "$model_sha" "$case_sha"; then
        return 0
    fi
    mkdir -p "$case_dir" || return 1
    rm -rf "$metadata" || return 1
    rm -rf "$metadata_tmp" || return 1
    rm -rf "$report" || return 1
    rm -rf "${report}.primary.tmp" || return 1
    rm -rf "${report}.filtered.tmp" || return 1
    rm -rf "$report_no_children" || return 1
    rm -rf "${report_no_children}.primary.tmp" || return 1
    rm -rf "${report_no_children}.filtered.tmp" || return 1
    rm -rf "$test_output" || return 1
    rm -rf "$case_dir/perf_script.txt" || return 1
    rm -rf "$perf_data" || return 1
    prepare_command "$label" "$model" "$iterations"
    perf_relax_sysctl
    kcore=$(perf_kcore_flag)
    call_graph="$PERF_RECORD_CALL_GRAPH"
    started=$(date +%s)
    write_progress RECORD "$index" "$TOTAL" "$label" running
    echo "[RECORD $index/$TOTAL] $label" | tee -a "$RUN_LOG"

    record_once() {
        local use_kcore="$1" use_call_graph="$2"
        local args=(record)
        [ -n "$use_kcore" ] && args+=("$use_kcore")
        args+=(-F "$PERF_RECORD_FREQ" -e "$PERF_RECORD_EVENT")
        if [ "$use_call_graph" != none ]; then args+=(--call-graph "$use_call_graph" -g); fi
        args+=(-o "$perf_data" -- "${CMD[@]}")
        timeout -k 30s "$CASE_TIMEOUT" perf "${args[@]}" 2>&1 | tee "$test_output" | tee -a "$RUN_LOG"
        return "${PIPESTATUS[0]}"
    }

    set +e
    record_once "$kcore" "$call_graph"
    record_exit=$?
    if [ -n "$kcore" ] && [ "$record_exit" -ne 124 ] && [ "$record_exit" -ne 137 ] && ! perf_data_present "$perf_data"; then
        echo "Retrying $label without --kcore" | tee -a "$RUN_LOG"
        rm -rf "$perf_data" || return 1
        kcore=""
        record_once "$kcore" "$call_graph"
        record_exit=$?
    fi
    if [ "$call_graph" != none ] && [ "$record_exit" -ne 124 ] && [ "$record_exit" -ne 137 ] && ! perf_data_present "$perf_data"; then
        echo "Retrying $label without call graph" | tee -a "$RUN_LOG"
        rm -rf "$perf_data" || return 1
        call_graph=none
        record_once "$kcore" "$call_graph"
        record_exit=$?
    fi
    set -e

    status=$(classify_exit "$record_exit")
    detail="caffe time and perf record completed"
    report_exit=0
    report_no_children_exit=0
    if [ "$status" = PASSED ] && ! perf_data_present "$perf_data"; then
        status=NO_SAMPLES
        detail="perf record produced no perf.data"
    fi
    if perf_data_present "$perf_data"; then
        if ! generate_perf_report "$perf_data" "$report"; then
            cleanup_failed=0
            rm -f "$report" || cleanup_failed=1
            rm -f "$report_no_children" || cleanup_failed=1
            rm -f "${report}.primary.tmp" || cleanup_failed=1
            rm -f "${report}.filtered.tmp" || cleanup_failed=1
            rm -f "${report_no_children}.primary.tmp" || cleanup_failed=1
            rm -f "${report_no_children}.filtered.tmp" || cleanup_failed=1
            if [ "$cleanup_failed" -ne 0 ]; then
                echo "ERROR: failed to clean partial perf report outputs for $label" >&2
            fi
            return 1
        fi
        report_exit="$PERF_REPORT_SELECTED_EXIT"
        report_usable="$PERF_REPORT_SELECTED_USABLE"
        report_retried="$PERF_REPORT_RETRIED"
        report_used_filtered="$PERF_REPORT_USED_FILTERED"
        report_retained_nonzero="$PERF_REPORT_RETAINED_NONZERO"
        report_explicit_no_samples="$PERF_REPORT_EXPLICIT_NO_SAMPLES"

        if ! generate_perf_report "$perf_data" "$report_no_children" --no-children -G; then
            cleanup_failed=0
            rm -f "$report" || cleanup_failed=1
            rm -f "$report_no_children" || cleanup_failed=1
            rm -f "${report}.primary.tmp" || cleanup_failed=1
            rm -f "${report}.filtered.tmp" || cleanup_failed=1
            rm -f "${report_no_children}.primary.tmp" || cleanup_failed=1
            rm -f "${report_no_children}.filtered.tmp" || cleanup_failed=1
            if [ "$cleanup_failed" -ne 0 ]; then
                echo "ERROR: failed to clean partial perf report outputs for $label" >&2
            fi
            return 1
        fi
        report_no_children_exit="$PERF_REPORT_SELECTED_EXIT"
        report_no_children_usable="$PERF_REPORT_SELECTED_USABLE"
        report_no_children_retried="$PERF_REPORT_RETRIED"
        report_no_children_used_filtered="$PERF_REPORT_USED_FILTERED"
        report_no_children_retained_nonzero="$PERF_REPORT_RETAINED_NONZERO"
        report_no_children_explicit_no_samples="$PERF_REPORT_EXPLICIT_NO_SAMPLES"

        if [ "$PERF_SCRIPT_ENABLED" = "1" ]; then
            set +e
            timeout -k 30s "$PERF_REPORT_TIMEOUT" perf script -i "$perf_data" > "$case_dir/perf_script.txt" 2>&1
            set -e
        fi

        # Some riscv64 perf builds abort in perf report (for example with
        # "double free or corruption") even though perf.data is valid. Keep
        # the successful workload and samples by synthesizing a report from
        # perf script output before applying the report quality gate.
        if [ "$status" = PASSED ] && {
            [ "$report_exit" -ne 0 ] || [ "$report_no_children_exit" -ne 0 ] ||
                ! report_has_usable_samples "$report" ||
                ! report_has_usable_samples "$report_no_children"
        }; then
            fallback_script="$case_dir/perf_script.txt"
            if [ ! -s "$fallback_script" ]; then
                set +e
                timeout -k 30s "$PERF_REPORT_TIMEOUT" perf script -i "$perf_data" > "$fallback_script" 2>&1
                script_exit=$?
                set -e
            fi
            if [ -s "$fallback_script" ] && python3 "$PERF_REPORT_SYNTHESIZER" \
                "$fallback_script" "$report" "$report_no_children"; then
                report_fallback=perf-script
                report_exit=0
                report_no_children_exit=0
                report_usable=1
                report_no_children_usable=1
                report_explicit_no_samples=0
                report_no_children_explicit_no_samples=0
                detail="perf report synthesized from retained perf script after native perf report crash"
            fi
        fi

        if [ "$report_retried" -eq 1 ] || [ "$report_no_children_retried" -eq 1 ]; then
            detail="$detail; filtered retry attempted after unusable perf report output"
        fi
        if [ "$report_used_filtered" -eq 1 ] || [ "$report_no_children_used_filtered" -eq 1 ]; then
            detail="$detail; filtered retry/degraded report used"
        fi
        if [ "$report_retained_nonzero" -eq 1 ] || [ "$report_no_children_retained_nonzero" -eq 1 ]; then
            detail="$detail; usable report output retained despite nonzero exit"
        fi
        if [ "$status" = PASSED ] && {
            [ "$report_explicit_no_samples" -eq 1 ] ||
                [ "$report_no_children_explicit_no_samples" -eq 1 ]
        }; then
            status=NO_SAMPLES
            detail="perf data contains no samples"
        elif [ "$status" = PASSED ] && {
            [ "$report_usable" -ne 1 ] || [ "$report_no_children_usable" -ne 1 ]
        }; then
            status=FAILED
            detail="$detail; perf report output is unusable"
        fi
    else
        printf '%s\n' "$detail" > "$report"
        printf '%s\n' "$detail" > "$report_no_children"
    fi
    elapsed=$(($(date +%s) - started))
    if ! (
        {
            echo "test_name=$label"
            echo "safe_test_name=$safe"
            echo "model_path=$model"
            echo "model_sha256=$model_sha"
            echo "case_sha256=$case_sha"
            echo "status=$status"
            echo "detail=$detail"
            echo "record_exit_code=$record_exit"
            echo "report_exit_code=$report_exit"
            echo "report_no_children_exit_code=$report_no_children_exit"
            if [ -n "$report_fallback" ]; then echo "report_fallback=$report_fallback"; fi
            echo "call_graph=$call_graph"
            echo "perf_freq=$PERF_RECORD_FREQ"
            echo "perf_event=$PERF_RECORD_EVENT"
            echo "iterations=$iterations"
            echo "effective_nproc=$THREADS"
            echo "perf_data=$perf_data"
            echo "perf_report=$report"
            echo "perf_report_no_children=$report_no_children"
            echo "test_output=$test_output"
        } > "$metadata_tmp"
    ); then
        rm -rf "$metadata_tmp"
        return 1
    fi
    mv -f "$metadata_tmp" "$metadata" || return 1
    write_progress RECORD "$index" "$TOTAL" "$label" "$status"
    echo "[RECORD DONE $index/$TOTAL] $label status=$status elapsed=${elapsed}s" | tee -a "$RUN_LOG"
    [ "$status" = PASSED ] || return 1
    publish_caffe_checkpoint "$label" "$model" "$iterations" "$safe" "$model_sha" "$case_sha"
}

failures=0
index=0
echo "Phase 1/2: running perf stat for all cases" | tee -a "$RUN_LOG"
while IFS='|' read -r label model iterations; do
    index=$((index + 1))
    if [ "$STAT_ENABLED" = "1" ]; then
        run_stat_case "$label" "$model" "$iterations" "$index" || failures=$((failures + 1))
    fi
done < "$EXPANDED_LIST"

index=0
echo "Phase 2/2: running perf record for all cases" | tee -a "$RUN_LOG"
if [ "$RECORD_ENABLED" = "1" ]; then
    [ "$PERF_RECORD_DIR" = "$RESULTS_DIR/perf_record" ] || {
        echo "ERROR: unsafe Caffe perf record path: $PERF_RECORD_DIR" >&2
        exit 1
    }
    rm -rf "$PERF_RECORD_DIR"
    mkdir -p "$PERF_RECORD_DIR"
fi
while IFS='|' read -r label model iterations; do
    index=$((index + 1))
    if [ "$RECORD_ENABLED" = "1" ]; then
        run_record_case "$label" "$model" "$iterations" "$index" || failures=$((failures + 1))
    fi
done < "$EXPANDED_LIST"

python3 ./caffe_time_tocsv.py "$RESULTS_DIR" "$RESULTS_DIR/caffe_results.csv" "$EXPANDED_LIST"
if [ -f ./perf_stat_txt.py ]; then
    python3 ./perf_stat_txt.py "$RESULTS_DIR/caffe_results.csv" "$RESULTS_DIR" --project "$PROJECT" --arch "$ARCH" || true
fi
if [ "$RECORD_ENABLED" = "1" ] && [ -f ./count_perf_record.py ]; then
    python3 ./count_perf_record.py "$RESULTS_DIR"
fi
if [ "$PERF_RECORD_KEEP_RAW" = "1" ] && [ "$PERF_RECORD_ARCHIVE_RAW" = "1" ]; then
    tar -czf "$RESULTS_DIR/perf_record_raw.tar.gz" -C "$RESULTS_DIR" perf_record
elif [ "$PERF_RECORD_KEEP_RAW" != "1" ]; then
    find "$PERF_RECORD_DIR" -type f -name perf.data -delete 2>/dev/null || true
fi

if [ "$failures" -ne 0 ]; then
    echo "Caffe profiling completed with $failures required case failure(s)" | tee -a "$RUN_LOG"
    exit 1
fi
echo "Caffe profiling completed" | tee -a "$RUN_LOG"
