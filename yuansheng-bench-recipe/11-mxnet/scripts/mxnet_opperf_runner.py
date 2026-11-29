#!/usr/bin/env python3
from __future__ import annotations

import argparse
import importlib
import json
import platform
from collections.abc import Callable
from pathlib import Path
from typing import Any

FIXED_CASES: dict[str, dict[str, Any]] = {
    "unary-exp": {
        "operator": "exp",
        "inputs": [{"data": (1024, 1024)}],
        "run_backward": True,
    },
    "elementwise-add": {
        "operator": "elemwise_add",
        "inputs": [{"lhs": (1024, 1024), "rhs": (1024, 1024)}],
        "run_backward": True,
    },
    "broadcast-add": {
        "operator": "broadcast_add",
        "inputs": [{"lhs": (1024, 1024), "rhs": (1024, 1)}],
        "run_backward": True,
    },
    "reduction-sum": {
        "operator": "sum",
        "inputs": [{"data": (1024, 1024), "axis": 1, "keepdims": False}],
        "run_backward": True,
    },
    "gemm-dot": {
        "operator": "dot",
        "inputs": [{"lhs": (256, 256), "rhs": (256, 256)}],
        "run_backward": True,
    },
    "activation-relu": {
        "operator": "Activation",
        "inputs": [{"data": (32, 64, 56, 56), "act_type": "relu"}],
        "run_backward": True,
    },
    "pooling2d": {
        "operator": "Pooling",
        "inputs": [
            {
                "data": (8, 32, 64, 64),
                "kernel": (3, 3),
                "stride": (2, 2),
                "pad": (1, 1),
                "pool_type": "max",
                "global_pool": False,
            }
        ],
        "run_backward": True,
    },
    "convolution2d": {
        "operator": "Convolution",
        "inputs": [
            {
                "data": (4, 3, 64, 64),
                "weight": (16, 3, 3, 3),
                "bias": (16,),
                "kernel": (3, 3),
                "stride": (1, 1),
                "dilate": (1, 1),
                "pad": (1, 1),
                "num_filter": 16,
                "layout": "NCHW",
            }
        ],
        "run_backward": True,
    },
    "fully-connected": {
        "operator": "FullyConnected",
        "inputs": [
            {
                "data": (256, 128),
                "weight": (64, 128),
                "bias": (64,),
                "num_hidden": 64,
                "flatten": True,
            }
        ],
        "run_backward": True,
    },
    "softmax-cross-entropy": {
        "operator": "softmax_cross_entropy",
        "inputs": [{"data": (1024, 128), "label": (1024,)}],
        # This loss cannot take a gradient with respect to its label input.
        # OpPerf's generic backward helper marks every NDArray input for gradient,
        # so use the valid forward path rather than mutating upstream code.
        "run_backward": False,
    },
}


FULL_CATEGORIES: dict[str, tuple[str, str]] = {
    "category-unary": (
        "benchmark.opperf.nd_operations.unary_operators",
        "run_mx_unary_operators_benchmarks",
    ),
    "category-binary-broadcast": (
        "benchmark.opperf.nd_operations.binary_operators",
        "run_mx_binary_broadcast_operators_benchmarks",
    ),
    "category-binary-elementwise": (
        "benchmark.opperf.nd_operations.binary_operators",
        "run_mx_binary_element_wise_operators_benchmarks",
    ),
    "category-binary-misc": (
        "benchmark.opperf.nd_operations.binary_operators",
        "run_mx_binary_misc_operators_benchmarks",
    ),
    "category-gemm": (
        "benchmark.opperf.nd_operations.gemm_operators",
        "run_gemm_operators_benchmarks",
    ),
    "category-random": (
        "benchmark.opperf.nd_operations.random_sampling_operators",
        "run_mx_random_sampling_operators_benchmarks",
    ),
    "category-reduction": (
        "benchmark.opperf.nd_operations.reduction_operators",
        "run_mx_reduction_operators_benchmarks",
    ),
    "category-sorting-searching": (
        "benchmark.opperf.nd_operations.sorting_searching_operators",
        "run_sorting_searching_operators_benchmarks",
    ),
    "category-indexing": (
        "benchmark.opperf.nd_operations.indexing_routines",
        "run_indexing_routines_benchmarks",
    ),
    "category-rearrange": (
        "benchmark.opperf.nd_operations.array_manipulation_operators",
        "run_rearrange_operators_benchmarks",
    ),
    "category-shape": (
        "benchmark.opperf.nd_operations.array_manipulation_operators",
        "run_shape_operators_benchmarks",
    ),
    "category-expanding": (
        "benchmark.opperf.nd_operations.array_manipulation_operators",
        "run_expanding_operators_benchmarks",
    ),
    "category-rounding": (
        "benchmark.opperf.nd_operations.array_manipulation_operators",
        "run_rounding_operators_benchmarks",
    ),
    "category-join-split": (
        "benchmark.opperf.nd_operations.array_manipulation_operators",
        "run_join_split_operators_benchmarks",
    ),
    "category-nn-basic": (
        "benchmark.opperf.nd_operations.nn_basic_operators",
        "run_nn_basic_operators_benchmarks",
    ),
    "category-activation": (
        "benchmark.opperf.nd_operations.nn_activation_operators",
        "run_activation_operators_benchmarks",
    ),
    "category-pooling": (
        "benchmark.opperf.nd_operations.nn_conv_operators",
        "run_pooling_operators_benchmarks",
    ),
    "category-convolution": (
        "benchmark.opperf.nd_operations.nn_conv_operators",
        "run_convolution_operators_benchmarks",
    ),
    "category-optimizer": (
        "benchmark.opperf.nd_operations.nn_optimizer_operators",
        "run_optimizer_operators_benchmarks",
    ),
    "category-transpose-convolution": (
        "benchmark.opperf.nd_operations.nn_conv_operators",
        "run_transpose_convolution_operators_benchmarks",
    ),
    "category-loss": (
        "benchmark.opperf.nd_operations.nn_loss_operators",
        "run_loss_operators_benchmarks",
    ),
    "category-misc": (
        "benchmark.opperf.nd_operations.misc_operators",
        "run_mx_misc_operators_benchmarks",
    ),
    "category-linalg": (
        "benchmark.opperf.nd_operations.linalg_operators",
        "run_linalg_operators_benchmarks",
    ),
}


def normalize_upstream_inputs(
    operator: str, inputs: list[dict[str, Any]]
) -> list[dict[str, Any]]:
    """Repair invalid or explosive inputs in the archived upstream OpPerf defaults."""
    normalized = [dict(values) for values in inputs]
    if operator == "random_binomial":
        for values in normalized:
            values["n"] = 1
    elif operator == "sample_binomial":
        for values in normalized:
            values["n"] = [20, 49]
    elif operator == "sample_categorical":
        for values in normalized:
            # Upstream combines a large probability tensor with an equally large
            # sample shape, creating a multi-gigabyte output for one benchmark.
            values["shape"] = (1,)
    elif operator == "sample_multinomial":
        for values in normalized:
            # A multinomial count must match the batch dimensions of a 2-D
            # probability matrix.  The archived generic defaults provide two
            # incompatible 1-D arrays and a huge sample shape.
            values["n"] = [20, 49]
            values["p"] = [[0.4, 0.6], [0.3, 0.7]]
            values["shape"] = ()
    elif operator == "GroupNorm":
        for values in normalized:
            data = values.get("data")
            if isinstance(data, (list, tuple)) and len(data) > 1:
                channels = int(data[1])
                values["gamma"] = (channels,)
                values["beta"] = (channels,)
    return normalized


def run_category_with_compatibility(
    function: Callable[..., Any],
    *,
    ctx: Any,
    dtype: str,
    warmup: int,
    runs: int,
) -> Any:
    """Call an upstream category while preserving its API and repairing inputs."""
    from benchmark.opperf.utils import benchmark_utils

    original_prepare = benchmark_utils.prepare_op_inputs

    def compatible_prepare(operator: str, params: Any, int64_tensor: str) -> Any:
        return normalize_upstream_inputs(
            operator, original_prepare(operator, params, int64_tensor)
        )

    benchmark_utils.prepare_op_inputs = compatible_prepare
    try:
        return function(
            ctx=ctx,
            dtype=dtype,
            profiler="native",
            int64_tensor="off",
            warmup=warmup,
            runs=runs,
        )
    finally:
        benchmark_utils.prepare_op_inputs = original_prepare


def execute_case(
    case: str,
    output: Path,
    *,
    warmup: int,
    runs: int,
    dtype: str,
    mx_module: Any = None,
    run_performance_test: Callable[..., Any] | None = None,
    numpy_version: str | None = None,
) -> dict[str, Any]:
    if warmup < 1 or runs < 1:
        raise ValueError("warmup and runs must be positive")
    if dtype not in {"float32", "float64"}:
        raise ValueError(f"unsupported dtype: {dtype}")
    if mx_module is None:
        import mxnet as mx_module
    if numpy_version is None:
        import numpy

        numpy_version = numpy.__version__

    kind = "fixed" if case in FIXED_CASES else "category"
    if kind == "fixed":
        if run_performance_test is None:
            from benchmark.opperf.utils.benchmark_utils import run_performance_test

        spec = FIXED_CASES[case]
        result = run_performance_test(
            getattr(mx_module.nd, spec["operator"]),
            inputs=spec["inputs"],
            run_backward=spec["run_backward"],
            dtype=dtype,
            ctx=mx_module.cpu(),
            profiler="native",
            warmup=warmup,
            runs=runs,
        )
    else:
        if case not in FULL_CATEGORIES:
            raise ValueError(f"unknown OpPerf case: {case}")
        module_name, function_name = FULL_CATEGORIES[case]
        function = getattr(importlib.import_module(module_name), function_name)
        result = run_category_with_compatibility(
            function,
            ctx=mx_module.cpu(),
            dtype=dtype,
            warmup=warmup,
            runs=runs,
        )

    payload = {
        "schema_version": 1,
        "case": case,
        "kind": kind,
        "config": {
            "ctx": "cpu",
            "dtype": dtype,
            "profiler": "native",
            "warmup": warmup,
            "runs": runs,
            "timing_unit": "us",
        },
        "runtime": {
            "python": platform.python_version(),
            "mxnet": str(mx_module.__version__),
            "numpy": str(numpy_version),
        },
        "results": result,
    }
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(
        json.dumps(payload, ensure_ascii=False, indent=2, default=str), encoding="utf-8"
    )
    return payload


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--case", required=True, choices=[*FIXED_CASES, *FULL_CATEGORIES])
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--warmup", type=int, default=25)
    parser.add_argument("--runs", type=int, default=100)
    parser.add_argument("--dtype", default="float32", choices=["float32", "float64"])
    args = parser.parse_args()
    execute_case(args.case, args.output, warmup=args.warmup, runs=args.runs, dtype=args.dtype)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
