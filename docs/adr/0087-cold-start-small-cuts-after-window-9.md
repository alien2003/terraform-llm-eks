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

## Consequences

- The expected gain is the mean of the waits above minus about 1 s, so about 5 s, inside the noise of one
  run. The next window measures it together with the other cuts.
