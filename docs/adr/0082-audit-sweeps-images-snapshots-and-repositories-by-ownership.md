# 0082. The audit sweeps machine images, snapshots and repositories by ownership

Date: 2026-12-28

## Status

Accepted.

## Context

`mise run audit` finds orphans in two ways: explicit describes of everything that bills by the hour, and the
Resource Groups Tagging API for anything carrying the `Project` tag. Three resource types fall through both.

- A machine image and the EBS snapshot behind it. `CreateImage` tags them only when the call passes
  `--tag-specifications` for both resource types; a call without it leaves an untagged image and an
  untagged snapshot. Snapshot storage bills per GB-month of data.
- An ECR repository created outside Terraform. The cache repositories under `llm-eks-cache/` are created
  by the pull-through rules and are reported as a standing cost (ADR 0080). Any other repository bills per
  GB-month for its images and carries whatever tags its creator gave it.

None of the three bills by the hour, so the price-based checks never looked for them. The kill Lambda and the
sweeper terminate instances and nothing else, so nothing removes them either. A planned experiment builds
exactly these: a GPU AMI with the vLLM image preloaded, and a re-layered copy of the image in its own
repository. Both are meant to be deleted before `mise run down`, and the audit has to prove that they were.

## Decision

The audit lists, in both scanned regions:

- every machine image owned by the account (`describe-images --owners self`);
- every EBS snapshot owned by the account (`describe-snapshots --owner-ids self`);
- every ECR repository whose name does not start with `llm-eks-cache/`.

Each one is an orphan, whatever its tags say. No stack in this repository creates any of them, and the
account exists for this project only, so there is no legitimate owner to exclude.

IAM roles created by hand are not added. A role bills nothing, and an orphan check that cannot cost money
would only add noise to the verdict. The window plan that creates one deletes it and reads the deletion
back.

## Consequences

- A window that creates an image, a snapshot or a repository cannot end with `down`'s disarm until they are
  gone. That is the point: the disarm is gated on a clean audit (ADR 0052).
- If a future stack creates a repository or an image on purpose, it has to be added here as an expected
  resource, as the two bootstrap buckets are.
- Three more read-only calls per region. `ec2:DescribeImages`, `ec2:DescribeSnapshots` and
  `ecr:DescribeRepositories` are inside the operator's permissions.

## Sources

- https://docs.aws.amazon.com/AWSEC2/latest/APIReference/API_CreateImage.html (TagSpecifications: image and
  snapshot)
- https://docs.aws.amazon.com/AWSEC2/latest/APIReference/API_DescribeImages.html (Owners, `self`)
- https://docs.aws.amazon.com/AWSEC2/latest/APIReference/API_DescribeSnapshots.html (OwnerIds, `self`)
