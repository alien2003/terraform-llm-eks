# 0070. Window-down forgets the objects of a cluster that is already gone

Date: 2026-12-11

## Status

Accepted. Adds a step to `scripts/window-down.sh` before the destroy of `infra/cluster`.

## Context

Window 2, attempt 3 (2026-12-08) was ended by its own timer. The kill Lambda deleted the node group and the
NAT gateway at 14:27:58Z, and the sweeper deleted the cluster at 14:31:40Z (ADR 0068 has the timeline). The
cluster state still held 160 addresses, 15 of them `helm_release` and `kubernetes_*` objects that lived
inside the cluster. Refreshing any of them means asking the cluster's API server, which no longer existed,
so `mise run down` could not destroy the AWS objects that were still billed or still listed. The next day I
pulled the state, ran `terraform state rm` on the 15 by hand, and only then could `down` finish.

A timer firing is the guardrails working, so this will happen again. The recovery should not depend on
somebody remembering the right `state rm` list.

## Decision

`forget_dead_cluster_objects`, in `scripts/lib/dead-cluster.sh`, runs before the destroy of `infra/cluster`
whenever its state is not empty:

- It asks EKS `DescribeCluster` for the cluster named by the stack's `cluster_name` output, or `llm-eks`
  when the output is missing. Only `ResourceNotFoundException` counts as gone. A cluster that answers,
  `AccessDenied`, throttling, or any other error leaves the state untouched, the same one-sided rule the
  audit uses for stale entries (ADR 0068).
- With the cluster gone, it removes every `helm_release`, `kubernetes_*` and `kubectl_*` address, resource
  or data source, at any module depth, matched on the resource type rather than the name. AWS objects stay
  in state and the destroy removes them or finds them already deleted.
- It prints the state serial before the removal. The state bucket is versioned, so that version is the
  backup; no copy of the state is written to disk, where it would need its own secret scanning.
- It skips the kubectl drain, since there are no nodes to drain.
- If the state cannot be read or `state rm` fails, the stack is not destroyed and counts as a failed
  destroy. The audit then decides, as before, and the timer stays armed if anything is left.

`test/dead-cluster.sh` runs it against stubbed `aws_ro` and `terraform` with the attempt-3 shape of state:
cluster gone, cluster present, AccessDenied, throttling, a second run with nothing left, unreadable state,
and a failing `state rm`. It runs in `mise run lint` and in the CI job `window script units` (named
`window-down units` until ADR 0072). A version that matched on names instead of types fails the first
case, because the fixture has AWS objects whose names contain `kubernetes` and `helm_release`.

## Consequences

- After a kill, `mise run down` is one command again.
- An object that Terraform forgets this way is not destroyed by Terraform. That is correct only because it
  lived inside the cluster: deleting the cluster deleted it. The type list is therefore the whole safety
  argument, and it is kept to the three providers that only talk to a Kubernetes API.
- No cloud test. The first real run will be the next time a timer ends a window.

Sources: [DescribeCluster errors](https://docs.aws.amazon.com/eks/latest/APIReference/API_DescribeCluster.html),
[terraform state rm](https://developer.hashicorp.com/terraform/cli/commands/state/rm).
