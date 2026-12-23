# Windows and costs

Every cloud resource this project creates exists inside a window: I open it with a written approval that names
a purpose, a maximum number of hours and a maximum number of dollars, and it closes the same session with a
clean audit and the kill timer disarmed. This page lists every window so far and what it cost. How a window
runs is in the README's window protocol section.

## The money

The spend figures are Cost Explorer's, not my estimates, unless the row says otherwise. They are gross spend
(usage only, before credits), minus the idle cost of what stands between windows, so each figure is what the
window itself added. The account has Free Tier credits, $100 at sign-up and $60 more from the Free Tier
activities, and every cent so far has been paid from them: November's gross was $3.22 and December's to the
21st $6.93, with a net bill of $0 both months.

| Date | Window | What happened | Spend |
| --- | --- | --- | --- |
| 2026-10-08 | 0 | Guardrails. Halted after 9 minutes on two surprises: the account plan was paid, and the credits API was denied to the administrator | $0 |
| 2026-11-08 | 0, attempt 2 | Stopped before the SMS step; nothing created | $0 |
| 2026-11-09 | 0, attempt 3 | Guardrails applied, drills run, email and SMS alerts proven | $0.16 |
| 2026-11-20 | 1 | Bootstrap and cluster up. No GPU node: the boundary denied Karpenter's dry-run CreateFleet | $0.33 |
| 2026-11-23 | 1, attempt 2 | No GPU node: the real CreateFleet was denied too, because its request context carries no instance type | $0.23 |
| 2026-11-24 | 0, re-apply | Boundary fixed for CreateFleet, one short Spot fleet to check tagging | about $0 |
| 2026-11-26 | 1, attempt 3 | First GPU node. vLLM hung capturing full CUDA graphs on the L4; no request served | $0.97 |
| 2026-11-27 | 1, attempts 4 and 5 | Attempt 4 stopped at pre-flight, Spot price over the line. Attempt 5: the hang was gone, a Kubernetes service link variable crashed vLLM | $0.78 |
| 2026-11-30 | 1, attempt 6 | vLLM Ready with no restarts, first request served | $0.50 |
| 2026-12-04 | 2, attempts 1 and 2 | My terminal dropped during `up`; then a chart repository reset the connection. Both torn down early | $0.42 |
| 2026-12-08 | 2, attempt 3 | `up` stopped reporting and nobody noticed; the kill timer and the sweeper tore it down | $0.59 |
| 2026-12-09 | 2, attempt 4 | Benchmarks at concurrency 1, 8 and 32 | $0.79 |
| 2026-12-10 | 2, attempt 5 | Dashboard renders at peak and at idle | $0.76 |
| 2026-12-11 | 3 | FP16 against FP8 benchmarks, live Grafana | $1.73 |
| 2026-12-16 | 4 | Spot interruption drill: no replacement node in 35 minutes | $0.60 |
| 2026-12-17 | 5 | Cold start before and after NVMe RAID0, the S3 streamer and the FP8 checkpoint | $0.76 |
| 2026-12-18 | 6 | Cold start with the vLLM image through the ECR cache, empty and filled | $0.58 |
| 2026-12-23 | 7 | Cold start with SOCI parallel pull | about $0.50, estimated |

Window 7's figure is my estimate from the hourly rates and the CloudTrail times. Cost Explorer posts a day
late; the row gets the real figure once it does.

## Between windows

What stands between windows costs a little every day: the Secrets Manager secrets and the S3 buckets, $0.0235
a day until 2026-12-18, and since then also the one cached vLLM image in ECR, $0.0555 a day in all (ECR
$0.0259, S3 $0.0167, Secrets Manager $0.0129). Those three lines are the whole idle bill: the guardrails
(budget, anomaly monitor, alarm, Lambda, schedules) do not show up in it.

## How close the estimates came

Before every window I write an estimate from `scripts/rates.json` (the hourly prices, each with its source and
the date it was read) and afterwards recompute it from the CloudTrail times. For the December windows, Cost
Explorer came in between 3% under and 11% over the recomputed estimate. The gap is nearly always the same two
lines: NAT gateway data processing and EBS, which the hourly rates leave out or round down, and the NAT
gateway being billed for every started hour.

No window came near its approved maximum. The largest was window 3, $1.73 against an approval of $7.
