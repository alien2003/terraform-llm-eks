# Money safety

The README describes the three layers and why I trust them in the order I do. This page is the detail behind
each one: what exactly is enforced, with which numbers, and how each part was proven to work before anything
expensive depended on it. All of it lives in `infra/guardrails`, which is applied with the administrator role
once, before anything else, and destroyed last.

## The operator role and its boundary

Every apply after the first runs as `llm-eks-operator`, a role that carries the permission boundary
`llm-eks-operator-boundary`. The boundary is a whitelist of instance types, not a blacklist of expensive ones
(ADR 0011):

| Use | Instance types | Market |
| --- | --- | --- |
| GPU | g6.xlarge, g6.2xlarge | Spot only |
| System | t3.medium, m7i.large | Spot or on demand |

Anything else is denied by type. An instance must also carry the project tag when it is launched, so that an
instance the sweeper and the audit cannot see cannot exist in the first place. The boundary also denies
creating IAM users and access keys, joining an organization, upgrading the account plan, and any change to the
guardrails themselves. Every role the operator creates must carry the same boundary (ADR 0012), so the
operator cannot get around it by creating a role without one.

One thing the boundary cannot filter is `ec2:CreateFleet`, which is how Karpenter launches nodes: its request
context carries no instance type, so a whitelist on that action denies every fleet. The type check happens one
step later instead: a real fleet authorizes `ec2:RunInstances` for every instance it starts, as the caller,
with the type and the tags in the request context. On 2026-11-24 a real fleet of one t3.nano was refused there
and a tagged t3.medium launched. Two windows were spent finding that out (ADR 0018).

The quota is the second fence. The account's G and VT Spot quota is 8 vCPU, exactly one g6.2xlarge, and the
on-demand G and VT quota stays at its default of 0. The targets are data in `quota_targets`, and `mise run
guard-status` fails if the account drifts from them (ADR 0014, ADR 0017).

### How it was drilled

`mise run guard-drill` runs the boundary through every case that matters, as the operator: EC2 launches with
`--dry-run` for the actions that support it, and `iam simulate-principal-policy` with real resource ARNs for
the ones that do not (ADR 0053). The last run, after the CreateFleet fix on 2026-11-24, had 77 cases, 77
passed. A sample of what it checks:

| Case | Expected |
| --- | --- |
| g6.xlarge and g6.2xlarge on Spot, tagged | allowed |
| A GPU type on demand | denied |
| p5.48xlarge, x2iedn.32xlarge on Spot | denied |
| A whitelisted type on demand without the project tag | denied |
| The kill role trusts only Lambda, carries no boundary and no managed policies | as stated |

The drill's CreateFleet cases expect an untagged or non-whitelisted fleet to be allowed. That is the point
above, not a gap: a dry run never reaches the `RunInstances` evaluation, so the type filter on Karpenter's
path is drilled by the launch cases, not the fleet ones.

## The timers

Two of them, and neither asks anyone before it acts.

The window timer is a one-shot EventBridge schedule, `llm-eks-window-<n>`, that `mise run up` arms before it
applies anything. It fires at the time the approval ends, counted from the approval message rather than from
when `up` got round to arming it (ADR 0061). It invokes `llm-eks-kill` with a full stop. `mise run down`
disarms it only after `mise run audit` reports zero orphans (ADR 0052).

The sweeper, `llm-eks-sweeper`, runs every 15 minutes whether or not a window is open. It stops project
compute once an instance is older than the longest window the protocol allows, 8 hours, plus 30 minutes. And
it escalates to a full stop when it finds an hourly resource with no instances behind it, no window timer
pending and more than an hour on its own clock: a NAT gateway or a cluster left behind by a teardown that did
not finish.

The kill Lambda is one function with three modes (ADR 0015). The order of a full stop is the point of it:
scale the managed node groups to zero, which also takes away the nodes Karpenter runs on so nothing launches a
replacement; delete the node groups, because a cluster cannot be deleted while one exists; terminate every
project-tagged instance, one call each; then delete the load balancers, the NAT gateways and the cluster, and
release the Elastic IPs.

### When it fired for real

On 2026-12-08, in the third attempt at window 2, `up` stopped reporting partway through and nobody noticed
before the approval ran out. The apply itself had finished; the cluster sat there with nothing to do. The
timer fired at the end of the approval. The kill Lambda terminated both system nodes, deleted the node group
and the NAT gateway, and was refused on the cluster because the node group was still being deleted. Four
minutes later the sweeper released the Elastic IP and deleted the cluster. What was left was the VPC, subnets,
security groups, IAM roles and the like: nothing that bills by the hour. Cost Explorer put that day at $0.59.

That is the case the two timers exist for, and it went the way the design says it should, including the part
where the first pass cannot finish the job.

## The money alarms

All of them publish to one SNS topic, `llm-eks-alerts`. Every message on that topic also invokes the kill
Lambda, so only the thresholds meant to stop spend are delivered there; the informational ones go to email
only.

| Signal | Threshold | What it does |
| --- | --- | --- |
| Budget `llm-eks-gross-spend`, credits excluded | $100 a month | Email at 25%, 50%, 80% and 100% |
| Budget action | $90 of gross spend | Attaches a deny policy to the operator role, and a full stop |
| CloudWatch billing alarm, month to date | $60 | Full stop through the alert topic |
| CloudWatch burn-rate alarm | $25 added in six hours | Full stop through the alert topic |
| Cost Anomaly Detection | $10 impact | Email |

The budget action sits at $90 so that the last automatic stop fires while the $100 of credits still covers the
spend; the account is on the paid plan, where spend past the credits goes to the card (ADR 0016). The
burn-rate threshold sits above the whole of an approved window and below the monthly budget, or it would
either never fire or tear down work I asked for.

Every threshold is on gross spend with credits excluded (ADR 0013). Credits are treated as cash. Whether AWS
Budgets sees usage that credits pay for was an open question until I checked: for 2026-12-01 the budget
reported $0.026 against $0.0235 of gross spend in Cost Explorer.

SMS reaches the topic only once the phone number has been verified in the SNS SMS sandbox by hand, so the SMS
subscription stays off until Terraform is told that has been done. Email is the path that always works.

A second topic, `llm-eks-notices`, has an email subscriber and no Lambda. It carries the alarms that watch
the kill path itself: the Lambda's errors and throttles, the sweeper going silent, and its dead-letter queue
filling up. Reporting a failed teardown into the topic that runs the teardown would only run it again.

## What this does not cover

The alarms lag by hours, because billing data does. The boundary limits what can be launched, not how long it
runs; that is the timers' job. And nothing here protects against an approved window that is simply expensive:
that is what the dollar figure in the approval message and the estimate before every window are for. The
record of what each window actually cost is on [Windows and costs](Windows-and-costs.md).
