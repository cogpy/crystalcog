#!/usr/bin/env python3
"""Run each spec/**/*_main_spec.cr in a separate Crystal process.

A combined suite can hide missing requires by loading another spec first.
This check intentionally shares no compilation unit between entrypoint specs.
Requires Python 3 and the same Crystal/native/shard dependencies as the full suite.
"""
import argparse
import json
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import time


def positive_seconds(value):
    seconds = float(value)
    if not 0 < seconds < float("inf"):
        raise argparse.ArgumentTypeError("timeout must be finite and greater than zero")
    return seconds


def run_one(root, target, log_path, timeout):
    command = ["crystal", "spec", target, "--error-trace", "--no-color"]
    log_path.parent.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    status, exit_code = "failed", None
    with log_path.open("w") as log:
        log.write("$ " + shlex.join(command) + "\n")
        log.flush()
        try:
            process = subprocess.Popen(command, cwd=root, stdout=log,
                                       stderr=subprocess.STDOUT, start_new_session=True)
            try:
                exit_code = process.wait(timeout=timeout)
                status = "passed" if exit_code == 0 else "failed"
            except subprocess.TimeoutExpired:
                # Kill group-inheriting children too, including llc/linker jobs.
                # This is not a sandbox for descendants that deliberately detach.
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait()
                status = "timed_out"
                log.write(f"\nTimed out after {timeout:g} seconds\n")
        except OSError as error:
            log.write(f"\nCould not run Crystal: {error}\n")
        elapsed = round(time.monotonic() - started, 3)
        log.write(f"\nResult: {status}; exit_code={exit_code}; elapsed={elapsed}s\n")
    return {"target": target, "status": status, "exit_code": exit_code,
            "elapsed_seconds": elapsed, "log": str(log_path)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1],
                        help="repository root (default: the runner's repository)")
    parser.add_argument("--log-dir", type=Path, default=Path("isolated-spec-results"))
    parser.add_argument("--timeout", type=positive_seconds, default=180,
                        help="per-file timeout in seconds (default: 180)")
    args = parser.parse_args()
    root = args.root.resolve()
    log_dir = args.log_dir if args.log_dir.is_absolute() else root / args.log_dir
    log_dir.mkdir(parents=True, exist_ok=True)
    targets = sorted(path.relative_to(root).as_posix()
                     for path in (root / "spec").rglob("*_main_spec.cr") if path.is_file())
    results = []
    if not targets:
        print("ERROR: no spec/**/*_main_spec.cr targets found; refusing a green empty run",
              file=sys.stderr, flush=True)
    for target in targets:
        print(f"Isolated spec: {target}", flush=True)
        log_path = log_dir / (target + ".log")
        result = run_one(root, target, log_path, args.timeout)
        results.append(result)
        print(f"  {result['status']} ({result['elapsed_seconds']}s) — {log_path}", flush=True)
        if result["status"] != "passed":
            print("\n".join(log_path.read_text(errors="replace").splitlines()[-20:]), flush=True)
    passed = sum(result["status"] == "passed" for result in results)
    failed = len(results) - passed
    success = bool(targets) and failed == 0
    summary = {"success": success, "passed": passed, "failed": failed, "results": results}
    (log_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(f"Isolated specs: {passed}/{len(results)} passed; {failed} failed", flush=True)
    return 0 if success else 1


if __name__ == "__main__":
    sys.exit(main())
