#!/usr/bin/env python3
"""Regression tests for the isolated-entrypoint runner and its PR workflow wiring.

Uses a fake Crystal executable: these tests verify orchestration, not Crystal code.
Requires the CI-pinned PyYAML==6.0.2. Run from any directory with Python 3.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
RUNNER = ROOT / "scripts/run_isolated_specs.py"
STUB = '''#!{python}
import json, os, subprocess, sys, time
from pathlib import Path
with open(os.environ["STUB_RECORD"], "a") as record:
    record.write(json.dumps(sys.argv[1:]) + "\\n")
if not Path("spec").is_dir():
    sys.exit(99)  # Runner must set cwd to the fixture repository, not its caller.
print("stub stdout diagnostic", flush=True)
print("stub stderr diagnostic", file=sys.stderr, flush=True)
if sys.argv[2] == os.environ.get("STUB_TIMEOUT_TARGET"):
    # A child must be killed with its compiler parent on timeout.
    marker = os.environ["STUB_CHILD_MARKER"]
    ready = os.environ["STUB_CHILD_READY"]
    subprocess.Popen([sys.executable, "-c",
        "import os, time; from pathlib import Path; Path(" + repr(ready) + ").write_text(str(os.getpid())); time.sleep(30); Path(" + repr(marker) + ").touch()"])
    time.sleep(10)
sys.exit(42 if sys.argv[2] == os.environ.get("STUB_FAIL_TARGET") else 0)
'''


class IsolatedRunnerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="isolated-spec-test-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        tools = self.root / "tools"
        tools.mkdir()
        crystal = tools / "crystal"
        crystal.write_text(STUB.format(python=sys.executable))
        crystal.chmod(0o755)
        self.record = self.root / "calls.jsonl"
        self.env = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ["PATH"],
                        STUB_RECORD=str(self.record), STUB_FAIL_TARGET="",
                        STUB_TIMEOUT_TARGET="", STUB_CHILD_MARKER=str(self.root / "child-survived"),
                        STUB_CHILD_READY=str(self.root / "child-ready-pid"))

    def fixture(self, target):
        path = self.root / target
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()

    def run_guard(self, *args, **env):
        return subprocess.run([sys.executable, str(RUNNER), "--root", str(self.root), *args],
                              cwd=self.root / "tools", env=dict(self.env, **env),
                              text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              timeout=10)

    def summary(self):
        return json.loads((self.root / "isolated-spec-results/summary.json").read_text())

    def calls(self):
        return [json.loads(line) for line in self.record.read_text().splitlines()]

    def test_discovers_nested_targets_and_runs_one_per_process_in_sorted_order(self):
        targets = ["spec/z/z_main_spec.cr", "spec/a/deep/a_main_spec.cr"]
        for target in targets + ["spec/a/other_spec.cr", "src/fake_main_spec.cr"]:
            self.fixture(target)
        result = self.run_guard()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.calls(), [["spec", t, "--error-trace", "--no-color"]
                                       for t in sorted(targets)])
        summary = self.summary()
        self.assertTrue(summary["success"])
        self.assertEqual(summary["passed"], 2)
        for entry in summary["results"]:
            log = Path(entry["log"]).read_text()
            self.assertIn("stub stdout diagnostic", log)
            self.assertIn("stub stderr diagnostic", log)
            self.assertEqual(entry["exit_code"], 0)

    def test_failure_is_nonzero_and_later_targets_still_run(self):
        targets = ["spec/a/a_main_spec.cr", "spec/b/b_main_spec.cr"]
        for target in targets:
            self.fixture(target)
        result = self.run_guard(STUB_FAIL_TARGET=targets[0])
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertEqual(len(self.calls()), 2)
        summary = self.summary()
        self.assertFalse(summary["success"])
        self.assertEqual((summary["passed"], summary["failed"]), (1, 1))
        self.assertEqual(summary["results"][0]["exit_code"], 42)
        self.assertIn("stub stderr diagnostic", result.stdout)

    def test_empty_discovery_fails(self):
        self.fixture("spec/other_spec.cr")
        result = self.run_guard()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("refusing a green empty run", result.stdout)
        self.assertFalse(self.record.exists())
        self.assertFalse(self.summary()["success"])

    def test_missing_compiler_fails_and_keeps_diagnostics(self):
        self.fixture("spec/a/a_main_spec.cr")
        result = self.run_guard(PATH="/nonexistent")
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("Could not run Crystal", result.stdout)
        self.assertFalse(self.summary()["success"])

    def test_timeout_kills_children_and_continues(self):
        targets = ["spec/a/a_main_spec.cr", "spec/b/b_main_spec.cr"]
        for target in targets:
            self.fixture(target)
        result = self.run_guard("--timeout", "2", STUB_TIMEOUT_TARGET=targets[0])
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertEqual([r["status"] for r in self.summary()["results"]], ["timed_out", "passed"])
        ready = self.root / "child-ready-pid"
        self.assertTrue(ready.exists(), "timeout test must prove the child actually started")
        child_pid = int(ready.read_text())
        # A killed orphan can briefly remain as a zombie until init reaps it.
        stat = Path(f"/proc/{child_pid}/stat")
        deadline = time.monotonic() + 1
        while True:
            try:
                state = stat.read_text().rsplit(")", 1)[1].split()[0]
            except FileNotFoundError:
                break
            if state == "Z":
                break
            self.assertLess(time.monotonic(), deadline, "compiler child still running")
            time.sleep(0.01)
        self.assertFalse((self.root / "child-survived").exists())
        self.assertEqual(len(self.calls()), 2)

    def test_invalid_timeouts_are_rejected(self):
        for value in ("0", "-1", "nan", "inf"):
            with self.subTest(value=value):
                result = self.run_guard("--timeout", value)
                self.assertEqual(result.returncode, 2, result.stdout)
                self.assertIn("timeout must be finite", result.stdout)


class WorkflowWiringTests(unittest.TestCase):
    def test_guard_is_required_on_pull_requests_and_push_script_changes(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci-e2e.yml").read_text())
        events = workflow.get("on", workflow.get(True))  # YAML 1.1 treats 'on' as a bool.
        self.assertIn("pull_request", events)
        self.assertNotIn("paths", events["pull_request"])
        self.assertIn("scripts/run_isolated_specs.py", events["push"]["paths"])
        job = workflow["jobs"]["isolated-entrypoints"]
        self.assertNotIn("if", job)
        self.assertNotIn("needs", job)
        self.assertEqual(job["timeout-minutes"], 35)
        steps = job["steps"]
        guard = [s for s in steps if "scripts/run_isolated_specs.py" in s.get("run", "")]
        self.assertEqual(len(guard), 1)
        self.assertEqual(guard[0]["run"].strip(), "python3 scripts/run_isolated_specs.py --timeout 180")
        self.assertNotIn("if", guard[0])
        self.assertFalse(guard[0].get("continue-on-error", False))
        deps = next(s for s in steps if s.get("name") == "Install exact locked dependencies")
        self.assertLess(steps.index(deps), steps.index(guard[0]))
        artifacts = [s for s in steps if s.get("uses", "").startswith("actions/upload-artifact@")
                     and "isolated-spec-results/" in s.get("with", {}).get("path", "")]
        self.assertEqual(len(artifacts), 1)
        self.assertEqual(artifacts[0].get("if"), "always()")
        self.assertGreater(steps.index(artifacts[0]), steps.index(guard[0]))

    def test_harness_is_wired_into_validate_scripts(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/validate-scripts.yml").read_text())
        steps = workflow["jobs"]["validate-nightly-required-gates"]["steps"]
        matches = [s for s in steps if "python3 scripts/validation/test_isolated_specs.py"
                   in s.get("run", "").splitlines()]
        self.assertEqual(len(matches), 1)
        self.assertNotIn("if", matches[0])
        self.assertFalse(matches[0].get("continue-on-error", False))


if __name__ == "__main__":
    unittest.main(verbosity=2)
