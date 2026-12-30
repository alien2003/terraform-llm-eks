# Changelog

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) loosely, and the version numbers
follow [Semantic Versioning](https://semver.org/). Before 1.0.0 anything may change between minor versions.

## 0.1.0 (unreleased)

The first release. Everything in it has been applied to a real account and destroyed again inside a cloud
window at least once.

### Added

- Three Terraform stacks with three lifecycles (ADR 0003): `infra/guardrails`, applied once with an
  administrator identity and destroyed last; `infra/bootstrap`, the state and weights buckets and the ECR
  pull-through cache that survive between windows; `infra/cluster`, created and destroyed inside one window,
  with `infra/cluster/platform` as a child module applied in a second pass (ADR 0037).
- The guardrails: an operator role with a permission boundary that whitelists instance types and requires
  Spot for GPU types, service-quota targets, a budget on gross spend with credits excluded and an automatic
  action, a Cost Anomaly Detection monitor, a billing alarm, one SNS topic, a kill Lambda, an always-on
  sweeper and a schedule group for one-shot window timers.
- The window entry points as mise tasks: `auth`, `guard-status`, `guard-drill`, `up`, `down`, `audit`,
  `lint`, `test`, `bench`, `demo`, `screenshot`, `wiki-sync`. `up` arms a kill timer that fires when the
  approval ends, and refuses to start if a chart repository or the model weights are not reachable first.
  `down` drains Karpenter's nodes before the platform destroy and disarms the timer only after a clean audit.
- Inference: Qwen2.5-7B-Instruct on vLLM 0.28.0, one replica on a g6.2xlarge Spot node from Karpenter
  1.14.1, scaled from zero by KEDA 2.20.2, kube-prometheus-stack and DCGM for metrics. By default vLLM
  streams the pre-quantized FP8 checkpoint `RedHatAI/Qwen2.5-7B-Instruct-FP8-dynamic` from S3 with the Run:ai
  Model Streamer onto a node whose NVMe instance store holds the image (ADR 0075 to 0078); the FP16 weights,
  an init-container copy and online FP8 (`vllm_quantization = "fp8_per_tensor"`, ADR 0071) remain options.
- The vLLM image comes through the ECR pull-through cache's Docker Hub rule by default
  (`vllm_image_from_cache` in `infra/cluster`, `enable_dockerhub_cache` in `infra/bootstrap`), pinned to its
  linux/amd64 digest, and the Karpenter node role may create repositories under that rule's prefix. Window 6
  measured the same pull time as Docker Hub directly; the reason is independence from Docker Hub's pull
  limits during a window (ADR 0080). `up` checks the Docker Hub secret has a value before it arms the timer.
- `gpu_fast_image_pull` in `infra/cluster`, off by default: GPU nodes pull through the SOCI snapshotter in
  parallel pull and unpack mode, through nodeadm's `FastImagePull` feature gate. Measured once: about 10 s off
  the pull, no change to the cold start, so it stays off (ADR 0081).
- k6 load profiles at concurrency 1, 8 and 32 (`mise run bench`), an in-cluster availability probe
  (ADR 0073), and a Spot interruption drill that goes through Karpenter's interruption queue rather than
  AWS FIS (ADR 0072).
- CI with no cloud credentials: format, validate, tflint, trivy, helm lint, kubeconform against real CRD
  schemas, shellcheck, markdownlint, actionlint, gitleaks, the kill Lambda's unit tests and a kind suite.
  Every action pinned to a commit SHA (ADR 0006).
- An architecture decision record under `docs/adr/` for every non-obvious choice, including the ones that
  turned out to be wrong.
- `mise run audit` also fails on any machine image or EBS snapshot the account owns and on any ECR
  repository outside the cache prefix, tagged or not (ADR 0082).
- Opt-in baked GPU AMI: `gpu_baked_ami_id` and `gpu_baked_snapshot_id` select an AMI by id, drop RAID0 and
  FastImagePull, and create the root from the snapshot at 300 MiB/s initialization (ADR 0084).
- Opt-in torch.compile cache seed: `vllm_compile_cache_seed_path` links a cache shipped in the vLLM image
  into `VLLM_CACHE_ROOT` before vLLM starts, copying nothing (ADR 0085, 0087).
- Opt-in model registry cache: `vllm_model_info_cache` mounts vLLM's `modelinfos` file for the default image
  and model, so the cold start skips a Python subprocess that only inspects the model class (ADR 0087).
- Opt-in engine start method: `vllm_engine_start_method = "fork"` starts vLLM's EngineCore process without a
  second import of vLLM and torch; `vllm serve` uses spawn otherwise (ADR 0087).
- The vLLM startup probe runs every 2 s instead of 10 s, with the same 900 s budget, so the pod turns Ready
  within about a second of the server answering (ADR 0087).
- Opt-in kubelet status frequency on GPU nodes: `gpu_node_status_update_frequency` (for example `"2s"`)
  so that `nvidia.com/gpu` reaches the API server sooner after the device plugin registers (ADR 0087).

### Measured

- Output tokens per second on one L4 at concurrency 1, 8 and 32: 17.3, 133.1 and 477.5 with FP16 weights,
  28.1, 215.1 and 786.5 with online FP8. The README has the latency and cost columns.
- Cold start from scale-to-zero, counted from the node request: 629 s with the FP16 weights copied by an init
  container onto gp3, 338 to 356 s with the FP8 checkpoint streamed onto the NVMe RAID0, with or without the
  ECR cache (windows 5 to 7). Waiting for a Spot node added 192 to 204 s before the node request in three of
  the five runs. The wiki's Cold start page has every phase.
- Cold start from a GPU AMI baked with the vLLM image in containerd: 260 s from the node request, the image
  already present on the node, against 347 s with SOCI in window 7. Splitting the 4.63 GB layer into 8 did not
  help: 359 s, the NVMe write held at 200 MB/s either way (window 8, ADR 0084).
- The baked AMI again, from the node request: 251 s. Fast Snapshot Restore on the AMI snapshot cut node boot
  from 85 s to 34 s and the start to 202 s, but costs $547.50 a month per AZ, so it is not used. Reading the
  hot files ahead at boot: 236 s, not separable from run-to-run spread. A torch.compile cache seeded from the
  image: compile 28.75 s to 1.32 s, start 221 s (window 9, ADR 0086).
- One warned Spot interruption on the only GPU node: no replacement within 35 minutes, because the old
  instance's Spot request held the 8 vCPU quota for 17 minutes after it was terminated and then the region
  had no Spot g6 capacity (ADR 0072).

### Known limitations

- One replica and a GPU Spot quota of one node, so a Spot interruption is an outage of tens of minutes.
- The SMS path of the alerts is unproven: the account is in the SNS SMS sandbox and `guard-status` cannot
  read its status with the operator role.
- The gitleaks pre-commit hook has to be installed by hand once per clone.
- The unwarned Spot drill was not run.
- Between windows the bootstrap stack bills about $0.06 a day (S3, Secrets Manager and the cached vLLM image
  in ECR); `mise run down` does not remove it. The wiki's Running it yourself page has the full teardown.
