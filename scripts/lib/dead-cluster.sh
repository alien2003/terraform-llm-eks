# shellcheck shell=bash
# Sourced by scripts/window-down.sh and test/dead-cluster.sh, after scripts/lib/common.sh.
#
# forget_dead_cluster_objects <stack dir> <cluster name> — when the EKS cluster is
# gone, drop the objects that lived inside it from the stack's state, so the destroy
# that follows does not try to reach them through an API server that no longer exists.
#
# Window 2, attempt 3 (2026-12-08): the one-shot timer fired, the kill Lambda and then
# the sweeper deleted the node group, the NAT gateway and the cluster. The cluster
# state still held 15 helm_release and kubernetes_* objects. Refreshing any of them
# means asking the dead endpoint, so `mise run down` could not destroy the rest of the
# stack until they were removed from state by hand the next day (ADR 0070).
#
# What goes: helm_release, kubernetes_* and kubectl_* addresses, resources and data
# sources, at any module depth. They exist only inside the cluster, so with the
# cluster gone there is nothing left to destroy for them. Everything with an AWS API
# (IAM roles, Pod Identity associations, the cluster record itself) stays, and the
# destroy removes it or finds it already gone.
#
# One-sided, like the audit's EKS check: only ResourceNotFoundException from
# DescribeCluster makes the cluster gone. A cluster that answers, AccessDenied,
# throttling or any other error leaves the state untouched, and the destroy runs as
# before. The state bucket is versioned (infra/bootstrap/buckets.tf), so the version
# before the removal is the backup; its serial is printed for that reason.
# https://docs.aws.amazon.com/eks/latest/APIReference/API_DescribeCluster.html
# https://developer.hashicorp.com/terraform/cli/commands/state/rm

# Matches `terraform state list` addresses of objects that live inside a cluster.
IN_CLUSTER_ADDRESS_RE='^(module\.[A-Za-z0-9_-]+(\[[^]]*\])?\.)*(data\.)?(helm_release|kubernetes_[a-z0-9_]+|kubectl_[a-z0-9_]+)\.'

# cluster_is_gone <cluster name> — true only on ResourceNotFoundException.
cluster_is_gone() {
  local name="$1" err
  if err="$(aws_ro eks describe-cluster --name "$name" --region "$WORK_REGION" \
       --output json 2>&1 >/dev/null)"; then
    return 1
  fi
  [[ "$err" =~ \(ResourceNotFoundException\) ]]
}

# Returns 0 when there was nothing to do or the removal succeeded, 1 when the state
# could not be read or `state rm` failed. Sets DEAD_CLUSTER=1 when the cluster is gone,
# so the caller can skip the kubectl drain as well.
# DEAD_CLUSTER is read by window-down.sh, which shellcheck does not see from here.
# shellcheck disable=SC2034
DEAD_CLUSTER=0
# shellcheck disable=SC2034
forget_dead_cluster_objects() {
  local dir="$1" name="$2" state serial
  local -a addresses=()
  DEAD_CLUSTER=0

  if ! cluster_is_gone "$name"; then
    return 0
  fi
  DEAD_CLUSTER=1
  warn "cluster $name does not exist, but $dir may still list objects inside it."

  if ! state="$(terraform -chdir="$dir" state list 2>/dev/null)"; then
    error "could not read the state of $dir; not removing anything."
    return 1
  fi
  mapfile -t addresses < <(grep -E "$IN_CLUSTER_ADDRESS_RE" <<<"$state" || true)
  if [ "${#addresses[@]}" -eq 0 ]; then
    check PASS "dead cluster" "no in-cluster objects left in state"
    return 0
  fi

  serial="$(terraform -chdir="$dir" state pull 2>/dev/null | jq -r '.serial // "unknown"' 2>/dev/null || true)"
  info "removing ${#addresses[@]} in-cluster objects from state (serial ${serial:-unknown} before; the bucket keeps that version):"
  printf '  %s\n' "${addresses[@]}" >&2
  if ! terraform -chdir="$dir" state rm "${addresses[@]}" >/dev/null; then
    error "terraform state rm failed in $dir."
    return 1
  fi
  check PASS "dead cluster" "${#addresses[@]} in-cluster objects removed from state"
}
