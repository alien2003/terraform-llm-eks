# 0067. Check the chart repositories before arming a window

Date: 2026-12-04

## Status

Accepted. Adds step 3c to `window-up` (ADR 0059 added 3b, the weights, on the same principle).

## Context

Window 2, attempt 2 (2026-12-04) armed its timer, applied the 111 resources of cluster phase 1, and then
failed at the plan of phase 2:

```text
Error: Error locating chart
  with module.platform[0].helm_release.keda,
Unable to locate chart keda: read tcp [...]:35020->[2606:50c0:8001::153]:443: read: connection reset by peer
```

The Helm provider downloads every remote chart while it plans, so a repository that cannot be reached
fails the plan, not the apply. In `window-up` that plan comes about 40 minutes after the timer was armed,
with the cluster, the NAT gateway and two system nodes already running. The abort rule then tears all of
it down. Nothing in phase 2 had been created; the attempt cost a cluster for 40 minutes and the window.

The same charts at the same versions had downloaded in every window 1 attempt from 3 to 6. Nothing in the
code changed: the route from the operator's host to GitHub Pages failed for a moment.

Six `helm_release` resources in `infra/cluster/platform` have a remote repository: Karpenter (OCI on
public.ecr.aws), KEDA, kube-prometheus-stack, nvidia-device-plugin, dcgm-exporter and external-secrets
(all HTTPS, four of them on `*.github.io`). The other two releases are local charts in the module.

## Decision

`scripts/charts.sh check` runs `helm pull` for each of the six into a throwaway directory, three attempts
each with a short back-off, and fails if any of them cannot be fetched. `window-up` runs it as step 3c,
after the weights check and before the cost confirmation, so a failure stops the window with nothing armed
and nothing applied.

The list is read from the Terraform: `repository`, `chart` and `version` of every `helm_release` in the
module, with the version resolved from the literal default of its variable in `variables.tf`. No chart
version is written down twice, so a chart bump cannot leave the check pulling the old version. `infra/cluster`
passes none of these variables through; if that changes, or a version is not `var.<name>`, the parser stops
with an error instead of skipping the chart. `charts.sh list` prints what it found, with no network.

Helm's cache, config and data directories point into the throwaway directory for the duration of the check,
so it neither reads nor changes the operator's own Helm setup.

## What it does not do

It does not make the later download certain. The plan fetches the charts again a few minutes to 40 minutes
later, and a route can fail in that gap. The check removes the cases that are already true when the window
opens: a repository that is down, a version removed from the index, a broken route from this host. Vendoring the
six charts into the repository would remove the second download as well, at the cost of committing third
party archives and changing how every chart bump is made. That is a larger decision and is not taken here.

The abort rule is unchanged: a failed platform plan inside a window still means `mise run down`.

## Verification

Run locally on 2026-12-04: `charts.sh list` printed the six releases with the versions in `variables.tf`;
`charts.sh check` pulled all six and exited 0. With two repositories blocked by the command sandbox it
reported each as FAIL with Helm's own error and exited 1. Two defects were found that way and fixed before
commit: `helm pull -d` does not create its destination directory, and an EXIT trap that names a function's
local variable fails under `set -u`.

## Sources

- `helm pull` (`--repo`, `--version`, `--destination`, OCI references).
  https://helm.sh/docs/helm/helm_pull/
- Helm provider `helm_release` `repository`, `chart`, `version`.
  https://registry.terraform.io/providers/hashicorp/helm/3.3.0/docs/resources/release
- Evidence in the working notes: `materials/journal/w2b-up-2026-12-04.log`, `materials/costs/windows.md`
  (window 2, attempt 2).
