#!/usr/bin/env bash
# scripts/spot-drill.sh warn|terminate <instance id>
#
# Window 3's Spot interruption drill (ADR 0072). Run inside an open window only, by
# hand, one call per drill; it is not a mise task and nothing calls it.
#
#   warn       put an EC2 Spot Instance Interruption Warning for the instance on
#              Karpenter's interruption queue, as EC2 would two minutes before a
#              reclaim. Karpenter drains the node and replaces it.
#   terminate  terminate the instance with no warning.
#
# Refuses unless a window timer is armed and the instance is a running Spot instance
# of the GPU NodePool with the project tag. Prints the UTC time of the action, which
# is the zero of the drill's timeline.

set -euo pipefail

# shellcheck source=scripts/lib/common.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
# shellcheck source=scripts/lib/spot-drill.sh
. "$REPO_ROOT/scripts/lib/spot-drill.sh"

require_cmd aws jq

[ "$#" -eq 2 ] || die "usage: scripts/spot-drill.sh warn|terminate <instance id>"
mode="$1"
id="$2"
case "$mode" in warn|terminate) ;; *) die "usage: scripts/spot-drill.sh warn|terminate <instance id>" ;; esac

aws_available || die "no usable AWS credentials; check with 'mise run auth operator'."
drill_window_open || die "no window timer is armed in $WINDOW_GROUP_NAME. The drill runs inside an open window only."
zone="$(drill_check_target "$id")" || die "refusing to touch $id."

# A billable change, and the window is open: the same gate up and down set.
export LLM_EKS_WINDOW_WRITE=1
at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
case "$mode" in
  warn) drill_send_warning "$id" ;;
  terminate) drill_terminate "$id" ;;
esac
check PASS "spot drill $mode" "$id in $zone at $at"
