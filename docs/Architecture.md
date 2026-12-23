# Architecture

What runs where, and why it is split the way it is. The exact variables and commands are in each stack's
README; this page is the map that connects them, with the decision record behind each part.

## Three stacks, three lifetimes

```text
infra/guardrails        applied once, destroyed last           local state
infra/bootstrap         outlives every window                  local state
infra/cluster           created and destroyed in each window   S3 backend
  platform/             child module, applied in a second pass same state as the cluster
```

Guardrails holds what protects the account: the operator role and its permission boundary, the budget and
its automatic action, the anomaly monitor, the billing alarm, the kill Lambda, the always-on sweeper and the
schedule group for window timers. It goes in before anything else and comes out after everything else.
It is described on its own in the README, because it is the part of the design I care about most.

Bootstrap holds what has to survive a window: the Terraform state bucket for the cluster stack, the weights
bucket with the model checkpoints, the ECR pull-through cache rules and the secret behind the Docker Hub one.
Nothing in it bills by the hour.

The cluster stack is everything that does bill by the hour, so it exists only between `mise run up` and
`mise run down`. Values cross from bootstrap to cluster through SSM parameters rather than remote state.

ADR 0003 explains the split, ADR 0004 and ADR 0021 the state backends, ADR 0022 the SSM handoff.

## Network

One VPC across three Availability Zones, chosen by where the GPU types are actually offered and then
pinned (ADR 0034). Private subnets for every node, public subnets only for the NAT gateway.

There is one NAT gateway, not one per zone, and an S3 gateway endpoint on every private route table. No
interface endpoints. The gateway endpoint is free and carries the two large flows this cluster has: model
weights from the weights bucket, and image layers from ECR, whose layers are served from S3. Interface
endpoints bill per hour per zone for the whole window, which costs more than the NAT traffic they would
save here (ADR 0030).

The Kubernetes API endpoint is public, narrowed to the CIDRs in `endpoint_public_access_cidrs`. A private
endpoint would need a bastion or an interface endpoint, and both bill for the whole window.

## The cluster

EKS on Kubernetes 1.35 (ADR 0032). Pods get AWS credentials through EKS Pod Identity, not IRSA (ADR 0031,
ADR 0041). Secrets keep the default envelope encryption (ADR 0036).

Two kinds of nodes:

| Nodes | Where they come from | Market | Types |
| --- | --- | --- | --- |
| System | EKS managed node group, two nodes | On demand | t3.medium, m7i.large |
| General | Karpenter NodePool `llm-eks-general` | Spot or on demand | t3.medium, m7i.large |
| GPU | Karpenter NodePool `llm-eks-gpu` | Spot only | g6.xlarge, g6.2xlarge |

The system node group carries Karpenter, CoreDNS and the monitoring stack. It is on demand because the thing
that replaces lost Spot nodes cannot itself run on a lost Spot node (ADR 0035).

The GPU pool is Spot only. The permission boundary denies an on-demand launch of a GPU type outright, and the
NodePool says the same thing so that Karpenter never asks (ADR 0011, ADR 0043). GPU nodes carry a
`nvidia.com/gpu` NoSchedule taint, consolidate only when empty, two minutes after the last pod leaves, and
are disrupted one at a time. Every instance, volume and network interface Karpenter launches gets the
project tags, because an untagged node is invisible to the sweeper and to `mise run audit`.

GPU nodes put containerd, kubelet and the snapshotter on a RAID0 array built from the instance's local NVMe
(ADR 0075). The gp3 root is sized for the OS and logs only (ADR 0079).

## The model

vLLM's OpenAI-compatible server, as a plain Deployment with one GPU, not KServe (ADR 0045). The served model
is Qwen/Qwen2.5-7B-Instruct, from a pre-quantized FP8 checkpoint (ADR 0077) that vLLM streams straight from
the weights bucket over the S3 gateway endpoint, with no copy to disk first (ADR 0076, ADR 0078).

The image comes through the ECR pull-through cache rather than from Docker Hub, so a window does not depend
on Docker Hub's anonymous pull limit (ADR 0080). SOCI parallel pull is available behind a switch and off by
default; it was measured once and did not shorten a cold start (ADR 0081).

## Scale to zero

KEDA owns the replica count. A ScaledObject with `minReplicaCount: 0` watches
`vllm:num_requests_waiting` in Prometheus. With no replica there is no GPU pod, so Karpenter removes the
GPU node two minutes later and the cluster bills only for the system nodes, the control plane and the NAT
gateway (ADR 0046).

Waking up is the slow direction. A request cannot wait for a GPU node to boot and a model to load, and the
HTTP add-on that would hold it sits in the request path of every measurement this project takes, so it is
not installed. Inside a window the deployment is scaled up on purpose before the work that needs it. How long
that takes, and what has been done about it, is in the README's cold start section.

## Observability

kube-prometheus-stack for Prometheus and Grafana, the NVIDIA DCGM exporter for GPU metrics, and vLLM's own
metrics through a ServiceMonitor. Grafana's admin password comes from Secrets Manager through External
Secrets (ADR 0042). Nothing keeps a persistent volume: the dashboards are provisioned from ConfigMaps and the
metrics only need to live as long as the window (ADR 0044).

## Pinned versions

Every version is pinned, the toolchain through mise (ADR 0001). The charts the platform layer installs:

| Chart | Version |
| --- | --- |
| karpenter | 1.14.1 |
| keda | 2.20.2 |
| kube-prometheus-stack | 90.0.0 |
| nvidia-device-plugin | 0.20.0 |
| dcgm-exporter | 4.8.3 |
| external-secrets | 2.10.0 |

The vLLM image is `vllm/vllm-openai` v0.28.0, pinned by digest to its amd64 manifest. Helm is 3, not 4
(ADR 0002).
