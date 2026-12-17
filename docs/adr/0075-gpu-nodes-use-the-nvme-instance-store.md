# 0075. GPU nodes put kubelet and containerd on the NVMe instance store

Date: 2026-12-17

## Status

Accepted. Adds `gpu_instance_store_policy` (default `RAID0`) to the platform layer and
`instanceStorePolicy` to the GPU EC2NodeClass. Measured in window 5, 2026-12-17; see the end.

## Context

Every cold start so far read its bytes from the GPU node's gp3 root volume, which is created with no
`throughput` or `iops`, so it runs at the gp3 baseline of 3,000 IOPS and 125 MiB/s. Three phases of the
window 2 cold start (611 s from wake to Ready) sit on that disk:

- the init container's `aws s3 sync` of the weights: 133 s;
- the vLLM image pull and unpack: 177 s (the image is 8,634,307,051 bytes compressed; window 1 recorded
  "Successfully pulled ... in 3m16.044s");
- vLLM reading the four safetensors shards: "Loading weights took 111.52 seconds" for 15,231,271,888 bytes,
  about 137 MB/s, which is the gp3 baseline and not the GPU, the CPU or the network.

Both GPU types in the whitelist ship a local NVMe disk that the node was not using: g6.xlarge has
1 x 250 GB NVMe SSD and g6.2xlarge 1 x 450 GB NVMe SSD, both listed at 40,625 / 20,000 random 4 KiB
read / write IOPS. AWS publishes no MB/s figure for them.

Karpenter 1.14.1 has one switch for this. The EC2NodeClass field `instanceStorePolicy` accepts exactly one
value, `RAID0` (CRD `enum: - RAID0`). On AL2023 Karpenter writes
`config.Spec.Instance.LocalStorage.Strategy = LocalStorageRAID0` into the generated NodeConfig
(`pkg/providers/amifamily/bootstrap/nodeadm.go`), and nodeadm runs `setup-local-disks` before containerd
and kubelet start. In the AMI release this project pins (`al2023@v20260903`) that script builds an md
RAID0 from every `NVMe_Instance_Storage_*` device, formats it XFS, mounts it at `/mnt/k8s-disks/0` and
bind-mounts `/var/lib/kubelet`, `/var/lib/containerd` and `/var/log/pods` onto it. A pod's emptyDir lives
under `/var/lib/kubelet/pods`, so the weights volume and the image store both move. Karpenter also reports
the node's ephemeral-storage as the instance store's total size when the policy is set
(`pkg/providers/instancetype/types.go`, `ephemeralStorage`).

## Decision

The GPU EC2NodeClass sets `instanceStorePolicy: RAID0`, through a platform variable whose only other
accepted value is the empty string. The general NodeClass does not change: its types carry no instance
store and nothing on them reads gigabytes.

The 120 GiB gp3 root stays as it is. It now holds the OS and logs, and could be much smaller, but how small
is a `df` on a real node, not a guess. Window 5 recorded it, and ADR 0079 sizes the root from it.

## Boundary and money

Nothing in the operator permission boundary is in the way. Instance store volumes are not EBS volumes:
they attach automatically on NVMe instance types, the launch template gains no block device mapping for
them, and the `volume` resource of `ec2:RunInstances` and `ec2:CreateFleet` with its `ec2:VolumeType`,
`ec2:VolumeSize` and `ec2:VolumeIops` keys describes the gp3 root only. The boundary's three volume Denies
bind `ec2:CreateVolume` and `ec2:ModifyVolume`, which nothing here calls. The instance whitelist and the
Spot-only rule are untouched. The instance store is included in the instance price.

## Consequences

- Expected, not yet measured: the model load and the init copy stop being capped at 125 MiB/s, and the image
  unpack writes to local NVMe. Window 5 measures each phase against the window 2 table.
- The data on the array is gone when the instance stops or terminates. A GPU node is never reused, so
  nothing is lost that would have survived anyway.
- If a future GPU type has no instance store, Karpenter falls back to the root volume's size for
  ephemeral-storage; the pod asks for 30Gi, which still fits in 120 GiB.
- `test/drain.sh` applies the GPU class against the real Karpenter 1.14.1 CRDs on kind and checks that the
  stored object carries `RAID0` and that a value outside the enum is refused.

## Measured in window 5

Window 5 changed the instance store, the loader and the weights together, in one second `up`, so a phase
can be attributed to one change only where the others cannot touch it. Both nodes were g6.2xlarge Spot.

| | no policy, gp3 root | RAID0 |
| --- | --- | --- |
| ephemeral-storage capacity | 125,751,276 Ki (the root) | 439,106,048 Ki (the array) |
| what is on `/dev/md127`, 418.7 GiB | no array | `/var/lib/containerd`, `/var/lib/kubelet`, `/var/log/pods`, `/var/lib/soci-snapshotter-grpc` |
| root used | 40.8 GiB | 6.4 GiB |
| kubelet pull of the 8,634,307,051-byte vLLM image | 3m13.058s | 2m17.522s |
| NodeClaim created to node Ready | 92 s | 89 s |

The image pull is the one phase only this change touches: 29% faster, less than the move off a 125 MiB/s
disk suggested, so the pull is now bound by something else, the registry transfer or the decompression;
I did not measure which. Assembling the array cost no visible boot time. The model load is in ADR 0076.

Sources: [Karpenter NodeClasses, instanceStorePolicy](https://karpenter.sh/docs/concepts/nodeclasses/),
[karpenter-provider-aws v1.14.1](https://github.com/aws/karpenter-provider-aws/tree/v1.14.1),
[amazon-eks-ami v20260903, setup-local-disks](https://github.com/awslabs/amazon-eks-ami/blob/v20260903/templates/al2023/runtime/bin/setup-local-disks),
[EC2 accelerated computing instance specifications](https://docs.aws.amazon.com/ec2/latest/instancetypes/ac.html),
[Instance store volume lifetime](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/instance-store-lifetime.html),
[Actions, resources and condition keys for Amazon EC2](https://docs.aws.amazon.com/service-authorization/latest/reference/list_amazonec2.html),
[gp3 baseline](https://docs.aws.amazon.com/ebs/latest/userguide/general-purpose.html).
