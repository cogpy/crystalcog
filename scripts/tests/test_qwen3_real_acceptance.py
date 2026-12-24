"""Offline UNIT HARNESS ONLY: tiny mocked artifacts/diagnostics, never real numerics.

No downloaded weights or compiler are required. Synthetic evidence stays inside
TemporaryDirectory and is never an acceptance archive or hosted-pass claim.
"""

import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest import mock
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("qwen3_acceptance", ROOT / "scripts/run_qwen3_real_acceptance.py")
runner = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runner)


class OfflineHarness(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="qwen3-unit-harness-")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.model = self.base / "model"
        self.output = self.base / "output"
        # Any accidental real network use makes these offline tests fail.
        network = mock.patch("socket.create_connection", side_effect=AssertionError("offline unit harness forbids network"))
        network.start()
        self.addCleanup(network.stop)

    def tiny_pin(self, data=b"unit-harness-only"):
        return len(data), hashlib.sha256(data).hexdigest()

    def response(self, data, length=None):
        response = io.BytesIO(data)
        response.headers = {} if length is None else {"Content-Length": length}
        return response

    def downloader(self, response):
        opener = mock.Mock()
        opener.open.return_value = response
        return mock.patch.object(runner.urllib.request, "build_opener", return_value=opener), opener

    def assert_no_partial(self):
        self.assertEqual(list(self.model.glob("*.partial")), [])

    def write_evidence(self, modes=None, counts="3 examples, 0 failures, 0 errors, 0 pending"):
        self.output.mkdir(exist_ok=True)
        modes = sorted(runner.EXPECTED_MODES) if modes is None else modes
        text = "UNIT HARNESS ONLY; not numerical evidence\n" + counts + "\n"
        text += "".join(f"Qwen3 genuine HF full-vector max absolute error {mode}: 0.001 (abs=0.005, rel=0.0001)\n" for mode in modes)
        log, xml = self.output / "crystal-spec.log", self.output / "spec-results.xml"
        log.write_text(text)
        suite = ET.Element("testsuite", tests="3", failures="0", errors="0", skipped="0")
        for file, name in sorted(runner.EXPECTED_TESTS):
            ET.SubElement(suite, "testcase", file=str(ROOT / file), name=name)
        ET.ElementTree(suite).write(xml)
        return log, xml


class PathAndArtifactTests(OfflineHarness):
    def test_paths_outside_repository_and_nonoverlap(self):
        self.assertEqual(runner.prepare_paths(self.model, self.output), (self.model, self.output))
        for model, output in ((self.model, self.model), (self.model, self.model / "out"),
                              (self.model / "in", self.model), (self.model, ROOT / "summary"),
                              (self.model, ROOT.parent), (ROOT / "weights", self.base / "other")):
            with self.subTest(model=model, output=output), self.assertRaises(runner.AcceptanceError):
                runner.prepare_paths(model, output)

    def test_nonempty_output_is_not_modified(self):
        self.output.mkdir()
        sentinel = self.output / "summary.json"
        sentinel.write_text("preserve")
        with self.assertRaises(runner.AcceptanceError):
            runner.prepare_paths(self.model, self.output)
        self.assertEqual(sentinel.read_text(), "preserve")

    def test_symlink_output_into_repository_rejected(self):
        self.output.symlink_to(ROOT, target_is_directory=True)
        with self.assertRaises(runner.AcceptanceError):
            runner.prepare_paths(self.model, self.output)

    def test_file_in_place_of_output_or_model_rejected(self):
        for path in (self.model, self.output):
            path.write_text("file")
        with self.assertRaises(runner.AcceptanceError):
            runner.prepare_paths(self.model, self.output)

    def test_exact_pins_match_frozen_manifest(self):
        manifest = json.loads((ROOT / "spec/fixtures/qwen3_real_reference/manifest.json").read_text())
        self.assertEqual(manifest["artifact"]["revision"], runner.REVISION)
        self.assertEqual(set(manifest["artifact"]["files"]), set(runner.ARTIFACTS))
        for name, (size, digest) in runner.ARTIFACTS.items():
            self.assertEqual((manifest["artifact"]["files"][name]["bytes"], manifest["artifact"]["files"][name]["sha256"]), (size, digest))

    def test_missing_artifacts_offline_never_download(self):
        with mock.patch.object(runner, "download_artifact") as download:
            with self.assertRaisesRegex(runner.AcceptanceError, "offline default"):
                runner.prepare_model(self.model, False)
            download.assert_not_called()
        self.assertFalse(self.model.exists())

    def test_same_size_corruption_and_wrong_size_rejected(self):
        self.model.mkdir()
        path = self.model / "config.json"
        for data in (b"bad", b"no"):
            path.write_bytes(data)
            with self.subTest(data=data), self.assertRaises(runner.AcceptanceError):
                runner.verify_artifact(path, self.tiny_pin(b"yes"))
            self.assertEqual(path.read_bytes(), data)

    def test_nonregular_artifacts_rejected(self):
        self.model.mkdir()
        target = self.base / "target"
        target.write_bytes(b"yes")
        path = self.model / "config.json"
        path.symlink_to(target)
        with self.assertRaises(runner.AcceptanceError):
            runner.verify_artifact(path, self.tiny_pin(b"yes"))
        path.unlink()
        path.mkdir()
        with self.assertRaises(runner.AcceptanceError):
            runner.verify_artifact(path, self.tiny_pin(b"yes"))

    def test_wrong_existing_file_fails_before_any_download(self):
        self.model.mkdir()
        path = self.model / "model.safetensors"
        path.write_bytes(b"wrong")
        with mock.patch.object(runner, "download_artifact") as download:
            with self.assertRaises(runner.AcceptanceError):
                runner.prepare_model(self.model, True)
            download.assert_not_called()
        self.assertEqual(path.read_bytes(), b"wrong")


class DownloadTests(OfflineHarness):
    def setUp(self):
        super().setUp()
        self.model.mkdir()
        self.data = b"tiny unit artifact"
        self.pin = self.tiny_pin(self.data)
        pins = mock.patch.object(runner, "ARTIFACTS", {"config.json": self.pin})
        pins.start()
        self.addCleanup(pins.stop)

    def download(self, response):
        patch, opener = self.downloader(response)
        with patch:
            runner.download_artifact(self.model, "config.json", self.pin)
        return opener

    def test_success_atomic_verified_and_no_credentials(self):
        patch, opener = self.downloader(self.response(self.data))
        with patch as build, mock.patch.dict(os.environ, {"HF_TOKEN": "not-used", "HTTPS_PROXY": "http://not-used"}):
            runner.download_artifact(self.model, "config.json", self.pin)
        self.assertEqual((self.model / "config.json").read_bytes(), self.data)
        request = opener.open.call_args.args[0]
        self.assertEqual(request.full_url, f"https://huggingface.co/Qwen/Qwen3-0.6B/resolve/{runner.REVISION}/config.json")
        self.assertNotIn("Authorization", request.headers)
        self.assertEqual(opener.open.call_args.kwargs["timeout"], 30)
        self.assertIsInstance(build.call_args.args[0], runner.urllib.request.ProxyHandler)
        self.assertEqual(build.call_args.args[0].proxies, {})
        self.assert_no_partial()

    def test_existing_correct_file_does_not_download(self):
        (self.model / "config.json").write_bytes(self.data)
        with mock.patch.object(runner.urllib.request, "build_opener") as build:
            runner.download_artifact(self.model, "config.json", self.pin)
            build.assert_not_called()

    def test_existing_wrong_file_is_not_overwritten(self):
        target = self.model / "config.json"
        target.write_bytes(b"wrong")
        with self.assertRaises(runner.AcceptanceError):
            self.download(self.response(self.data))
        self.assertEqual(target.read_bytes(), b"wrong")

    def test_unpinned_filename_or_pin_refused(self):
        for name, pin in (("tokenizer.json", self.pin), ("config.json", (1, "bad"))):
            with self.subTest(name=name, pin=pin), self.assertRaises(runner.AcceptanceError):
                runner.download_artifact(self.model, name, pin)

    def test_short_wrong_hash_and_oversize_bodies_clean_up(self):
        for data in (self.data[:-1], b"x" * len(self.data), self.data + b"oversize"):
            with self.subTest(length=len(data)), self.assertRaises(runner.AcceptanceError):
                self.download(self.response(data))
            self.assertFalse((self.model / "config.json").exists())
            self.assert_no_partial()

    def test_bad_content_length_cleans_up(self):
        for length in ("99999999999", "-1", "not-an-integer"):
            with self.subTest(length=length), self.assertRaises(runner.AcceptanceError):
                self.download(self.response(self.data, length))
            self.assert_no_partial()

    def test_network_error_suppresses_signed_urls_and_cleans_up(self):
        response = self.response(b"")
        response.read = mock.Mock(side_effect=OSError("https://cdn.invalid/?signed-secret=do-not-leak"))
        with self.assertRaises(runner.AcceptanceError) as raised:
            self.download(response)
        self.assertNotIn("signed-secret", str(raised.exception))
        self.assertNotIn("https://", str(raised.exception))
        self.assert_no_partial()

    def test_keyboard_interruption_cleans_only_our_partial(self):
        stale = self.model / ".stale.partial"
        stale.write_text("not ours")
        response = self.response(b"")
        response.read = mock.Mock(side_effect=KeyboardInterrupt)
        with self.assertRaises(KeyboardInterrupt):
            self.download(response)
        self.assertEqual(list(self.model.glob("*.partial")), [stale])
        self.assertFalse((self.model / "config.json").exists())

    def test_total_deadline_cleans_up(self):
        with mock.patch.object(runner.time, "monotonic", side_effect=[0, 601]):
            with self.assertRaisesRegex(runner.AcceptanceError, "deadline"):
                self.download(self.response(self.data))
        self.assert_no_partial()

    def test_atomic_publication_never_clobbers_a_racing_file(self):
        target = self.model / "config.json"

        def race(source, destination):
            target.write_bytes(b"concurrent-writer")
            raise FileExistsError("must not overwrite")

        with mock.patch.object(runner.os, "link", side_effect=race):
            with self.assertRaises(runner.AcceptanceError):
                self.download(self.response(self.data))
        self.assertEqual(target.read_bytes(), b"concurrent-writer")
        self.assert_no_partial()

    def test_redirect_policy_public_https_only(self):
        for url in ("http://huggingface.co/file", "https://evil.invalid/file", "https://huggingface.co.evil.invalid/file",
                    "https://cdn.hf.co.evil.invalid/file", "https://user:secret@huggingface.co/file",
                    "https://huggingface.co:444/file"):
            self.assertFalse(runner.public_url(url), url)
            with self.assertRaises(runner.AcceptanceError):
                runner.PublicRedirect().redirect_request(mock.Mock(), None, 302, "redirect", {}, url)
        for url in ("https://huggingface.co/file", "https://cdn-lfs.huggingface.co/file",
                    "https://us.aws.cdn.hf.co/xet-bridge-us/file?signature=not-logged",
                    "https://cas-bridge.xethub.hf.co/file?signature=not-logged"):
            self.assertTrue(runner.public_url(url), url)


class EvidenceTests(OfflineHarness):
    def test_required_modes_include_exactly_four_rewritten_diagnostics(self):
        self.assertEqual(runner.EXPECTED_MODES, {
            "prompt5/load_batch", "continuation12/load_batch",
            "prompt5/load_incremental", "continuation12/load_incremental",
            "prompt5/direct_chunked", "continuation12/direct_chunked",
            "prompt5/load_rewind", "continuation12/load_rewind",
            "prompt5/direct_rewind", "continuation12/direct_rewind",
        })

    def test_actual_three_dot_formatter_prefix_is_accepted(self):
        log, xml = self.write_evidence()
        text = log.read_text().replace("Qwen3 genuine", "...Qwen3 genuine", 1)
        log.write_text(text)
        self.assertEqual(len(runner.collect_evidence(log, xml)["max_absolute_errors"]), 10)

    def test_successful_structured_parsing_is_unit_harness_not_numerics(self):
        log, xml = self.write_evidence()
        evidence = runner.collect_evidence(log, xml)
        self.assertEqual(evidence["examples"], 3)
        self.assertEqual(set(evidence["max_absolute_errors"]), runner.EXPECTED_MODES)
        self.assertNotIn("numerical_acceptance", evidence)
        runner.annotate_junit(xml, "a" * 40, True)
        suite = ET.parse(xml).getroot()
        self.assertEqual(len(suite.findall("testcase")), 3)
        props = {p.get("name"): p.get("value") for p in suite.findall("properties/property")}
        self.assertEqual(props["git_head"], "a" * 40)
        self.assertEqual(props["working_tree_dirty"], "true")
        self.assertEqual(props["model_revision"], runner.REVISION)

    def test_no_summary_no_tests_partial_count_and_pending_rejected(self):
        for counts in ("", "0 examples, 0 failures, 0 errors, 0 pending", "2 examples, 0 failures, 0 errors, 0 pending",
                       "3 examples, 0 failures, 0 errors, 1 pending", "3 examples, 1 failures, 0 errors, 0 pending",
                       "3 examples, 0 failures, 1 errors, 0 pending",
                       "3 examples, 0 failures, 0 errors, 0 pending\n3 examples, 0 failures, 0 errors, 0 pending"):
            with self.subTest(counts=counts), self.assertRaises(runner.AcceptanceError):
                runner.collect_evidence(*self.write_evidence(counts=counts))

    def test_missing_duplicate_and_unknown_modes_rejected(self):
        modes = sorted(runner.EXPECTED_MODES)
        for values in ([], modes[:-1], modes + modes[:1], modes + ["prompt5/unknown"]):
            with self.subTest(values=values), self.assertRaises(runner.AcceptanceError):
                runner.collect_evidence(*self.write_evidence(modes=values))

    def test_old_six_modes_and_each_missing_rewritten_mode_rejected(self):
        original = {
            "prompt5/load_batch", "continuation12/load_batch",
            "prompt5/load_incremental", "continuation12/load_incremental",
            "prompt5/direct_chunked", "continuation12/direct_chunked",
        }
        rewritten = {
            "prompt5/load_rewind", "continuation12/load_rewind",
            "prompt5/direct_rewind", "continuation12/direct_rewind",
        }
        with self.assertRaisesRegex(runner.AcceptanceError, "all ten"):
            runner.collect_evidence(*self.write_evidence(modes=sorted(original)))
        for missing in sorted(rewritten):
            modes = sorted((original | rewritten) - {missing})
            with self.subTest(missing=missing), self.assertRaisesRegex(runner.AcceptanceError, "all ten"):
                runner.collect_evidence(*self.write_evidence(modes=modes))

    def test_nonfinite_negative_malformed_and_loosened_tolerance_rejected(self):
        for original, changed in ((": 0.001 ", ": nan "), (": 0.001 ", ": inf "), (": 0.001 ", ": -1 "),
                                  (": 0.001 ", ": nope "), ("abs=0.005", "abs=0.006"),
                                  ("rel=0.0001", "rel=0.001"), ("(abs=", "(absolute=")):
            log, xml = self.write_evidence()
            log.write_text(log.read_text().replace(original, changed, 1))
            with self.subTest(changed=changed), self.assertRaises(runner.AcceptanceError):
                runner.collect_evidence(log, xml)

    def test_missing_invalid_or_incomplete_junit_rejected(self):
        for kind in ("missing", "invalid", "count", "skipped", "failure", "identity", "duplicate"):
            log, xml = self.write_evidence()
            suite = ET.parse(xml).getroot()
            if kind == "missing":
                xml.unlink()
            elif kind == "invalid":
                xml.write_text("not xml")
            else:
                if kind == "count":
                    suite.set("tests", "0")
                elif kind == "skipped":
                    suite.set("skipped", "1")
                elif kind == "failure":
                    ET.SubElement(suite.find("testcase"), "failure")
                elif kind == "identity":
                    suite.find("testcase").set("name", "unrelated integrity example")
                else:
                    suite.findall("testcase")[1].attrib.update(suite.findall("testcase")[0].attrib)
                ET.ElementTree(suite).write(xml)
            with self.subTest(kind=kind), self.assertRaises(runner.AcceptanceError):
                runner.collect_evidence(log, xml)


class ProcessAndMainTests(OfflineHarness):
    def test_directory_based_junit_orchestration_unit_harness_only(self):
        def process(command, log_path, env, timeout):
            if "--version" in command:
                log_path.write_text("Crystal 1.20.1 (unit harness only)\n")
                return 0
            directory = Path(command[command.index("--junit_output") + 1])
            self.assertEqual(directory, self.output / "junit")
            directory.mkdir()
            log, xml = self.write_evidence()
            log.write_text(log.read_text().replace("Qwen3 genuine", "...Qwen3 genuine", 1))
            xml.replace(directory / "output.xml")
            return 0

        with mock.patch.object(runner, "git_head", return_value="b" * 40), \
                mock.patch.object(runner, "source_dirty", return_value=True), \
                mock.patch.object(runner.shutil, "which", return_value="/unit-harness-only/crystal"), \
                mock.patch.object(runner, "prepare_model"), \
                mock.patch.object(runner, "run_logged", side_effect=process), \
                contextlib.redirect_stdout(io.StringIO()):
            code = runner.main(["--model-dir", str(self.model), "--output-dir", str(self.output)])
        self.assertEqual(code, 0)
        self.assertTrue((self.output / "spec-results.xml").is_file())
        self.assertFalse((self.output / "junit").exists())
        self.assertTrue(json.loads((self.output / "summary.json").read_text())["numerical_acceptance"])
        # This synthetic success exists only in the unit harness temp directory.

    def test_environment_is_normalized_without_breaking_crystal_path(self):
        with mock.patch.dict(os.environ, {"APP_ENV": "test", "CRYSTALCOG_ENV": "test", "HF_TOKEN": "unused",
                                          "CRYSTAL_WORKERS": "99", "CRYSTAL_PATH": "/external/shards:/compiler/src"}):
            env = runner.normalized_env(self.model)
        self.assertNotIn("APP_ENV", env)
        self.assertNotIn("CRYSTALCOG_ENV", env)
        self.assertNotIn("HF_TOKEN", env)
        self.assertEqual(env["CRYSTAL_PATH"], "/external/shards:/compiler/src")
        self.assertEqual(env["QWEN3_MODEL_DIR"], str(self.model))
        self.assertEqual(env["CRYSTAL_WORKERS"], "2")
        self.assertEqual(env["HF_HUB_OFFLINE"], "1")

    def test_nonzero_process_is_propagated_and_logged(self):
        log = self.base / "exit.log"
        code = runner.run_logged([sys.executable, "-c", "print('unit harness only'); raise SystemExit(7)"], log, os.environ.copy(), 5)
        self.assertEqual(code, 7)
        self.assertIn("unit harness only", log.read_text())

    def test_timeout_cleans_descendant_process_group(self):
        pid_file = self.base / "child.pid"
        child = "import signal,time; signal.signal(signal.SIGTERM,signal.SIG_IGN); time.sleep(60)"
        script = ("import subprocess,sys,time; from pathlib import Path; "
                  f"p=subprocess.Popen([sys.executable,'-c',{child!r}]); "
                  f"Path({str(pid_file)!r}).write_text(str(p.pid)); time.sleep(60)")
        with self.assertRaisesRegex(runner.AcceptanceError, "timed out"):
            runner.run_logged([sys.executable, "-c", script], self.base / "timeout.log", os.environ.copy(), 0.3)
        pid = int(pid_file.read_text())
        # A killed orphan can briefly remain a zombie under sandbox PID 1.
        status = Path(f"/proc/{pid}/stat")
        deadline = time.monotonic() + 2
        while status.exists() and status.read_text().split()[2] not in ("Z", "X") and time.monotonic() < deadline:
            time.sleep(0.01)
        if status.exists():
            self.assertIn(status.read_text().split()[2], ("Z", "X"))

    def invoke_main(self, compiler_path="/unit-harness-only/crystal", **patches):
        with contextlib.ExitStack() as stack:
            stack.enter_context(mock.patch.object(runner, "git_head", return_value="b" * 40))
            stack.enter_context(mock.patch.object(runner, "source_dirty", return_value=True))
            stack.enter_context(mock.patch.object(runner.shutil, "which", return_value=compiler_path))
            for name, value in patches.items():
                stack.enter_context(mock.patch.object(runner, name, **value))
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            code = runner.main(["--model-dir", str(self.model), "--output-dir", str(self.output)])
        summary = json.loads((self.output / "summary.json").read_text())
        self.assertEqual(summary["git_head"], "b" * 40)
        self.assertTrue(summary["working_tree_dirty"])
        self.assertFalse(summary["numerical_acceptance"])
        self.assertEqual(summary["status"], "failed")
        self.assertTrue((self.output / "runner.log").is_file())
        return code, summary

    def test_missing_compiler_writes_failure_not_numerical_acceptance(self):
        code, summary = self.invoke_main(compiler_path=None)
        self.assertEqual(code, 1)
        self.assertIn("compiler missing", summary["error"])
        self.assertFalse(summary["artifacts_verified"])
        self.assertFalse((self.output / "spec-results.xml").exists())

    def test_nonzero_and_timeout_never_claim_acceptance(self):
        def process(command, log_path, env, timeout, fail_by_timeout=False):
            if "--version" in command:
                log_path.write_text("Crystal 1.20.1 (unit harness only)\n")
                return 0
            log_path.write_text("UNIT HARNESS ONLY\n")
            if fail_by_timeout:
                raise runner.AcceptanceError("process timed out")
            return 7

        for fail_by_timeout in (False, True):
            if self.output.exists():
                for path in self.output.iterdir():
                    path.unlink()
            behavior = lambda *args: process(*args, fail_by_timeout=fail_by_timeout)
            code, summary = self.invoke_main(run_logged={"side_effect": behavior}, prepare_model={"return_value": None})
            self.assertEqual(code, 1)
            self.assertTrue(summary["artifacts_verified"])

    def test_bad_timeout_argument_and_repo_output_do_not_write(self):
        for arguments in (["--timeout-seconds", "0"], ["--timeout-seconds", "1801"]):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                runner.main(["--model-dir", str(self.model), "--output-dir", str(self.output), *arguments])
        self.assertFalse(self.output.exists())
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            runner.main(["--model-dir", str(self.model), "--output-dir", str(ROOT)])


class WorkflowContractTests(unittest.TestCase):
    def test_ordinary_pr_validation_runs_offline_harness_only(self):
        workflow = (ROOT / ".github/workflows/validate-scripts.yml").read_text()
        job = workflow.split("  validate-qwen3-acceptance-runner:\n", 1)[1]
        self.assertIn("timeout-minutes: 5", job)
        self.assertIn("python3 -B -m unittest discover -s scripts/tests -p 'test_qwen3_real_acceptance.py' -v", job)
        self.assertNotIn("--download-pinned", job)
        self.assertNotIn("run_qwen3_real_acceptance.py ", job)
        self.assertNotIn("continue-on-error", job)

    @classmethod
    def setUpClass(cls):
        # JSON is a YAML subset: use stdlib JSON parsing instead of adding PyYAML.
        cls.workflow = json.loads((ROOT / ".github/workflows/qwen3-real-acceptance.yml").read_text())
        cls.job = cls.workflow["jobs"]["real-acceptance"]
        cls.steps = cls.job["steps"]

    def test_only_explicit_manual_boolean_opt_in(self):
        self.assertEqual(set(self.workflow["on"]), {"workflow_dispatch"})
        inputs = self.workflow["on"]["workflow_dispatch"]["inputs"]
        self.assertEqual(set(inputs), {"confirm_download"})
        self.assertEqual(inputs["confirm_download"]["type"], "boolean")
        self.assertIs(inputs["confirm_download"]["required"], True)
        self.assertIs(inputs["confirm_download"]["default"], False)
        self.assertEqual(self.job["if"], "github.event_name == 'workflow_dispatch' && inputs.confirm_download == true")
        for step in self.steps:
            self.assertNotIn("${{ inputs.", step.get("run", ""))
            self.assertNotIn("github.event.inputs", step.get("run", ""))

    def test_permissions_bounded_resources_and_locked_shards(self):
        self.assertEqual(self.workflow["permissions"], {"contents": "read"})
        self.assertNotIn("permissions", self.job)
        self.assertNotIn("secrets", self.job)
        self.assertEqual(self.job["timeout-minutes"], 40)
        self.assertEqual(self.job["runs-on"], "ubuntu-24.04")
        self.assertEqual(self.workflow["env"]["CRYSTAL_WORKERS"], "2")
        self.assertEqual(next(s for s in self.steps if s.get("uses") == "crystal-lang/install-crystal@v1")["with"]["crystal"], "1.20.1")
        self.assertIs(next(s for s in self.steps if s.get("uses") == "actions/checkout@v4")["with"]["persist-credentials"], False)
        install = next(s for s in self.steps if s["name"] == "Install locked shards")["run"]
        self.assertIn("shards install --frozen --jobs=2", install)
        self.assertIn("git diff --exit-code -- shard.lock", install)
        self.assertTrue(any("libevent-dev libssl-dev" in s.get("run", "") for s in self.steps))
        self.assertFalse(any(s.get("continue-on-error", False) for s in self.steps))

    def test_fixed_immutable_model_path_and_logs_only_upload(self):
        command = next(s for s in self.steps if s["name"] == "Run pinned genuine examples")["run"]
        self.assertIn(f'--model-dir "${{{{ runner.temp }}}}/qwen3-model-{runner.REVISION}"', command)
        self.assertIn('--output-dir "${{ runner.temp }}/qwen3-real-acceptance"', command)
        self.assertIn("--download-pinned --timeout-seconds 1200", command)
        self.assertIn("ulimit -v 12582912", command)
        uploads = [s for s in self.steps if s.get("uses", "").startswith("actions/upload-artifact@")]
        self.assertEqual(len(uploads), 1)
        self.assertEqual(uploads[0]["if"], "always()")
        expected = {"runner.log", "crystal-version.log", "crystal-spec.log", "summary.json", "spec-results.xml"}
        paths = uploads[0]["with"]["path"].splitlines()
        self.assertEqual(set(paths), {"${{ runner.temp }}/qwen3-real-acceptance/" + name for name in expected})
        self.assertEqual(uploads[0]["with"]["retention-days"], 7)
        self.assertNotIn("safetensors", uploads[0]["with"]["path"])
        self.assertNotIn("*", uploads[0]["with"]["path"])


if __name__ == "__main__":
    unittest.main()
