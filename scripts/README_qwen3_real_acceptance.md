# Bounded pinned Qwen3 acceptance runner

`run_qwen3_real_acceptance.py` is a **Python 3 standard-library orchestrator**, not a Python numerical dependency, oracle generator, model loader, tokenizer, or server. It invokes the **three existing genuine-model Crystal examples** against the already-frozen independent HF final-position full-logit vectors. It does not change production code, the reference generator, frozen artifacts, tolerances, or either original pending marker. This increment does **not** close #922/#923.

## Local use: offline by default

Provision Crystal **1.20.1**, its native dependencies, and locked shards (`shards install --frozen`). Add the compiler to `PATH`. If reusing an external shard directory, set `CRYSTAL_PATH` to that directory plus the compiler's standard-library path; do not create persistent `lib` links. The runner preserves `CRYSTAL_PATH` and normalizes `CRYSTAL_WORKERS=2`, `NO_COLOR=1`, the offline HF flags, and unsets `APP_ENV`/`CRYSTALCOG_ENV` for the subprocess.

```bash
python3 -B scripts/run_qwen3_real_acceptance.py \
  --model-dir /absolute/path/to/pinned-qwen3-snapshot \
  --output-dir /absolute/path/to/new-empty-evidence-directory
```

Both paths are required. Canonical paths must not overlap each other or the repository (including through symlinks or repository ancestors). A nonempty output is always refused, with no overwrite option. The summary filename is fixed inside this external output directory: there is no arbitrary summary-path option that could overwrite repository content. Use a fresh directory for each attempt.

The model must contain these two regular, non-symlink files at revision `c1899de289a04d12100db370d81485cdf75e47ca` of public `Qwen/Qwen3-0.6B`:

| File | Exact bytes | SHA256 |
|---|---:|---|
| `config.json` | 726 | `660db3b73d788119c04535e48cf9be5f55bc3100841a718637ae695b442f27dd` |
| `model.safetensors` | 1503300328 | `f47f71177f32bcd101b7573ec9171e6a57f4f4d31148d38e382306f42996874b` |

Only adding **`--download-pinned`** authorizes fetching missing files. There is no model/revision/URL override. Existing files are all validated before any download; wrong existing content fails and is never replaced. Downloads start only at the two pinned public immutable HF URLs and follow only approved public HTTPS redirects to `huggingface.co` or its subdomains, `*.cdn.hf.co`, or `*.xethub.hf.co`. The `*.cdn.hf.co` entry is required because Hugging Face currently redirects LFS/Xet downloads to regional hosts such as `us.aws.cdn.hf.co`; before that repair, a pinned download failed closed with `refused non-public-HF HTTPS redirect` rather than weakening the policy. Hosts are matched by exact label boundary, so lookalikes such as `cdn.hf.co.evil.invalid` remain rejected. Downloads never use auth handlers, cookies, netrc, HF credentials, or environment proxies. Redirect/signed URLs and raw network exception messages are not logged. This intentionally cannot support an authenticated or proxy-required download.

Each file is streamed in at most 1 MiB blocks, limited to its exact byte count plus a one-byte oversize probe, SHA256 checked, then published with an atomic **no-clobber hard link** from a random same-directory `.partial` file. Only this invocation's partial is removed on failure/interruption; stale partials from other invocations are not overwritten or removed. No automatic retry or resume is implemented. Each request/read has a 30-second socket timeout; each artifact has a 600-second deadline checked between reads (an in-progress operation can take up to its socket timeout). The overall hosted job has a separate deadline. A filesystem supporting ordinary POSIX hard links is required for downloads.

`--timeout-seconds` bounds the Crystal compile-and-spec subprocess (default **1200**, permitted range **1–1800**); compiler version probing is separately bounded to 15 seconds. The process runs in its own POSIX group. Timeout, interruption, or exit triggers group cleanup, including compiler/spec descendants. Compilation and actual model inference are sequential; do not run concurrently with another heavy model/maintenance job.

## Bounded rewritten-cache transitions

The existing incremental-load example and direct-constructor example each reuse their already-filled twelve-token cache. No example name, model load, capacity, or pending marker is added. Each performs the same bounded sequence:

1. Overwrite positions 5–11 with seven copies of `PROMPT.last` (token 1879), leaving `initialized_length == 12`. Every supplied suffix token differs from the original continuation. This setup changes actual cached contents; its logits are not an oracle case.
2. Call `forward([PROMPT.last], 4)`, rewriting the fifth token at a nonzero position while preserving the first four positions. The token at position 4 is unchanged, but the changed suffix is logically discarded. Require `initialized_length == 5` and check every returned logit against the unchanged `prompt5` vector.
3. Reject `forward([CONTINUATION.last], 11)` with the initialized-prefix error. Position 11 was previously filled and is inside both capacities, so this is a discarded-tail gap check, not a capacity or token-ID rejection. Require the initialized length and returned rewind logits to remain unchanged.
4. Call `forward(CONTINUATION[5, 7], 5)`, restoring the original seven-token suffix. Require `initialized_length == 12` and check every final logit against the unchanged `continuation12` vector. This also tests that the preserved prefix remains usable after the rejected request.

These checks add `prompt5/load_rewind`, `continuation12/load_rewind`, `prompt5/direct_rewind`, and `continuation12/direct_rewind` to the six existing diagnostics. They add three successful forward calls per entry point, covering fifteen supplied tokens, plus one preflight rejection. They use no additional model or reference vector. The direct path still ends exactly at capacity; the load path still has capacity 16. Coverage remains limited to these transitions and the existing frozen corpus, not arbitrary rewrites, contexts, or generated language.

## Evidence and fail-closed acceptance

The runner invokes only:

```text
crystal spec spec/integrations/platform/aphrodite_jax_spec.cr \
  spec/integrations/platform/aphrodite_jax_base_spec.cr \
  --example 'AphroditeJax with Qwen3-0.6B weights' \
  --junit_output /external/output/junit
```

Crystal 1.20.1 writes `junit/output.xml`; the runner preserves that actual file as `spec-results.xml` and removes the empty intermediate directory. The parser accommodates Crystal's three progress dots preceding its first after-suite diagnostic.

It sets `QWEN3_MODEL_DIR` to the verified canonical model directory. Exit zero alone is insufficient. Acceptance requires all of the following:

- Exactly one console summary of **3 examples, 0 failures, 0 errors, 0 pending**.
- Exactly the ten finite, nonnegative full-vector maximum-error diagnostics: `prompt5` and `continuation12`, each with `load_batch`, `load_incremental`, `direct_chunked`, `load_rewind`, and `direct_rewind`. The original six diagnostics alone cannot qualify. Unknown, repeated, missing, malformed, nonfinite, or negative diagnostics fail. The printed tolerance must remain **absolute 0.005, relative 0.0001**. The existing Crystal helper, not the runner's maximum statistic, checks every logit against `0.005 + 1e-4 * abs(expected)`.
- Actual **Crystal-generated JUnit** identifying the exact three existing example names/files, with three testcases and zero failures/errors/skipped. A successful no-tests run, offline-integrity-only suite, partial diagnostic run, or pending-only run cannot qualify.
- The tested Git HEAD is the same before and after the run. The machine summary and JUnit properties record the exact HEAD, pinned model revision, and dirty-worktree state. A dirty run is explicitly marked and is not evidence that the commit alone reproduces uncommitted source. Do not edit the worktree during acceptance; the dirty boolean is provenance context, not a content lock.

The output consists only of `runner.log`, `crystal-version.log`, `crystal-spec.log`, `summary.json`, and `spec-results.xml` as available. `summary.json` records the subprocess exit code when available, verification state, elapsed time, command, parsed ten-mode measurements, and **`numerical_acceptance`**, which remains false for provisioning/compiler/process/evidence failures. Passing artifact integrity alone is never numerical acceptance. Path/argument rejection happens before output creation; other failures produce the summary and runner log. A compiler failure or timeout may have no completed Crystal JUnit: the runner does **not fabricate numerical testcases** to hide this. Existing valid JUnit gets source properties even on an acceptance rejection.

No weights, vectors, compiler binaries/caches, environment dump, or credentials are copied to output. The runner does not regenerate the oracle, loosen tolerance, remove pending markers, generate language, or claim coverage beyond the frozen five- and twelve-token corpus.

## Manual GitHub Actions workflow

`.github/workflows/qwen3-real-acceptance.yml` is JSON-formatted YAML so stdlib tests can parse its full structure without a YAML package. GitHub Actions and `actionlint` accept this YAML subset. Its **only trigger is `workflow_dispatch`**; no schedule, push, pull-request, workflow-call, or other automatic event downloads a model. The sole input is the boolean **`confirm_download`**, default false; it must explicitly be true for the job to run. No user input is interpolated into a shell command, model path, or upload path.

The job uses Ubuntu 24.04, Crystal 1.20.1, native dependencies, `shards install --frozen --jobs=2`, a lockfile drift check, offline unit/contract tests, two Crystal workers, a 12 GiB virtual-memory ceiling, a 1200-second compiler/spec limit, and a 40-minute job timeout. These hosted resource bounds still require genuine hosted validation on the selected architecture. The model path under `runner.temp` embeds the immutable revision. The external output directory and each uploaded filename are fixed. The upload action runs `always()` and whitelists only the five evidence filenames, never a parent directory, model directory, or wildcard. Token permissions are `contents: read`, checkout does not persist credentials, and no write permissions or secrets are requested.

**A new workflow is not available to dispatch until present on the default branch. Premerge hosted execution has NOT been verified, and this change makes no claim of hosted genuine acceptance.** After review/merge, a separately authorized operator may open Actions → Manual pinned Qwen3 real acceptance → Run workflow, select the intended ref and explicitly set `confirm_download=true`. Archive the resulting logs/summary/JUnit and verify the exact tested HEAD and ten modes. A skipped job with the default false input is not acceptance. Local offline tests, syntax checks, yesterday's genuine six-mode local run, and a green job without the evidence gate do not establish a new genuine hosted pass or validate the added rewind modes.

## Verifying downloaded evidence

`verify_qwen3_acceptance.py` is an offline checker for an archived evidence directory. It does not download weights, run Crystal, or produce numerical evidence; it checks that `summary.json`, `crystal-spec.log`, `spec-results.xml`, `crystal-version.log`, and `runner.log` are complete and mutually consistent.

```bash
python3 -B scripts/verify_qwen3_acceptance.py \
  --evidence-dir /absolute/path/to/downloaded-evidence \
  --expected-git-head <40-character-tested-sha>
```

It requires the ten diagnostic modes, the exact `0.005`/`0.0001` tolerances, a 3/0/0/0 counts line, the three pinned JUnit identities, Crystal 1.20.1, the pinned model revision, and matching git HEAD and working-tree properties. Add `--json` for a machine-readable result. A PASS means the evidence set is internally coherent; it is not a cryptographic attestation and does not prove that GitHub hosted the run or that the tested commit is on `main`.

## Lightweight offline tests (no inference)

```bash
python3 -B -m unittest discover -s scripts/tests \
  -p 'test_qwen3_real_acceptance.py' -v
python3 -B -m unittest discover -s scripts/tests \
  -p 'test_verify_qwen3_acceptance.py' -v
```

The existing Validate Scripts workflow also runs this offline harness on relevant pull requests and pushes, with a five-minute job limit. That ordinary validation job never invokes the genuine acceptance runner or enables downloads.

These stdlib `unittest` tests **are a unit harness only**. Tiny byte buffers stand in for downloads; synthetic diagnostic/JUnit examples are held in temporary directories and never constitute a numerical acceptance archive. Network connection attempts are forbidden in the harness. It covers pinned metadata, wrong existing files, path/symlink safety, bounded/interrupted/oversize/hash-mismatched downloads and partial cleanup, redirect/credential safety, missing compiler, nonzero exit, timeout process-group cleanup, environment normalization, no-summary/no-tests/pending/partial-mode/JUnit rejection, structured parsing, source properties, and manual workflow input/permission/resource/upload contracts. An independent ten-mode contract and explicit omission of each new rewind diagnostic prevent the old six-mode evidence from qualifying.

No actual model download or heavy genuine-model run was performed as part of this lightweight implementation validation. See the unchanged [genuine fixture README](../spec/fixtures/qwen3_real_reference/README.md) for yesterday's bounded genuine local measurements and independent HF provenance.
