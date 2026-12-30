# 0085. A torch.compile cache seeded from the image

Date: 2026-12-29

## Status

Accepted, 2026-12-29, after window 9: compile 28.75 s to 1.32 s, engine init 41.07 s to 11.41 s, the seed
copy 15 s, wake to pod Ready 257 s to 230 s. Numbers and the decision to keep it opt-in: ADR 0086.
The init container that copied the cache was replaced by links made in the vLLM container: ADR 0087.

## Context

On every cold start vLLM compiles the model with torch.compile before it can serve. Window 8 logged
`torch.compile took 29.38 s in total` on the baked AMI and 28.40 s on the split image, about a third of
the 148 s between container start and pod Ready (ADR 0084). The compile lands in
`$VLLM_CACHE_ROOT/torch_compile_cache`, and in all three windows that logged it the cache directory hash
was the same, `afaa623434`, because model, config, torch build and GPU model did not change.

vLLM documents that directory as safe to copy between machines or bake into a container image, and
recompiles when the cache does not match: the cache key covers the configs, the PyTorch configs and the
model's forward code. Inductor and Triton artifacts sit under the same directory.
https://docs.vllm.ai/en/stable/design/torch_compile/ and
https://docs.vllm.ai/en/stable/configuration/optimization/

Two constraints shape where the cache can live:

- The Deployment mounts an emptyDir at the vLLM user's home, so that the container can run with a
  read-only root filesystem. A cache baked into the image under `~/.cache/vllm` would be hidden by it.
- The inference namespace enforces the baseline Pod Security Standard, which forbids hostPath volumes,
  so a cache on the node's disk cannot be mounted either.

## Decision

The cache travels inside the vLLM image, at a path outside the home directory, and an init container
copies it into `VLLM_CACHE_ROOT` before vLLM starts:

- chart value `compileCache.seedPath`, Terraform variable `vllm_compile_cache_seed_path`, both empty by
  default; empty renders exactly what the chart rendered before
- the init container runs from the vLLM image itself, which is already on the node, with a read-only
  root filesystem and only the home volume mounted
- a missing seed directory is logged and the pod starts as before; a seed that does not match is
  recompiled by vLLM, so a stale cache costs the copy and nothing else

Tying the cache to the image digest is deliberate: a new vLLM version, a new model or a changed
compilation config means a new image anyway, and the cache key would miss on the old one.

## Consequences

- An image with a seed is built per model and config: the compile has to run once on the target GPU
  model to produce it. Window 9 takes it from a running pod and adds it as one extra layer.
- The copy runs on every cold start. Its cost is the cache size over the node's disk speed, measured in
  window 9 next to the compile time it replaces.
