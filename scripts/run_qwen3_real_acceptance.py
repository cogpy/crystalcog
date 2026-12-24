#!/usr/bin/env python3
"""Run the three existing pinned Qwen3 examples; stdlib only, offline by default.

No oracle generation, tokenization, or language-generation claim. See
scripts/README_qwen3_real_acceptance.md for evidence and hosted-CI limitations.
"""

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import tempfile
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
REVISION = "c1899de289a04d12100db370d81485cdf75e47ca"
ARTIFACTS = {
    "config.json": (726, "660db3b73d788119c04535e48cf9be5f55bc3100841a718637ae695b442f27dd"),
    "model.safetensors": (1503300328, "f47f71177f32bcd101b7573ec9171e6a57f4f4d31148d38e382306f42996874b"),
}
SPEC_FILES = (
    "spec/integrations/platform/aphrodite_jax_spec.cr",
    "spec/integrations/platform/aphrodite_jax_base_spec.cr",
)
EXAMPLE = "AphroditeJax with Qwen3-0.6B weights"
EXPECTED_TESTS = {
    (SPEC_FILES[0], EXAMPLE + " matches reference logits for <|im_start|>user\\nHello world"),
    (SPEC_FILES[0], EXAMPLE + " gives the same real-weight logits for a prompt batch as token by token"),
    (SPEC_FILES[1], EXAMPLE + " matches reference logits for <|im_start|>user\\nHello world and chunked append through the direct constructor"),
}
EXPECTED_MODES = {
    f"{case}/{mode}"
    for case in ("prompt5", "continuation12")
    for mode in ("load_batch", "load_incremental", "direct_chunked", "load_rewind", "direct_rewind")
}
BLOCK_BYTES = 1024 * 1024
DOWNLOAD_SECONDS = 600
SOCKET_SECONDS = 30
MAX_LOG_BYTES = 16 * 1024 * 1024


class AcceptanceError(Exception):
    """Safe, credential-free diagnostic suitable for output artifacts."""


def overlaps(left, right):
    return left == right or left in right.parents or right in left.parents


def prepare_paths(model, output):
    model, output = model.resolve(), output.resolve()
    if overlaps(model, output):
        raise AcceptanceError("model and output directories must not overlap")
    if overlaps(output, ROOT):
        raise AcceptanceError("output directory must not overlap the repository")
    if overlaps(model, ROOT):
        raise AcceptanceError("model directory must not overlap the repository")
    if output.exists() and (not output.is_dir() or any(output.iterdir())):
        raise AcceptanceError("output directory must be an empty directory or a new path")
    if model.exists() and not model.is_dir():
        raise AcceptanceError("model directory is not a directory")
    output.mkdir(parents=True, exist_ok=True)
    return model, output


def verify_artifact(path, pin):
    if not stat.S_ISREG(path.lstat().st_mode):
        raise AcceptanceError(f"artifact must be a regular, non-symlink file: {path.name}")
    size, expected = pin
    if path.stat().st_size != size:
        raise AcceptanceError(f"pinned artifact size mismatch: {path.name}")
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(BLOCK_BYTES), b""):
            digest.update(block)
    if digest.hexdigest() != expected:
        raise AcceptanceError(f"pinned artifact SHA256 mismatch: {path.name}")


def public_url(url):
    parsed = urllib.parse.urlsplit(url)
    host = parsed.hostname or ""
    return (parsed.scheme == "https" and not parsed.username and not parsed.password
            and parsed.port in (None, 443)
            and (host == "huggingface.co" or host.endswith(".huggingface.co")
                 or host == "cdn.hf.co" or host.endswith(".cdn.hf.co")
                 or host.endswith(".xethub.hf.co")))


class PublicRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, msg, headers, newurl):
        if not public_url(newurl):
            raise AcceptanceError("refused non-public-HF HTTPS redirect")
        return super().redirect_request(request, fp, code, msg, headers, newurl)


def download_artifact(model_dir, name, pin):
    # Only the two hard-coded immutable URLs are request entry points. No auth,
    # cookies, netrc, environment proxies, HF client, retry, or URL logging.
    if name not in ARTIFACTS or pin != ARTIFACTS[name]:
        raise AcceptanceError("download is restricted to pinned artifacts")
    destination = model_dir / name
    if destination.exists() or destination.is_symlink():
        verify_artifact(destination, pin)
        return
    url = f"https://huggingface.co/Qwen/Qwen3-0.6B/resolve/{REVISION}/{name}"
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), PublicRedirect())
    request = urllib.request.Request(url, headers={"User-Agent": "CrystalCog-pinned-acceptance/1"})
    partial = None
    deadline = time.monotonic() + DOWNLOAD_SECONDS
    try:
        with tempfile.NamedTemporaryFile(dir=model_dir, prefix=f".{name}.", suffix=".partial", delete=False) as stream:
            partial = Path(stream.name)
            with opener.open(request, timeout=SOCKET_SECONDS) as response:
                length = response.headers.get("Content-Length")
                if length is not None and int(length) != pin[0]:
                    raise AcceptanceError(f"download Content-Length mismatch: {name}")
                digest, total = hashlib.sha256(), 0
                while True:
                    if time.monotonic() >= deadline:
                        raise AcceptanceError(f"download deadline exceeded: {name}")
                    block = response.read(min(BLOCK_BYTES, pin[0] - total + 1))
                    if time.monotonic() >= deadline:
                        raise AcceptanceError(f"download deadline exceeded: {name}")
                    if not block:
                        break
                    total += len(block)
                    if total > pin[0]:
                        raise AcceptanceError(f"download size cap exceeded: {name}")
                    digest.update(block)
                    stream.write(block)
                if total != pin[0] or digest.hexdigest() != pin[1]:
                    raise AcceptanceError(f"download size/SHA256 mismatch: {name}")
                stream.flush()
                os.fsync(stream.fileno())
        # Atomic no-clobber publication on this same filesystem. Never replace
        # even a concurrently created wrong file. The random partial is ours only.
        os.link(partial, destination)
    except AcceptanceError:
        raise
    except Exception as error:
        # HTTP/network exception messages can contain signed redirect URLs.
        raise AcceptanceError(f"download failed: {name} ({type(error).__name__}); URL details suppressed") from None
    finally:
        if partial is not None:
            partial.unlink(missing_ok=True)


def prepare_model(model_dir, allow_download):
    # Check ALL existing files before downloading any missing ones.
    missing = []
    for name, pin in ARTIFACTS.items():
        path = model_dir / name
        if path.exists() or path.is_symlink():
            verify_artifact(path, pin)
        else:
            missing.append(name)
    if missing and not allow_download:
        raise AcceptanceError("missing pinned artifacts (offline default): " + ", ".join(missing))
    if missing:
        model_dir.mkdir(parents=True, exist_ok=True)
        for name in missing:
            download_artifact(model_dir, name, ARTIFACTS[name])


def normalized_env(model_dir):
    env = os.environ.copy()
    for key in ("APP_ENV", "CRYSTALCOG_ENV", "HF_TOKEN", "HUGGING_FACE_HUB_TOKEN", "GITHUB_TOKEN", "GH_TOKEN"):
        env.pop(key, None)
    env.update(QWEN3_MODEL_DIR=str(model_dir), CRYSTAL_WORKERS="2", NO_COLOR="1",
               HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_DATASETS_OFFLINE="1",
               HF_HUB_DISABLE_TELEMETRY="1", TOKENIZERS_PARALLELISM="false")
    return env


def run_logged(command, log_path, env, timeout):
    with log_path.open("wb") as log:
        process = subprocess.Popen(command, cwd=ROOT, env=env, stdout=log,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        try:
            return process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            raise AcceptanceError(f"process timed out after {timeout} seconds; see {log_path.name}") from None
        finally:
            # Also kill descendants if the leader has already exited. Never
            # leave Crystal's compiler/spec subprocess alive after a timeout.
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                pass
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()


def git_head():
    result = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True,
                            text=True, timeout=10, check=True)
    head = result.stdout.strip()
    if not re.fullmatch(r"[0-9a-f]{40}", head):
        raise AcceptanceError("could not determine tested git HEAD")
    return head


def source_dirty():
    return bool(subprocess.run(["git", "status", "--porcelain"], cwd=ROOT,
                               capture_output=True, text=True, timeout=10, check=True).stdout)


def collect_evidence(log_path, junit_path):
    if log_path.stat().st_size > MAX_LOG_BYTES:
        raise AcceptanceError("spec log exceeds evidence size cap")
    text = log_path.read_text(encoding="utf-8", errors="replace")
    counts = re.findall(r"^(\d+) examples, (\d+) failures, (\d+) errors, (\d+) pending$", text, re.M)
    if counts != [("3", "0", "0", "0")]:
        raise AcceptanceError("expected exactly 3 examples, 0 failures, 0 errors, 0 pending")
    prefix = "Qwen3 genuine HF full-vector max absolute error "
    modes = {}
    for line in text.splitlines():
        # Crystal's dot formatter can leave the three progress dots on the
        # first after_suite diagnostic line. Remove only that known prefix.
        line = line.removeprefix("...")
        if not line.startswith(prefix):
            continue
        match = re.fullmatch(re.escape(prefix) + r"(\w+/\w+): (\S+) \(abs=(\S+), rel=(\S+)\)", line)
        if not match:
            raise AcceptanceError("malformed full-vector diagnostic")
        mode, error, absolute, relative = match.groups()
        try:
            error, absolute, relative = float(error), float(absolute), float(relative)
        except ValueError:
            raise AcceptanceError("invalid full-vector diagnostic number") from None
        if mode in modes or mode not in EXPECTED_MODES or not math.isfinite(error) or error < 0:
            raise AcceptanceError("unexpected, duplicate, or nonfinite full-vector diagnostic")
        if (absolute, relative) != (0.005, 0.0001):
            raise AcceptanceError("unexpected full-vector tolerance")
        modes[mode] = error
    if modes.keys() != EXPECTED_MODES:
        raise AcceptanceError("all ten full-vector diagnostic modes are required")
    if not junit_path.is_file() or junit_path.stat().st_size > MAX_LOG_BYTES:
        raise AcceptanceError("missing or oversize Crystal JUnit evidence")
    try:
        suite = ET.parse(junit_path).getroot()
        if suite.tag != "testsuite" or any(suite.get(key) != value for key, value in
                                          {"tests": "3", "failures": "0", "errors": "0", "skipped": "0"}.items()):
            raise AcceptanceError("Crystal JUnit must report 3 tests and no failures/errors/skipped")
        cases = suite.findall("testcase")
        identities = {(str((ROOT / case.get("file", "")).resolve().relative_to(ROOT)), case.get("name")) for case in cases}
        if len(cases) != 3 or identities != EXPECTED_TESTS or any(list(case) for case in cases):
            raise AcceptanceError("Crystal JUnit must identify exactly the three successful existing examples")
    except (ET.ParseError, ValueError) as error:
        raise AcceptanceError(f"invalid Crystal JUnit evidence ({type(error).__name__})") from None
    return {"examples": 3, "failures": 0, "errors": 0, "pending": 0,
            "max_absolute_errors": dict(sorted(modes.items()))}


def annotate_junit(path, head, dirty):
    # Preserve Crystal's real testcase results, adding source identity only.
    if not path.is_file() or path.stat().st_size > MAX_LOG_BYTES:
        return
    try:
        tree = ET.parse(path)
    except ET.ParseError:
        return
    properties = ET.Element("properties")
    tree.getroot().insert(0, properties)
    for name, value in {"git_head": head, "working_tree_dirty": str(dirty).lower(), "model_revision": REVISION}.items():
        ET.SubElement(properties, "property", name=name, value=value or "unknown")
    tree.write(path, encoding="utf-8", xml_declaration=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model-dir", type=Path, required=True)
    parser.add_argument("--output-dir", type=Path, required=True)
    parser.add_argument("--download-pinned", action="store_true", help="explicitly fetch missing pinned PUBLIC files only")
    parser.add_argument("--timeout-seconds", type=int, default=1200, help="Crystal compilation+spec deadline (1..1800; default 1200)")
    args = parser.parse_args(argv)
    if not 1 <= args.timeout_seconds <= 1800:
        parser.error("--timeout-seconds must be between 1 and 1800")
    try:
        model, output = prepare_paths(args.model_dir, args.output_dir)
    except (AcceptanceError, OSError) as error:
        parser.error(str(error) if isinstance(error, AcceptanceError) else "cannot prepare safe directories")
    started = time.monotonic()
    summary = {"schema_version": 1, "status": "failed", "numerical_acceptance": False,
               "git_head": None, "working_tree_dirty": None, "model_revision": REVISION,
               "download_permitted": args.download_pinned, "artifacts_verified": False,
               "scope": "three pinned-model full-vector examples only; not generation or proof of hosted execution"}
    junit = output / "spec-results.xml"
    junit_dir = output / "junit"
    try:
        if os.name != "posix":
            raise AcceptanceError("POSIX process-group cleanup is required")
        summary["git_head"] = git_head()
        summary["working_tree_dirty"] = source_dirty()
        compiler = shutil.which("crystal")
        if not compiler:
            raise AcceptanceError("Crystal compiler missing from PATH (requires Crystal 1.20.1)")
        env = normalized_env(model)
        if run_logged([compiler, "--version"], output / "crystal-version.log", env, 15) != 0:
            raise AcceptanceError("Crystal version command failed")
        if not (output / "crystal-version.log").read_text().startswith("Crystal 1.20.1 "):
            raise AcceptanceError("requires Crystal 1.20.1 exactly")
        prepare_model(model, args.download_pinned)
        summary["artifacts_verified"] = True
        # Crystal 1.20.1 takes a directory, and writes output.xml inside it.
        command = [compiler, "spec", *SPEC_FILES, "--example", EXAMPLE, "--junit_output", str(junit_dir)]
        summary["command"] = command
        summary["process_exit_code"] = run_logged(command, output / "crystal-spec.log", env, args.timeout_seconds)
        if (junit_dir / "output.xml").is_file():
            (junit_dir / "output.xml").replace(junit)
            junit_dir.rmdir()
        if summary["process_exit_code"] != 0:
            raise AcceptanceError("Crystal spec exited nonzero; see crystal-spec.log")
        summary["evidence"] = collect_evidence(output / "crystal-spec.log", junit)
        if git_head() != summary["git_head"]:
            raise AcceptanceError("git HEAD changed during acceptance")
        if source_dirty() != summary["working_tree_dirty"]:
            raise AcceptanceError("working-tree dirty state changed during acceptance")
        summary.update(status="passed", numerical_acceptance=True)
    except AcceptanceError as error:
        summary["error"] = str(error)
    except KeyboardInterrupt:
        summary["error"] = "acceptance interrupted"
    except Exception as error:
        summary["error"] = f"acceptance failed ({type(error).__name__}); details suppressed"
    finally:
        if (junit_dir / "output.xml").is_file() and not junit.exists():
            (junit_dir / "output.xml").replace(junit)
            junit_dir.rmdir()
        annotate_junit(junit, summary["git_head"], summary["working_tree_dirty"])
        summary["elapsed_seconds"] = round(time.monotonic() - started, 3)
        (output / "summary.json").write_text(json.dumps(summary, indent=2, sort_keys=True, allow_nan=False) + "\n", encoding="utf-8")
        message = ("PASS: all three real examples and ten modes accepted" if summary["numerical_acceptance"]
                   else "FAIL: " + summary["error"])
        (output / "runner.log").write_text(message + "\n", encoding="utf-8")
        print(message)
        print(f"Evidence: {output / 'summary.json'}")
    return 0 if summary["numerical_acceptance"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
