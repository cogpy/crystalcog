# Genuine pinned Qwen3 final-position full-logit references

These two frozen vectors were computed by the actual **Hugging Face `transformers.Qwen3ForCausalLM`**, using genuine local `Qwen/Qwen3-0.6B` weights at immutable revision **`c1899de289a04d12100db370d81485cdf75e47ca`**. They are independent expectations, not Crystal-generated values or selected argmax checks. No pretrained weights are checked in. No tokenizer, model download, or generated-language behavior is exercised or claimed by these fixtures.

## Bounded corpus and binary format

| Case | Exact input token IDs | Final position | Vocabulary entries | Vector bytes |
|---|---|---:|---:|---:|
| `prompt5` | `[151644,872,198,9707,1879]` | 4 | 151936 | 607744 |
| `continuation12` | `[151644,872,198,9707,1879,0,3555,374,279,6722,315,9625]` | 11 | 151936 | 607744 |

Each `.f32le` file is a headerless, vocabulary-index-ordered vector of **little-endian IEEE-754 Float32**, containing every vocabulary logit at the final input position. The two vectors occupy **1,215,488 bytes total**. No positions outside this bounded corpus are represented; the Crystal forward API returns only the last position of a call. These are explicitly supplied token IDs, not independently verified tokenizer output.

`manifest.json` records every vector's size and SHA256, exact token IDs, final positions, encoding, tolerance, generator SHA256, package/source pins, external config/weight size/digest/immutable URL, and the reference loading/computation policy. The spec-only Crystal helper anchors the manifest SHA256 itself, verifies the generator digest and corpus, checks both vectors for size/digest/finite nondegenerate values, and decodes the byte order explicitly. This is an integrity and reviewed-provenance guard, not a cryptographic authenticity claim: intentional oracle changes require reviewing the generator, pins, vectors, manifest, and anchor together.

## Actual Hugging Face computation policy

The optional generator requires PyTorch **2.7.1** (`2.7.1+cpu` accepted), Transformers **4.51.3**, safetensors **0.5.3**, and NumPy **2.2.6**, with the same pinned `configuration_qwen3.py` and `modeling_qwen3.py` source hashes as the synthetic oracle. Hugging Face offline/telemetry flags are set before imports. The generator never calls `from_pretrained`, constructs a tokenizer, downloads data, or generates text.

Computation uses CPU, eager attention, Float32 parameters/activations, evaluation/inference mode, **one intra-op and one inter-op thread**, deterministic algorithms, and **MKLDNN disabled**. It constructs the model on `meta`, reads the verified local safetensors using `safe_open`, widens BF16 weights directly into CPU Float32 storage, loads strictly with `assign=True`, then calls `tie_weights`. It recreates `Qwen3RotaryEmbedding` on CPU because its nonpersistent `inv_freq` buffer would otherwise remain on `meta`; all parameters and buffers are verified CPU-resident before inference. This avoids simultaneously allocating randomly initialized full-model storage and a second full Float32 copy. Run HF and Crystal sequentially, not concurrently.

HF freezes each full-batch final vector, then independently checks cached `5+7` chunks and incremental tokens at the two represented positions against it using `0.0005 + 1e-5 * abs(expected)`. Initial HF maximum absolute errors were **0.0** for both chunked positions, **1.4066696166992188e-5** for incremental `prompt5`, and **1.9311904907226562e-5** for incremental `continuation12`. The genuine HF prompt confirms the preserved top-five IDs `[198,0,4894,11,304]` and `logits[198] = 15.221016883850098`.

## Always-running offline integrity acceptance

```bash
env -u QWEN3_MODEL_DIR crystal spec \
  spec/integrations/platform/aphrodite_jax_real_reference_spec.cr
```

These three integrity examples require **no Python, Hugging Face installation, network, or external model weights**. They validate frozen provenance and all entries in both vectors, reject edited corpus/provenance manifests, and reject same-size byte corruption and truncation using only safe temporary copies. They do **not** execute a genuine model. The separate `qwen3_reference` fixtures remain synthetic numerical coverage; they are unchanged.

## Optional local genuine numerical acceptance

`QWEN3_MODEL_DIR` in the existing real-Qwen3 specs now explicitly means the **pinned immutable artifact above**, not an arbitrary Qwen3 model or revision. The helper validates `config.json` (726 bytes; SHA256 `660db3b73d788119c04535e48cf9be5f55bc3100841a718637ae695b442f27dd`) and `model.safetensors` (1,503,300,328 bytes; SHA256 `f47f71177f32bcd101b7573ec9171e6a57f4f4d31148d38e382306f42996874b`) by streaming bounded blocks. Validation is cached once per canonical directory within the spec process only; production loaders are unchanged. A different artifact **fails explicitly**, rather than silently omitting numerical tests. Provision these exact files outside the repository before opting in; the specs do not fetch them.

```bash
QWEN3_MODEL_DIR=/path/to/the/pinned/local/snapshot crystal spec \
  spec/integrations/platform/aphrodite_jax_spec.cr \
  spec/integrations/platform/aphrodite_jax_base_spec.cr \
  --example 'AphroditeJax with Qwen3-0.6B weights'
```

The **three existing opt-in examples** are extended rather than adding model loads or another pending marker:

- `Qwen3.load`, capacity 16: every prompt5 logit and every full-batch continuation12 logit are checked against their independent vectors.
- The existing second loader, capacity 16: every incremental final logit at positions 4 and 11 is checked against HF, retaining the original Crystal batch-versus-incremental comparison.
- The existing base example now uses `Qwen3.new(config, TensorSet.new(dir), 12)`: every prefill5 logit and every append7 final logit is checked, ending **exactly at capacity 12**. Original prompt top-five and `15.221` checks are preserved in both files.

Every entry must be finite and satisfy the explicit conservative Float32 rule:

```text
abs(actual - expected) <= 0.005 + 1e-4 * abs(expected)
```

The helper reports observed maximum absolute errors by corpus case and execution mode. This tolerance was chosen before actual Crystal comparison; do not loosen it just to obtain a pass. Expected vectors are not copied from Crystal, and no kernels or production loader code were changed speculatively.

Initial local Crystal 1.20.1 Linux aarch64 validation with `CRYSTAL_WORKERS=2`, `NO_COLOR=1`, and `APP_ENV`/`CRYSTALCOG_ENV` unset passed all three opt-in examples with no failures, errors, or pending examples. Actual full-vector maximum absolute errors were:

| Case | Mode | Maximum absolute error |
|---|---|---:|
| `prompt5` | loader batch | 2.6702880859375e-5 |
| `prompt5` | loader incremental | 2.6702880859375e-5 |
| `prompt5` | direct chunked | 2.6702880859375e-5 |
| `continuation12` | loader batch | 2.8371810913085938e-5 |
| `continuation12` | loader incremental | 2.682209014892578e-5 |
| `continuation12` | direct chunked | 2.682209014892578e-5 |

With `QWEN3_MODEL_DIR` absent, the two opt-in examples are not defined, so the nightly issue generator no longer sees a pending marker; ordinary hosted CI therefore does not run a genuine model. Passing offline integrity is **not genuine hosted-CI numerical acceptance**. Local opt-in evidence does not close **#922/#923**, claim language generation, or prove another snapshot, platform, prompt, or longer context.

## Optional reproduction (not a CI dependency)

From the repository root, with the exact optional reference environment already installed and the pinned artifact locally available:

```bash
REFERENCE_PYTHON=/path/to/pinned-reference-env/bin/python
out=$(mktemp -d)
"$REFERENCE_PYTHON" scripts/generate_qwen3_real_reference.py \
  --model-dir /path/to/the/pinned/local/snapshot \
  --output-dir "$out" \
  --verify-against spec/fixtures/qwen3_real_reference
rm -rf "$out"
```

Both `--model-dir` and `--output-dir` are required. Model and output directories cannot overlap. A nonempty output directory requires explicit `--regenerate`; there is no default output path or implicit golden overwrite. Artifact hashes are streamed before loading and wrong dependency versions/source bytes are rejected. `--verify-against` compares the manifest and both vectors by SHA256; README documentation is not generated output. Reference hashes can change with Float32 rounding on another CPU/platform. Review numeric and provenance differences rather than silently blessing cross-platform byte drift. Intentional replacement requires an explicit output directory, `--regenerate`, and an updated reviewed Crystal manifest anchor.
