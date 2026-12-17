# 0076. vLLM can stream the weights from S3 instead of an init-container copy

Date: 2026-12-17

## Status

Accepted as an option. Adds `weights_loader` (`copy`, the default, or `stream`) to the platform layer and
`weights.loader` to the inference chart. The default stays `copy` until window 5 has run `stream` on a real
node; flipping it is a separate change with that measurement behind it.

## Context

Two phases of the window 2 cold start move the same 15,231,271,888 bytes twice: the init container's
`aws s3 sync` from the bucket to the node's disk (133 s), then vLLM reading them back off that disk
("Loading weights took 111.52 seconds"). Both ran against the gp3 root at its baseline. ADR 0075 moves the
disk to NVMe; this record removes the disk from the path.

vLLM v0.28.0 ships a loader for exactly this. At that tag:

- `vllm/model_executor/model_loader/__init__.py` registers `"runai_streamer": RunaiModelStreamerLoader`.
  The loader accepts three `--model-loader-extra-config` keys, `distributed`, `concurrency` and
  `memory_limit`; any other key is an error.
- The official image installs it: `docker/Dockerfile` installs
  `runai-model-streamer[s3,gcs,azure]` with `RUNAI_MODEL_STREAMER_VERSION=">=0.15.7"` in the runtime base
  stage that `vllm-openai` builds on. The exact version inside the pinned digest is not written down
  anywhere I could read without pulling the image; 0.16.1 was the newest release when 0.28.0 was built.
- With an `s3://` model, `ModelConfig.maybe_pull_model_tokenizer_for_runai` downloads every file that is
  not a weight (`config.json`, the tokenizer, `generation_config.json`) into
  `$VLLM_ASSETS_CACHE/model_streamer/<hash>`, and `VLLM_ASSETS_CACHE` defaults to
  `$XDG_CACHE_HOME/vllm/assets`. The chart already points `XDG_CACHE_HOME` at the writable home volume, so
  the read-only root filesystem is unaffected.
- The tensors are read by the streamer's native client with ranged GETs into CPU buffers and copied to the
  GPU. Nothing is written to disk.

## Decision

`weights.loader: stream` changes the pod in four places: no init container, no `models` emptyDir,
`--model s3://<bucket>/<prefix> --load-format runai_streamer --model-loader-extra-config
{"concurrency":16,"memory_limit":2147483648}`, and `AWS_REGION` / `AWS_DEFAULT_REGION` in the environment.
`--served-model-name` is unchanged, so the metric label, the KEDA query and the dashboards are unchanged.

Concurrency 16 is the first value to measure, not a tuned one; the streamer's default for object storage
is 8. The 2 GiB buffer cap is above the largest single tensor (the bf16 embedding, about 1.09 GB) and
leaves room under the container's 12Gi limit. The streamer documents two different defaults for this cap,
40 GB in one page and unlimited in another, so it is set explicitly rather than trusted.

The Region is set because the native client looks for it in `AWS_DEFAULT_REGION`, then `AWS_REGION`, then
the config file, then IMDS, and this pod cannot reach IMDS (hop limit 1).

## IAM and the boundary

The inference role needs nothing new. The streamer lists the prefix with `ListObjectsV2` and
`Prefix=<prefix>/` (non-weight files and the safetensors listing go through boto3), downloads the small
files with boto3's `download_file` (`HeadObject` and `GetObject`, both authorized by `s3:GetObject`), and
reads the shards with ranged `GetObject`. The role already allows `s3:ListBucket` with `s3:prefix`
`StringLike` `<prefix>/*`, which matches `<prefix>/`, and `s3:GetObject` on `<prefix>/*`. The operator
boundary is not involved: it bounds what the operator and the roles it creates may be granted, and `s3:*`
is inside its ceiling. Traffic goes through the existing S3 gateway endpoint, which has no data charge.

## Credentials: the part that is read, not proven

The pod gets credentials from EKS Pod Identity: the webhook sets `AWS_CONTAINER_CREDENTIALS_FULL_URI`
(`http://169.254.170.23/v1/credentials`) and `AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE`. boto3 supports both.
The native client in runai-model-streamer 0.16.1 is built on AWS SDK for C++ 1.11.584 and, by default in
that release, builds its S3 client with no explicit credentials, which means the SDK's default chain. In
1.11.584 that chain adds the general HTTP credentials provider when `AWS_CONTAINER_CREDENTIALS_FULL_URI` is
set, reads the token file, and allows `169.254.170.23`. Releases 0.15.7 and 0.16.0 instead resolve
credentials through boto3 and hand them to the native side, which also works with Pod Identity.

So both code paths support Pod Identity on paper. Neither has run in this cluster. Window 5 checks it first:
if the vLLM log shows an S3 access error, the fallback is the `copy` loader, one variable away.

## Consequences

- Expected, not measured: the init-container phase disappears and the load is bounded by S3 and the
  network (g6.2xlarge: up to 10 Gbps) instead of a disk. The streamer's own benchmark (an older release on
  a g5.12xlarge) read a 15 GB file from S3 in 4.88 s at concurrency 32; that is a ceiling to compare with,
  not a forecast.
- A pod start reads the weights from S3 every time, as the copy loader already did. S3 GET requests are
  billed per thousand; a 15 GB read in 8 MiB chunks is under two thousand requests.
- `--quantization fp8_per_tensor` still works with this loader: quantization runs in the base loader's
  `load_model` after the weights are in, whichever loader read them.
- `test/suite.sh` renders the chart with `weights.loader=stream`, sends the Deployment through a server
  dry run on kind and checks the four changes.

## Measured in window 5

Window 5 changed the instance store, the loader and the weights together, in one second `up`, so a phase
can be attributed to one change only where the others cannot touch it.

The init-container phase is gone: 132 s for the FP16 copy before, nothing after. vLLM's
`Model loading took` went from 113.35 s (14.29 GiB, from the gp3 copy) to 13.70 s (8.18 GiB, streamed);
the second figure is the FP8 checkpoint of ADR 0077, so it is the streamer and the smaller read together.
8,708,788,568 bytes in at most 13.70 s is at least 635 MB/s, with `concurrency` 16, the first value tried.

Credentials worked as read above: the image carries runai-model-streamer 0.16.1, the native client took
Pod Identity credentials with no change to the inference role, and there was no S3 error in the log. A
local run before the window had shown the same client signing every ranged GET with credentials from a
container credentials endpoint and the token file, and failing closed with a wrong token.

Sources: [vLLM Run:ai Model Streamer](https://docs.vllm.ai/en/stable/models/extensions/runai_model_streamer/),
[vLLM v0.28.0 source](https://github.com/vllm-project/vllm/tree/v0.28.0),
[runai-model-streamer](https://github.com/run-ai/runai-model-streamer),
[AWS SDK for C++ 1.11.584](https://github.com/aws/aws-sdk-cpp/tree/1.11.584),
[EKS Pod Identity, how it works](https://docs.aws.amazon.com/eks/latest/userguide/pod-id-how-it-works.html).
