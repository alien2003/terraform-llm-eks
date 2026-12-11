# 0071. Online FP8 quantization as a switch on the same weights

Date: 2026-12-11

## Status

Accepted. Adds `vllm_quantization` to `infra/cluster` and `model.quantization` to the inference chart.

## Context

Window 3 compares the cost per million output tokens of the model as served now (FP16) and quantized. The
L4 is an Ada GPU, SM 8.9, and vLLM documents FP8 W8A8 on Ada with hardware FP8. Two ways to get there: a
pre-quantized checkpoint, which means a second set of pinned weights in `weights.json`, an upload in a window
and a second model id on every dashboard; or online quantization of the weights already in the bucket.

Online is one flag. The question was which value. The current vLLM stable docs call it
`quantization="fp8_per_tensor"`; older docs call it `fp8`. The pinned image (vLLM 0.28.0, digest in
`vllm_image_digest`) does not answer `vllm serve --help` on a machine with no GPU: the CLI stops with
`RuntimeError: Failed to infer device type` before it parses arguments. So I read the image's own code,
pulled by digest and run with no network:

- the quantization registry lists 31 methods, among them `fp8`, `fp8_per_tensor`, `fp8_per_channel`,
  `fp8_per_block` and `online`;
- `fp8_per_tensor` is registered as an online shorthand for `OnlineQuantizationConfig`;
- `fp8` on a checkpoint that is not FP8-serialized gives every linear layer
  `Fp8PerTensorOnlineLinearMethod`.

For these weights the two values mean the same thing in 0.28.0.

## Decision

- `vllm_quantization`, a root variable of `infra/cluster`, empty by default, validated to be empty or
  `fp8_per_tensor`. It reaches the chart as `model.quantization`, which adds `--quantization <value>` to
  the vLLM arguments only when set.
- `fp8_per_tensor` rather than `fp8`: it names the scheme and does not depend on how a later `fp8` treats
  an unserialized checkpoint. Anything else is refused until it has been checked against the image.
- Inside a window the switch is `TF_VAR_vllm_quantization=fp8_per_tensor mise run up ...` with the same
  WINDOW_ID, WINDOW_HOURS and APPROVED_AT. `up` leaves an armed timer alone on a second run, and its
  confirmed plan shows the one change to `helm_release.inference`. No new entry point, nothing outside
  Terraform's view, and `down` needs no extra argument because a destroy does not read the value.

## Consequences

- The FP8 pod starts on the same node with the same weights; the comparison changes one thing.
- vLLM's docs say online dynamic FP8 gives limited latency improvement compared with a calibrated
  checkpoint. The window measures what it gives on this card; it does not claim the best FP8 can do.
- Not proved on a GPU. The first real load is in window 3, and its log line is the evidence.

Sources: [vLLM quantization, supported hardware](https://docs.vllm.ai/en/stable/features/quantization/),
[FP8 W8A8](https://docs.vllm.ai/en/stable/features/quantization/llm_compressor/fp8/).
