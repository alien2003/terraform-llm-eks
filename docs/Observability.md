# Observability

What the cluster measures, where it shows up, and which numbers I look at first. Everything here lives only as
long as a window: Prometheus and Grafana keep no persistent volume (ADR 0044), so anything worth keeping is
exported to a file before `mise run down`.

## What collects what

kube-prometheus-stack runs Prometheus and Grafana on the system nodes. Prometheus selects every ServiceMonitor
and PodMonitor in the cluster, so a component only has to ship one to be scraped. The two sources that matter
for this project:

| Source | How it is scraped | What it gives |
| --- | --- | --- |
| vLLM | ServiceMonitor on the API port | Requests running and waiting, KV cache use, tokens, latency histograms |
| NVIDIA DCGM exporter | DaemonSet on the GPU nodes | Utilization, memory, power, temperature, clocks, XID errors |

Node exporter and kube-state-metrics come with the chart and cover the rest: disk, network and CPU per node,
and the state of every Kubernetes object. The node exporter is what showed, in window 7, where the image pull
spends its time ([Cold start](Cold-start.md)).

Grafana's admin password lives in Secrets Manager and reaches the cluster through External Secrets (ADR 0042).
Grafana keeps the Prometheus data source plugin it ships with (ADR 0069). Dashboards are provisioned from
ConfigMaps, so they come back identical with every cluster.

## The inference dashboard

`llm-eks / Inference`, one variable: the served model name.

| Panel | Query, in short | Why it is there |
| --- | --- | --- |
| Serving replicas | `count(vllm:num_requests_running)` | Zero means the model is asleep |
| Requests running | `vllm:num_requests_running` | Batch size the engine is actually running |
| Requests waiting | `vllm:num_requests_waiting` | The KEDA trigger; above zero means demand exceeds the batch |
| KV cache usage | `vllm:kv_cache_usage_perc` | Close to 100% means requests start queueing on memory |
| Token throughput | rate of `vllm:generation_tokens_total` | Output tokens per second, the benchmark's headline number |
| Time to first token | p50, p95, p99 of `vllm:time_to_first_token_seconds` | What a streaming client feels first |
| End to end request latency | p50, p95, p99 of `vllm:e2e_request_latency_seconds` | The whole request |
| Queue time | p95 of `vllm:request_queue_time_seconds` | Time spent waiting before the engine took the request |
| Finished requests by reason | rate of `vllm:request_success_total` by reason | Stop, length, abort or error |

![Inference dashboard during the FP8 runs of window 3](images/inference-fp8.png)

## The GPU dashboard

`llm-eks / GPU`, one variable: the DCGM exporter instance.

| Panel | Metric | Why it is there |
| --- | --- | --- |
| GPU utilisation | `DCGM_FI_DEV_GPU_UTIL` | Share of time a kernel was resident. Busy is not the same as efficient |
| Graphics engine active | `DCGM_FI_PROF_GR_ENGINE_ACTIVE` | A finer view of the same thing; compare the two |
| Framebuffer memory used | `DCGM_FI_DEV_FB_USED` | vLLM claims 90% of the card at start; this should be flat |
| Tensor pipe active | `DCGM_FI_PROF_PIPE_TENSOR_ACTIVE` | How much of the time the tensor cores did the work |
| Power draw | `DCGM_FI_DEV_POWER_USAGE` | The L4's limit is 72 W; at the limit the card is the bottleneck |
| GPU temperature | `DCGM_FI_DEV_GPU_TEMP` | |
| SM clock | `DCGM_FI_DEV_SM_CLOCK` | Drops under power or thermal limits |
| Last XID error code | `DCGM_FI_DEV_XID_ERRORS` | Driver-reported hardware and driver errors; "No data" is the good state |
| Memory copy utilisation | `DCGM_FI_DEV_MEM_COPY_UTIL` | |
| PCIe throughput | `DCGM_FI_PROF_PCIE_RX_BYTES` | Spikes while weights move onto the card |

![GPU dashboard during the FP8 runs of window 3](images/gpu-fp8.png)

## What I look at first

During a benchmark: requests waiting, token throughput and power draw. If requests are waiting and the card is
at its power limit, the card is the limit. In window 3 it sat at 100% utilization and 71 W of 72 W under FP8
at concurrency 32 ([Benchmarks](Benchmarks.md)).

During a cold start: nothing on these dashboards, because the pod does not exist yet. The phase timings come
from the timestamps the API server and the kubelet record on the pod, the node and the NodeClaim, and the node
exporter fills in what the disk and network were doing.

During a Spot drill: the probe's log, not Prometheus. The probe runs on a system node and survives the GPU
node going away; the scrape target it would be measuring does not ([Spot interruption](Spot-interruption.md)).

## Getting a picture out

`mise run screenshot <dashboard-uid> <output.png> [from] [to]` renders a dashboard to PNG through Grafana's
image renderer, with no browser. The two dashboard images on this page were taken that way, inside a window,
before `down` took Prometheus with it.
