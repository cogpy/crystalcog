"""Offline unit harness for verify_qwen3_acceptance.py.

Synthetic summaries and tiny XML/log files stand in for downloaded workflow
artifacts. No model, compiler, network, or real numerical evidence is used.
"""

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
SPEC = importlib.util.spec_from_file_location(
    "qwen3_verify", ROOT / "scripts/verify_qwen3_acceptance.py"
)
verify = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(verify)


class EvidenceHarness(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="qwen3-verify-harness-")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name) / "evidence"
        self.base.mkdir()
        self.head = "a" * 40
        self.revision = verify.REVISION
        self.modes = sorted(verify.EXPECTED_MODES)
        self.errors = {mode: 2.8e-05 for mode in self.modes}
        self.write_valid()

    def summary(self):
        return {
            "schema_version": 1,
            "status": "passed",
            "numerical_acceptance": True,
            "git_head": self.head,
            "working_tree_dirty": False,
            "model_revision": self.revision,
            "download_permitted": True,
            "artifacts_verified": True,
            "process_exit_code": 0,
            "elapsed_seconds": 466.927,
            "scope": verify.EXPECTED_SCOPE,
            "command": [
                "/usr/bin/crystal", "spec", *verify.SPEC_FILES,
                "--example", verify.EXAMPLE,
                "--junit_output", str(self.base / "junit"),
            ],
            "evidence": {
                "examples": 3,
                "failures": 0,
                "errors": 0,
                "pending": 0,
                "max_absolute_errors": dict(self.errors),
            },
        }

    def log(self, modes=None):
        modes = self.modes if modes is None else modes
        text = "UNIT HARNESS ONLY; not numerical evidence\n"
        text += "3 examples, 0 failures, 0 errors, 0 pending\n"
        text += "".join(
            f"Qwen3 genuine HF full-vector max absolute error {mode}: {self.errors[mode]!r} "
            f"(abs=0.005, rel=0.0001)\n"
            for mode in modes
        )
        return text

    def junit(self, *, failure=False, extra=False, properties=None):
        root = ET.Element("testsuite", {
            "tests": "3", "failures": "0", "errors": "0", "skipped": "0",
        })
        props = ET.SubElement(root, "properties")
        values = {
            "git_head": self.head,
            "working_tree_dirty": "false",
            "model_revision": self.revision,
        }
        values.update(properties or {})
        for name, value in values.items():
            ET.SubElement(props, "property", {"name": name, "value": value})
        for spec, name in sorted(verify.EXPECTED_TESTS):
            case = ET.SubElement(root, "testcase", {"file": spec, "name": name})
            if failure:
                ET.SubElement(case, "failure")
        if extra:
            ET.SubElement(root, "testcase", {
                "file": verify.SPEC_FILES[0], "name": "unexpected extra example",
            })
        return ET.tostring(root, encoding="unicode")

    def write_file(self, name, text):
        (self.base / name).write_text(text, encoding="utf-8")

    def write_summary(self, summary=None):
        self.write_file("summary.json", json.dumps(summary or self.summary(), indent=2))

    def write_valid(self):
        self.write_summary()
        self.write_file("crystal-spec.log", self.log())
        self.write_file("spec-results.xml", self.junit())
        self.write_file("crystal-version.log", "Crystal 1.20.1 [test]\n")
        self.write_file("runner.log", "PASS: all three real examples and ten modes accepted\n")

    def assert_invalid(self, message=None):
        with self.assertRaises(verify.VerificationError) as raised:
            verify.verify_evidence(self.base)
        if message:
            self.assertIn(message, str(raised.exception))


class SummaryTests(EvidenceHarness):
    def test_valid_evidence_passes_and_reports_ten_modes(self):
        result = verify.verify_evidence(self.base, expected_git_head=self.head)
        self.assertEqual(result["status"], "passed")
        self.assertEqual(result["git_head"], self.head)
        self.assertEqual(result["model_revision"], self.revision)
        self.assertEqual(result["examples"], 3)
        self.assertEqual(result["modes"], 10)
        self.assertAlmostEqual(result["max_absolute_error"], 2.8e-05)

    def test_expected_git_head_mismatch_is_rejected(self):
        with self.assertRaises(verify.VerificationError):
            verify.verify_evidence(self.base, expected_git_head="b" * 40)

    def test_summary_status_flags_are_required(self):
        mutations = {
            "schema_version": 2,
            "status": "failed",
            "numerical_acceptance": False,
            "artifacts_verified": False,
            "working_tree_dirty": True,
            "process_exit_code": 1,
        }
        for field, value in mutations.items():
            with self.subTest(field=field):
                summary = self.summary()
                summary[field] = value
                self.write_summary(summary)
                self.assert_invalid()

    def test_model_revision_scope_and_elapsed_are_required(self):
        for field, value in (
            ("model_revision", "0" * 40),
            ("scope", "some other scope"),
            ("elapsed_seconds", 0),
        ):
            with self.subTest(field=field):
                summary = self.summary()
                summary[field] = value
                self.write_summary(summary)
                self.assert_invalid()

    def test_summary_must_contain_exactly_ten_modes(self):
        summary = self.summary()
        summary["evidence"]["max_absolute_errors"].pop(self.modes[0])
        self.write_summary(summary)
        self.assert_invalid("ten diagnostic modes")

    def test_summary_log_error_mismatch_is_rejected(self):
        summary = self.summary()
        summary["evidence"]["max_absolute_errors"][self.modes[0]] = 0.002
        self.write_summary(summary)
        self.assert_invalid("disagree")


class LogTests(EvidenceHarness):
    def test_missing_or_duplicate_mode_is_rejected(self):
        self.write_file("crystal-spec.log", self.log(modes=self.modes[:-1]))
        self.assert_invalid("ten full-vector")
        self.write_file("crystal-spec.log", self.log(modes=self.modes + [self.modes[0]]))
        self.assert_invalid("duplicate")

    def test_tolerance_and_nonfinite_error_are_rejected(self):
        self.write_file("crystal-spec.log", self.log().replace("abs=0.005", "abs=0.01", 1))
        self.assert_invalid("tolerance")
        self.write_file("crystal-spec.log", self.log().replace(repr(self.errors[self.modes[0]]), "nan", 1))
        self.assert_invalid("finite")

    def test_counts_line_is_required(self):
        self.write_file("crystal-spec.log", self.log().replace(
            "3 examples, 0 failures, 0 errors, 0 pending",
            "2 examples, 0 failures, 0 errors, 0 pending",
        ))
        self.assert_invalid("3/0/0/0")


class JunitTests(EvidenceHarness):
    def test_failure_child_or_extra_case_is_rejected(self):
        self.write_file("spec-results.xml", self.junit(failure=True))
        self.assert_invalid("failure/error/skipped")
        self.write_file("spec-results.xml", self.junit(extra=True))
        self.assert_invalid("exactly three")

    def test_property_mismatch_is_rejected(self):
        self.write_file("spec-results.xml", self.junit(properties={"git_head": "b" * 40}))
        self.assert_invalid("git_head")
        self.write_file("spec-results.xml", self.junit(
            properties={"working_tree_dirty": "true"}
        ))
        self.assert_invalid("working_tree_dirty")
        self.write_file("spec-results.xml", self.junit(
            properties={"model_revision": "0" * 40}
        ))
        self.assert_invalid("model_revision")


class FileSafetyTests(EvidenceHarness):
    def test_missing_or_malformed_files_are_rejected(self):
        (self.base / "summary.json").unlink()
        self.assert_invalid("missing summary.json")
        self.write_file("summary.json", "{")
        self.assert_invalid("not valid JSON")
        self.write_summary()
        self.write_file("spec-results.xml", "<testsuite>")
        self.assert_invalid("not valid XML")

    def test_wrong_compiler_or_runner_log_is_rejected(self):
        self.write_file("crystal-version.log", "Crystal 1.22.3 [test]\n")
        self.assert_invalid("Crystal 1.20.1")
        self.write_file("crystal-version.log", "Crystal 1.20.1 [test]\n")
        self.write_file("runner.log", "FAIL: simulated\n")
        self.assert_invalid("PASS line")

    def test_symlink_evidence_is_rejected(self):
        target = self.base / "summary-target.json"
        target.write_text(json.dumps(self.summary()), encoding="utf-8")
        (self.base / "summary.json").unlink()
        (self.base / "summary.json").symlink_to(target)
        self.assert_invalid("symlink")

    def test_missing_directory_is_rejected(self):
        with self.assertRaises(verify.VerificationError):
            verify.verify_evidence(self.base / "missing")


class CliTests(EvidenceHarness):
    def test_cli_passes_valid_evidence_and_emits_json(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = verify.main([
                "--evidence-dir", str(self.base),
                "--expected-git-head", self.head,
                "--json",
            ])
        self.assertEqual(code, 0)
        result = json.loads(output.getvalue())
        self.assertEqual(result["status"], "passed")
        self.assertEqual(result["modes"], 10)

    def test_cli_fails_invalid_evidence(self):
        summary = self.summary()
        summary["status"] = "failed"
        self.write_summary(summary)
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = verify.main(["--evidence-dir", str(self.base)])
        self.assertEqual(code, 1)
        self.assertIn("FAIL:", output.getvalue())


class WorkflowContractTests(unittest.TestCase):
    def test_validate_scripts_runs_verifier_offline(self):
        workflow = (ROOT / ".github/workflows/validate-scripts.yml").read_text()
        job = workflow.split("  validate-qwen3-acceptance-runner:\n", 1)[1]
        self.assertIn("timeout-minutes: 5", job)
        self.assertIn(
            "python3 -B -m unittest discover -s scripts/tests "
            "-p 'test_verify_qwen3_acceptance.py' -v",
            job,
        )
        self.assertNotIn("--download-pinned", job)
        self.assertNotIn("run_qwen3_real_acceptance.py ", job)


if __name__ == "__main__":
    unittest.main()
