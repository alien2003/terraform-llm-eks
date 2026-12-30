# 0087. Small cuts in the cold start after window 9

Date: 2026-12-30

## Status

Accepted in part after window 10. Kept: the 2 s startup probe (default), the linked compile cache, the kubelet
status frequency (opt-in). Fixed and not yet measured on a GPU: the registry cache (opt-in). Removed: the engine
start method, which does nothing on a GPU.

## Context

Window 9 left the baked AMI at 230 to 257 s from wake to pod Ready (ADR 0086). The large items are done:
the image is on the disk, the weights stream from S3, the compile cache can be seeded. What is left are
several gaps of a few seconds each that the logs of windows 8 and 9 show, and no single one of them is
worth a window. This record collects them, one section per cut, each shipped as its own change.

## Where the 84 s before the weight load go

From container start to the first weight read the six runs of windows 8 and 9 took 68 to 93 s. Split at the
lines vLLM logs (1 s resolution, pod and log captures of each run):

| Segment | w8 A | w8 split (NVMe) | w9 wakes 1 to 4 |
| --- | --- | --- | --- |
| Start to first log line | 29 | 19 | 30 to 39 |
| To `Resolved architecture` | 21 | 18 | 20 to 21 |
| To the platform's IR op line | 9 | 6 | 7 to 9 |
| To EngineCore's first line | 23 | 23 | 22 to 23 |
| To the first weight read | 2 | 2 | 2 to 3 |

To see inside the segments without a GPU, I unpacked the same image digest locally and ran it with NVML
faked as one L4 and vLLM's log at DEBUG with millisecond timestamps, until the worker asked for a device:

- The first segment is imports. Warm, they took 22.4 s on four local vCPU; by own time torch 8.6 s,
  transformers 4.1 s, vLLM 3.7 s, the OpenAI SDK 2.8 s. It is the only segment the disk moves (19 s on NVMe).
- The second is almost all one step. With an empty `$VLLM_CACHE_ROOT/modelinfos`, vLLM inspects the model
  class in a new Python process, which imports vLLM and the model's module again: 26.3 s locally, against
  0.002 s when the cache file is there. The segment does not move with the disk because the files are already
  in the page cache; it is CPU.
- The fourth includes the tokenizer and the renderer, 2.2 s, and then the engine process. `vllm serve` sets
  `VLLM_WORKER_MULTIPROC_METHOD=spawn` when the variable is unset, so the EngineCore process starts a fresh
  interpreter and imports everything a third time before its first line. The line that says so is DEBUG.
- With the model on a local path, loading the config, the generation config and the tokenizer made no DNS
  lookup and no connection. `HF_HUB_OFFLINE` would change nothing here, so it is not set.

## The model registry cache

vLLM keeps the inspection result in `$VLLM_CACHE_ROOT/modelinfos/<module>-<class>.json`, keyed by a hash of
the model's source file, and reads it instead of spawning when the hash matches. The home volume is an empty
emptyDir on every cold start, so the file never survived.

`vllm_model_info_cache`, false by default, ships the file for `Qwen2ForCausalLM` in the chart, as vLLM
wrote it in the image itself, in a ConfigMap. Locally: 0.0017 s from a read-only copy; with a wrong hash vLLM
logged `Error saving model info cache`, ran the subprocess (29.2 s) and went on, which is today's behaviour. A
new image needs a new file; the old one would be ignored, not trusted.

The first version mounted the ConfigMap read-only at `$VLLM_CACHE_ROOT/modelinfos`. In window 10 the pod
never started: `PermissionError: [Errno 13] Permission denied: '/home/vllm/.cache/vllm/assets'`, four
restarts. A mount point inside the home emptyDir makes the runtime create the missing parents, `.cache` and
`.cache/vllm`, owned by root, and vLLM runs as 65532. The local test had mounted into a directory that already
existed, and the kind suite never started a process in that pod. The same layout under podman reproduces it.

Now the ConfigMap is mounted at `/etc/vllm-modelinfos`, outside the home volume, and the start shell copies
the files into `$VLLM_CACHE_ROOT/modelinfos` before it execs `vllm serve`; the copies are writable, so a stale
file is replaced as on any start. The suite runs the rendered pod spec on the kind system node as 65532 with a
stand-in `vllm` that creates `assets` and reads the copy. The cut itself is not measured on a GPU yet: window
10 ran with it off after the crash, and the registry segment stayed at 17.0 s (g6.2xlarge) and 20.5 to 20.8 s
(g6.xlarge).

## The engine process started with fork

`vllm serve` sets `VLLM_WORKER_MULTIPROC_METHOD=spawn` when it is unset, and vLLM's design notes say why:
spawn is the most compatible, fork is the fastest but breaks with dependencies that use threads, and vLLM
itself forces spawn, with a warning, if CUDA was initialized before the engine starts.
<https://docs.vllm.ai/en/stable/design/multiprocessing/>

`vllm_engine_start_method`, empty by default, sets the variable. Locally, with fork and the registry cache,
the time from the renderer's line to EngineCore's first line went from 14.4 s to 8.7 s, and the handshake
that spawn reached 64 s after the renderer came within the same 8.7 s. That run had no GPU: NVML was a stand-in
that answered as an L4, and CUDA itself never initialized.

Window 10 measured it on a g6.xlarge (wake B). vLLM overrode the variable before the engine started:

```text
WARNING [system_utils.py:157] We must use the `spawn` multiprocessing start method. Overriding
VLLM_WORKER_MULTIPROC_METHOD to 'spawn'. [...] Reasons: CUDA is initialized
```

On a real GPU the API server process has initialized CUDA by then, so fork is never used and the segment
stayed at 22.7 s (22.0 to 23.4 s in the other wakes of windows 8 to 10). The option changed nothing on the
only hardware this project runs on, so it was removed again. The second import stays until vLLM starts the
engine before it touches CUDA, which is not a setting.

## The startup probe

The startup probe ran every 10 s with 90 failures allowed, a 900 s budget. vLLM starts answering
`/health` at an arbitrary moment, so the pod waited for the next probe: the time from `Application
startup complete` in the vLLM log to pod Ready was 7, 7, 5, 11, 2 and 4 s in the six runs of windows 8
and 9.

The probe now runs every 2 s and allows 450 failures, the same 900 s. The readiness probe is not changed:
Kubernetes documents that while a container is not Ready the kubelet may run the readiness probe outside
its period to make the pod Ready sooner.
<https://kubernetes.io/docs/concepts/workloads/pods/probes/>

A probe every 2 s is one HTTP request to an endpoint that does no work, for the first two or three
minutes of the pod's life.

## The kubelet status frequency on GPU nodes

The pod cannot be scheduled until `nvidia.com/gpu` is on the node, and Karpenter marks the NodeClaim
Initialized at the same moment. From node Ready to pod scheduled took 13, 6, 7, 21 and 6 s in window 8's
baked run and window 9's four wakes. In that gap the device plugin's pod starts, pulls its 55 MB image from
nvcr.io, registers with the kubelet, and the kubelet reports the new capacity.

The kubelet computes node status every `nodeStatusUpdateFrequency`, 10 s by default, and posts it when it
changed. A capacity that appears just after one computation waits up to 10 s for the next. Once the update
frequency is set explicitly, `nodeStatusReportFrequency` defaults to the same value instead of 5 minutes,
so an unchanged status would be posted every few seconds too; the chart pins it at 5 minutes.
<https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/>

`gpu_node_status_update_frequency`, empty by default, writes both fields into a NodeConfig in the GPU
class's userData, which Karpenter merges with its own. It applies to the alias and the baked AMI. It is
opt-in until a window shows the gap shrink and the node stays healthy.

The device plugin's image is not mirrored anywhere this stack can cache it: it is published on nvcr.io
only, which the ECR pull-through cache does not support. Pre-pulling it into the baked AMI is the other
half of this gap and is left to the bake.

## The compile cache, linked instead of copied

ADR 0085 seeded the compile cache with an init container that copied it into `VLLM_CACHE_ROOT`. In
window 9's wake 4 the init container ran from 13:37:40 to 13:37:44 and the vLLM container started two
seconds later; it copied 42,196 KiB, of which vLLM then read one AOT artifact. Each start paid for a second
container and for reading every file of the seed from a lazily restored disk. ADR 0086's 15 s for the
seed runs from pod scheduled to the init container's end and so includes the first container start from the
image, which the vLLM container paid without a seed too: 12 s in wake 1.

The init container is gone. With `compileCache.seedPath` set, the vLLM container runs a short POSIX shell
in place of the image's entrypoint: it links every file of the seed into `VLLM_CACHE_ROOT` with `cp -R -s`,
writes a marker so that a restart in the same pod does nothing, and `exec`s `vllm serve` with the chart's
arguments unchanged. Nothing is copied; vLLM reads the artifact it needs through the link.

Links into a read-only image are safe because of how vLLM 0.28.0 writes, read in
`vllm/compilation/decorators.py` of the image: a loaded AOT artifact is not saved again, and a new one is
written to a temporary file and moved over the old path with `os.replace`, which replaces a link instead of
writing through it, inside a `try` that only logs a failure. New cache entries go into the directories,
which are real. The script was run in the image's own root filesystem, `dash` and GNU coreutils 9.4: one
file linked, the arguments reached `vllm serve`, and a second run linked nothing.

## What window 10 measured

Window 10, 2026-12-30, ran three wakes. Wake 0 ran on the default path (alias AMI, image pulled through the
ECR cache), with vLLM logging at DEBUG with millisecond timestamps. Wake A ran on the baked AMI with the linked
compile cache, the device plugin image in the AMI, the 2 s probe and the 2 s kubelet status. Wake B was wake A
plus fork. The registry cache was on for the first try of wake 0, crashed it (see above), and was off for the
rest.

| Phase (s) | w9 wake 4 | w10 wake 0 | w10 wake A | w10 wake B |
| --- | --- | --- | --- | --- |
| Instance type | g6.2xlarge | g6.2xlarge | g6.xlarge | g6.xlarge |
| NodeClaim to node Ready | 75 | 66 | 87 | 80 |
| Node Ready to pod scheduled | 6 | 28 | 5 | 3 |
| Seed init container | 15 | none | none (links) | none (links) |
| Image pull and start | 2 | 140 | 12 | 13 |
| Container start to weight load | 93 | 66 | 92 | 96 |
| Weight load | 14 | 14 | 21 | 17 |
| torch.compile | 1.3 | 28.3 | 1.5 | 1.5 |
| Server up to pod Ready | 4 | 0.8 | 2.3 | 2.1 |
| NodeClaim to pod Ready | 221 | 353 | 231 | 224 |

What holds:

- The kubelet NodeConfig reached the node: `configz` showed `nodeStatusUpdateFrequency: 2s`,
  `nodeStatusReportFrequency: 5m0s`.
- With the device plugin image already in containerd ("already present on machine"), Node Ready to scheduled
  took 5 and 3 s; in wake 0 it took 28 s. The pull from nvcr.io is only 2.7 s of that. Most of the gap is the
  DaemonSet pod starting 18 s after the node turned Ready.
- The linked seed removed the init container: compile 1.5 s, and the container started 12 to 13 s after
  scheduling, the shell included, against 15 + 2 s in window 9.
- With the probe every 2 s, the pod turned Ready 0.8 to 2.3 s after `Starting vLLM server`.
- Fork: no effect, removed (section above).
- The registry cache: not measured on a GPU. Fixed after the window.

What does not hold: wakes A and B against window 9. Karpenter took g6.xlarge for both, the cheaper Spot pool
that hour. On its 4 vCPU the imports took 36.8 and 41.8 s, against 30 to 39 s on g6.2xlarge, and the weight
load took 17 to 21 s against 13 to 14 s. That eats the 10 to 15 s the cuts saved. The DEBUG profile of wake 0
splits the 66 s before the weight load into:

- 2.9 s to the first log line;
- 32.8 s to `Resolved architecture`: imports, then the registry subprocess, 17.0 s;
- 5.4 s of the rest of the config;
- 0.5 s for the tokenizer;
- 21.9 s until EngineCore's first line: the spawn and its second import;
- 2.5 s of worker start.

## Consequences

- Fork does not apply on a GPU: vLLM forces spawn once CUDA is initialized (window 10, wake B). The option
  was removed; the fourth segment, about 22 s, stays.
- The registry cache is still expected to take about 17 s on a g6.2xlarge, the subprocess wake 0 logged. It
  needs one wake to confirm, now that it starts.
- The linked compile cache and the device plugin image in the AMI hold; together with the probe they took
  about 20 s out of the steps around vLLM in wakes A and B.
- Comparisons across windows have to pin the instance type. Both whitelisted types share the pool;
  `gpu_instance_types` narrowed to one type does it without a code change.
- What is left before the weight load on a g6.2xlarge: about 30 s of imports, 22 s of spawn and second import,
  and 5 to 9 s of config. Only the imports respond to faster storage; the spawn needs a change in vLLM.
