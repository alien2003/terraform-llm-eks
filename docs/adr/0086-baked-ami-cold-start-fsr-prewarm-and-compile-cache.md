# 0086. Baked AMI cold start: no Fast Snapshot Restore, no prewarm, the compile cache stays opt-in

Date: 2026-12-29

## Status

Accepted.

## Context

With the baked AMI of ADR 0084 a cold start took 266 s from wake to pod Ready in window 8 (260 s from
NodeClaim to pod Ready, the figure ADR 0084 quotes). The root
volume is created from the AMI snapshot with `volumeInitializationRate: 300`, so its blocks still arrive
from the snapshot while the node boots and vLLM starts. Two questions were open:

1. How much of the start is lazy reading of that root volume? From container start to the first weight
   load vLLM took 84 s on the baked AMI against 67 to 68 s on local NVMe in windows 7 and 8, so the disk
   could explain at most about 17 s of vLLM's own start. Boot was not measured apart from it.
2. What does the compile cache of ADR 0085 save? Compile took about 30 s on every run.

Window 9 (2026-12-29) measured four wakes on the same cluster, one GPU node at a time, at least 10
minutes apart.

1. Wake 1, the baseline: the baked AMI as in window 8, rate 300.
2. Wake 2, the upper bound for the disk: Fast Snapshot Restore (FSR) on the AMI snapshot in us-east-1b,
   the GPU class pinned to that subnet, no initialization rate. With a rate set, the volume ignores FSR.
3. Wake 3, prewarm: wake 1's setup plus user data that reads, in the background before nodeadm, the
   files that were in the page cache after wake 1 was Ready. That was 182 entries covering 2.72 of the
   3.73 GB that were resident (2,815 MiB in containerd snapshots, 740 MiB in `/usr`).
4. Wake 4, the compile cache: a second AMI whose vLLM image has one extra layer with the cache taken from
   wake 1's pod (455 entries, 42 MB unpacked), imported into containerd under a local name, and the chart
   value `compileCache.seedPath` set.

| Phase (s) | w8 A | wake 1 | wake 2 FSR | wake 3 prewarm | wake 4 cache |
| --- | --- | --- | --- | --- | --- |
| Wake to NodeClaim | 6 | 6 | 7 | 8 | 9 |
| NodeClaim to node Ready | 96 | 85 | 34 | 75 | 75 |
| Node Ready to pod scheduled | 13 | 6 | 7 | 21 | 6 |
| Seed init container | 0 | 0 | 0 | 0 | 15 |
| Image start | 3 | 12 | 2 | 4 | 2 |
| Container start to pod Ready | 148 | 148 | 159 | 136 | 123 |
| **Wake to Ready** | **266** | **257** | **209** | **244** | **230** |
| Container start to weight load | 84 | 87 | 85 | 81 | 93 |
| torch.compile | 29.38 | 28.75 | 28.91 | 28.48 | 1.32 |
| Engine init (profile, KV cache, warm-up) | 42.13 | 41.07 | 40.98 | 38.18 | 11.41 |

Wakes 1, 3 and 4 ran on g6.2xlarge. Karpenter picked g6.xlarge for wake 2, which has half the CPUs: its
weight load took 21.8 s against 13.6 to 14.2 s on the others. That load time is the only phase where the
instance type shows.

## Decision

**No Fast Snapshot Restore.** FSR removed 51 s of boot: NodeClaim to node Ready went from 85 s to 34 s, the
volume reported `fastRestored: true` and was fully initialized when it was created. It did nothing for vLLM:
87 s and 85 s from container start to weight load. So lazy reading slows the OS and nodeadm, not vLLM. The
price does not fit this project. FSR bills $0.75 per hour for each snapshot in each Availability Zone whether
or not a node is running. That is $547.50 a month for one AZ at 730 hours, or $1,642.50 for the three AZs the
GPU class can use, to save under a minute on a start that happens a few times a day. A GPU node on Spot costs
under $1 an hour. The window paid the one-hour minimum, $0.75, for 13 minutes of FSR.

**No prewarm.** Wake 3 was 13 s faster than wake 1, but the numbers do not tie the gain to the prewarm.
Wake 4, with no prewarm, booted in the same 75 s as wake 3. vLLM's own start in wake 3 gained 6 s (81 against
87), and node Ready to scheduled lost 15 s. The reader took 59 s and ended as the container started, so it
competed with the start rather than getting ahead of it. One sample each, inside the spread between runs:
not enough to carry a user data script that has to be rebuilt for every image.

**The compile cache stays opt-in, and ADR 0085 is accepted.** The seeded cache was loaded directly
("Directly load AOT compilation"): compile went from 28.75 s to 1.32 s and engine init from 41.07 s to 11.41
s. The copy cost 15 s in the init container (42 MB read from the snapshot-backed root at boot), so the net
gain was 27 s, 257 s to 230 s. It stays off by default because the cache has to be built per model, vLLM
version, compile config and GPU model, and the image that carries it is built outside the repository for now.

## Consequences

- The baked AMI is still the fastest supported path: 266 s and 257 s from wake to Ready in windows 8 and 9.
- Wake 4 took 93 s from container start to weight load, 6 s more than wake 1, most of it before vLLM's first
  log line (39 s against 34). The image has one more layer, unpacked from a different snapshot; one sample
  does not say which.
- The boot phase is now known to be disk-bound on a snapshot-backed root: 85 s with rate 300, 34 s with FSR.
  Any cheaper way to get the root's blocks early (a smaller root snapshot, fewer blocks touched at boot) is
  aimed at those 51 s, not at vLLM.
- The cache copy reads its 42 MB from the same lazy root. A cache in the AMI outside the image, or a smaller
  cache, would cut the 15 s; neither is built.
- Evidence: the window 9 entry in the cost record, the phase tables and vLLM logs of the four wakes, and the
  kill timer and CloudTrail records of the teardown. Prices: the EC2 Price List for FSR, $0.75 per DSU-hour
  in us-east-1.
