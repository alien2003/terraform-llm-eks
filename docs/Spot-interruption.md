# Spot interruption

The GPU node is Spot, so sooner or later EC2 takes it back with a two-minute warning. I wanted to know what
that costs the service on this setup: one replica, one GPU node, and an account whose GPU Spot quota fits
exactly one g6.2xlarge. So in window 4 I sent one warning on purpose and watched.

## How the drill works

Without AWS Fault Injection Service. `scripts/spot-drill.sh warn <instance id>` puts an EC2 Spot interruption
warning on Karpenter's interruption queue, built from the documented event shape, so Karpenter cannot tell it
from a real one and the drill exercises the real handling path (ADR 0072). The script refuses unless a window
timer is armed and the instance is a running, project-tagged Spot instance in the GPU NodePool.

The record is a probe, not the benchmark. A small pod on a system node, which Karpenter does not manage, asks
the vLLM Service for a one-token completion every two seconds and logs the HTTP code and the time (ADR 0073).
A benchmark through `kubectl port-forward` dies with the pod and then measures nothing.

## What happened

2026-12-16, us-east-1, one g6.2xlarge Spot node serving Qwen2.5-7B in FP8. All times UTC.

| Time | Event |
| --- | --- |
| 18:45:20 | Warning sent |
| 18:45:24 | Last successful probe |
| 18:45:26 | Karpenter marks the node interrupted, evicts vLLM; probes fail from here |
| 18:45:28 | Replacement NodeClaim created, 8 s after the warning |
| 18:45:33 | Its first launch attempt: refused, the Spot instance count is exceeded |
| 18:46:30 | Karpenter terminates the old instance |
| 18:48 to 19:02 | Five more attempts, about every 3 min 20 s, all refused on the quota |
| 19:03:29 | The old instance's Spot request closes; the quota is free again |
| 19:05 to 19:19 | Five more attempts, all refused: no Spot g6 capacity in the region |
| 19:20:24 | I stopped the drill, as the plan said I would after 35 minutes |

Karpenter did everything right and fast: cordon, evict and a replacement request inside eight seconds. The
replacement never arrived. The probe logged 1,040 failed completions and no recovery; the outage was at least
35 minutes and 16 seconds and was still going when I stopped it.

![Timeline of the drill: probe results, NodeClaims and vLLM pods](images/interruption-timeline.png)

## Why it took so long

Two things, one after the other.

The old instance was terminated a minute after the warning, but its Spot request stayed open for another 16
minutes and 59 seconds. Until EC2 closed it, the instance's 8 vCPU still counted against the account's G and
VT Spot quota of 8 vCPU, and every launch attempt was refused with `MaxSpotInstanceCountExceeded`. In window 2
the same hold had lasted at least 6 minutes 18 seconds, and in window 6 it was still there 6 minutes 53
seconds after a terminate.

Once the quota was free, us-east-1 had no Spot g6 capacity for the next quarter of an hour. That is the
market. The market and the same quota hold delayed three of the five cold starts on [Cold
start](Cold-start.md) by about three minutes each.

## What follows

With one replica and a quota sized to exactly one GPU node, an interruption is an outage of tens of minutes,
and the two-minute warning does not shorten it. What would:

- quota headroom for a second GPU node, so the replacement does not wait for the old Spot request to close;
- a second replica on a second node, so an interruption costs capacity rather than the service;
- a second instance type or zone in the NodePool with capacity when the first has none. The pool already
  allows g6.xlarge next to g6.2xlarge, but at 8 vCPU of quota the quota, not the type, was the limit for the
  first 18 minutes.

Each of those costs money every hour the cluster runs or needs a quota increase, and this project does not
take them by default. A second drill, with no warning at all, was planned and dropped: it would have met the
same quota hold and the same market, and measured them again rather than the missing two minutes.
