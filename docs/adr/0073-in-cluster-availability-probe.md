# 0073. An in-cluster probe records availability during the drill

Date: 2026-12-11

## Status

Accepted. Adds `bench/probe.yaml` and a probe case to `test/suite.sh`.

## Context

The Spot interruption drill of window 3 (ADR 0072) needs a timeline of whether the model answered, second by
second, while its only GPU node is drained or terminated and replaced. The benchmarks so far ran k6 through
`kubectl port-forward svc/vllm`. A port-forward to a Service picks one pod and stays bound to it; when that
pod goes, the port-forward fails and does not come back on its own. A k6 run through one would record the
port-forward breaking, not the Service recovering.

## Decision

One pod, `llm-eks-probe`, in the `inference` namespace on a system node (`llm-eks.io/role: system`). The
system nodes come from the managed node group, not from Karpenter, so the drill does not touch the node
the probe runs on. Every 2 s it asks the Service for `/v1/models` (5 s timeout) and for a one-token
completion (20 s timeout) and prints one JSON line per request: UTC time, endpoint, curl's HTTP code as a
string ("000" when there was no HTTP answer at all), and total seconds.

The image is `curlimages/curl` 8.17.0, pinned by its multi-arch index digest. The pod runs as the image's
non-root user with a read-only root filesystem, no capabilities and no service account token.

It is applied and removed with kubectl inside the window, from the window plan. Its log is the measurement,
copied to `materials/measurements/` before the pod is deleted.

`test/suite.sh` runs it in kind against a Service that does not exist: the pod must become Ready under its
security context and node selector, and every line must parse with the four fields, with "000" codes. That
is the shape of an outage, which is what the drill is for.

## Consequences

- The probe adds about one request per second to the server, negligible next to a benchmark.
- The resolution is the 2 s interval plus the request time. Good enough for gaps measured in minutes.
- Seconds-resolution timestamps from busybox `date`; finer timing is not available in this image without a
  second tool.

Sources: [kubectl port-forward](https://kubernetes.io/docs/reference/kubectl/generated/kubectl_port-forward/),
[curl --write-out](https://curl.se/docs/manpage.html#-w).
