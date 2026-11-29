#!/usr/bin/env bash

is_lower_sha256() {
    [[ "$1" =~ ^[0-9a-f]{64}$ ]]
}

is_shell_exit_code() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    ((10#$1 <= 255))
}

sha256_digest_from_output() {
    local output="$1" digest remainder
    [[ "$output" != *$'\n'* ]] || return 1
    IFS=$' \t' read -r digest remainder <<< "$output"
    is_lower_sha256 "$digest" || return 1
    printf '%s\n' "$digest"
}

sha256_file() {
    local path="$1" output
    [ -f "$path" ] && [ ! -L "$path" ] || return 1
    output=$(sha256sum "$path") || return 1
    sha256_digest_from_output "$output"
}

case_sha256() {
    local label="$1" model="$2" iterations="$3" output
    output=$(printf '%s\0%s\0%s' "$label" "$model" "$iterations" | sha256sum) || return 1
    sha256_digest_from_output "$output"
}

metadata_unique_value() {
    local metadata="$1" key="$2"
    [ -s "$metadata" ] && [ -f "$metadata" ] && [ ! -L "$metadata" ] || return 1
    awk -v key="$key" '
        index($0, key "=") == 1 {
            count++
            value = substr($0, length(key) + 2)
        }
        END {
            if (count != 1) exit 1
            print value
        }
    ' "$metadata"
}

report_has_usable_samples() {
    local report_file="$1"
    [ -s "$report_file" ] && [ -f "$report_file" ] && [ ! -L "$report_file" ] || return 1
    awk '
        match($0, /^# Samples:[[:space:]]*[0-9]+([.][0-9]+)?[KkMmGg]?([[:space:]]|$)/) {
            samples = substr($0, RSTART, RLENGTH)
            sub(/^# Samples:[[:space:]]*/, "", samples)
            if ((samples + 0) > 0) positive_samples = 1
        }
        /^[[:space:]]*[0-9]+([.][0-9]+)?%[[:space:]]+[^[:space:]]+/ {
            symbol_row = 1
        }
        END { exit !(positive_samples && symbol_row) }
    ' "$report_file"
}

report_explicitly_has_no_samples() {
    local report_file="$1"
    [ -s "$report_file" ] && [ -f "$report_file" ] && [ ! -L "$report_file" ] || return 1
    awk '
        tolower($0) ~ /(^|[^[:alnum:]])has[[:space:]]+no[[:space:]]+samples([^[:alnum:]]|$)/ {
            no_samples = 1
        }
        tolower($0) ~ /(^[[:space:][:punct:]]*|:)[[:space:]]*no[[:space:]]+samples[[:space:][:punct:]]*$/ {
            no_samples = 1
        }
        /^# Samples:[[:space:]]*0+([.][0]+)?[KkMmGg]?([[:space:]]|$)/ {
            no_samples = 1
        }
        END { exit !no_samples }
    ' "$report_file"
}

caffe_checkpoint_is_reusable() {
    local candidate="$1" formal_dir="$2" label="$3" safe="$4" model="$5" iterations="$6"
    local expected_model_sha="$7" expected_case_sha="$8" event="$9" frequency="${10}"
    local call_graph="${11}" metadata="$candidate/metadata.txt" key value

    [ -d "$candidate" ] && [ ! -L "$candidate" ] || return 1
    [ -s "$metadata" ] && [ -f "$metadata" ] && [ ! -L "$metadata" ] || return 1

    while IFS='|' read -r key value; do
        [ "$(metadata_unique_value "$metadata" "$key")" = "$value" ] || return 1
    done <<EOF
status|PASSED
test_name|$label
safe_test_name|$safe
model_path|$model
iterations|$iterations
model_sha256|$expected_model_sha
case_sha256|$expected_case_sha
perf_event|$event
perf_freq|$frequency
call_graph|$call_graph
record_exit_code|0
perf_data|$formal_dir/perf.data
perf_report|$formal_dir/perf_report.txt
perf_report_no_children|$formal_dir/perf_report_no_children.txt
test_output|$formal_dir/test_output.txt
EOF

    is_lower_sha256 "$expected_model_sha" || return 1
    is_lower_sha256 "$expected_case_sha" || return 1
    for key in model_sha256 case_sha256; do
        value=$(metadata_unique_value "$metadata" "$key") || return 1
        is_lower_sha256 "$value" || return 1
    done
    for key in report_exit_code report_no_children_exit_code; do
        value=$(metadata_unique_value "$metadata" "$key") || return 1
        is_shell_exit_code "$value" || return 1
    done
    for key in perf.data perf_report.txt perf_report_no_children.txt test_output.txt; do
        [ -s "$candidate/$key" ] && [ -f "$candidate/$key" ] && [ ! -L "$candidate/$key" ] || return 1
    done
    report_has_usable_samples "$candidate/perf_report.txt" || return 1
    report_has_usable_samples "$candidate/perf_report_no_children.txt" || return 1
    ! report_explicitly_has_no_samples "$candidate/perf_report.txt" || return 1
    ! report_explicitly_has_no_samples "$candidate/perf_report_no_children.txt" || return 1
}
