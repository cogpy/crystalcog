#!/usr/bin/env python3
"""Verify a pinned Qwen3-0.6B acceptance evidence directory offline.

This is an independent artifact checker, not an acceptance runner. It does not
download weights, invoke Crystal, or produce numerical evidence. It checks that
a directory produced by run_qwen3_real_acceptance.py is internally consistent
and complete enough to support the three-example/ten-mode claim.

It is intended for reviewing downloaded workflow artifacts. A PASS here is a
consistency check, not a cryptographic attestation and not proof of hosted
execution; it only says the evidence set itself is coherent.
"""

import argparse
import json
import math
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET

try:
    from run_qwen3_real_acceptance import (
        EXAMPLE,
        EXPECTED_MODES,
        EXPECTED_TESTS,
        MAX_LOG_BYTES,
        REVISION,
        SPEC_FILES,
    )
except ModuleNotFoundError:
    # Running as `python3 scripts/verify_qwen3_acceptance.py` puts scripts/ on
    # sys.path. This fallback keeps importlib-based tests working too.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from run_qwen3_real_acceptance import (
        EXAMPLE,
        EXPECTED_MODES,
        EXPECTED_TESTS,
        MAX_LOG_BYTES,
        REVISION,
        SPEC_FILES,
    )

EXPECTED_SCOPE = "three pinned-model full-vector examples only; not generation or proof of hosted execution"
DIAGNOSTIC_PREFIX = "Qwen3 genuine HF full-vector max absolute error "
PASS_LINE = "PASS: all three real examples and ten modes accepted"
HEAD_RE = re.compile(r"[0-9a-f]{40}")


class VerificationError(Exception):
    """Raised when an evidence directory is incomplete or inconsistent."""


def _require(condition, message):
    if not condition:
        raise VerificationError(message)


def _read_text(path, label, *, strict=True):
    if path.is_symlink():
        raise VerificationError(f"{label} must not be a symlink")
    if not path.is_file():
        raise VerificationError(f"missing {label}")
    if path.stat().st_size > MAX_LOG_BYTES:
        raise VerificationError(f"{label} exceeds the evidence size cap")
    try:
        return path.read_text(encoding="utf-8", errors="strict" if strict else "replace")
    except (OSError, UnicodeError) as error:
        raise VerificationError(f"cannot read {label} ({type(error).__name__})") from None


def _number(value, label):
    _require(isinstance(value, (int, float)) and not isinstance(value, bool),
             f"{label} must be numeric")
    value = float(value)
    _require(math.isfinite(value), f"{label} must be finite")
    return value


def _integer(value, label):
    _require(type(value) is int, f"{label} must be an integer")
    return value


def _diagnostic_number(text, label):
    try:
        value = float(text)
    except ValueError:
        raise VerificationError(f"invalid {label}") from None
    _require(math.isfinite(value) and value >= 0, f"{label} must be finite and non-negative")
    return value


def _parse_summary(base):
    text = _read_text(base / "summary.json", "summary.json")
    try:
        summary = json.loads(text)
    except json.JSONDecodeError:
        raise VerificationError("summary.json is not valid JSON") from None
    _require(isinstance(summary, dict), "summary.json must contain an object")
    return summary


def _check_summary(summary, expected_git_head, expected_model_revision):
    _require(_integer(summary.get("schema_version"), "schema_version") == 1,
             "unsupported summary schema version")
    _require(summary.get("status") == "passed", "summary status is not passed")
    _require(summary.get("numerical_acceptance") is True, "numerical_acceptance is not true")
    _require(summary.get("artifacts_verified") is True, "artifacts_verified is not true")
    _require(summary.get("working_tree_dirty") is False, "working_tree_dirty is not false")
    _require(summary.get("process_exit_code") == 0, "process_exit_code is not zero")
    _require(summary.get("scope") == EXPECTED_SCOPE, "summary scope is not the pinned acceptance scope")
    _require(isinstance(summary.get("download_permitted"), bool), "download_permitted must be boolean")

    head = summary.get("git_head")
    _require(isinstance(head, str) and HEAD_RE.fullmatch(head), "git_head must be a 40-character lowercase SHA")
    if expected_git_head is not None:
        _require(head == expected_git_head, "git_head does not match the expected commit")
    revision = summary.get("model_revision")
    _require(revision == expected_model_revision, "model_revision does not match the expected revision")

    elapsed = _number(summary.get("elapsed_seconds"), "elapsed_seconds")
    _require(elapsed > 0, "elapsed_seconds must be positive")

    command = summary.get("command")
    _require(isinstance(command, list) and command and all(isinstance(item, str) for item in command),
             "command must be a non-empty string list")
    _require(Path(command[0]).name == "crystal", "command does not invoke a crystal compiler")
    _require(all(spec in command for spec in SPEC_FILES), "command does not include both pinned spec files")
    _require("--example" in command and EXAMPLE in command, "command does not select the pinned example")

    evidence = summary.get("evidence")
    _require(isinstance(evidence, dict), "summary evidence must be an object")
    for key, expected in (("examples", 3), ("failures", 0), ("errors", 0), ("pending", 0)):
        _require(_integer(evidence.get(key), f"evidence.{key}") == expected,
                 f"evidence.{key} must be {expected}")
    errors = evidence.get("max_absolute_errors")
    _require(isinstance(errors, dict), "evidence.max_absolute_errors must be an object")
    _require(set(errors) == EXPECTED_MODES, "summary must contain exactly the ten diagnostic modes")
    for mode, value in errors.items():
        _number(value, f"summary error {mode}")
    return head, revision


def _check_log(text):
    counts = re.findall(r"^(\d+) examples, (\d+) failures, (\d+) errors, (\d+) pending$",
                        text, re.MULTILINE)
    _require(counts == [("3", "0", "0", "0")],
             "spec log must contain exactly one successful 3/0/0/0 counts line")

    modes = {}
    for line in text.splitlines():
        # Crystal's dot formatter can leave three progress dots on the first
        # after_suite diagnostic line. Remove only that known prefix.
        line = line.removeprefix("...")
        if not line.startswith(DIAGNOSTIC_PREFIX):
            continue
        match = re.fullmatch(
            re.escape(DIAGNOSTIC_PREFIX) + r"(\w+/\w+): (\S+) \(abs=(\S+), rel=(\S+)\)",
            line,
        )
        _require(match is not None, "malformed full-vector diagnostic")
        mode, error, absolute, relative = match.groups()
        _require(mode not in modes, "duplicate full-vector diagnostic")
        _require(mode in EXPECTED_MODES, "unexpected full-vector diagnostic mode")
        error = _diagnostic_number(error, f"error for {mode}")
        absolute = _diagnostic_number(absolute, f"absolute tolerance for {mode}")
        relative = _diagnostic_number(relative, f"relative tolerance for {mode}")
        _require((absolute, relative) == (0.005, 0.0001),
                 "unexpected full-vector tolerance")
        modes[mode] = error

    _require(set(modes) == EXPECTED_MODES, "all ten full-vector diagnostic modes are required")
    return modes


def _check_junit(text, head, revision):
    try:
        root = ET.fromstring(text)
    except ET.ParseError:
        raise VerificationError("spec-results.xml is not valid XML") from None
    _require(root.tag == "testsuite", "JUnit root must be testsuite")
    for key, value in {"tests": "3", "failures": "0", "errors": "0", "skipped": "0"}.items():
        _require(root.get(key) == value, f"JUnit {key} must be {value}")

    cases = root.findall("testcase")
    _require(len(cases) == 3, "JUnit must contain exactly three testcases")
    _require(all(not list(case) for case in cases),
             "JUnit testcases must not contain failure/error/skipped children")
    identities = set()
    for case in cases:
        file_name = Path(case.get("file", "")).as_posix()
        matches = [spec for spec in SPEC_FILES if file_name.endswith(spec)]
        _require(len(matches) == 1, "JUnit testcase file is not one of the pinned specs")
        identities.add((matches[0], case.get("name")))
    _require(identities == EXPECTED_TESTS,
             "JUnit testcase identities do not match the three pinned examples")

    properties = root.find("properties")
    _require(properties is not None, "JUnit properties are missing")
    values = {element.get("name"): element.get("value")
              for element in properties.findall("property")}
    _require(values.get("git_head") == head, "JUnit git_head does not match summary")
    _require(values.get("working_tree_dirty") == "false",
             "JUnit working_tree_dirty is not false")
    _require(values.get("model_revision") == revision,
             "JUnit model_revision does not match summary")


def verify_evidence(evidence_dir, expected_git_head=None, expected_model_revision=REVISION):
    """Verify an evidence directory and return a compact result dictionary."""
    base = Path(evidence_dir).resolve()
    _require(base.is_dir(), "evidence directory does not exist")
    if expected_git_head is not None:
        _require(isinstance(expected_git_head, str) and HEAD_RE.fullmatch(expected_git_head),
                 "expected git head must be a 40-character lowercase SHA")

    summary = _parse_summary(base)
    head, revision = _check_summary(summary, expected_git_head, expected_model_revision)
    summary_errors = summary["evidence"]["max_absolute_errors"]

    log_text = _read_text(base / "crystal-spec.log", "crystal-spec.log", strict=False)
    log_errors = _check_log(log_text)
    _require(set(summary_errors) == set(log_errors),
             "summary and log diagnostic modes differ")
    for mode, value in log_errors.items():
        _require(abs(float(summary_errors[mode]) - value) <= 1e-15,
                 f"summary and log disagree on {mode}")
    _require(abs(max(float(value) for value in summary_errors.values()) - max(log_errors.values())) <= 1e-15,
             "summary maximum does not match the log maximum")

    junit_text = _read_text(base / "spec-results.xml", "spec-results.xml")
    _check_junit(junit_text, head, revision)

    version_text = _read_text(base / "crystal-version.log", "crystal-version.log")
    _require(version_text.startswith("Crystal 1.20.1 "),
             "crystal-version.log does not record Crystal 1.20.1")

    runner_text = _read_text(base / "runner.log", "runner.log")
    _require(runner_text.strip() == PASS_LINE,
             "runner.log does not contain exactly the acceptance PASS line")

    return {
        "status": "passed",
        "git_head": head,
        "model_revision": revision,
        "examples": 3,
        "modes": len(log_errors),
        "max_absolute_error": max(log_errors.values()),
        "download_permitted": summary["download_permitted"],
    }


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Verify a pinned Qwen3 acceptance evidence directory offline."
    )
    parser.add_argument("--evidence-dir", type=Path, required=True,
                        help="directory containing summary.json and the four evidence files")
    parser.add_argument("--expected-git-head", default=None,
                        help="optional 40-character commit SHA that the evidence must name")
    parser.add_argument("--expected-model-revision", default=REVISION,
                        help="expected pinned model revision")
    parser.add_argument("--json", action="store_true", help="emit a machine-readable result")
    args = parser.parse_args(argv)

    try:
        result = verify_evidence(args.evidence_dir, args.expected_git_head,
                                 args.expected_model_revision)
    except VerificationError as error:
        print(f"FAIL: {error}")
        return 1

    if args.json:
        print(json.dumps(result, sort_keys=True))
    else:
        print("PASS: verified pinned Qwen3 acceptance evidence")
        print(f"git_head={result['git_head']}")
        print(f"model_revision={result['model_revision']}")
        print(f"examples={result['examples']} modes={result['modes']}")
        print(f"max_absolute_error={result['max_absolute_error']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
