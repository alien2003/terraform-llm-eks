# 0068. The audit asks EKS whether a Pod Identity association is gone

Date: 2026-12-09

## Status

Accepted. Extends the stale-entry check in `scripts/audit.sh` from EC2 types to one EKS type.

## Context

Window 2, attempt 3 (2026-12-08) was ended by its own timer: at 14:27:58Z the kill Lambda terminated the two
system nodes, deleted the node group and the NAT gateway, and at 14:31:40Z the sweeper released the Elastic IP
and deleted the cluster. The next day `mise run down` destroyed what was left of `infra/cluster` and the
audit came back dirty with three orphans:

```text
FAIL  cluster-stack leftover  arn:aws:eks:us-east-1:<account>:podidentityassociation/llm-eks/a-l7uwnzpk1gihywkgj
FAIL  cluster-stack leftover  arn:aws:eks:us-east-1:<account>:podidentityassociation/llm-eks/a-ywwd2nggshwkpfj8z
FAIL  cluster-stack leftover  arn:aws:eks:us-east-1:<account>:podidentityassociation/llm-eks/a-cscwo2limhk86j3ls
```

A Pod Identity association lives inside its cluster. With no cluster, `DescribePodIdentityAssociation` on
each of the three answered `ResourceNotFoundException: No cluster found for name: llm-eks`, and
`list-clusters` was empty. The Resource Groups Tagging API still listed them a day later. The audit only
knew how to recognise a stale tagging entry for EC2 types, so anything from EKS that the tagging API returned
counted as live, and the timer could not be disarmed.

## Decision

`eks_resource_gone` handles ARNs of the form `podidentityassociation/<cluster>/<association-id>`. It calls
`eks describe-pod-identity-association` and treats the record as gone only on `ResourceNotFoundException`
(HTTP 404). That covers both a missing association and a missing cluster. Success, AccessDenied, throttling,
a server error, a malformed ARN and every other EKS type leave the record an orphan, as for EC2: a false
orphan costs a re-run, a false "gone" costs money. Both tag sweeps call `resource_gone`, which tries EC2 first
and then EKS. A stale entry is still printed as a WARN with its ARN.

Only this one EKS type is added, because it is the only one I have seen stuck. Add-ons and access entries
also live inside a cluster, but I have no evidence of them staying in the tagging API, so they stay orphans
until there is some.

## Verification

On 2026-12-09, `mise run audit` against the account as the first `down` left it: the three associations
moved from FAIL to WARN and the audit reported zero orphans. The second `down` then closed the window with
the same result. With `aws_ro` stubbed, the function returned "gone" only for a well-formed association ARN
with `ResourceNotFoundException`. An empty success, AccessDenied, throttling, an ARN with no association ID,
an empty cluster name and an add-on ARN all stayed orphans.

## Sources

- `DescribePodIdentityAssociation`, errors.
  https://docs.aws.amazon.com/eks/latest/APIReference/API_DescribePodIdentityAssociation.html
- `GetResources` may return resources that no longer exist.
  https://docs.aws.amazon.com/resourcegroupstagging/latest/APIReference/API_GetResources.html
- Evidence in the working notes: `materials/journal/w2c-down-2026-12-09.log`, `materials/costs/windows.md`
  (window 2, attempt 3).
