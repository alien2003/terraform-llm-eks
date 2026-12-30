#!/usr/bin/env bash
# The window-down drain, run for real against a kind cluster (ADR 0066 and addendum).
#
# scripts/test.sh calls this after test/suite.sh. It installs the real CRDs of the
# pinned Karpenter and KEDA charts, applies the project's own nodepools and inference
# charts, scales vLLM to one replica the way KEDA's minReplicaCount 1 does in a
# window, creates a NodeClaim, and then runs drain_karpenter_nodes from
# scripts/lib/drain.sh, the same function window-down runs. There are no controllers,
# so nothing launches and nothing reacts; what is tested is that every patch the
# drain sends is accepted by the real schemas and leaves the cluster in the state
# that stops Karpenter asking for a replacement node:
#
#   ScaledObject  annotated autoscaling.keda.sh/paused-replicas=0
#   Deployment    spec.replicas 0
#   NodePool      spec.limits.cpu "0", for every NodePool
#   NodeClaim     none left, and deleted only after the three above
#
# It creates cluster-scoped CRDs, so it runs only against a kind context with none of
# those CRDs present, and removes everything it created.

set -euo pipefail

# shellcheck source=scripts/lib/common.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../scripts" && pwd)/lib/common.sh"

# scripts/test.sh exports the kind cluster's kubeconfig; without it this refuses
# rather than fall back to the one in the home directory (Rule 1).
export KUBECONFIG="${KUBECONFIG:?run this through scripts/test.sh, which exports the kind cluster kubeconfig}"

require_cmd kubectl helm jq

NS="llm-eks-drain-test"
CHART_DIR="$REPO_ROOT/infra/cluster/platform/charts"
CRDS=(nodepools.karpenter.sh nodeclaims.karpenter.sh ec2nodeclasses.karpenter.k8s.aws scaledobjects.keda.sh)

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/llm-eks-drain.XXXXXX")"
INSTALLED_CRDS=0

cleanup() {
  kubectl delete namespace "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if [ "$INSTALLED_CRDS" -eq 1 ]; then
    kubectl delete nodeclaims.karpenter.sh,nodepools.karpenter.sh,ec2nodeclasses.karpenter.k8s.aws \
      --all --ignore-not-found --wait=false >/dev/null 2>&1 || true
    kubectl delete -f "$WORK_DIR/crds.yaml" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

heading "drain test — context $(kubectl config current-context 2>/dev/null || echo none)"

case "$(kubectl config current-context 2>/dev/null)" in
  kind-*) ;;
  *) die "this installs cluster-scoped CRDs and runs only against a kind context." ;;
esac
for crd in "${CRDS[@]}"; do
  if kubectl get crd "$crd" >/dev/null 2>&1; then
    die "CRD $crd already exists here. This test installs and removes its own; run it on a fresh kind cluster."
  fi
done

# ------------------------------------------------------------------ the CRDs
charts="$("$REPO_ROOT/scripts/charts.sh" list)"
IFS=$'\t' read -r _ k_repo k_chart k_version <<<"$(awk -F'\t' '$1 == "karpenter"' <<<"$charts")"
IFS=$'\t' read -r _ e_repo e_chart e_version <<<"$(awk -F'\t' '$1 == "keda"' <<<"$charts")"

# Each fetch is checked on its own and retried. They used to share one { ...; } group
# whose status was the last command's, so a failed Karpenter fetch (a network blip on
# the chart registry) went unnoticed and the test died later on "CRD not found".
fetch() { # fetch OUT CMD...: three attempts, 10 and 20 s apart
  local out="$1" attempt; shift
  for attempt in 1 2 3; do
    "$@" >"$out" 2>>"$WORK_DIR/crds.err" && [ -s "$out" ] && return 0
    [ "$attempt" -lt 3 ] && sleep $((attempt * 10))
  done
  return 1
}
fetch "$WORK_DIR/karpenter-crds.yaml" helm show crds "$k_repo/$k_chart" --version "$k_version" ||
  die "could not fetch the Karpenter CRDs: $(tail -c 200 "$WORK_DIR/crds.err" | tr '\n' ' ')"
fetch "$WORK_DIR/keda-crds.yaml" helm template keda "$e_chart" --repo "$e_repo" --version "$e_version" \
  --show-only templates/crds/crd-scaledobjects.yaml ||
  die "could not fetch the KEDA ScaledObject CRD: $(tail -c 200 "$WORK_DIR/crds.err" | tr '\n' ' ')"
{ cat "$WORK_DIR/karpenter-crds.yaml"; echo "---"; cat "$WORK_DIR/keda-crds.yaml"; } >"$WORK_DIR/crds.yaml"

INSTALLED_CRDS=1
kubectl apply --server-side -f "$WORK_DIR/crds.yaml" >/dev/null
kubectl wait --for=condition=Established "${CRDS[@]/#/crd/}" --timeout=60s >/dev/null
check PASS "CRDs" "karpenter $k_version, keda $e_version"

# ------------------------------------------------------------------ the objects
kubectl create namespace "$NS" >/dev/null

# Applied one object at a time: the inference chart's ServiceMonitor has no CRD here.
apply_chart() {
  local chart="$1" ns="$2" doc_dir="$WORK_DIR/$1" doc
  mkdir -p "$doc_dir"
  helm template t "$CHART_DIR/$chart" --namespace "$ns" |
    awk -v dir="$doc_dir" '
      BEGIN { n = 0; file = sprintf("%s/%04d.yaml", dir, n) }
      /^---[[:space:]]*$/ { n++; file = sprintf("%s/%04d.yaml", dir, n); next }
      { print > file }'
  for doc in "$doc_dir"/*.yaml; do
    grep -q '^kind:' "$doc" || continue
    grep -q '^kind: ServiceMonitor' "$doc" && continue
    kubectl apply -n "$ns" -f "$doc" >/dev/null
  done
}
apply_chart llm-eks-nodepools "$NS"
apply_chart llm-eks-inference "$NS"

# As in a window after the wake: KEDA's minReplicaCount 1 holds the Deployment at 1.
kubectl -n "$NS" scale deployment vllm --replicas=1 >/dev/null

gpu_pool="$(kubectl get nodepools.karpenter.sh -o json |
  jq -r '[.items[] | select(.metadata.name | test("gpu"))][0].metadata.name')"
gpu_class="$(kubectl get nodepools.karpenter.sh "$gpu_pool" -o jsonpath='{.spec.template.spec.nodeClassRef.name}')"
kubectl apply -f - >/dev/null <<EOF
apiVersion: karpenter.sh/v1
kind: NodeClaim
metadata:
  name: drain-test-gpu
  labels:
    karpenter.sh/nodepool: $gpu_pool
spec:
  nodeClassRef:
    group: karpenter.k8s.aws
    kind: EC2NodeClass
    name: $gpu_class
  requirements:
    - key: karpenter.sh/capacity-type
      operator: In
      values: ["spot"]
EOF
check PASS "objects" "project nodepools and inference charts, vllm at 1 replica, 1 NodeClaim in $gpu_pool"

# The GPU class asks for the NVMe instance store as RAID0 (ADR 0075). The stored object
# is what Karpenter reads, and a value outside the CRD's enum must be refused here
# rather than discovered as a NodeClass that never turns Ready in a window.
stored_policy="$(kubectl get ec2nodeclasses.karpenter.k8s.aws "$gpu_class" -o jsonpath='{.spec.instanceStorePolicy}')"
if [ "$stored_policy" = "RAID0" ]; then
  check PASS "gpu instance store" "$gpu_class stored with instanceStorePolicy RAID0"
else
  check FAIL "gpu instance store" "$gpu_class has instanceStorePolicy '${stored_policy}', want RAID0"
fi
if kubectl get ec2nodeclasses.karpenter.k8s.aws "$gpu_class" -o json |
     jq '.spec.instanceStorePolicy = "RAID1"' |
     kubectl apply --dry-run=server -f - >/dev/null 2>&1; then
  check FAIL "instance store enum" "the API server accepted instanceStorePolicy RAID1"
else
  check PASS "instance store enum" "RAID1 refused by the CRD"
fi

# SOCI parallel pull is off by default (ADR 0081): the stored GPU class carries no
# userData. With the switch on, the CRD must accept the class and keep the
# NodeConfig with the FastImagePull gate as written.
stored_user_data="$(kubectl get ec2nodeclasses.karpenter.k8s.aws "$gpu_class" -o jsonpath='{.spec.userData}')"
if [ -z "$stored_user_data" ]; then
  check PASS "fast image pull off" "$gpu_class has no userData by default"
else
  check FAIL "fast image pull off" "$gpu_class has userData by default"
fi
fip_user_data="$(helm template t "$CHART_DIR/llm-eks-nodepools" --namespace "$NS" \
  --set gpu.fastImagePull=true --show-only templates/ec2nodeclass-gpu.yaml |
  kubectl apply --dry-run=server -o jsonpath='{.spec.userData}' -f - 2>"$WORK_DIR/fip.err" || true)"
if grep -q 'FastImagePull: true' <<<"$fip_user_data"; then
  check PASS "fast image pull on" "the CRD accepts the class with the FastImagePull NodeConfig"
else
  check FAIL "fast image pull on" "not stored: $(head -c 200 "$WORK_DIR/fip.err" | tr '\n' ' ')"
fi

# The kubelet status frequency (ADR 0087) is off by default, which the check above
# already shows: no userData. Set, it must reach the stored class with a baked AMI
# too, where FastImagePull is dropped, and carry the report frequency with it.
nsuf_user_data="$(helm template t "$CHART_DIR/llm-eks-nodepools" --namespace "$NS" \
  --set gpu.nodeStatusUpdateFrequency=2s --set gpu.fastImagePull=true \
  --set gpu.bakedAmi.id=ami-0123456789abcdef0 --set gpu.bakedAmi.snapshotID=snap-0123456789abcdef0 \
  --show-only templates/ec2nodeclass-gpu.yaml |
  kubectl apply --dry-run=server -o jsonpath='{.spec.userData}' -f - 2>"$WORK_DIR/nsuf.err" || true)"
if grep -q 'nodeStatusUpdateFrequency: "2s"' <<<"$nsuf_user_data" &&
   grep -q 'nodeStatusReportFrequency: "5m"' <<<"$nsuf_user_data" &&
   ! grep -q 'FastImagePull' <<<"$nsuf_user_data"; then
  check PASS "kubelet status frequency" "baked class stored with 2s and 5m, and without FastImagePull"
else
  check FAIL "kubelet status frequency" "not stored: $(head -c 200 "$WORK_DIR/nsuf.err" | tr '\n' ' ')"
fi

# ------------------------------------------------------------------ the drain
# shellcheck source=scripts/lib/drain.sh
. "$REPO_ROOT/scripts/lib/drain.sh"
DRAIN_KUBECONFIG="$KUBECONFIG"
DRAIN_TIMEOUT=60
DRAIN_POLL=2

drain_karpenter_nodes 2>&1 | tee "$WORK_DIR/drain.out" >&2

# ------------------------------------------------------------------ the result
# expect NAME WANT GOT DETAIL
expect() {
  if [ "$3" = "$2" ]; then check PASS "$1" "$4"; else check FAIL "$1" "$4"; fi
}

paused="$(kubectl -n "$NS" get scaledobject vllm -o json |
  jq -r '.metadata.annotations["autoscaling.keda.sh/paused-replicas"] // "absent"')"
expect "scaledobject paused at 0" 0 "$paused" "paused-replicas=$paused"

replicas="$(kubectl -n "$NS" get deployment vllm -o jsonpath='{.spec.replicas}')"
expect "deployment at 0" 0 "$replicas" "spec.replicas=$replicas"

open_pools="$(kubectl get nodepools.karpenter.sh -o json |
  jq -r '[.items[] | select((.spec.limits.cpu // "unset" | tostring) != "0") | .metadata.name] | join(", ")')"
expect "nodepools closed" "" "$open_pools" "still open: ${open_pools:-none}"

claims="$(kubectl get nodeclaims.karpenter.sh --no-headers 2>/dev/null | wc -l | tr -d ' ')"
expect "nodeclaims gone" 0 "$claims" "$claims left"

# The order is the point: the NodeClaim must go after the workload and the pools.
last_quiesce="$(grep -nE 'paused at 0|scaled to 0|nodepool closed' "$WORK_DIR/drain.out" | tail -n 1 | cut -d: -f1 || true)"
drained="$(grep -n 'Karpenter nodes drained' "$WORK_DIR/drain.out" | head -n 1 | cut -d: -f1 || true)"
if [ -n "$last_quiesce" ] && [ -n "$drained" ] && [ "$last_quiesce" -lt "$drained" ]; then
  check PASS "order" "workload and pools closed before the NodeClaims were deleted"
else
  check FAIL "order" "quiesce line ${last_quiesce:-none}, drained line ${drained:-none}"
fi

check_summary "drain test"
