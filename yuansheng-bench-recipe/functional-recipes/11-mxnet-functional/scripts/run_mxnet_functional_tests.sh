#!/usr/bin/env bash
# Run Apache MXNet's upstream CPU pytest shard semantics on native RISC-V64 or ARM64.
set -euo pipefail

SOURCE_DIR="${SOURCE_DIR:-/workspace/source}"
BUILD_DIR="${BUILD_DIR:-/workspace/build}"
RESULTS_DIR="${RESULTS_DIR:-/workspace/results}"
MXNET_FUNCTIONAL_CASE="${MXNET_FUNCTIONAL_CASE:-upstream-cpu-all}"
MXNET_PYTEST_WORKERS="${MXNET_PYTEST_WORKERS:-16}"
MXNET_OMP_NUM_THREADS="${MXNET_OMP_NUM_THREADS:-auto}"
MXNET_FUNCTIONAL_TIMEOUT="${MXNET_FUNCTIONAL_TIMEOUT:-14400}"
MXNET_FUNCTIONAL_EXTERNAL_DATA_AVAILABLE="${MXNET_FUNCTIONAL_EXTERNAL_DATA_AVAILABLE:-0}"
MXNET_COMPAT_SITE_DIR="${MXNET_COMPAT_SITE_DIR:-/workspace}"
FUNCTIONAL_AUX_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
MXNET_FUNCTIONAL_COMPAT_RULES="${MXNET_FUNCTIONAL_COMPAT_RULES:-$FUNCTIONAL_AUX_DIR/mxnet_run15_compat_rules.json}"

NON_OPERATOR_LIST="${MXNET_SMOKE_NON_OPERATOR_LIST:-mxnet_smoke_non_operator_nodes.txt}"
OPERATOR_LIST="${MXNET_SMOKE_OPERATOR_LIST:-mxnet_smoke_operator_nodes.txt}"
SERIAL_LIST="${MXNET_SMOKE_SERIAL_LIST:-mxnet_smoke_serial_nodes.txt}"

die() { echo "ERROR: $*" >&2; exit 1; }
[[ "$MXNET_PYTEST_WORKERS" =~ ^[1-9][0-9]*$ ]] || die "MXNET_PYTEST_WORKERS must be positive"
[[ "$MXNET_FUNCTIONAL_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "MXNET_FUNCTIONAL_TIMEOUT must be positive"
case "$MXNET_FUNCTIONAL_EXTERNAL_DATA_AVAILABLE" in
    0|1) ;;
    *) die "MXNET_FUNCTIONAL_EXTERNAL_DATA_AVAILABLE must be 0 or 1" ;;
esac
case "$MXNET_FUNCTIONAL_CASE" in
    upstream-cpu-smoke|upstream-cpu-non-operator|upstream-cpu-operator|upstream-cpu-serial|upstream-cpu-all) ;;
    *) die "unknown functional case: $MXNET_FUNCTIONAL_CASE" ;;
esac
case "$(uname -m)" in
    riscv64|aarch64) ;;
    *) [ "${MXNET_ALLOW_NON_RISCV_TEST:-0}" = "1" ] || die "native riscv64 or aarch64 required" ;;
esac
command -v python3 >/dev/null 2>&1 || die "python3 is required"
command -v pytest >/dev/null 2>&1 || die "pytest is required"
command -v timeout >/dev/null 2>&1 || die "timeout is required"
[ -s "$BUILD_DIR/libmxnet.so" ] || die "MXNet library missing: $BUILD_DIR/libmxnet.so"
[ -d "$SOURCE_DIR/tests/python/unittest" ] || die "upstream suite missing"
[ -f ./mxnet_functional_report.py ] || die "reporter missing"
[ -f "$FUNCTIONAL_AUX_DIR/mxnet_functional_compat.py" ] || die "compatibility plugin missing"
[ -f "$MXNET_FUNCTIONAL_COMPAT_RULES" ] || die "compatibility rules missing"

for list in "$NON_OPERATOR_LIST" "$OPERATOR_LIST" "$SERIAL_LIST"; do
    [ -f "$list" ] || die "smoke list missing: $list"
done

if [ "$MXNET_OMP_NUM_THREADS" = "auto" ]; then
    # Match upstream's nproc-based policy and honor container CPU quotas.
    available_cpus=$(nproc)
    effective_omp=$((available_cpus / MXNET_PYTEST_WORKERS))
    [ "$effective_omp" -ge 1 ] || effective_omp=1
else
    [[ "$MXNET_OMP_NUM_THREADS" =~ ^[1-9][0-9]*$ ]] || die "MXNET_OMP_NUM_THREADS must be auto or positive"
    effective_omp="$MXNET_OMP_NUM_THREADS"
fi

export OMP_NUM_THREADS="$effective_omp"
export OPENBLAS_NUM_THREADS="$effective_omp"
export MXNET_ONEDNN_DEBUG=0
export MXNET_STORAGE_FALLBACK_LOG_VERBOSE=0
export MXNET_SUBGRAPH_VERBOSE=0
export MXNET_ENABLE_CYTHON=0
export MXNET_FUNCTIONAL_EXTERNAL_DATA_AVAILABLE
export DMLC_LOG_STACK_TRACE_DEPTH=100
export MXNET_LIBRARY_PATH="$BUILD_DIR/libmxnet.so"
export MXNET_SOURCE_DIR="$SOURCE_DIR"
export MXNET_BUILD_DIR="$BUILD_DIR"
export MXNET_FUNCTIONAL_COMPAT_RULES
export PYTHONPATH="$FUNCTIONAL_AUX_DIR:$MXNET_COMPAT_SITE_DIR:$SOURCE_DIR/python:$SOURCE_DIR${PYTHONPATH:+:$PYTHONPATH}"
mkdir -p "$RESULTS_DIR"

read_nodes() {
    local path="$1" line
    while IFS= read -r line; do
        line="${line%%#*}"
        line=$(printf '%s' "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ -n "$line" ] || continue
        [[ "$line" =~ ^tests/python/unittest/[A-Za-z0-9_.-]+::[A-Za-z0-9_]+$ ]] || \
            die "invalid smoke node: $line"
        printf '%s\n' "$line"
    done < "$path"
}
mapfile -t non_operator_nodes < <(read_nodes "$NON_OPERATOR_LIST")
mapfile -t operator_nodes < <(read_nodes "$OPERATOR_LIST")
mapfile -t serial_nodes < <(read_nodes "$SERIAL_LIST")
[ "${#non_operator_nodes[@]}" -gt 0 ] || die "non-operator smoke list is empty"
[ "${#operator_nodes[@]}" -gt 0 ] || die "operator smoke list is empty"
[ "${#serial_nodes[@]}" -gt 0 ] || die "serial smoke list is empty"

checkout_commit=$(git -C "$SOURCE_DIR" rev-parse HEAD 2>/dev/null || echo unknown)
{
    echo "selected_case=$MXNET_FUNCTIONAL_CASE"
    echo "workers=$MXNET_PYTEST_WORKERS"
    echo "omp_threads=$effective_omp"
    echo "timeout_seconds=$MXNET_FUNCTIONAL_TIMEOUT"
    echo "external_data_available=$MXNET_FUNCTIONAL_EXTERNAL_DATA_AVAILABLE"
    echo "library=$MXNET_LIBRARY_PATH"
    echo "checkout_commit=$checkout_commit"
    echo "compatibility_adapter=sitecustomize-legacy-numpy-aliases"
    echo "functional_compatibility_policy=run15-exact-node-v1"
    python3 - <<'PY'
import importlib.metadata as metadata
import platform
print(f"python_version={platform.python_version()}")
for name in ("numpy", "scipy", "pytest", "pytest-xdist"):
    try:
        print(f"{name}_version={metadata.version(name)}")
    except metadata.PackageNotFoundError:
        print(f"{name}_version=missing")
PY
} > "$RESULTS_DIR/mxnet-functional-config.txt"

aggregate_status=0
xml_paths=()
record_status() {
    local status="$1"
    if [ "$status" -ne 0 ] && [ "$aggregate_status" -eq 0 ]; then aggregate_status="$status"; fi
}

write_progress() {
    local shard="$1" status="$2" elapsed="$3" log="$4" xml="$5"
    {
        echo "phase=FUNCTIONAL"
        echo "shard=$shard"
        echo "status=$status"
        echo "elapsed_seconds=$elapsed"
        echo "log=$log"
        echo "xml=$xml"
        echo "updated_at=$(date -Iseconds)"
    } > "$RESULTS_DIR/mxnet-functional-progress.txt"
}

validate_nodes() {
    local shard="$1"; shift
    echo "[COLLECT] $shard nodes=$#"
    (cd "$SOURCE_DIR" && pytest --collect-only -q "$@")
}

run_shard() {
    local shard="$1" engine="$2"; shift 2
    local log="$RESULTS_DIR/mxnet-functional-${shard}.log"
    local xml="$RESULTS_DIR/mxnet-functional-${shard}.xml"
    local start status elapsed pytest_pid heartbeat_pid
    start=$(date +%s); status=0
    write_progress "$shard" running 0 "$log" "$xml"
    echo "[FUNCTIONAL] start shard=$shard"
    if [ "$engine" = "naive" ]; then
        (cd "$SOURCE_DIR" && MXNET_ENGINE_TYPE=NaiveEngine OMP_NUM_THREADS="$effective_omp" \
            MXNET_FUNCTIONAL_COMPAT_REPORT="$RESULTS_DIR/mxnet-functional-compatibility-${shard}.json" \
            timeout -k 30s "$MXNET_FUNCTIONAL_TIMEOUT" pytest -p mxnet_functional_compat "$@" --junitxml="$xml") \
            > "$log" 2>&1 &
    else
        (cd "$SOURCE_DIR" && OMP_NUM_THREADS="$effective_omp" \
            MXNET_FUNCTIONAL_COMPAT_REPORT="$RESULTS_DIR/mxnet-functional-compatibility-${shard}.json" \
            timeout -k 30s "$MXNET_FUNCTIONAL_TIMEOUT" pytest -p mxnet_functional_compat "$@" --junitxml="$xml") \
            > "$log" 2>&1 &
    fi
    pytest_pid=$!
    (
        while kill -0 "$pytest_pid" 2>/dev/null; do
            sleep 60
            if kill -0 "$pytest_pid" 2>/dev/null; then
                echo "[FUNCTIONAL] heartbeat shard=$shard elapsed=$(($(date +%s) - start))s"
            fi
        done
    ) &
    heartbeat_pid=$!
    wait "$pytest_pid" || status=$?
    kill "$heartbeat_pid" 2>/dev/null || true
    wait "$heartbeat_pid" 2>/dev/null || true
    elapsed=$(($(date +%s) - start))
    write_progress "$shard" "$status" "$elapsed" "$log" "$xml"
    echo "[FUNCTIONAL DONE] shard=$shard status=$status elapsed=${elapsed}s log=$log xml=$xml"
    [ -f "$xml" ] && xml_paths+=("$xml")
    record_status "$status"
}

run_smoke() {
    validate_nodes non-operator "${non_operator_nodes[@]}"
    validate_nodes operator "${operator_nodes[@]}"
    validate_nodes serial "${serial_nodes[@]}"
    run_shard non-operator default -m 'not serial' -n "$MXNET_PYTEST_WORKERS" --durations=50 --verbose \
        "${non_operator_nodes[@]}"
    run_shard operator naive -m 'not serial' -n "$MXNET_PYTEST_WORKERS" --durations=50 --verbose \
        "${operator_nodes[@]}"
    run_shard serial default -m 'serial' --durations=50 --verbose "${serial_nodes[@]}"
}

run_full_non_operator() {
    run_shard non-operator default -m 'not serial' -k 'not test_operator' -n "$MXNET_PYTEST_WORKERS" \
        --durations=50 --verbose tests/python/unittest
}
run_full_operator() {
    run_shard operator naive -m 'not serial' -k 'test_operator' -n "$MXNET_PYTEST_WORKERS" \
        --durations=50 --verbose tests/python/unittest
}
run_full_serial() {
    run_shard serial default -m 'serial' --durations=50 --verbose tests/python/unittest
}

case "$MXNET_FUNCTIONAL_CASE" in
    upstream-cpu-smoke) run_smoke ;;
    upstream-cpu-non-operator) run_full_non_operator ;;
    upstream-cpu-operator) run_full_operator ;;
    upstream-cpu-serial) run_full_serial ;;
    upstream-cpu-all)
        run_full_non_operator
        run_full_operator
        run_full_serial
        ;;
esac

report_args=(
    --exit-code "$aggregate_status"
    --selected-case "$MXNET_FUNCTIONAL_CASE"
    --json "$RESULTS_DIR/mxnet-functional-test.json"
    --xlsx "$RESULTS_DIR/mxnet-functional-test.xlsx"
    --md "$RESULTS_DIR/mxnet-functional-test.md"
)
for xml in "${xml_paths[@]}"; do report_args+=(--xml "$xml"); done
python3 ./mxnet_functional_report.py "${report_args[@]}"
exit "$aggregate_status"
