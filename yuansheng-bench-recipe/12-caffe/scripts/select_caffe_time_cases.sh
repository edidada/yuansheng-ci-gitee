#!/usr/bin/env bash
set -euo pipefail

case "${CAFFE_WORKLOAD_PROFILE:-upstream}" in
    upstream) exec sed 's/\r$//' caffe_time_cases.txt ;;
    extended-49) exec sed 's/\r$//' caffe_time_extended_cases.txt ;;
    *)
        echo "ERROR: CAFFE_WORKLOAD_PROFILE must be upstream or extended-49" >&2
        exit 2
        ;;
esac
