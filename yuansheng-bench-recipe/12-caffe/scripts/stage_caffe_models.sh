#!/usr/bin/env bash
set -euo pipefail

WORKSPACE_DIR="${WORKSPACE_DIR:-/workspace}"
MANIFEST="${MANIFEST:-$WORKSPACE_DIR/caffe_time_extended_cases.txt}"
CHECKSUMS="${CHECKSUMS:-$WORKSPACE_DIR/caffe_time_extended_models.sha256.txt}"

declare -a manifest_models=()
declare -a checksum_hashes=()
declare -a checksum_models=()
declare -a originally_present=()
declare -A seen_labels=()
declare -A seen_manifest_models=()
declare -A seen_checksum_models=()
stage_dir=""
preserve_stage_dir=0
transaction_active=0
committed=0

cleanup() {
    local model
    [[ -n "$stage_dir" && -d "$stage_dir" ]] || return 0
    for model in "${manifest_models[@]}"; do
        rm -f -- "$stage_dir/staged/$model"
        if [[ "$preserve_stage_dir" == "0" ]]; then
            rm -f -- "$stage_dir/backup/$model"
        fi
    done
    rm -f -- "$stage_dir/verify.sha256"
    rmdir -- "$stage_dir/staged" 2>/dev/null || true
    if [[ "$preserve_stage_dir" == "0" ]]; then
        rmdir -- "$stage_dir/backup" 2>/dev/null || true
        rmdir -- "$stage_dir" 2>/dev/null || true
    fi
}

rollback_transaction() {
    local index model target_file backup_file rollback_failed=0
    for ((index=${#manifest_models[@]} - 1; index >= 0; index--)); do
        model="${manifest_models[$index]}"
        target_file="$WORKSPACE_DIR/$model"
        backup_file="$stage_dir/backup/$model"
        if [[ "${originally_present[$index]}" == "1" ]]; then
            if ! rm -f -- "$target_file" || ! mv -f -- "$backup_file" "$target_file"; then
                echo "ERROR: failed to restore $target_file from $backup_file" >&2
                rollback_failed=1
            fi
        elif ! rm -f -- "$target_file"; then
            echo "ERROR: failed to remove partially published $target_file" >&2
            rollback_failed=1
        fi
    done
    if [[ "$rollback_failed" != "0" ]]; then
        preserve_stage_dir=1
        echo "ERROR: rollback incomplete; backups retained in $stage_dir" >&2
        return 1
    fi
}

handle_exit() {
    local status="$1"
    trap - EXIT
    trap '' HUP INT TERM
    if [[ "$transaction_active" == "1" && "$committed" == "0" ]]; then
        if ! rollback_transaction; then
            status=1
        fi
    fi
    cleanup
    exit "$status"
}

handle_signal() {
    local status="$1"
    trap '' HUP INT TERM
    exit "$status"
}

trap 'handle_exit "$?"' EXIT
trap 'handle_signal 129' HUP
trap 'handle_signal 130' INT
trap 'handle_signal 143' TERM

[[ -f "$MANIFEST" ]] || { echo "ERROR: missing $MANIFEST" >&2; exit 1; }
[[ -f "$CHECKSUMS" ]] || { echo "ERROR: missing $CHECKSUMS" >&2; exit 1; }

while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="${raw_line%$'\r'}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    if [[ ! "$line" =~ ^([^\|]*)\|([^\|]*)\|([^\|]*)$ ]]; then
        echo "ERROR: invalid manifest line: $line" >&2
        exit 2
    fi

    label="${BASH_REMATCH[1]}"
    model="${BASH_REMATCH[2]}"
    iterations="${BASH_REMATCH[3]}"
    [[ "$label" =~ ^[A-Za-z0-9_.-]+$ ]] || {
        echo "ERROR: invalid label: $label" >&2
        exit 2
    }
    [[ "$model" =~ ^[0-9]{2}-[A-Za-z0-9_.-]+\.prototxt$ ]] || {
        echo "ERROR: invalid model: $model" >&2
        exit 2
    }
    [[ "$iterations" == "3" ]] || {
        echo "ERROR: iterations must be 3: $line" >&2
        exit 2
    }

    if [[ -n "${seen_labels[$label]+present}" ]]; then
        echo "ERROR: duplicate label: $label" >&2
        exit 2
    fi
    if [[ -n "${seen_manifest_models[$model]+present}" ]]; then
        echo "ERROR: duplicate model: $model" >&2
        exit 2
    fi
    seen_labels["$label"]=1
    seen_manifest_models["$model"]=1
    manifest_models+=("$model")
done < "$MANIFEST"

[[ ${#manifest_models[@]} -gt 0 ]] || {
    echo "ERROR: manifest contains no models" >&2
    exit 2
}

checksum_pattern='^([0-9a-f]{64})  ([0-9]{2}-[A-Za-z0-9_.-]+\.prototxt)$'
while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="${raw_line%$'\r'}"
    if [[ ! "$line" =~ $checksum_pattern ]]; then
        echo "ERROR: invalid checksum line: $line" >&2
        exit 2
    fi
    checksum="${BASH_REMATCH[1]}"
    model="${BASH_REMATCH[2]}"
    if [[ -n "${seen_checksum_models[$model]+present}" ]]; then
        echo "ERROR: duplicate checksum model: $model" >&2
        exit 2
    fi
    seen_checksum_models["$model"]=1
    checksum_hashes+=("$checksum")
    checksum_models+=("$model")
done < "$CHECKSUMS"

if [[ ${#manifest_models[@]} -ne ${#checksum_models[@]} ]]; then
    echo "ERROR: manifest and checksum model counts differ" >&2
    exit 2
fi

for ((index=0; index < ${#manifest_models[@]}; index++)); do
    if [[ "${manifest_models[$index]}" != "${checksum_models[$index]}" ]]; then
        echo "ERROR: manifest and checksum model order differs at index $index" >&2
        exit 2
    fi
    source_file="$WORKSPACE_DIR/${manifest_models[$index]}.txt"
    if [[ ! -f "$source_file" ]]; then
        echo "ERROR: missing $source_file" >&2
        exit 1
    fi
done

stage_dir=$(mktemp -d "$WORKSPACE_DIR/.caffe-model-stage.XXXXXX")
mkdir -- "$stage_dir/staged" "$stage_dir/backup"

for ((index=0; index < ${#manifest_models[@]}; index++)); do
    model="${manifest_models[$index]}"
    source_file="$WORKSPACE_DIR/${model}.txt"
    sed 's/\r$//' "$source_file" > "$stage_dir/staged/$model"
    printf '%s  staged/%s\n' "${checksum_hashes[$index]}" "$model" \
        >> "$stage_dir/verify.sha256"
done

if ! (cd "$stage_dir" && sha256sum -c "verify.sha256"); then
    echo "ERROR: staged Caffe model checksum verification failed" >&2
    exit 1
fi

for model in "${manifest_models[@]}"; do
    target_file="$WORKSPACE_DIR/$model"
    backup_file="$stage_dir/backup/$model"
    if [[ -e "$target_file" || -L "$target_file" ]]; then
        if ! cp -- "$target_file" "$backup_file"; then
            echo "ERROR: failed to back up $target_file" >&2
            exit 1
        fi
        originally_present+=("1")
    else
        originally_present+=("0")
    fi
done

transaction_active=1
for model in "${manifest_models[@]}"; do
    target_file="$WORKSPACE_DIR/$model"
    if ! mv -f -- "$stage_dir/staged/$model" "$target_file"; then
        echo "ERROR: failed to publish $target_file" >&2
        exit 1
    fi
done
committed=1
transaction_active=0
