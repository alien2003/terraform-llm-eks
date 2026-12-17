# 0078. Stream the FP8 checkpoint by default

Date: 2026-12-17

## Status

Accepted. Changes the defaults set by ADR 0076 and ADR 0077: `weights_loader` is `stream`, and the root
stack's `weights_repo` is `RedHatAI/Qwen2.5-7B-Instruct-FP8-dynamic`. Narrows ADR 0071: online FP8 is now
an option for the FP16 weights only.

## Context

Both were added as options with the default left alone until a window had run them. Window 5 did, on
2026-12-17: two cold starts of the same served model on a g6.2xlarge Spot node each, in one cluster, the
first with the init-container copy of the FP16 weights on the gp3 root, the second with the NVMe instance
store (ADR 0075), the S3 streamer and the FP8 checkpoint.

| | copy, FP16, gp3 | stream, FP8 checkpoint, NVMe |
| --- | --- | --- |
| init container copy | 132 s | none |
| vLLM `Model loading took` | 113.35 s, 14.29 GiB | 13.70 s, 8.18 GiB |
| from the node request to Ready | 629 s | 354 s |
| c32 output tokens/s | 786.5 (online FP8, window 3, 2 min) | 802.4 (60 s, first run after Ready) |

The streamer took its credentials from EKS Pod Identity with no change to the inference role, and the
checkpoint ran on vLLM's Cutlass FP8 kernel, the same hardware path online FP8 reaches on the L4.

## Decision

- `weights_loader` defaults to `stream` in the root stack, the platform layer and the chart.
- The root stack's `weights_repo` defaults to the FP8 checkpoint. The platform layer keeps `""` (the served
  model's own weights) as its default, so the choice is made once, at the root.
- The chart's own defaults follow, so `helm template` with no arguments renders what a window runs.
  `test/suite.sh` checks both loaders explicitly.

## Consequences

- `vllm_quantization = "fp8_per_tensor"` on its own now fails at plan time, because the default weights are
  already quantized. Online FP8 still works, on the FP16 weights: set `weights_repo = ""` with it. The
  precondition's message says so. ADR 0071 stays the record of how that path was checked; it is no longer
  what a default window serves.
- The bucket keeps both sets of weights, and `up` still checks both, because the FP16 weights are what a
  comparison against windows 2 to 4 needs.
- The copy loader stays, for a bucket the streamer cannot read and for a like-for-like rerun of window 2.
- The served name, the `model_name` metric label, the KEDA query, the dashboards, the probe and the
  benchmark are unchanged. What a benchmark record has to state is which weights were loaded.
