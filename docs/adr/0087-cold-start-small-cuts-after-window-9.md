# 0087. Small cuts in the cold start after window 9

Date: 2026-12-30

## Status

Proposed. Each cut is measured in the next window before this record is accepted.

## Context

Window 9 left the baked AMI at 230 to 257 s from wake to pod Ready (ADR 0086). The large items are done:
the image is on the disk, the weights stream from S3, the compile cache can be seeded. What is left are
several gaps of a few seconds each that the logs of windows 8 and 9 show, and no single one of them is
worth a window. This record collects them, one section per cut, each shipped as its own change.

## The startup probe

The startup probe ran every 10 s with 90 failures allowed, a 900 s budget. vLLM starts answering
`/health` at an arbitrary moment, so the pod waited for the next probe: the time from `Application
startup complete` in the vLLM log to pod Ready was 7, 7, 5, 11, 2 and 4 s in the six runs of windows 8
and 9.

The probe now runs every 2 s and allows 450 failures, the same 900 s. The readiness probe is not changed:
Kubernetes documents that while a container is not Ready the kubelet may run the readiness probe outside
its period to make the pod Ready sooner.
<https://kubernetes.io/docs/concepts/workloads/pods/probes/>

A probe every 2 s is one HTTP request to an endpoint that does no work, for the first two or three
minutes of the pod's life.

## The kubelet status frequency on GPU nodes

The pod cannot be scheduled until `nvidia.com/gpu` is on the node, and Karpenter marks the NodeClaim
Initialized at the same moment. From node Ready to pod scheduled took 13, 6, 7, 21 and 6 s in window 8's
baked run and window 9's four wakes. In that gap the device plugin's pod starts, pulls its 55 MB image from
nvcr.io, registers with the kubelet, and the kubelet reports the new capacity.

The kubelet computes node status every `nodeStatusUpdateFrequency`, 10 s by default, and posts it when it
changed. A capacity that appears just after one computation waits up to 10 s for the next. Once the update
frequency is set explicitly, `nodeStatusReportFrequency` defaults to the same value instead of 5 minutes,
so an unchanged status would be posted every few seconds too; the chart pins it at 5 minutes.
<https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/>

`gpu_node_status_update_frequency`, empty by default, writes both fields into a NodeConfig in the GPU
class's userData, which Karpenter merges with its own. It applies to the alias and the baked AMI. It is
opt-in until a window shows the gap shrink and the node stays healthy.

The device plugin's image is not mirrored anywhere this stack can cache it: it is published on nvcr.io
only, which the ECR pull-through cache does not support. Pre-pulling it into the baked AMI is the other
half of this gap and is left to the bake.

## Consequences

- The expected gain is the mean of the waits above minus about 1 s, so about 5 s, inside the noise of one
  run. The next window measures it together with the other cuts.
- The kubelet frequency at 2 s should take the status wait from 0 to 10 s down to 0 to 2 s, about 4 s on
  average; the image pull and the plugin's own start stay.
