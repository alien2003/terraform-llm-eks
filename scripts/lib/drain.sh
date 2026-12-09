# shellcheck shell=bash
# Sourced by scripts/window-down.sh and test/drain.sh, after scripts/lib/common.sh.
#
# drain_karpenter_nodes — stop the GPU workload from asking for nodes, then delete
# every NodeClaim and wait for them to be gone, while the cluster, its NAT gateway and
# the Karpenter controller are all still up.
#
# The nodepools release cannot uninstall until its EC2NodeClass and NodePool lose
# Karpenter's termination finalizers, and those go only when every node they
# launched has terminated. In window 1, attempt 6 (2026-11-30) the GPU node was
# still draining when Helm's per-operation timeout ran out and the platform destroy
# failed (ADR 0066). Deleting the NodeClaims first makes Karpenter terminate its
# nodes now, so the uninstall finds nothing to wait for.
#
# Deleting them alone is not enough. In window 2, attempt 4 (2026-12-09) the vLLM
# Deployment still wanted one replica when the NodeClaim went, its pod went Pending,
# and Karpenter asked EC2 for a replacement GPU node three times in six minutes
# during the teardown. The 8 vCPU Spot quota refused all three; nothing in the
# project did. So two things happen before the delete (ADR 0066, addendum):
#
#   1. Every KEDA ScaledObject is paused at zero replicas with the
#      autoscaling.keda.sh/paused-replicas annotation, and its target Deployment is
#      scaled to 0 directly as well, so the pod goes even if KEDA is not running.
#   2. Every NodePool's spec.limits.cpu is set to "0". Karpenter does not provision
#      past a NodePool's limits, so even a pod that turns up Pending later cannot get
#      a node. The NodePools are deleted by the destroy that follows anyway.
#
# Best effort throughout: no kubectl, no kubeconfig or an unreachable cluster skips
# it, a resource type whose CRD is absent is skipped, and a drain that runs out of
# time is a warning. The destroy and the audit still decide.
# https://keda.sh/docs/2.22/concepts/scaling-deployments/#pausing-autoscaling
# https://github.com/aws/karpenter-provider-aws/blob/main/pkg/apis/crds/karpenter.sh_nodepools.yaml
# https://github.com/aws/karpenter-provider-aws/blob/main/designs/termination.md

# The kubeconfig every call here uses. window-down points it at the window's;
# test/drain.sh at the kind cluster's.
: "${DRAIN_KUBECONFIG:=${WINDOW_KUBECONFIG:-}}"
# How long to wait for NodeClaims to go, in seconds. The test sets it short.
: "${DRAIN_TIMEOUT:=600}"

_dk() {
  kubectl --kubeconfig "$DRAIN_KUBECONFIG" --request-timeout=20s "$@"
}

# quiesce_gpu_workloads — steps 1 and 2 above. Prints one check line per object.
quiesce_gpu_workloads() {
  local line ns name kind target
  if _dk get scaledobjects.keda.sh -A --no-headers >/dev/null 2>&1; then
    while IFS=$'\t' read -r ns name kind target; do
      [ -n "$name" ] || continue
      if _dk -n "$ns" annotate scaledobject "$name" \
           autoscaling.keda.sh/paused-replicas=0 --overwrite >/dev/null 2>&1; then
        check PASS "paused at 0" "scaledobject $ns/$name"
      else
        check WARN "paused at 0" "could not annotate scaledobject $ns/$name"
      fi
      # scaleTargetRef.kind defaults to Deployment when it is not set.
      if [ "${kind:-Deployment}" = "Deployment" ] && [ -n "$target" ]; then
        if _dk -n "$ns" scale deployment "$target" --replicas=0 >/dev/null 2>&1; then
          check PASS "scaled to 0" "deployment $ns/$target"
        else
          check WARN "scaled to 0" "could not scale deployment $ns/$target"
        fi
      fi
    done < <(_dk get scaledobjects.keda.sh -A -o json 2>/dev/null | jq -r '.items[] |
      [.metadata.namespace, .metadata.name,
       (.spec.scaleTargetRef.kind // "Deployment"), (.spec.scaleTargetRef.name // "")] | @tsv')
  fi

  if _dk get nodepools.karpenter.sh --no-headers >/dev/null 2>&1; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      if _dk patch nodepool "$line" --type merge \
           -p '{"spec":{"limits":{"cpu":"0"}}}' >/dev/null 2>&1; then
        check PASS "nodepool closed" "$line: limits.cpu 0, no new nodes"
      else
        check WARN "nodepool closed" "could not patch nodepool $line"
      fi
    done < <(_dk get nodepools.karpenter.sh -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
  fi
}

drain_karpenter_nodes() {
  local deadline count
  command -v kubectl >/dev/null 2>&1 || return 0
  command -v jq >/dev/null 2>&1 || return 0
  [ -n "$DRAIN_KUBECONFIG" ] && [ -s "$DRAIN_KUBECONFIG" ] || return 0
  if ! count="$(_dk get nodeclaims --no-headers 2>/dev/null | wc -l)"; then
    return 0
  fi
  [ "$count" -gt 0 ] || return 0
  info "--- draining $count Karpenter NodeClaim(s) before the platform destroy"
  quiesce_gpu_workloads
  _dk delete nodeclaims --all --wait=false >/dev/null 2>&1 || true
  deadline=$(($(date +%s) + DRAIN_TIMEOUT))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    count="$(_dk get nodeclaims --no-headers 2>/dev/null | wc -l)" || count=1
    if [ "$count" -eq 0 ]; then
      check PASS "Karpenter nodes drained" "no NodeClaims left"
      return 0
    fi
    sleep "${DRAIN_POLL:-15}"
  done
  warn "NodeClaims still present after $((DRAIN_TIMEOUT / 60)) minute(s); continuing to the destroy."
}
