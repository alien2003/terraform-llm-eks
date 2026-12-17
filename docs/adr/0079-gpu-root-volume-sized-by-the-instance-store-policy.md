# 0079. The GPU root volume is sized by the instance store policy

Date: 2026-12-17

## Status

Accepted. `gpu_node_volume_size` in the platform layer becomes empty by default, and the size follows
`gpu_instance_store_policy`. Follows ADR 0075, which left the 120 GiB root as it was until a window had
measured what it holds.

## Context

The 120 GiB gp3 root was sized to hold the vLLM image and a full copy of the FP16 weights. With RAID0
(ADR 0075) both moved to the NVMe instance store. Window 5 read the node exporter's filesystem series on
both GPU nodes:

| GPU node | root size | root used | what was on the root |
| --- | --- | --- | --- |
| no instance store policy, copy loader | 119.9 GiB | 40.8 GiB | OS, logs, the 8.63 GB image unpacked, 15.2 GB of weights |
| RAID0, stream loader | 119.9 GiB | 6.4 GiB | OS and logs |

On the RAID0 node `/var/lib/containerd`, `/var/lib/kubelet`, `/var/log/pods` and
`/var/lib/soci-snapshotter-grpc` were all on `/dev/md127`, 418.7 GiB. The AMI,
`amazon-eks-node-al2023-x86_64-nvidia-1.35-v20260903`, has a 20 GiB root snapshot, so nothing smaller
than 20 GiB can be asked for.

## Decision

- Empty `gpu_node_volume_size` means: 40Gi with `RAID0`, 120Gi without it. An explicit value still wins,
  validated to be a whole number of Gi.
- 40Gi is six times the measured 6.4 GiB and twice the AMI snapshot. It is also what a system node gets,
  so there is one small size in the project rather than two.
- The chart's own default follows the RAID0 case.

## Boundary and money

No boundary change: the boundary caps a volume at 120 GiB and 40 GiB is under it. The 120 GiB case is still
possible and is what `guard-drill` checks as the largest permitted volume. `scripts/rates.json` keeps the
120 GiB price for the GPU root, because the figure `up` prints is a ceiling; at the default it overstates by
$0.0088 an hour. The saving itself is small: 80 GiB of gp3 for the life of a GPU node, $0.0088 an hour.

## Consequences

- Turning RAID0 off brings the 120 GiB root back by itself, so the window 2 configuration can still be rerun.
- With RAID0, a pod's `ephemeral-storage` is counted against the instance store, not the root, so the
  inference pod's 30Gi request is unaffected by the smaller root.
- If a later image or log volume grows the root past 40 GiB, the node exporter's
  `node_filesystem_avail_bytes` on `/` is where it shows first.
