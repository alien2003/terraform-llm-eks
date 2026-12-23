# 0081. SOCI parallel pull on GPU nodes, behind a switch

Date: 2026-12-22

## Status

Rejected as a default, 2026-12-23. The switch `gpu_fast_image_pull` stays in `infra/cluster` and the
platform layer, off by default. Window 7 measured one cold start with it on (see Measured result below):
the pull was about 10 s shorter and the cold start was not shorter at all.

## Context

The vLLM image pull is the longest phase of a cold start the project still controls. kubelet reported
`Pulled` after 2m17.522s in window 5 (Docker Hub) and after 2m17.8s and 2m23.657s in window 6 (ECR miss and
hit), all onto the NVMe RAID0 array of a g6.2xlarge. That is about 63 MB/s of compressed bytes. ADR 0080
showed the registry is not the limit.

The image, `vllm/vllm-openai` v0.28.0 amd64, is 32 gzip layers and 8,634,264,805 bytes. Three layers are
over 1 GB and hold 87% of it; the largest alone is 4,634,733,612 bytes, 54%.

containerd 2.2.5, which the pinned AMI ships, already decompresses gzip with igzip or unpigz when either is
on the PATH (`pkg/archive/compression`, `gzipDecompress`). So a faster decompressor is not on offer. What
containerd does not do is fetch one layer over several connections, or unpack several layers at once.

The SOCI snapshotter's parallel pull and unpack mode does both: ranged requests in chunks for each layer,
and layers unpacked side by side. AWS recommends it in the EKS best practices guide for large AI/ML images,
and EKS Auto Mode turns it on for every G, P and Trn instance with local NVMe.

On the AL2023 AMI this stack pins (`al2023@v20260903`) it is one switch. nodeadm has a feature gate,
`FastImagePull`. With it on, nodeadm sets `snapshotter = "soci"` in the containerd config and writes the
SOCI config from its own template: 20 concurrent downloads per image, 16 MB chunks, 12 concurrent unpacks
per image, unpacked blobs discarded, unpigz for gzip. These sit inside the ranges AWS recommends for images
in ECR. The gate is ignored on nodes with fewer than 4 vCPU or less than 7 GiB of memory. Both GPU types in
the whitelist pass: g6.xlarge sits exactly on the CPU line, g6.2xlarge has 8 vCPU.

The nodeadm docs call the gate experimental and ask for 600 MiB/s or more on the root EBS volume. That
advice is for nodes whose containerd lives on EBS. Here containerd, kubelet and the SOCI root
(`/var/lib/soci-snapshotter-grpc`, already on the array in windows 5 and 6) are on the NVMe RAID0 that ADR
0075 set up, which is what the AWS launch post recommends over a tuned EBS volume.

## Decision

The GPU EC2NodeClass gets a `userData` with a bare NodeConfig that sets the gate, rendered only when
`gpu.fastImagePull` is true:

```yaml
userData: |
  apiVersion: node.eks.aws/v1alpha1
  kind: NodeConfig
  spec:
    featureGates:
      FastImagePull: true
```

Karpenter merges it into a MIME archive with its own generated NodeConfig. Karpenter's values win for the
cluster details, taints, labels and kubelet settings; `featureGates` is none of those. The general node
class is not touched.

The switch is `gpu_fast_image_pull` in `infra/cluster`, passed to the platform layer and the chart, and it is
off by default. Every number this project has published so far was measured without SOCI, and a default
that changes the snapshotter on an experimental gate waits for a measurement on this node.

No settings of my own go into the SOCI config. nodeadm's template is already in the recommended range, and a
hand-written config would have to be kept in step with the AMI.

## Expected effect

If unpacking one layer at a time was the limit, the largest layer becomes the critical path: 4.63 GB at the
same 63 MB/s is about 74 s, with the other two large layers unpacking beside it. If fetching was the limit,
chunked fetch removes it and the pull lands lower. The estimate written down before any window is a kubelet
`Pulled` of 45 to 80 s, against about 138 s now: 60 to 90 s off a best cold start of 340 s.

## Measured result, window 7

One wake on 2026-12-23, a fresh g6.2xlarge Spot node in us-east-1a, the image already in the ECR cache,
`TF_VAR_gpu_fast_image_pull=true`. Read on the node through `kubectl debug`: containerd had
`snapshotter = "soci"`, and the SOCI config was nodeadm's, parallel pull and unpack with 20 downloads and
12 unpacks per image, 16 MB chunks, unpigz for gzip. So the gate did what it says.

| | Window 6, ECR miss | Window 6, ECR hit | Window 7, ECR hit, SOCI |
| --- | --- | --- | --- |
| kubelet `Pulled` | 137.8 s | 143.7 s | 130.0 s |
| Image pull and container start | 140 s | 145 s | 132 s |
| Node request to vLLM Ready | 338 s | 356 s | 347 s |

The pull came in 8 to 14 s under window 6, far from the 45 to 80 s estimated above, and the cold start from
the node request was 9 s longer than window 6's best. One run each; the differences are within what this
project can tell apart.

The node exporter shows where the time went. Network receive ran at 96 to 138 MB/s and was done about 75 s
into the pull, so the parallel download worked. For the next minute the array took writes at about 200 MB/s
with the network near zero, one to two of eight cores busy and up to 2.7 cores in iowait. That tail is
the largest layer, 4.63 GB, unpacking as one stream: parallel unpack helps with many layers, and this image
has one that holds more than half its bytes.

Of the two cases in the expected effect section, the first one holds: fetching was not the limit, unpacking
the largest layer is, and SOCI's parallelism does not reach inside a layer.

## Verification before merge

- `helm template` with the switch off renders no `userData`; with it on, the block above.
- kubeconform `-strict` against the Karpenter CRD schema: valid both ways.
- `test/drain.sh` on kind: the stored GPU class has no `userData` by default, and the API server accepts the
  class with the switch on and stores the NodeConfig as written.

## Consequences

- A window turns it on with `TF_VAR_gpu_fast_image_pull=true` for `mise run up` and wakes the GPU node once.
  The windows already measured are the baseline. A GPU node that is already running keeps the
  snapshotter it booted with; the switch applies to the next node.
- Every image on a GPU node goes through SOCI, the weights-staging init container and the DaemonSets
  included. They are small next to the vLLM image.
- The kubelet event does not say which snapshotter pulled. The pull time is the signal: the three runs before
  window 7 spread over 6 s, so a drop of tens of seconds would not have been noise. Window 7 dropped about
  10 s.
- More CPU and disk I/O during the pull, on a node where nothing else runs yet. No cost per hour.
- If the gate breaks a node (never Ready, or an image that does not unpack), the window's abort path is the
  usual one, and the switch goes back to false.

## Sources

- EKS best practices, AI/ML performance, "Using SOCI snapshotter to pre-pull images":
  <https://docs.aws.amazon.com/eks/latest/best-practices/aiml-performance.html>
- AWS Containers blog, "Introducing Seekable OCI Parallel Pull mode for Amazon EKS" (parameters and
  recommended values):
  <https://aws.amazon.com/blogs/containers/introducing-seekable-oci-parallel-pull-mode-for-amazon-eks/>
- EKS Auto Mode release notes, 2025-11-19:
  <https://docs.aws.amazon.com/eks/latest/userguide/auto-change.html>
- nodeadm, "Enabling fast image pull (experimental)" and the `Feature` enum:
  <https://github.com/awslabs/amazon-eks-ami/blob/main/nodeadm/doc/examples.md>,
  <https://github.com/awslabs/amazon-eks-ami/blob/main/nodeadm/doc/api.md>
- nodeadm source at tag v20260903: `nodeadm/internal/containerd/config.go` (`UseSOCISnapshotter`) and
  `nodeadm/internal/containerd/snapshotter/soci-snapshotter.config.toml`
- containerd v2.2.5, `pkg/archive/compression/compression.go`
- Karpenter, EC2NodeClass `spec.userData` for AL2023: <https://karpenter.sh/docs/concepts/nodeclasses/>
