# Cold start

The time from asking for one replica to vLLM answering, with no GPU node running. The cluster scales to zero
between uses (see [Architecture](Architecture.md)), so this is the wait every first request after a quiet
period pays. I measured it five times across three windows in December 2026, each time on a fresh g6.2xlarge
Spot node in us-east-1, and changed one thing at a time.

Every boundary in the tables below is a timestamp the API server or the kubelet recorded, read back from the
pod, the node, the NodeClaim and the events after each run. One run per configuration: treat differences of
ten seconds or so as noise.

## The runs

| Phase (s) | gp3, init copy, FP16 | RAID0, stream, FP8 | ECR cache, empty | ECR cache, filled | ECR cache, SOCI |
| --- | --- | --- | --- | --- | --- |
| Scale-up to node request | 6 | 204 | 2 | 192 | 196 |
| Node request to node Ready | 92 | 89 | 69 | 79 | 82 |
| Node Ready to pod scheduled | 7 | 4 | 8 | 6 | 4 |
| Weights copied by the init container | 132 | none | none | none | none |
| Image pull and container start | 196 | 139 | 140 | 145 | 132 |
| Model load, compile and warm-up | 202 | 122 | 121 | 126 | 129 |
| Total, scale-up to Ready | 635 | 558 | 340 | 548 | 543 |
| From the node request | 629 | 354 | 338 | 356 | 347 |

Columns one and two are window 5 (2026-12-17), three and four window 6 (2026-12-18), five window 7
(2026-12-23).

The first row is mostly Spot. In three of the five runs Karpenter's first request got no node: twice EC2 had
no Spot g6 capacity, and once the previous node's Spot request still held the account's GPU Spot quota.
Karpenter got a node on its next try about three minutes later. That wait belongs to the market and the quota,
not to anything on this page, which is why the last row starts the clock at the request that got the node.

![Cold start before and after, phase bars on one axis](images/cold-start-before-after.png)

## What changed, one window at a time

Window 5 took the cold start from 629 s to 354 s from the node request, with three changes applied together.
The GPU node puts containerd and kubelet on a RAID0 array of its local NVMe instead of the gp3 root (ADR
0075). vLLM streams the weights from S3 into GPU memory instead of an init container copying them to disk
first (ADR 0076). And the checkpoint is a pre-quantized FP8 one, 8.71 GB against 15.23 GB of FP16 weights (ADR
0077, ADR 0078). The init container's 132 s went away entirely, the image pull got 57 s shorter now that it
writes to NVMe, and the model load dropped from 202 s to 122 s.

Window 6 moved the image to the ECR pull-through cache, once with the cache empty and once with the image in
it. The pull took 140 s and 145 s, against 139 s from Docker Hub. The registry is not the limit, so the cache
stays on for a different reason: a window does not depend on Docker Hub's anonymous pull limit (ADR 0080).

Window 7 turned on SOCI parallel pull and unpack through nodeadm's `FastImagePull` gate. The node ran the soci
snapshotter with 20 concurrent downloads and 12 concurrent unpacks per image. kubelet reported the pull in
130.0 s, against 137.8 s and 143.7 s in window 6. It is off by default again (ADR 0081).

![kubelet Pulled for the vLLM image, four ways](images/image-pull-soci.png)

## Where the time goes now

About 80 s for EC2 to boot a node and kubelet to report Ready, about 130 to 145 s to pull and start the 8.6 GB
vLLM image, and about 120 to 130 s for vLLM to load, compile and warm up.

The image pull is the phase I looked at hardest, and window 7 showed where it stops. With SOCI on, the node
exporter had the network receiving at 96 to 138 MB/s and done within about 75 s of the pull starting. For the
next minute the array took writes at about 200 MB/s with the network near zero and one or two of eight cores
busy. That tail is the largest layer of the image, 4.63 GB on its own, unpacking as one stream. Parallel
unpack helps an image made of many similar layers; this one has a single layer with more than half its bytes.

For the last phase, vLLM's own log in window 7 reports 13.8 s of model load, 28.6 s in `torch.compile` and
37.7 s of engine initialisation (profiling, KV cache, warm-up). The log does not say whether the compile time
is counted inside the engine figure, so I do not add them up.

The next levers, none of them tried yet: an image without the single large layer, or a smaller one; and
caching vLLM's compile output between nodes.
