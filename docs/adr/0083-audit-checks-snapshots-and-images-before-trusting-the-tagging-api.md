# 0083. The audit checks snapshots and images before trusting the tagging API

Date: 2026-12-28

## Status

Accepted.

## Context

The audit reads the Resource Groups Tagging API for anything carrying the `Project` tag. That API keeps
listing resources for a while after they are deleted, so an EC2 hit is checked against the service's own
describe call before it counts (ADR 0060). The check knew volumes, security groups, network interfaces,
subnets, VPCs, route tables, network ACLs, launch templates, endpoints, internet gateways, Elastic IPs,
instances, fleets and Spot requests. It did not know snapshots or machine images. Any other type stays an
orphan, by design: a false orphan costs a re-run, a false "gone" costs money.

Window 8 (2026-12-28) created a GPU AMI with a tagged root snapshot and deleted both before `mise run
down`. Twenty minutes after the delete, `describe-snapshots` answered `InvalidSnapshot.NotFound` and the
ownership sweep from ADR 0082 found no snapshot, but the tagging API still listed the snapshot's ARN with
`Stack=cluster`. The audit reported it as a cluster-stack leftover, `down` left the window timer armed, and
the window could not close.

## Decision

`ec2_resource_gone` learns two more types:

- `snapshot`: `describe-snapshots --snapshot-ids`. Gone only on an error code ending in `.NotFound`, like
  the other table entries.
- `image`: `describe-images --image-ids`. EC2 answers a describe of a deregistered image with an empty list
  rather than an error, so an empty answer or the state `deregistered` counts as gone, as does
  `InvalidAMIID.NotFound` or `InvalidAMIID.Unavailable`. Anything else leaves it an orphan.

A live image or snapshot is still caught by the ownership sweep, which does not depend on tags.

## Consequences

- A snapshot or image deleted inside a window shows up as `WARN stale tagging entry` until the tagging API
  drops it, and no longer holds the timer.
- The one-sided rule is unchanged: success with a live state, AccessDenied, throttling or any other error
  leaves the resource an orphan.

## Sources

- https://docs.aws.amazon.com/resourcegroupstagging/latest/APIReference/API_GetResources.html
- https://docs.aws.amazon.com/AWSEC2/latest/APIReference/API_DescribeSnapshots.html
- https://docs.aws.amazon.com/AWSEC2/latest/APIReference/API_DescribeImages.html
