#!/usr/bin/env bash
# scripts/lib/spot-drill.sh against stubs (ADR 0072). No cloud: aws_ro, aws_write and
# account_id are shell functions that answer from fixtures and record what they were
# asked. Run by `mise run lint` and the CI job "window script units".

set -euo pipefail

# shellcheck source=scripts/lib/common.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../scripts" && pwd)/lib/common.sh"
# shellcheck source=scripts/lib/spot-drill.sh
. "$REPO_ROOT/scripts/lib/spot-drill.sh"

require_cmd jq

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/llm-eks-spot-drill.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

ID=i-0123456789abcdef0
SCHEDULES='{"Schedules":[{"Name":"llm-eks-window-3"}]}'
# instance <state> <lifecycle or empty> <Project> <nodepool>
instance() {
  jq -cn --arg id "$ID" --arg s "$1" --arg l "$2" --arg p "$3" --arg n "$4" '{Reservations:[{Instances:[
    ({InstanceId:$id, State:{Name:$s}, Placement:{AvailabilityZone:"us-east-1b"},
      Tags:[{Key:"Project",Value:$p},{Key:"karpenter.sh/nodepool",Value:$n}]}
     + (if $l == "" then {} else {InstanceLifecycle:$l} end))]}]}'
}
INSTANCE="$(instance running spot "$PROJECT_TAG" "$GPU_NODEPOOL_NAME")"

aws_ro() {
  case "$1 $2" in
    "scheduler list-schedules") printf '%s\n' "$SCHEDULES" ;;
    "ec2 describe-instances") printf '%s\n' "$INSTANCE" ;;
    "sqs get-queue-url") printf 'https://sqs.us-east-1.amazonaws.com/000000000000/%s\n' "$4" ;;
    *) echo "unexpected aws_ro $*" >&2; return 2 ;;
  esac
}
aws_write() { printf '%s\n' "$@" >"$WORK_DIR/write"; }
account_id() { echo 000000000000; }

failures=0
pass() { check PASS "$1" "$2"; }
fail() { check FAIL "$1" "$2"; failures=$((failures + 1)); }

heading "spot interruption drill (ADR 0072)"

# 1. The message has every field Karpenter 1.14.1's spot interruption parser routes on.
msg="$(spot_warning_message "$ID" 000000000000 us-east-1 2026-12-11T12:00:00Z)"
if jq -e --arg id "$ID" '.version == "0" and .source == "aws.ec2"
     and .["detail-type"] == "EC2 Spot Instance Interruption Warning"
     and .detail["instance-id"] == $id and .detail["instance-action"] == "terminate"
     and .resources == ["arn:aws:ec2:us-east-1:000000000000:instance/\($id)"]
     and (.id | startswith("drill-"))' <<<"$msg" >/dev/null; then
  pass "message" "version, source, detail-type, detail, resources"
else
  fail "message" "$msg"
fi

# 2. A valid target prints its zone.
if [ "$(drill_check_target "$ID" 2>/dev/null)" = "us-east-1b" ]; then
  pass "valid target" "running, spot, project, GPU NodePool"
else
  fail "valid target" "refused"
fi

# 3-7. Every refusal.
refuse() {
  local label="$1" id="$2"
  if drill_check_target "$id" >/dev/null 2>&1; then fail "refuses: $label" "accepted"; else pass "refuses: $label" "$3"; fi
}
INSTANCE="$(instance running "" "$PROJECT_TAG" "$GPU_NODEPOOL_NAME")"; refuse "on-demand" "$ID" "no InstanceLifecycle"
INSTANCE="$(instance running spot other "$GPU_NODEPOOL_NAME")"; refuse "other project" "$ID" "Project=other"
INSTANCE="$(instance running spot "$PROJECT_TAG" "${NAME_PREFIX}-general")"; refuse "general NodePool" "$ID" "system capacity is not a target"
INSTANCE="$(instance shutting-down spot "$PROJECT_TAG" "$GPU_NODEPOOL_NAME")"; refuse "not running" "$ID" "shutting-down"
INSTANCE="$(instance running spot "$PROJECT_TAG" "$GPU_NODEPOOL_NAME")"; refuse "malformed id" "i-xyz; rm" "rejected before any call"

# 8. No armed timer, no drill.
SCHEDULES='{"Schedules":[]}'
if drill_window_open; then fail "window closed" "treated as open"; else pass "window closed" "no timer, refused"; fi
SCHEDULES='{"Schedules":[{"Name":"llm-eks-window-3"}]}'

# 9. warn sends that message to the interruption queue.
rm -f "$WORK_DIR/write"
drill_send_warning "$ID"
if grep -qx "https://sqs.us-east-1.amazonaws.com/000000000000/$INTERRUPTION_QUEUE_NAME" "$WORK_DIR/write" &&
   grep -qx 'send-message' "$WORK_DIR/write" &&
   grep -F '"detail-type":"EC2 Spot Instance Interruption Warning"' "$WORK_DIR/write" | jq -e --arg id "$ID" '.detail["instance-id"] == $id' >/dev/null; then
  pass "warn" "send-message to $INTERRUPTION_QUEUE_NAME"
else
  fail "warn" "$(tr '\n' ' ' <"$WORK_DIR/write")"
fi

# 10. terminate terminates that instance and nothing else.
rm -f "$WORK_DIR/write"
drill_terminate "$ID"
if [ "$(tr '\n' ' ' <"$WORK_DIR/write")" = "ec2 terminate-instances --instance-ids $ID --region $WORK_REGION --output json " ]; then
  pass "terminate" "one instance"
else
  fail "terminate" "$(tr '\n' ' ' <"$WORK_DIR/write")"
fi

[ "$failures" -eq 0 ] || die "$failures spot drill case(s) failed."
info "spot drill: 10 cases, 0 failed"
