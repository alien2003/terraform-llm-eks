# 0084. A baked GPU AMI as an opt-in, and no split image

Date: 2026-12-28

## Status

Accepted.

## Context

Window 7 left the cold start at 347 s from NodeClaim to pod Ready on a g6.2xlarge with SOCI
parallel pull: 82 s to node Ready, 4 s to scheduling, 132 s of image pull and start, 129 s of
load, compile and warm-up (ADR 0081). The pull is the one phase the model does not set. Of the
image's 8.63 GB, one layer is 4.63 GB, so parallel pull has one large unpack to wait for.

Window 8 (2026-12-28) tried two ways around that pull, one GPU wake each.

B splits the large layer. A stdlib re-layering script cut layer 17 into 8 layers on an m7i.large
builder: 96,942 entries, 32 layers become 39, whiteouts and hardlink groups kept whole, every
entry checked against the source. The compressed parts are 0.32 to 1.03 GB. The image was pushed
to a temporary ECR repository and the Deployment pointed at it, SOCI on, RAID0 on, as in window 7.

A bakes the image into the AMI. A second m7i.large booted the EKS optimized AL2023 NVIDIA AMI
(v20260903), pulled the cached vLLM image into containerd's `k8s.io` namespace, labelled it
managed, and powered off; CreateImage made the AMI from its root. The GPU class selected the AMI
by id with `amiFamily: AL2023`. RAID0 had to go: `setup-local-disks` copies `/var/lib/containerd`
onto the array before it bind mounts it, so the baked image would cost a 27 GB copy at boot. With
RAID0 gone FastImagePull goes too, since SOCI does not see an image overlayfs unpacked. The
120 GiB gp3 root was created from the AMI snapshot with `volumeInitializationRate: 300` and
`throughput: 500`, so the snapshot blocks arrive at 300 MiB/s rather than lazily from S3.

## Measurements

NodeClaim to pod Ready, one wake each:

| phase | window 7, SOCI | B, split image, SOCI | A, baked AMI |
| --- | --- | --- | --- |
| instance | g6.2xlarge | g6.xlarge | g6.2xlarge |
| NodeClaim to node Ready | 82 s | 72 s | 96 s |
| node Ready to scheduled | 4 s | 7 s | 13 s |
| image pull and start | 132 s | 143 s | 3 s |
| load, compile, warm-up | 129 s | 137 s | 148 s |
| total | 347 s | 359 s | **260 s** |

- B: kubelet pulled 8,598,934,959 bytes in 141.4 s. The node took 105 MB/s from the network in its
  first minute, then wrote to the NVMe array at a flat 200 MB/s for two minutes with 2 of 4 vCPU in
  iowait. Window 7 hit the same 200 MB/s. Splitting the layer let more unpacks run at once, and
  the disk was already the limit, so nothing changed. Spot gave B a g6.xlarge rather than the
  g6.2xlarge of window 7, and one wake cannot separate that from the split.
- A: kubelet logged `Container image ... already present on machine` and the container started
  3 s after scheduling. Node Ready took 14 s longer, a larger root from a snapshot. Model loading
  took 14.8 s against 23.6 s on B; torch.compile and warm-up were within 5 s of B. The whole
  load phase was 19 s longer than window 7, inside what one wake can tell apart.
- A saves 87 s against window 7, above the 30 s this window set for changing the chart.

Bake: the pull on the builder took 280 s, containerd held 27 GB, the snapshot is 35,150,888,960
bytes (32.7 GiB) of a 60 GiB volume, and the AMI was available 32 min after CreateImage. B's
re-layering took 400 s on the builder plus the push.

## Decision

- No split image. The re-layering script stays out of the repository.
- The baked AMI becomes an opt-in, off by default: `gpu_baked_ami_id` and `gpu_baked_snapshot_id`
  in the cluster stack, `gpu.bakedAmi.id` and `gpu.bakedAmi.snapshotID` in the nodepools chart. Set,
  the GPU class selects the AMI by id with `amiFamily: AL2023`, drops `instanceStorePolicy` and the
  FastImagePull user data, sizes the root at 120Gi, and creates it from the snapshot at 300 MiB/s
  initialization and 500 MiB/s throughput. The chart fails the render if the AMI is set without
  the snapshot.
- Baking is not automated yet. The AMI exists only while a window keeps it: the next step is a
  bake run inside `mise run up`, behind the same variable, that builds the AMI from the image
  digest the chart pins and that `mise run down` deregisters. The audit already fails on any
  owned image or snapshot (ADR 0082), so an AMI left behind cannot go unnoticed.

## Consequences

- A cold start from a baked AMI is about 260 s, and the image digest is fixed at bake time: a new
  vLLM tag means a new AMI. The Deployment must reference the same digest, or kubelet pulls.
- Each GPU boot pays volume initialization for the snapshot, $0.0036 per GB at 201 to 300 MiB/s,
  about $0.12 for 32.7 GiB, and gp3 throughput above the 125 MiB/s baseline. Keeping the AMI costs
  $0.05 per GB-month of snapshot, about $1.64 a month.
- Without RAID0 the root gp3 carries the image and the weights stream, so a copy loader would read
  through gp3 again (ADR 0075). The stream loader this stack uses does not stage weights on disk.
- Results are one wake per variant. The ranking is clear, the exact seconds are not.

## Sources

- https://karpenter.sh/docs/concepts/nodeclasses/ (amiSelectorTerms id, amiFamily,
  blockDeviceMappings volumeInitializationRate and snapshotID)
- https://github.com/awslabs/amazon-eks-ami/blob/main/templates/al2023/runtime/bin/setup-local-disks
- https://docs.aws.amazon.com/ebs/latest/userguide/initalize-volume.html
- https://aws.amazon.com/ebs/pricing/
