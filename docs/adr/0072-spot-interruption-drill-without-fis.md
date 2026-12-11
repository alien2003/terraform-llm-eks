# 0072. The Spot interruption drill uses Karpenter's queue, not FIS

Date: 2026-12-11

## Status

Accepted. Adds `scripts/spot-drill.sh`, `scripts/lib/spot-drill.sh` and `test/spot-drill.sh`.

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
