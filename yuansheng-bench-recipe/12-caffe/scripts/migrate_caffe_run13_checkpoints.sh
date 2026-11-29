#!/usr/bin/env bash
set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
COMMON="$SCRIPT_DIR/caffe_checkpoint_common.sh"
[ -f "$COMMON" ] || { echo "ERROR: Caffe checkpoint helpers missing: $COMMON" >&2; exit 1; }
. <(sed 's/\r$//' "$COMMON")

[ "${CAFFE_ALLOW_LEGACY_MIGRATION:-0}" = "1" ] || {
    echo "ERROR: explicit legacy migration opt-in is required" >&2
    exit 2
}
[ "${CAFFE_EXPECTED_SOURCE_RUN:-}" = "13" ] || {
    echo "ERROR: this migration is restricted to audited Run #13" >&2
    exit 2
}
[ "${CAFFE_WORKLOAD_PROFILE:-}" = "extended-49" ] || {
    echo "ERROR: Run #13 migration requires the extended-49 profile" >&2
    exit 2
}

WORKSPACE_DIR="${WORKSPACE_DIR:-/workspace}"
RUN13_RESULTS_DIR="$WORKSPACE_DIR/results"
[ "${RESULTS_DIR:-$RUN13_RESULTS_DIR}" = "$RUN13_RESULTS_DIR" ] || {
    echo "ERROR: Run #13 results directory cannot be overridden" >&2
    exit 2
}
RESULTS_DIR="$RUN13_RESULTS_DIR"
PERF_RECORD_DIR="$RESULTS_DIR/perf_record"
CHECKPOINT_ROOT="${CAFFE_CHECKPOINT_ROOT:-$WORKSPACE_DIR/.caffe-perf-checkpoints}"
RUN13_PERF_EVENT=cpu-clock
RUN13_PERF_FREQ=99
RUN13_PERF_CALL_GRAPH=none
[ "${PERF_RECORD_EVENT:-$RUN13_PERF_EVENT}" = "$RUN13_PERF_EVENT" ] && \
    [ "${PERF_RECORD_FREQ:-$RUN13_PERF_FREQ}" = "$RUN13_PERF_FREQ" ] && \
    [ "${PERF_RECORD_CALL_GRAPH:-$RUN13_PERF_CALL_GRAPH}" = "$RUN13_PERF_CALL_GRAPH" ] || {
    echo "ERROR: Run #13 perf configuration cannot be overridden" >&2
    exit 2
}
MANIFEST="$WORKSPACE_DIR/caffe_time_extended_cases.txt"
CHECKSUMS="$WORKSPACE_DIR/caffe_time_extended_models.sha256.txt"
AUDIT="$CHECKPOINT_ROOT/migration-audit.tsv"
WORKSPACE_MARKER="$WORKSPACE_DIR/.riscv-ci-workspace.json"
AUDITED_WORKSPACE_KEY=20260815-run-13-0203f3204cc4
EXPECTED_MANIFEST_SHA256=3fa2f817882319c5427fa6e2b016fd5960669a140ca47e347a42962b7ed6bb88
EXPECTED_CHECKSUMS_SHA256=e46521edf3f25917af861d7ada6895e8e014a233f34ce3864380a968ff7e8036
[ -d "$WORKSPACE_DIR" ] && [ ! -L "$WORKSPACE_DIR" ] || {
    echo "ERROR: invalid workspace directory" >&2
    exit 2
}
workspace_logical=$(cd "$WORKSPACE_DIR" && pwd -L) || exit 2
workspace_physical=$(cd "$WORKSPACE_DIR" && pwd -P) || exit 2
[ "$workspace_logical" = "$workspace_physical" ] || {
    echo "ERROR: workspace path must not traverse a symlink" >&2
    exit 2
}
workspace_basename=$(basename -- "${WORKSPACE_DIR%/}")
case "$workspace_basename" in
    workspace) ;;
    *) echo "ERROR: workspace path is not the audited Run #13 mount or host directory" >&2; exit 2 ;;
esac
[ -s "$WORKSPACE_MARKER" ] && [ -f "$WORKSPACE_MARKER" ] && [ ! -L "$WORKSPACE_MARKER" ] || {
    echo "ERROR: missing or unsafe Run #13 workspace marker" >&2
    exit 2
}
if ! python3 - "$WORKSPACE_MARKER" "$AUDITED_WORKSPACE_KEY" <<'PY'
import json
import sys


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key: {key}")
        result[key] = value
    return result


with open(sys.argv[1], "rb") as source:
    payload = json.loads(source.read().decode("utf-8"), object_pairs_hook=unique_object)
if not isinstance(payload, dict):
    raise ValueError("workspace marker must be a JSON object")
expected = {
    "run_id": 13,
    "workspace_owner_run_id": 13,
    "workspace_key": sys.argv[2],
    "pipeline_name": "caffe-time",
    "repository_url": "https://github.com/BVLC/caffe.git",
    "repository_branch": "master",
}
for key, value in expected.items():
    if payload.get(key) != value or type(payload.get(key)) is not type(value):
        raise ValueError(f"unexpected workspace marker field: {key}")
PY
then
    echo "ERROR: workspace marker does not identify audited Caffe Run #13" >&2
    exit 2
fi
[ -d "$RESULTS_DIR" ] && [ ! -L "$RESULTS_DIR" ] || {
    echo "ERROR: invalid Run #13 results directory" >&2
    exit 2
}
results_logical=$(cd "$RESULTS_DIR" && pwd -L) || exit 2
results_physical=$(cd "$RESULTS_DIR" && pwd -P) || exit 2
[ "$results_logical" = "$results_physical" ] && [ "$results_physical" = "$workspace_physical/results" ] || {
    echo "ERROR: Run #13 results must be a real directory inside the workspace" >&2
    exit 2
}
[ -d "$PERF_RECORD_DIR" ] && [ ! -L "$PERF_RECORD_DIR" ] || {
    echo "ERROR: missing or unsafe Run #13 perf record directory" >&2
    exit 2
}
perf_record_logical=$(cd "$PERF_RECORD_DIR" && pwd -L) || exit 2
perf_record_physical=$(cd "$PERF_RECORD_DIR" && pwd -P) || exit 2
[ "$perf_record_logical" = "$perf_record_physical" ] && \
    [ "$perf_record_physical" = "$results_physical/perf_record" ] || {
    echo "ERROR: Run #13 perf record must be a real directory inside results" >&2
    exit 2
}
[ -f "$MANIFEST" ] && [ ! -L "$MANIFEST" ] || { echo "ERROR: invalid extended manifest" >&2; exit 2; }
[ -f "$CHECKSUMS" ] && [ ! -L "$CHECKSUMS" ] || { echo "ERROR: invalid extended checksums" >&2; exit 2; }
[ "$(sha256_file "$MANIFEST")" = "$EXPECTED_MANIFEST_SHA256" ] || {
    echo "ERROR: extended manifest does not match the packaged Run #13 manifest" >&2
    exit 2
}
[ "$(sha256_file "$CHECKSUMS")" = "$EXPECTED_CHECKSUMS_SHA256" ] || {
    echo "ERROR: extended checksums do not match the packaged Run #13 checksums" >&2
    exit 2
}
[ "$CHECKPOINT_ROOT" = "$WORKSPACE_DIR/.caffe-perf-checkpoints" ] || {
    echo "ERROR: Run #13 migration checkpoint root must be inside its workspace" >&2
    exit 2
}
if [ -e "$CHECKPOINT_ROOT" ] || [ -L "$CHECKPOINT_ROOT" ]; then
    echo "ERROR: migration requires a nonexistent checkpoint root" >&2
    exit 2
fi

declare -a labels=() models=() iterations_list=() model_hashes=() case_hashes=()
declare -a old_metadata_hashes=() details=() effective_nprocs=()
declare -a report_exits=() report_no_children_exits=()
declare -A seen_labels=() seen_models=()

while IFS= read -r raw_line || [ -n "$raw_line" ]; do
    line="${raw_line%$'\r'}"
    [ -z "$line" ] && continue
    [[ "$line" == \#* ]] && continue
    [[ "$line" =~ ^([^\|]+)\|([^\|]+)\|([^\|]+)$ ]] || {
        echo "ERROR: invalid extended manifest row: $line" >&2
        exit 2
    }
    label="${BASH_REMATCH[1]}"
    model="${BASH_REMATCH[2]}"
    iterations="${BASH_REMATCH[3]}"
    [[ "$label" =~ ^[0-9]{2}-[A-Za-z0-9_.-]+$ ]] || { echo "ERROR: invalid label: $label" >&2; exit 2; }
    [[ "$model" =~ ^[0-9]{2}-[A-Za-z0-9_.-]+\.prototxt$ ]] || { echo "ERROR: invalid model: $model" >&2; exit 2; }
    [ "$label" = "${model%.prototxt}" ] || { echo "ERROR: label/model mismatch: $line" >&2; exit 2; }
    [ "$iterations" = "3" ] || { echo "ERROR: iterations must be 3: $line" >&2; exit 2; }
    [ -z "${seen_labels[$label]+present}" ] || { echo "ERROR: duplicate label: $label" >&2; exit 2; }
    [ -z "${seen_models[$model]+present}" ] || { echo "ERROR: duplicate model: $model" >&2; exit 2; }
    seen_labels["$label"]=1
    seen_models["$model"]=1
    labels+=("$label")
    models+=("$model")
    iterations_list+=("$iterations")
done < "$MANIFEST"
[ "${#labels[@]}" -eq 49 ] || { echo "ERROR: extended manifest must contain exactly 49 cases" >&2; exit 2; }

declare -a checksum_hashes=() checksum_models=()
declare -A seen_checksum_models=()
checksum_pattern='^([0-9a-f]{64})  ([0-9]{2}-[A-Za-z0-9_.-]+\.prototxt)$'
while IFS= read -r raw_line || [ -n "$raw_line" ]; do
    line="${raw_line%$'\r'}"
    [[ "$line" =~ $checksum_pattern ]] || { echo "ERROR: invalid checksum row: $line" >&2; exit 2; }
    digest="${BASH_REMATCH[1]}"
    model="${BASH_REMATCH[2]}"
    [ -z "${seen_checksum_models[$model]+present}" ] || {
        echo "ERROR: duplicate checksum model: $model" >&2
        exit 2
    }
    seen_checksum_models["$model"]=1
    checksum_hashes+=("$digest")
    checksum_models+=("$model")
done < "$CHECKSUMS"
[ "${#checksum_models[@]}" -eq 49 ] || { echo "ERROR: checksum manifest must contain exactly 49 models" >&2; exit 2; }

shopt -s nullglob dotglob
formal_case_dirs=("$PERF_RECORD_DIR"/*)
[ "${#formal_case_dirs[@]}" -eq 49 ] || { echo "ERROR: Run #13 must contain exactly 49 result cases" >&2; exit 2; }
for case_path in "${formal_case_dirs[@]}"; do
    [ -d "$case_path" ] && [ ! -L "$case_path" ] || { echo "ERROR: invalid result case path: $case_path" >&2; exit 2; }
    case_name=$(basename -- "$case_path")
    [ -n "${seen_labels[$case_name]+present}" ] || { echo "ERROR: unexpected Run #13 result case: $case_name" >&2; exit 2; }
done

validate_legacy_metadata() {
    local metadata="$1" formal_dir="$2" label="$3" iterations="$4"
    local line key value
    local legacy_test_name="" legacy_safe_test_name="" legacy_status="" legacy_detail=""
    local legacy_record_exit="" legacy_report_exit="" legacy_report_no_children_exit=""
    local legacy_call_graph="" legacy_perf_freq="" legacy_perf_event=""
    local legacy_iterations="" legacy_effective_nproc="" legacy_perf_data=""
    local legacy_perf_report="" legacy_perf_report_no_children="" legacy_test_output=""
    local -A keys=()
    [ -s "$metadata" ] && [ -f "$metadata" ] && [ ! -L "$metadata" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^([A-Za-z0-9_]+)=(.*)$ ]] || return 1
        key="${BASH_REMATCH[1]}"
        [ -z "${keys[$key]+present}" ] || return 1
        case "$key" in
            test_name|safe_test_name|status|detail|record_exit_code|report_exit_code|report_no_children_exit_code|call_graph|perf_freq|perf_event|iterations|effective_nproc|perf_data|perf_report|perf_report_no_children|test_output) ;;
            *) return 1 ;;
        esac
        keys["$key"]=1
        value="${BASH_REMATCH[2]}"
        case "$key" in
            test_name) legacy_test_name="$value" ;;
            safe_test_name) legacy_safe_test_name="$value" ;;
            status) legacy_status="$value" ;;
            detail) legacy_detail="$value" ;;
            record_exit_code) legacy_record_exit="$value" ;;
            report_exit_code) legacy_report_exit="$value" ;;
            report_no_children_exit_code) legacy_report_no_children_exit="$value" ;;
            call_graph) legacy_call_graph="$value" ;;
            perf_freq) legacy_perf_freq="$value" ;;
            perf_event) legacy_perf_event="$value" ;;
            iterations) legacy_iterations="$value" ;;
            effective_nproc) legacy_effective_nproc="$value" ;;
            perf_data) legacy_perf_data="$value" ;;
            perf_report) legacy_perf_report="$value" ;;
            perf_report_no_children) legacy_perf_report_no_children="$value" ;;
            test_output) legacy_test_output="$value" ;;
        esac
    done < "$metadata"
    [ "${#keys[@]}" -eq 16 ] || return 1
    [ "$legacy_status" = PASSED ] || return 1
    [ "$legacy_test_name" = "$label" ] || return 1
    [ "$legacy_safe_test_name" = "$label" ] || return 1
    [ "$legacy_iterations" = "$iterations" ] || return 1
    [ "$legacy_perf_event" = "$RUN13_PERF_EVENT" ] || return 1
    [ "$legacy_perf_freq" = "$RUN13_PERF_FREQ" ] || return 1
    [ "$legacy_call_graph" = "$RUN13_PERF_CALL_GRAPH" ] || return 1
    [ "$legacy_record_exit" = 0 ] || return 1
    [ "$legacy_perf_data" = "$formal_dir/perf.data" ] || return 1
    [ "$legacy_perf_report" = "$formal_dir/perf_report.txt" ] || return 1
    [ "$legacy_perf_report_no_children" = "$formal_dir/perf_report_no_children.txt" ] || return 1
    [ "$legacy_test_output" = "$formal_dir/test_output.txt" ] || return 1
    [ -n "$legacy_detail" ] || return 1
    [[ "$legacy_effective_nproc" =~ ^[1-9][0-9]*$ ]] || return 1
    is_shell_exit_code "$legacy_report_exit" || return 1
    is_shell_exit_code "$legacy_report_no_children_exit" || return 1
    VALIDATED_DETAIL="$legacy_detail"
    VALIDATED_EFFECTIVE_NPROC="$legacy_effective_nproc"
    VALIDATED_REPORT_EXIT="$legacy_report_exit"
    VALIDATED_REPORT_NO_CHILDREN_EXIT="$legacy_report_no_children_exit"
}

for ((index=0; index < 49; index++)); do
    label="${labels[$index]}"
    model="${models[$index]}"
    iterations="${iterations_list[$index]}"
    [ "$model" = "${checksum_models[$index]}" ] || { echo "ERROR: manifest/checksum order mismatch at $label" >&2; exit 2; }
    model_file="$WORKSPACE_DIR/$model"
    model_sha=$(sha256_file "$model_file") || { echo "ERROR: invalid staged model: $model" >&2; exit 2; }
    [ "$model_sha" = "${checksum_hashes[$index]}" ] || { echo "ERROR: staged model digest mismatch: $model" >&2; exit 2; }
    case_sha=$(case_sha256 "$label" "$model" "$iterations") || { echo "ERROR: failed to hash case: $label" >&2; exit 2; }
    formal_dir="$PERF_RECORD_DIR/$label"
    metadata="$formal_dir/metadata.txt"
    validate_legacy_metadata "$metadata" "$formal_dir" "$label" "$iterations" || {
        echo "ERROR: invalid Run #13 metadata: $label" >&2
        exit 2
    }
    for artifact in perf.data perf_report.txt perf_report_no_children.txt test_output.txt; do
        [ -s "$formal_dir/$artifact" ] && [ -f "$formal_dir/$artifact" ] && [ ! -L "$formal_dir/$artifact" ] || {
            echo "ERROR: invalid Run #13 artifact: $label/$artifact" >&2
            exit 2
        }
    done
    report_has_usable_samples "$formal_dir/perf_report.txt" || { echo "ERROR: unusable Run #13 report: $label" >&2; exit 2; }
    report_has_usable_samples "$formal_dir/perf_report_no_children.txt" || { echo "ERROR: unusable Run #13 no-children report: $label" >&2; exit 2; }
    ! report_explicitly_has_no_samples "$formal_dir/perf_report.txt" || { echo "ERROR: no samples in Run #13 report: $label" >&2; exit 2; }
    ! report_explicitly_has_no_samples "$formal_dir/perf_report_no_children.txt" || { echo "ERROR: no samples in Run #13 no-children report: $label" >&2; exit 2; }
    model_hashes+=("$model_sha")
    case_hashes+=("$case_sha")
    old_metadata_hashes+=("$(sha256_file "$metadata")")
    details+=("$VALIDATED_DETAIL")
    effective_nprocs+=("$VALIDATED_EFFECTIVE_NPROC")
    report_exits+=("$VALIDATED_REPORT_EXIT")
    report_no_children_exits+=("$VALIDATED_REPORT_NO_CHILDREN_EXIT")
done

transaction_root=$(mktemp -d "$WORKSPACE_DIR/.caffe-perf-checkpoints.migrate.tmp.XXXXXX") || {
    echo "ERROR: failed to create migration transaction" >&2
    exit 1
}
transaction_id="run13-migration.$$.$RANDOM"
published_root_owned=0
cleanup_transaction() {
    local cleanup_owned="$published_root_owned"
    local source_consumed=0
    if [ ! -e "$transaction_root" ] && [ ! -L "$transaction_root" ]; then
        source_consumed=1
    fi
    if [ "$cleanup_owned" -eq 0 ] && [ "$source_consumed" -eq 1 ] && \
        [ -d "$CHECKPOINT_ROOT" ] && [ ! -L "$CHECKPOINT_ROOT" ] && \
        [ -s "$CHECKPOINT_ROOT/.migration-id" ] && [ -f "$CHECKPOINT_ROOT/.migration-id" ] && \
        [ ! -L "$CHECKPOINT_ROOT/.migration-id" ] && \
        [ "$(cat "$CHECKPOINT_ROOT/.migration-id")" = "$transaction_id" ]; then
        cleanup_owned=1
    fi
    case "$transaction_root" in
        "$WORKSPACE_DIR"/.caffe-perf-checkpoints.migrate.tmp.*)
            if [ -e "$transaction_root" ] || [ -L "$transaction_root" ]; then
                rm -rf -- "$transaction_root" 2>/dev/null || true
                if [ -e "$transaction_root" ] || [ -L "$transaction_root" ]; then
                    echo "ERROR: migration transaction cleanup left $transaction_root" >&2
                fi
            fi
            ;;
    esac
    if [ "$cleanup_owned" -eq 1 ]; then
        rm -rf -- "$CHECKPOINT_ROOT" 2>/dev/null || true
        if [ -e "$CHECKPOINT_ROOT" ] || [ -L "$CHECKPOINT_ROOT" ]; then
            echo "ERROR: owned published checkpoint cleanup left $CHECKPOINT_ROOT" >&2
        fi
    fi
}
trap cleanup_transaction EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
printf '%s\n' "$transaction_id" > "$transaction_root/.migration-id"
audit_tmp="$transaction_root/migration-audit.tsv.tmp"
printf 'case\tmodel_sha256\tcase_sha256\told_metadata_sha256\tresult\n' > "$audit_tmp"

for ((index=0; index < 49; index++)); do
    label="${labels[$index]}"
    model="${models[$index]}"
    iterations="${iterations_list[$index]}"
    formal_dir="$PERF_RECORD_DIR/$label"
    temp_dir="$transaction_root/$label"
    mkdir "$temp_dir" || { echo "ERROR: failed to create migration case: $label" >&2; exit 1; }
    publication_ok=1
    for artifact in perf.data perf_report.txt perf_report_no_children.txt test_output.txt; do
        cp -a "$formal_dir/$artifact" "$temp_dir/$artifact" || publication_ok=0
    done
    if [ -f "$formal_dir/perf_script.txt" ] && [ ! -L "$formal_dir/perf_script.txt" ]; then
        cp -a "$formal_dir/perf_script.txt" "$temp_dir/perf_script.txt" || publication_ok=0
    fi
    cp -a "$formal_dir/metadata.txt" "$temp_dir/metadata.pre-hash.txt" || publication_ok=0
    if [ "$publication_ok" -eq 1 ]; then
        {
            echo "test_name=$label"
            echo "safe_test_name=$label"
            echo "model_path=$model"
            echo "model_sha256=${model_hashes[$index]}"
            echo "case_sha256=${case_hashes[$index]}"
            echo "status=PASSED"
            echo "detail=${details[$index]}"
            echo "record_exit_code=0"
            echo "report_exit_code=${report_exits[$index]}"
            echo "report_no_children_exit_code=${report_no_children_exits[$index]}"
            echo "call_graph=$RUN13_PERF_CALL_GRAPH"
            echo "perf_freq=$RUN13_PERF_FREQ"
            echo "perf_event=$RUN13_PERF_EVENT"
            echo "iterations=$iterations"
            echo "effective_nproc=${effective_nprocs[$index]}"
            echo "perf_data=$formal_dir/perf.data"
            echo "perf_report=$formal_dir/perf_report.txt"
            echo "perf_report_no_children=$formal_dir/perf_report_no_children.txt"
            echo "test_output=$formal_dir/test_output.txt"
        } > "$temp_dir/metadata.txt.tmp" || publication_ok=0
    fi
    if [ "$publication_ok" -eq 1 ]; then
        mv -T "$temp_dir/metadata.txt.tmp" "$temp_dir/metadata.txt" || publication_ok=0
    fi
    if [ "$publication_ok" -ne 1 ]; then
        echo "ERROR: failed to construct migrated checkpoint: $label" >&2
        exit 1
    fi
    printf '%s\t%s\t%s\t%s\tMIGRATED\n' "$label" "${model_hashes[$index]}" \
        "${case_hashes[$index]}" "${old_metadata_hashes[$index]}" >> "$audit_tmp"
    echo "[MIGRATE $((index + 1))/49] $label result=PREPARED"
done

if ! mv -T "$audit_tmp" "$transaction_root/migration-audit.tsv"; then
    echo "ERROR: failed to publish migration audit" >&2
    exit 1
fi

migration_transaction_is_complete() {
    local root="$1" index label model iterations formal_dir expected_audit_line
    local -a transaction_case_dirs=() audit_lines=()
    [ -d "$root" ] && [ ! -L "$root" ] || return 1
    [ -s "$root/.migration-id" ] && [ -f "$root/.migration-id" ] && [ ! -L "$root/.migration-id" ] || return 1
    [ "$(cat "$root/.migration-id")" = "$transaction_id" ] || return 1
    [ -s "$root/migration-audit.tsv" ] && [ -f "$root/migration-audit.tsv" ] && [ ! -L "$root/migration-audit.tsv" ] || return 1
    transaction_case_dirs=("$root"/*/)
    [ "${#transaction_case_dirs[@]}" -eq 49 ] || return 1
    mapfile -t audit_lines < "$root/migration-audit.tsv" || return 1
    [ "${#audit_lines[@]}" -eq 50 ] || return 1
    [ "${audit_lines[0]}" = $'case\tmodel_sha256\tcase_sha256\told_metadata_sha256\tresult' ] || return 1
    for ((index=0; index < 49; index++)); do
        label="${labels[$index]}"
        model="${models[$index]}"
        iterations="${iterations_list[$index]}"
        formal_dir="$PERF_RECORD_DIR/$label"
        expected_audit_line="${label}"$'\t'"${model_hashes[$index]}"$'\t'"${case_hashes[$index]}"$'\t'"${old_metadata_hashes[$index]}"$'\tMIGRATED'
        [ "${audit_lines[$((index + 1))]}" = "$expected_audit_line" ] || return 1
        [ "$(sha256_file "$root/$label/metadata.pre-hash.txt")" = "${old_metadata_hashes[$index]}" ] || return 1
        caffe_checkpoint_is_reusable "$root/$label" "$formal_dir" "$label" "$label" "$model" "$iterations" \
            "${model_hashes[$index]}" "${case_hashes[$index]}" "$RUN13_PERF_EVENT" \
            "$RUN13_PERF_FREQ" "$RUN13_PERF_CALL_GRAPH" || return 1
    done
}

migration_transaction_is_complete "$transaction_root" || {
    echo "ERROR: invalid completed migration transaction" >&2
    exit 1
}

if [ -e "$CHECKPOINT_ROOT" ] || [ -L "$CHECKPOINT_ROOT" ]; then
    echo "ERROR: checkpoint root appeared during migration" >&2
    exit 1
fi
publish_rc=0
mv -T -n "$transaction_root" "$CHECKPOINT_ROOT" || publish_rc=$?
if [ -e "$transaction_root" ] || [ -L "$transaction_root" ]; then
    if [ "$publish_rc" -ne 0 ]; then
        echo "ERROR: failed to publish migration transaction" >&2
    else
        echo "ERROR: migration transaction was not published" >&2
    fi
    exit 1
fi
if [ "$publish_rc" -ne 0 ]; then
    if [ -d "$CHECKPOINT_ROOT" ] && [ ! -L "$CHECKPOINT_ROOT" ] && \
        [ -s "$CHECKPOINT_ROOT/.migration-id" ] && [ -f "$CHECKPOINT_ROOT/.migration-id" ] && \
        [ ! -L "$CHECKPOINT_ROOT/.migration-id" ] && \
        [ "$(cat "$CHECKPOINT_ROOT/.migration-id")" = "$transaction_id" ]; then
        published_root_owned=1
    fi
    echo "ERROR: migration rename returned nonzero after consuming its source" >&2
    exit 1
fi
published_root_owned=1
migration_transaction_is_complete "$CHECKPOINT_ROOT" || {
    echo "ERROR: published migration transaction failed final validation" >&2
    exit 1
}
trap - EXIT HUP INT TERM
published_root_owned=0
echo "Run #13 migration completed: 49 checkpoints result=MIGRATED" || true
exit 0
