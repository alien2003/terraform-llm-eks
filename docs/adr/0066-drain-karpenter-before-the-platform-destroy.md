# 0066. Drain Karpenter's nodes before the platform destroy

Date: 2026-12-01

## Status

Accepted. Amends the destroy step of ADR 0060 alongside ADR 0065.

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
