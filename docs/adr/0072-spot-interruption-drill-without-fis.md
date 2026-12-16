# 0072. The Spot interruption drill uses Karpenter's queue, not FIS

Date: 2026-12-11

## Status

Accepted. Adds `scripts/spot-drill.sh`, `scripts/lib/spot-drill.sh` and `test/spot-drill.sh`. Addendum 2026-12-16
below.

## Context

Window 3 measures what a Spot interruption costs the one vLLM replica, with and without the two-minute
warning. AWS FIS can send a real interruption (`aws:ec2:send-spot-instance-interruptions`), but it needs an
experiment role and a boundary change, which is an admin apply requested in writing. The question was
whether the drill can be done with what the operator already has.

Checked on 2026-12-11, read-only:

- `aws iam simulate-principal-policy` on the operator role, boundary included: `sqs:SendMessage` to
  `llm-eks-karpenter-interruption` and `ec2:TerminateInstances` are allowed. The queue policy from the
  terraform-aws-modules karpenter submodule denies only non-TLS requests, so a same-account principal with
  an identity allow can send.
- Karpenter v1.14.1, `pkg/controllers/interruption`: a message with `version` "0", `source` "aws.ec2",
  `detail-type` "EC2 Spot Instance Interruption Warning" and `detail.instance-id` is a spot interruption.
  Its action is CordonAndDrain, which deletes the NodeClaim and so drains the node, and it marks that
  instance type in that zone as unavailable for Spot. The message body is the EventBridge event itself.
- `enable_spot_termination = true` creates five EventBridge rules on that queue, including EC2 instance
  state-change. A terminated instance is therefore also seen by Karpenter, after the fact.

## Decision

`scripts/spot-drill.sh warn|terminate <instance id>`:

- `warn` puts the interruption warning on the queue, built with jq from the documented shape. Karpenter
  cannot tell it from one EC2 sent, which is the point: the drill exercises the real handling path.
- `terminate` terminates the instance with no warning.
- Both refuse unless a window timer is armed in `llm-eks-windows`, and unless the instance is running, Spot,
  tagged with the project tag and in the `llm-eks-gpu` NodePool. The id is checked for shape before any
  call. Only then does it set the write gate that `up` and `down` set.

It is not a mise task. It runs once or twice in window 3, by hand, from the window plan; the task list in
the workspace rules is not widened for it.

`test/spot-drill.sh` runs ten stub cases in `mise run lint` and the CI job `window script units`: the
message fields, the valid target, five refusals, the closed window, and the exact write calls.

## Consequences

- No guardrail change and no FIS role. The real signal from EC2 is not exercised; what is exercised is
  everything Karpenter does after receiving it. FIS remains possible later if the author asks for it.
- In the warned drill the replacement cannot be the same type in the same zone, because Karpenter marks
  that offering unavailable. With 8 vCPU of Spot quota and an 8 vCPU g6.2xlarge, the replacement can only
  launch once the old instance is gone. Both are part of what the drill measures.
- The unwarned drill is "no two-minute notice", not "Karpenter never learns".

Sources: [Karpenter interruption handling](https://github.com/aws/karpenter-provider-aws/tree/v1.14.1/pkg/controllers/interruption),
[EC2 Spot interruption notices](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/spot-instance-termination-notices.html).

## Addendum, 2026-12-16: what window 4 showed

I ran the warned drill once, on the only GPU node: a g6.2xlarge Spot in use1-az1, vLLM with FP8, the probe
from ADR 0073 asking every 2 s. Times are UTC.

- 18:45:20 the warning went on the queue. Six seconds later Karpenter had cordoned the node, evicted vLLM
  and created a replacement NodeClaim. The probe failed from 18:45:26.
- 18:46:30 Karpenter terminated the old instance, and EC2 reported it `terminated`.
- Its Spot request stayed `active` with status `fulfilled` until 19:03:29, 16 min 59 s after the terminate.
  Until then the 8 vCPU stayed on the G and VT Spot quota, and six CreateFleet calls failed with
  `MaxSpotInstanceCountExceeded`, one every 3 min 20 s.
- From 19:05:16 the quota was free and the next five calls failed with `InsufficientInstanceCapacity`.
- At 19:20:24, 35 min after the warning, nothing had launched. The window plan stops the drill there, so the
  unwarned drill was not run.

So "the replacement can only launch once the old instance is gone" is too kind. With the quota sized to one
GPU node, the replacement waits for EC2 to close the old Spot request, which took 17 min here. Window 2 saw
the same error for at least 6 min 18 s. A two-minute warning does not shorten that. Then it still needs
Spot capacity, and a cold start of about 11 min after that. One Spot GPU node and a quota with no headroom
gives an outage measured in tens of minutes, not one cold start. The fix is quota headroom (16 vCPU lets
the replacement launch while the old request is still open) or a second replica. Both cost money that this
project does not spend by default.

Evidence is in the workspace measurements for window 4: the probe log, the Karpenter log, the CloudTrail
CreateFleet and TerminateInstances events, and the Spot request state sampled every 15 s.
