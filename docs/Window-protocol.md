# Window protocol

The README gives the rule: nothing billable exists outside a window, and a window opens only with a written
approval in one fixed shape. This page is what happens between that message and the window being recorded as
closed, what each step checks, and the rules I added after a window taught me something.

## Before the approval

Every window is rehearsed locally first, in a plan that names the exact commands, their order, how long each
should take, the abort rules and a cost estimate. The plan ends with the approval line, so the hours and
dollars in it are the ones the plan was costed against.

The checks that do not cost anything run before the message is sent as well: `mise run guard-status`, `mise
run audit`, the Spot price history for the GPU types against the line in `scripts/rates.json`, and the
account's GPU Spot quota.

## The approval

```text
APPROVE CLOUD WINDOW <n>: <purpose>; max <hours>h; max $<amount>
```

The time it arrives is the start of the window. `mise run up` takes it as `APPROVED_AT` and the kill timer
fires at that time plus the hours, not at the time `up` arms it (ADR 0061). On window 1's second attempt the
difference was 42 minutes of window that nobody had approved.

## What `mise run up` does

`mise run up WINDOW_ID=<n> WINDOW_HOURS=<h> APPROVED_AT=<utc>` is the protocol made mechanical (ADR 0059). It
stops at the first thing that is wrong, and nothing in this list has a flag to skip it:

1. `WINDOW_ID` and `WINDOW_HOURS` must be given. There is no default and no prompt for them.
2. `guard-status` must be green. With the Docker Hub cache on, the default, the cache's secret must hold a
   value.
3. The longest window the protocol allows is read from the guardrails stack, which publishes it next to the
   sweeper's age. A window longer than that would be killed by the sweeper underneath whoever is using it.
4. The weights must be in the bucket, and every remote Helm chart must answer (ADR 0067). A chart repository
   that reset the connection during the platform plan ended window 2's second attempt.
5. The cost estimate comes from `scripts/rates.json`, at the steady state and at the ceiling the stack
   permits. The ceiling is the figure in the confirmation prompt, because that is what the approval's dollar
   amount is checked against. A missing rate stops the script; it never guesses a price (ADR 0055).
6. The one-shot kill timer is armed. Only now is anything applied: if the apply hangs or the session dies,
   the timer is already there.
7. Plan and apply, one confirmed plan file at a time: bootstrap, cluster phase 1, the Grafana secret and the
   kubeconfig, cluster phase 2 for the platform layer (ADR 0037).

In windows 5 and 6 `up` took 27 to 34 minutes from start to an open window. Running it twice is safe: an armed
timer is reported and left alone, because extending a window takes a new approval, not a second run.

## Inside the window

Only the work the plan lists. GPU work in this project is waking the GPU node by scaling the vLLM deployment
to one replica, measuring, and scaling it back to zero; Karpenter removes the node two minutes after the pod
goes.

One rule from window 6: a second wake waits at least ten minutes after the previous GPU node terminated. The
old instance's Spot request keeps holding the account's GPU Spot quota, 8 vCPU, which is the whole of one
g6.2xlarge, for a while after the instance is gone: 6 minutes 53 seconds after the terminate in window 6, 17
minutes in the window 4 drill. A wake inside that time waits for the quota, not for capacity.

If anything fails that the plan did not expect, the rule is to tear down first and investigate afterwards.

## What `mise run down` does

The order is the safety property: destroy, then audit, then disarm the timer, and the disarm only if the audit
was clean (ADR 0052). Disarming first would leave a failed destroy with no backstop.

Before the destroy it drains Karpenter's nodes, so the platform layer's Helm releases are not left waiting on
finalizers for a node that is still shutting down (ADR 0066). It removes network interfaces the VPC CNI
leaked, which otherwise hold a subnet and a security group and fail the network destroy (ADR 0065). And if the
cluster is already gone, it forgets the Kubernetes objects in state rather than trying to reach an API server
that does not exist (ADR 0070).

It destroys `infra/cluster` and nothing else. In windows 6 and 7 `down` took about 22 to 25 minutes.

## What `mise run audit` counts as an orphan

Two axes, and either one is enough. By stack: anything tagged `Stack=cluster` that is still there after `down`
is an orphan, whatever it costs. By price: anything with an hourly price is an orphan whichever stack claims
it, so instances, volumes, NAT gateways, Elastic IPs, load balancers, interface endpoints, EKS clusters and
node groups. And anything with the project tag and no stack tag, because nobody can attribute it.

The project tag cannot see everything. A load balancer created by a Kubernetes Service or a volume left by a
PersistentVolumeClaim carries Kubernetes' tags, not the project's. So the audit also sweeps those resource
types without the tag filter, and checks EKS Pod Identity associations by asking EKS rather than the tagging
API (ADR 0068).

If the audit reports anything, fixing it is the only thing allowed until it reports clean.

## Closing

The window is recorded with its timings, what was done, what was not and why, the estimated spend and, a day
later, Cost Explorer's figure ([Windows and costs](Windows-and-costs.md)). A window never spans two sessions
and never outlives my attention: if I have to leave, it closes first.
