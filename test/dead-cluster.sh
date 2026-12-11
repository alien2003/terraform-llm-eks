#!/usr/bin/env bash
# forget_dead_cluster_objects from scripts/lib/dead-cluster.sh, against stubs (ADR 0070).
#
# No cloud and no cluster: `aws_ro` and `terraform` are replaced by shell functions
# that answer from fixtures and record what they were asked. The state fixture is the
# shape window 2, attempt 3 left behind: the platform's helm releases, namespaces and
# dashboards config map, next to AWS objects that must stay, including two whose
# names contain "kubernetes" or "helm_release" but whose types are AWS types.
#
# Run by `mise run lint` and by the CI job of the same name.

set -euo pipefail

# shellcheck source=scripts/lib/common.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../scripts" && pwd)/lib/common.sh"
# shellcheck source=scripts/lib/dead-cluster.sh
. "$REPO_ROOT/scripts/lib/dead-cluster.sh"

require_cmd jq

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/llm-eks-dead-cluster.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

# 14 in-cluster objects, one of them a data source, then 7 that must stay.
cat >"$WORK_DIR/state" <<'EOF'
data.aws_caller_identity.current
module.eks.aws_eks_cluster.this[0]
module.karpenter.aws_sqs_queue.this[0]
module.vpc.aws_nat_gateway.this[0]
module.platform[0].aws_iam_policy.kubernetes_reader
module.platform[0].aws_iam_role.helm_release_reader
module.platform[0].aws_eks_pod_identity_association.this["vllm"]
module.platform[0].data.kubernetes_namespace_v1.default
module.platform[0].helm_release.dcgm_exporter
module.platform[0].helm_release.external_secrets
module.platform[0].helm_release.inference
module.platform[0].helm_release.karpenter
module.platform[0].helm_release.keda
module.platform[0].helm_release.kube_prometheus_stack
module.platform[0].helm_release.nodepools
module.platform[0].helm_release.nvidia_device_plugin
module.platform[0].helm_release.secrets
module.platform[0].kubernetes_config_map_v1.dashboards["llm-eks"]
module.platform[0].kubernetes_namespace_v1.external_secrets
module.platform[0].kubernetes_namespace_v1.inference
module.platform[0].kubernetes_namespace_v1.keda
module.platform[0].kubernetes_namespace_v1.monitoring
EOF
EXPECTED_REMOVED=15
EXPECTED_KEPT=7

# Stubs. DESCRIBE is what DescribeCluster answers: ok, or an error code.
DESCRIBE=ok
STATE_LIST_FAILS=0
RM_FAILS=0
aws_ro() {
  case "$DESCRIBE" in
    ok) echo '{"cluster":{"status":"ACTIVE"}}' ;;
    *) echo "An error occurred ($DESCRIBE) when calling the DescribeCluster operation: x" >&2; return 254 ;;
  esac
}
terraform() {
  shift # -chdir=<dir>
  case "$1 $2" in
    "state list") [ "$STATE_LIST_FAILS" -eq 0 ] || return 1; cat "$WORK_DIR/state" ;;
    "state pull") echo '{"serial":156}' ;;
    "state rm")
      shift 2
      [ "$RM_FAILS" -eq 0 ] || return 1
      printf '%s\n' "$@" >"$WORK_DIR/removed"
      grep -vxF -f "$WORK_DIR/removed" "$WORK_DIR/state" >"$WORK_DIR/state.new" || true
      mv "$WORK_DIR/state.new" "$WORK_DIR/state"
      ;;
    *) echo "unexpected terraform $*" >&2; return 2 ;;
  esac
}

failures=0
pass() { check PASS "$1" "$2"; }
fail() { check FAIL "$1" "$2"; failures=$((failures + 1)); }

reset_case() {
  DESCRIBE="$1"; STATE_LIST_FAILS=0; RM_FAILS=0
  rm -f "$WORK_DIR/removed"
  cp "$WORK_DIR/state.orig" "$WORK_DIR/state"
}
cp "$WORK_DIR/state" "$WORK_DIR/state.orig"
TOTAL="$(wc -l <"$WORK_DIR/state.orig")"

heading "dead-cluster state cleanup (ADR 0070)"

# 1. Cluster gone: exactly the in-cluster objects go, every AWS object stays.
reset_case ResourceNotFoundException
if forget_dead_cluster_objects infra/cluster llm-eks 2>/dev/null &&
   [ "$DEAD_CLUSTER" -eq 1 ] &&
   [ "$(wc -l <"$WORK_DIR/removed")" -eq "$EXPECTED_REMOVED" ] &&
   [ "$(wc -l <"$WORK_DIR/state")" -eq "$EXPECTED_KEPT" ] &&
   ! grep -qE '(^|\.)(data\.)?(helm_release|kubernetes_[a-z0-9_]+)\.' "$WORK_DIR/state" &&
   grep -qx 'module.platform\[0\].aws_iam_policy.kubernetes_reader' "$WORK_DIR/state" &&
   grep -qx 'module.platform\[0\].aws_iam_role.helm_release_reader' "$WORK_DIR/state"; then
  pass "cluster gone" "$EXPECTED_REMOVED of $TOTAL removed, AWS objects kept"
else
  fail "cluster gone" "expected $EXPECTED_REMOVED removed and $EXPECTED_KEPT kept"
fi

# 2-4. Cluster answers, or the answer is not a clean not-found: state untouched.
for answer in ok AccessDeniedException ThrottlingException; do
  reset_case "$answer"
  if forget_dead_cluster_objects infra/cluster llm-eks 2>/dev/null &&
     [ "$DEAD_CLUSTER" -eq 0 ] && [ ! -e "$WORK_DIR/removed" ] &&
     cmp -s "$WORK_DIR/state" "$WORK_DIR/state.orig"; then
    pass "describe: $answer" "state untouched"
  else
    fail "describe: $answer" "state was changed or the cluster was taken for dead"
  fi
done

# 5. Cluster gone, nothing in-cluster left (a second run): no state rm at all.
reset_case ResourceNotFoundException
grep -vE "$IN_CLUSTER_ADDRESS_RE" "$WORK_DIR/state.orig" >"$WORK_DIR/state"
if forget_dead_cluster_objects infra/cluster llm-eks 2>/dev/null && [ ! -e "$WORK_DIR/removed" ]; then
  pass "second run" "nothing to remove, no state rm"
else
  fail "second run" "state rm ran with nothing to remove"
fi

# 6-7. State unreadable, or state rm fails: report failure so down does not destroy.
reset_case ResourceNotFoundException
STATE_LIST_FAILS=1
if ! forget_dead_cluster_objects infra/cluster llm-eks 2>/dev/null && [ ! -e "$WORK_DIR/removed" ]; then
  pass "state unreadable" "returns failure, removes nothing"
else
  fail "state unreadable" "did not fail"
fi
reset_case ResourceNotFoundException
RM_FAILS=1
if ! forget_dead_cluster_objects infra/cluster llm-eks 2>/dev/null; then
  pass "state rm fails" "returns failure"
else
  fail "state rm fails" "did not fail"
fi

if [ "$failures" -ne 0 ]; then
  die "$failures dead-cluster case(s) failed."
fi
info "dead-cluster: 7 cases, 0 failed"
