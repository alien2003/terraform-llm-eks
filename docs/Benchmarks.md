# Benchmarks

What one L4 on Spot serves, at three levels of concurrency, in FP16 and in FP8, and what that works out to per
million output tokens. The README carries the table; this page carries how it was measured, what it leaves
out, and what changed when the weights went to a pre-quantized checkpoint.

## Setup

Qwen/Qwen2.5-7B-Instruct on one g6.2xlarge (one NVIDIA L4, 23,034 MiB of memory as nvidia-smi reports it) on
Spot in us-east-1, vLLM 0.28.0. Load from k6 on my machine through `kubectl port-forward`, so every latency
includes that hop. Each request asks for 128 output tokens; each profile runs for two minutes at a fixed
number of concurrent requests. `mise run bench` runs the profiles and writes the raw k6 output.

FP16 is the model's own weights. FP8 here is vLLM's online quantization of the same weights at load time
(`--quantization fp8_per_tensor`, ADR 0071), applied to the same node by a second `up`, so the two columns
share the instance, the image and the weights.

## Throughput and latency

| Precision | Concurrency | Output tokens/s | p50 latency | p95 latency | Requests |
| --- | --- | --- | --- | --- | --- |
| FP16 | 1 | 17.3 | 6.49 s | 6.55 s | 19 |
| FP16 | 8 | 133.1 | 7.22 s | 7.28 s | 136 |
| FP16 | 32 | 477.5 | 7.96 s | 8.22 s | 512 |
| FP8 | 1 | 28.1 | 4.38 s | 4.45 s | 28 |
| FP8 | 8 | 215.1 | 3.96 s | 4.66 s | 242 |
| FP8 | 32 | 786.5 | 4.41 s | 5.02 s | 889 |

Latency is the whole request, all 128 tokens. No request failed in any run. FP16 at concurrency 1 and 8 is
from window 2 (2026-12-09); everything else is window 3 (2026-12-11), where FP16 at 32 came within 0.2% of
window 2's 477.6 tokens/s.

FP8 serves 1.62 to 1.65 times the tokens per second of FP16 at every concurrency, at 55% to 67% of the median
latency.

![Inference dashboard during the FP8 runs](images/inference-fp8.png)

## Why FP8 helps this much on an L4

From vLLM's startup logs:

| | FP16 | FP8 |
| --- | --- | --- |
| Weights in GPU memory | 14.29 GiB | 8.17 GiB |
| KV cache | 4.39 GiB, 82,224 tokens | 10.35 GiB, 193,744 tokens |
| Requests of 8,192 tokens that fit at once | 10.04 | 23.65 |

`gpu_memory_utilization` is 0.9 either way, so vLLM claims the same share of the card. FP8 spends the six GiB
the weights no longer need on KV cache, and more requests fit in a batch. The card was at 100% utilization and
71 W of its 72 W limit under FP8 at concurrency 32, so the card, not the setup, is what ran out.

## Cost per million output tokens

The price is what the Spot instance cost while it ran on 2026-12-11, $0.8361 an hour in use1-az2, divided by
the measured throughput. The on-demand column is for comparison only: on-demand GPU is denied by the boundary.
The last column adds the rest of the cluster at its hourly rate (control plane, NAT gateway, two system nodes,
volumes), $1.0912 an hour in all.

| Precision | Concurrency | Spot | On demand ($0.9776/h) | Whole stack at Spot |
| --- | --- | --- | --- | --- |
| FP16 | 1 | $13.40 | $15.67 | $17.49 |
| FP16 | 8 | $1.75 | $2.04 | $2.28 |
| FP16 | 32 | $0.49 | $0.57 | $0.63 |
| FP8 | 1 | $8.26 | $9.66 | $10.78 |
| FP8 | 8 | $1.08 | $1.26 | $1.41 |
| FP8 | 32 | $0.30 | $0.35 | $0.39 |

Every figure assumes the node is busy the whole hour. It leaves out every idle hour, the cold start, and the
time before and after a window, so it is a floor, not a bill. What the windows really cost is on [Windows and
costs](Windows-and-costs.md).

## The pre-quantized checkpoint

Since window 5 the default is not online quantization but a pre-quantized FP8 checkpoint,
RedHatAI/Qwen2.5-7B-Instruct-FP8-dynamic, streamed from S3 (ADR 0077, ADR 0078). It was chosen for the cold
start: 8.71 GB to read instead of 15.23 GB.

I ran one profile on it, concurrency 32, right after the cold start in window 5: 802.4 tokens/s, p50 4.62 s,
p95 4.92 s, 438 requests, no failures. That run lasted 60 seconds rather than two minutes and was the first
load after Ready, which on the earlier runs carried a warm-up tail, so it is not a like-for-like row for the
table. It does say the checkpoint serves at least as fast as online FP8.

## How to repeat it

`mise run bench <concurrency>` inside a window. Run one profile and throw it away before any run you keep. In
window 3 the first FP16 pass at 32, started 11 seconds after vLLM reported Ready, gave 444.3 tokens/s with a
p95 of 11.68 s; the pass after it gave 477.5 tokens/s and 8.22 s.
