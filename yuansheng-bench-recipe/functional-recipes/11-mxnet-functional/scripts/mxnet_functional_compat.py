"""Narrow pytest compatibility policy for recovering MXNet Run #15."""

import json
import os
import platform
import subprocess
from dataclasses import asdict, dataclass
from importlib import metadata
from pathlib import Path

import pytest

PINNED_COMMIT = "b84609d3fc73d20929c114eab95faaa56e6c5ede"
DEFAULT_RULES_PATH = Path(__file__).resolve().parent.parent / "mxnet_run15_compat_rules.json"


@dataclass(frozen=True)
class EnvironmentFingerprint:
    commit: str
    architecture: str
    python_version: str
    numpy_version: str
    scipy_version: str
    use_opencv: bool | None
    external_data_available: bool | None


@dataclass(frozen=True)
class CompatibilityRule:
    nodeid: str
    action: str
    reason_code: str
    reason: str
    condition: str


def _load_rules() -> tuple[CompatibilityRule, ...]:
    rules_path = Path(os.environ.get("MXNET_FUNCTIONAL_COMPAT_RULES", DEFAULT_RULES_PATH))
    payload = json.loads(rules_path.read_text(encoding="utf-8"))
    rules = tuple(CompatibilityRule(**item) for item in payload)
    nodeids = {rule.nodeid for rule in rules}
    if len(rules) != 84 or len(nodeids) != 84:
        raise RuntimeError("Run #15 compatibility manifest must contain 84 unique nodes")
    if any(rule.action not in {"skip", "xfail"} for rule in rules):
        raise RuntimeError("Run #15 compatibility manifest has an invalid action")
    return rules


RUN15_RULES = _load_rules()
_RULES_BY_NODE = {rule.nodeid: rule for rule in RUN15_RULES}


def _package_version(name: str) -> str:
    try:
        return metadata.version(name)
    except metadata.PackageNotFoundError:
        return "missing"


def _checkout_commit(source_dir: Path) -> str:
    try:
        result = subprocess.run(
            ["git", "-C", str(source_dir), "rev-parse", "HEAD"],
            check=True,
            capture_output=True,
            text=True,
            timeout=10,
        )
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    return result.stdout.strip()


def _opencv_capability(build_dir: Path) -> bool | None:
    cache = build_dir / "CMakeCache.txt"
    try:
        lines = cache.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return None
    for line in lines:
        if line.startswith("USE_OPENCV:BOOL="):
            value = line.partition("=")[2].strip().upper()
            if value in {"ON", "TRUE", "1"}:
                return True
            if value in {"OFF", "FALSE", "0"}:
                return False
    return None


def _external_data_capability() -> bool | None:
    value = os.environ.get("MXNET_FUNCTIONAL_EXTERNAL_DATA_AVAILABLE")
    if value == "1":
        return True
    if value == "0":
        return False
    return None


def detect_environment() -> EnvironmentFingerprint:
    source_dir = Path(os.environ.get("MXNET_SOURCE_DIR", "/workspace/source"))
    build_dir = Path(os.environ.get("MXNET_BUILD_DIR", "/workspace/build"))
    return EnvironmentFingerprint(
        commit=_checkout_commit(source_dir),
        architecture=platform.machine(),
        python_version=platform.python_version(),
        numpy_version=_package_version("numpy"),
        scipy_version=_package_version("scipy"),
        use_opencv=_opencv_capability(build_dir),
        external_data_available=_external_data_capability(),
    )


def rule_applies(rule: CompatibilityRule, env: EnvironmentFingerprint) -> bool:
    if env.commit != PINNED_COMMIT or env.architecture != "riscv64":
        return False
    if rule.condition == "run15-riscv":
        return True
    if rule.condition == "opencv-disabled":
        return env.use_opencv is False
    if rule.condition == "run15-python-stack":
        return (
            env.python_version.startswith("3.11.")
            and env.numpy_version.startswith("1.24.")
            and env.scipy_version.startswith("1.12.")
        )
    if rule.condition == "run15-offline-data":
        return env.external_data_available is False
    if rule.condition == "run15-float16-percentile":
        return (
            env.python_version.startswith("3.11.")
            and env.numpy_version.startswith("1.24.")
            and env.scipy_version.startswith("1.12.")
        )
    return False


def classify_node(
    nodeid: str, env: EnvironmentFingerprint
) -> CompatibilityRule | None:
    rule = _RULES_BY_NODE.get(nodeid)
    if rule is None or not rule_applies(rule, env):
        return None
    return rule


_config = None
_observed: dict[str, dict[str, str]] = {}


def pytest_configure(config) -> None:
    global _config
    _config = config
    config._mxnet_compat_environment = detect_environment()


def pytest_collection_modifyitems(config, items) -> None:
    env = config._mxnet_compat_environment
    for item in items:
        rule = classify_node(item.nodeid, env)
        if rule is None:
            continue
        reason = f"[{rule.reason_code}] {rule.reason}"
        if rule.action == "skip":
            item.add_marker(pytest.mark.skip(reason=reason))
        else:
            item.add_marker(pytest.mark.xfail(reason=reason, strict=False))


def pytest_runtest_logreport(report) -> None:
    if _config is None or hasattr(_config, "workerinput"):
        return
    rule = classify_node(report.nodeid, _config._mxnet_compat_environment)
    if rule is None:
        return
    if report.when == "setup" and report.skipped and rule.action == "skip":
        outcome = "skipped"
    elif hasattr(report, "wasxfail"):
        outcome = "xfailed" if report.skipped else "xpassed"
    else:
        return
    _observed[report.nodeid] = {
        "action": rule.action,
        "reason_code": rule.reason_code,
        "outcome": outcome,
    }


def pytest_sessionfinish(session, exitstatus) -> None:
    config = session.config
    if hasattr(config, "workerinput"):
        return
    report_path = os.environ.get("MXNET_FUNCTIONAL_COMPAT_REPORT")
    if not report_path:
        return
    env = config._mxnet_compat_environment
    activated = [rule for rule in RUN15_RULES if rule_applies(rule, env)]
    payload = {
        "schema_version": 1,
        "environment": asdict(env),
        "activated_rule_count": len(activated),
        "activated_rules": [asdict(rule) for rule in activated],
        "observed": [
            {"nodeid": nodeid, **details}
            for nodeid, details in sorted(_observed.items())
        ],
        "pytest_exit_status": int(exitstatus),
    }
    destination = Path(report_path)
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(json.dumps(payload, indent=2, sort_keys=True), encoding="utf-8")
