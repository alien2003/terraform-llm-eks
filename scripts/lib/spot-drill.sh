# shellcheck shell=bash
# Sourced by scripts/spot-drill.sh and test/spot-drill.sh, after scripts/lib/common.sh.
#
# The Spot interruption drill of window 3 (ADR 0072), in two forms:
#
#   warn       the message EC2 would send two minutes before reclaiming the instance,
#              put on Karpenter's interruption queue by hand. Karpenter 1.14.1 parses
#              it like a real one: version "0", source "aws.ec2", detail-type "EC2 Spot
#              Instance Interruption Warning", detail.instance-id. Its action is
#              CordonAndDrain (delete the NodeClaim, graceful termination), and it
#              marks that instance type in that zone as unavailable for Spot.
#   terminate  the instance is terminated with no warning at all. Karpenter still
#              learns of it afterwards, through the EC2 state-change rule that feeds
#              the same queue.
#
# Only a running Spot instance of the GPU NodePool, carrying the project tag, is a
# valid target, and only while a window timer is armed.
# https://github.com/aws/karpenter-provider-aws/tree/v1.14.1/pkg/controllers/interruption

INTERRUPTION_QUEUE_NAME="${NAME_PREFIX}-karpenter-interruption"
GPU_NODEPOOL_NAME="${NAME_PREFIX}-gpu"

# drill_window_open — true when at least one window timer is armed.
drill_window_open() {
  local names
  names="$(aws_ro scheduler list-schedules --group-name "$WINDOW_GROUP_NAME" \
    --region "$WORK_REGION" --output json | jq -r '.Schedules[].Name')" || return 1
  [ -n "$names" ]
}

# drill_check_target <instance id> — prints the instance's zone when it is a valid
# target, otherwise says why not and returns 1.
drill_check_target() {
  local id="$1" json reason
  [[ "$id" =~ ^i-[0-9a-f]{8,17}$ ]] || { error "not an instance id: $id"; return 1; }
  json="$(aws_ro ec2 describe-instances --instance-ids "$id" --region "$WORK_REGION" \
    --output json)" || { error "could not describe $id"; return 1; }
  reason="$(jq -r --arg project "$PROJECT_TAG" --arg pool "$GPU_NODEPOOL_NAME" '
    [.Reservations[].Instances[]] as $i
    | if ($i | length) != 1 then "not exactly one instance"
      else $i[0] as $x
      | ([($x.Tags // [])[] | {(.Key): .Value}] | add // {}) as $t
      | if $x.State.Name != "running" then "state is \($x.State.Name)"
        elif ($x.InstanceLifecycle // "on-demand") != "spot" then "not a Spot instance"
        elif $t.Project != $project then "Project tag is not \($project)"
        elif $t["karpenter.sh/nodepool"] != $pool then "not in NodePool \($pool)"
        else "ok \($x.Placement.AvailabilityZone)" end
      end' <<<"$json")"
  case "$reason" in
    ok\ *) printf '%s\n' "${reason#ok }" ;;
    *) error "$id is not a drill target: $reason"; return 1 ;;
  esac
}

# spot_warning_message <instance id> <account> <region> <time> — the EventBridge
# event as EC2 sends it, which is also the SQS message body Karpenter reads.
spot_warning_message() {
  local id="$1" account="$2" region="$3" time="$4"
  jq -cn --arg id "$id" --arg account "$account" --arg region "$region" --arg time "$time" \
    --arg event "drill-$(date -u +%Y%m%dT%H%M%SZ)-$id" '{
      version: "0",
      id: $event,
      "detail-type": "EC2 Spot Instance Interruption Warning",
      source: "aws.ec2",
      account: $account,
      time: $time,
      region: $region,
      resources: ["arn:aws:ec2:\($region):\($account):instance/\($id)"],
      detail: {"instance-id": $id, "instance-action": "terminate"}
    }'
}

# drill_send_warning <instance id>
drill_send_warning() {
  local id="$1" url body
  url="$(aws_ro sqs get-queue-url --queue-name "$INTERRUPTION_QUEUE_NAME" \
    --region "$WORK_REGION" --query QueueUrl --output text)" || return 1
  body="$(spot_warning_message "$id" "$(account_id)" "$WORK_REGION" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")"
  aws_write sqs send-message --queue-url "$url" --message-body "$body" \
    --region "$WORK_REGION" --output json >/dev/null
}

# drill_terminate <instance id>
drill_terminate() {
  aws_write ec2 terminate-instances --instance-ids "$1" --region "$WORK_REGION" \
    --output json >/dev/null
}
