# 0077. A pre-quantized FP8 checkpoint as a second set of weights

Date: 2026-12-17

## Status

Accepted as an option. Adds `scripts/weights-fp8.json`, a loop over every manifest in `scripts/weights.sh`,
and `weights_repo` to `infra/cluster` and the platform layer. The default stays the FP16 weights with online
FP8 available (ADR 0071) until window 5 has served the checkpoint; making it the default is a separate
change with that run behind it.

## Context

ADR 0071 chose online FP8 over a pre-quantized checkpoint because the checkpoint meant a second set of
pinned weights, an upload in a window and a second model id. Online FP8 still reads the full FP16 weights
at every cold start, 15,231,271,888 bytes, and quantizes them after the load: window 3 recorded "Loading
weights took 108.45 seconds" and "Model loading took 8.17 GiB memory and 117.119874 seconds" with
`Fp8PerTensorOnlineLinearMethod`.

Qwen publishes no FP8 checkpoint of Qwen2.5-7B-Instruct. The one from a maintainer of the tooling is
`RedHatAI/Qwen2.5-7B-Instruct-FP8-dynamic` (formerly under `neuralmagic/`, which redirects), read through
the Hugging Face API on 2026-12-17:

- commit `ac476eaa998e2828f703e2be7d2a36f4cdfa2d4a`, last modified 2026-12-02; `cardData.license`
  `apache-2.0`, not gated. The repository has no LICENSE file; the card points at the base model's.
- two shards, 4,985,986,696 and 3,722,801,872 bytes, 8,708,788,568 in all: 57% of the FP16 read. Not half,
  because `lm_head` is left in BF16 (`"ignore": ["lm_head"]`).
- `quantization_config`: `compressed-tensors`, `float-quantized`, weights FP8 per channel (static),
  activations FP8 per token (dynamic). Made with llm-compressor; the card does not say which version.
- `tokenizer.json`, `tokenizer_config.json` (which holds the chat template), `vocab.json` and `merges.txt`
  are byte-identical to the base model's. `generation_config.json` has the same values.
- the card's own evaluation (lm-eval, OpenLLM v1, run on vLLM 0.8.4): average 72.94 against 73.16 for the
  base, 99.7% recovery.

vLLM v0.28.0 serves this format on the L4. Its quantization table marks "llm-compressor FP8 (W8A8)" as
supported on Ada (SM 8.9); the compressed-tensors W8A8 FP8 scheme returns a minimum capability of 89; and
the FP8 kernel list resolves to the same `CutlassFP8ScaledMMLinearKernel` that window 3 logged, because the
Marlin and FlashInfer kernels decline SM 8.9. That last step is my reading of the source, and the startup
log of the first run confirms or corrects it.

## Decision

- `scripts/weights-fp8.json` pins the checkpoint the same way `weights.json` pins the base: commit, size of
  every file, the LFS sha256 for the shards and the git blob id for the small files. It also records
  `base_model` and `prequantized: compressed-tensors`.
- `scripts/weights.sh` runs every subcommand once per `scripts/weights*.json`, each into
  `models/<model_id>` and its own local cache. `window-up` needs no change: its weights step and the
  background upload both call the script.
- `weights_repo` selects which weights the pod loads. `model_id` stays the served name and the
  `model_name` metric label, so the KEDA query, the dashboards, the probe and the benchmark do not change;
  what changes is the bucket prefix and, through it, the prefix the inference role may read. The release
  refuses a `weights_repo` that no manifest names, and refuses `vllm_quantization` together with a
  pre-quantized checkpoint, both as plan-time preconditions.

## Boundary and money

No IAM or boundary change: the inference role's two statements are built from the same prefix, so they
follow `weights_repo`. The upload is inside a window (`weights.sh push` refuses outside one). Storage grows
by 8.7 GB in S3 Standard, about $0.20 a month at $0.023 per GB-month until the bucket is destroyed.

## Consequences

- Expected, not measured: the cold-start read drops from 15.2 GB to 8.7 GB, and the quantize-after-load
  pass disappears. Window 5 measures it.
- Every `up` now checks both models in the bucket or in the local cache, so a fresh machine needs
  `scripts/weights.sh fetch` for 8.7 GB more before its first window.
- Two sets of weights answer to one served name. The deployment's `--model` argument and the vLLM startup
  log say which one is loaded, and every benchmark record has to say it too.

## Measured in window 5

Window 5 changed the instance store, the loader and the weights together, in one second `up`, so a phase
can be attributed to one change only where the others cannot touch it.

vLLM loaded the checkpoint as `quantization=compressed-tensors` and selected
`CutlassFP8ScaledMMLinearKernel for CompressedTensorsW8A8Fp8`, the same hardware FP8 path online FP8
reaches on the L4. Weights in GPU memory: 8.18 GiB, against 14.29 GiB for FP16. `torch.compile` and the
warm-up took 28.15 s and 37.07 s, against 16.63 s and 25.76 s for FP16 in the same window, on a node with
no compile cache.

Serving: one 60-second run at concurrency 32, the first after Ready, gave 802.4 output tokens/s, p50
4.62 s, p95 4.92 s, no failure. Window 3's online FP8 gave 786.5 tokens/s, 4.41 s and 5.02 s over two
minutes. Not the same run length, so I read it as "no slower", not as a gain.

Sources: [RedHatAI/Qwen2.5-7B-Instruct-FP8-dynamic](https://huggingface.co/RedHatAI/Qwen2.5-7B-Instruct-FP8-dynamic),
[vLLM v0.28.0 quantization support table](https://github.com/vllm-project/vllm/blob/v0.28.0/docs/features/quantization/README.md),
[vLLM v0.28.0 compressed-tensors W8A8 FP8 scheme](https://github.com/vllm-project/vllm/tree/v0.28.0/vllm/model_executor/layers/quantization/compressed_tensors),
[S3 pricing](https://aws.amazon.com/s3/pricing/).
