# 0066. Drain Karpenter's nodes before the platform destroy

Date: 2026-12-01

## Status

Accepted. Amends the destroy step of ADR 0060 alongside ADR 0065. Addendum 2026-12-09 below.

## Context

Window 1, attempt 6 (2026-11-30) served its first request, then scaled the inference Deployment to zero at
14:03:22Z and ran `mise run down` about a minute later.

The targeted destroy of `module.platform` failed after five minutes:

```text
Unable to uninstall Helm release llm-eks: uninstallation completed with 1 error(s): context deadline exceeded
```

`llm-eks` is the release that holds the EC2NodeClasses and NodePools. On delete they keep Karpenter's
termination finalizers until every node they launched is gone, and the GPU node was still draining. The
release's `timeout` was 300 s, which the Helm provider applies to each individual Kubernetes operation.
`down` did the right thing next: it refused to destroy the network under a platform that was still there,
and the audit held the window open. At 14:14Z the NodeClaims, NodePools and EC2NodeClasses were gone; a
second `down` destroyed the rest and closed the window at 14:31:33Z.

## Decision

Two changes, either of which would have been enough on that day:

- `window-down` runs `drain_karpenter_nodes` before the platform destroy: it deletes every NodeClaim and
  waits up to 10 minutes for none to remain. Deleting a NodeClaim starts Karpenter's termination workflow
  (cordon, drain, terminate the instance, remove the finalizer), the same path the Spot interruption
  handler uses, so the GPU node goes while the controller, the cluster and the NAT gateway are all still
  there. It is best effort: no kubectl, no kubeconfig or an unreachable API skips it, and a timeout is a
  warning.
- `helm_release.nodepools` gets `timeout = 900` instead of 300, as the backstop.

## Not changed

The GPU dashboard's `$node` variable reads `label_values(DCGM_FI_DEV_GPU_UTIL, instance)`, labelled
"exporter instance", and every panel filters on `instance`. In Prometheus that label is the exporter pod's
`ip:9400`, so the variable and the queries agree. The node name is there too, as the exporter's own
`hostname` label; showing it instead is a readability change, not a fix.

## Sources

- Helm provider 3.3.0, `helm_release.timeout`: "Time in seconds to wait for any individual kubernetes
  operation. Defaults to 300 seconds."
  https://registry.terraform.io/providers/hashicorp/helm/3.3.0/docs/resources/release
- Karpenter termination design and the interruption handler's direct NodeClaim delete.
  https://github.com/aws/karpenter-provider-aws/blob/main/designs/termination.md
  https://github.com/aws/karpenter-provider-aws/blob/main/pkg/controllers/interruption/utils.go
- Evidence in the working notes: `materials/journal/w1f-down-2026-11-30.log`, `w1f-down2-2026-11-30.log`,
  `materials/measurements/w1f-prom-dcgm.json`, `w1f-dcgm-metrics.txt`.

## Addendum, 2026-12-09: quiesce the workload before the NodeClaims go

Window 2, attempt 4 ran `down` with vLLM awake: KEDA's `minReplicaCount` was 1. The drain deleted the GPU
NodeClaim and the instance terminated at 15:14:12Z. The vLLM pod went Pending at once, and Karpenter did its
job and asked EC2 for a replacement GPU node. CloudTrail shows `CreateFleet` at 15:14:11, 15:17:21 and
15:20:30Z, each failing with `MaxSpotInstanceCountExceeded`. The 8 vCPU Spot quota was the only thing that
stopped a second GPU node from launching during the teardown. The platform destroy succeeded and the audit was
clean, so this cost nothing that day, but a larger quota would have made it a new node billed for the length
of the destroy.

`drain_karpenter_nodes` moves to `scripts/lib/drain.sh` and, before it deletes any NodeClaim:

- annotates every KEDA ScaledObject `autoscaling.keda.sh/paused-replicas: "0"`, which scales its target to 0
  and pauses autoscaling, and also scales the target Deployment to 0 directly, so the pod goes even if KEDA
  does not;
- sets `spec.limits.cpu` to `"0"` on every NodePool. Karpenter does not provision past a NodePool's limits, so
  a pod that turns up Pending later still gets no node. The destroy deletes the NodePools anyway.

Both are best effort, like the rest of the drain: an absent CRD is skipped, a failed patch is a warning.

`test/drain.sh` runs this function against a kind cluster with the real CRDs of the pinned Karpenter (1.14.1)
and KEDA (2.20.2) charts and the project's own nodepools and inference charts, vLLM at 1 replica and one
NodeClaim. It checks the annotation, `spec.replicas` 0, `limits.cpu` 0 on every NodePool, no NodeClaim left,
and that the NodeClaims were deleted after the rest. There are no controllers in kind, so it proves the
patches are accepted by the real schemas and sent in the right order, not Karpenter's reaction to them. With
the quiesce step removed, four of its checks fail.

Sources for the addendum:

- KEDA 2.22, pausing autoscaling (`autoscaling.keda.sh/paused-replicas`).
  https://keda.sh/docs/2.22/concepts/scaling-deployments/#pausing-autoscaling
- Karpenter NodePool CRD, `spec.limits`: "Limits define a set of bounds for provisioning capacity."
  https://github.com/aws/karpenter-provider-aws/blob/main/pkg/apis/crds/karpenter.sh_nodepools.yaml
- Evidence in the working notes: `materials/costs/windows.md` (window 2, attempt 4),
  `materials/journal/w2d-down-2026-12-09.log`.
