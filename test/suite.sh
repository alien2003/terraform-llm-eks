#!/usr/bin/env bash
# The integration cases. scripts/test.sh builds the cluster and calls this; this file
# knows nothing about how the cluster came to exist, which is what lets it also be
# pointed at a real one.
#
# It requires a working kubectl context and nothing else. It creates namespaces and
# renders manifests; apart from the Grafana case below, which installs into a namespace
# of its own and removes it, it applies nothing for real. Every chart apply is a
# server-side dry run, which is the interesting kind: it goes through admission and schema validation
# on a live API server, so it catches the things `helm template` and kubeconform
# cannot — a field the API rejects, a name that is too long, an immutable field set.
#
# It deliberately does not set KUBECONFIG. scripts/test.sh exports a workspace-local
# one before it creates anything, because kind writes to that file; this script only
# reads the current context and talks to the API server, and being pointable at a
# cluster the reader already has is the whole reason it is a separate file.
#
# Custom resources whose CRDs are not installed here are reported SKIPPED rather than
# failed. Karpenter, KEDA and the Prometheus operator define theirs on the real
# cluster, and pretending a kind cluster can validate them would be a lie the suite
# tells itself.

set -euo pipefail

# shellcheck source=scripts/lib/common.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../scripts" && pwd)/lib/common.sh"

require_cmd kubectl helm jq

NAMESPACE="${LLM_EKS_TEST_NAMESPACE:-llm-eks-test}"
CHART_DIR="$REPO_ROOT/infra/cluster/platform/charts"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/llm-eks-suite.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

heading "integration suite — context $(kubectl config current-context 2>/dev/null || echo none)"

# ------------------------------------------------------------------ the cluster

if kubectl version --request-timeout=10s >/dev/null 2>&1; then
  check PASS "api server reachable" "$(kubectl config current-context)"
else
  die "no reachable Kubernetes API server. scripts/test.sh should have created one; run it rather than this file."
fi

# `kind create cluster --wait` waits for the control plane only. In CI the worker has
# joined by then but is not yet Ready, and a check taken a second later failed on every
# run since the first one. So the suite waits for every node, and the check below
# reports whatever is still not Ready when the wait gives up.
kubectl wait --for=condition=Ready nodes --all --timeout=120s >/dev/null 2>&1 || true

not_ready="$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 != "Ready" { print $1 }')"
node_count="$(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')"
if [ -z "$not_ready" ] && [ "$node_count" -gt 0 ]; then
  check PASS "nodes ready" "$node_count/$node_count"
else
  check FAIL "nodes ready" "not ready: ${not_ready:-<no nodes at all>}"
fi

# The kind config labels one worker the way the real system node group is labelled.
# A chart that selects on it has somewhere to go.
if kubectl get nodes -l llm-eks.io/role=system --no-headers 2>/dev/null | grep -q .; then
  check PASS "system role label" "llm-eks.io/role=system present"
else
  check FAIL "system role label" "no node carries llm-eks.io/role=system; test/kind-cluster.yaml sets it"
fi

kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml |
  kubectl apply -f - >/dev/null 2>&1 || true

# ------------------------------------------------------------------ the charts

if [ ! -d "$CHART_DIR" ]; then
  check SKIP "charts" "no $CHART_DIR yet"
else
  mapfile -t CHARTS < <(find "$CHART_DIR" -maxdepth 2 -name Chart.yaml -print0 2>/dev/null |
    xargs -0 -n1 dirname 2>/dev/null | sort -u)

  if [ "${#CHARTS[@]}" -eq 0 ]; then
    check SKIP "charts" "no Chart.yaml under $CHART_DIR"
  fi

  for chart in "${CHARTS[@]}"; do
    name="$(basename "$chart")"
    rendered="$WORK_DIR/$name.yaml"

    if ! helm template "$name" "$chart" --namespace "$NAMESPACE" >"$rendered" 2>"$WORK_DIR/$name.err"; then
      check FAIL "render $name" "$(head -c 160 "$WORK_DIR/$name.err" | tr '\n' ' ')"
      continue
    fi
    check PASS "render $name" "$(grep -c '^kind:' "$rendered") objects"

    # One document at a time, so that a custom resource with no CRD skips itself
    # instead of taking the whole chart down with it.
    doc_dir="$WORK_DIR/$name-docs"
    mkdir -p "$doc_dir"
    awk -v dir="$doc_dir" '
      BEGIN { n = 0; file = sprintf("%s/%04d.yaml", dir, n) }
      /^---[[:space:]]*$/ { n++; file = sprintf("%s/%04d.yaml", dir, n); next }
      { print > file }
    ' "$rendered"

    applied=0
    skipped=0
    failed=0
    for doc in "$doc_dir"/*.yaml; do
      [ -s "$doc" ] || continue
      grep -q '^kind:' "$doc" || continue

      kind_name="$(sed -n 's/^kind:[[:space:]]*//p' "$doc" | head -n 1)"

      if kubectl apply --dry-run=server --namespace "$NAMESPACE" -f "$doc" \
           >"$WORK_DIR/apply.out" 2>&1; then
        applied=$((applied + 1))
      elif grep -qiE 'no matches for kind|could not find the requested resource|ensure CRDs are installed' \
             "$WORK_DIR/apply.out"; then
        skipped=$((skipped + 1))
        note "  skipped $kind_name: its CRD is not installed on a kind cluster"
      else
        failed=$((failed + 1))
        error "  $kind_name rejected by the API server:"
        sed 's/^/      /' "$WORK_DIR/apply.out" >&2
      fi
    done

    if [ "$failed" -eq 0 ]; then
      check PASS "server dry-run $name" "$applied validated, $skipped skipped for missing CRDs"
    else
      check FAIL "server dry-run $name" "$failed rejected, $applied validated, $skipped skipped"
    fi
  done
fi

# ------------------------------------------------------------------ loaders
#
# The loop above renders the inference chart with its defaults, which since window 5
# is the stream loader (ADR 0078). The two loaders differ in four places: the init
# container, the models volume, what --model is (an s3:// prefix with runai_streamer,
# or the staged directory), and the Region in the environment. Each loader is rendered
# on its own, the API server checks it, and jq checks the four places.

loader_check() {
  local loader="$1" expect="$2" detail="$3"
  local doc="$WORK_DIR/inference-$loader.yaml"
  if helm template t "$CHART_DIR/llm-eks-inference" --namespace "$NAMESPACE" \
       --set "weights.loader=$loader" --show-only templates/deployment.yaml >"$doc" 2>"$WORK_DIR/$loader.err"; then
    if kubectl apply --dry-run=server --namespace "$NAMESPACE" -f "$doc" -o json >"$WORK_DIR/$loader.json" 2>"$WORK_DIR/$loader.err" &&
       jq -e ".spec.template.spec as \$p | $expect" "$WORK_DIR/$loader.json" >/dev/null; then
      check PASS "$loader loader" "$detail"
    else
      check FAIL "$loader loader" "$(head -c 200 "$WORK_DIR/$loader.err" | tr '\n' ' ')"
    fi
  else
    check FAIL "$loader loader" "render: $(head -c 160 "$WORK_DIR/$loader.err" | tr '\n' ' ')"
  fi
}

# shellcheck disable=SC2016 # $p is a jq variable, not a shell one.
loader_check stream '($p.initContainers // [] | length) == 0
  and ([$p.volumes[].name] | index("models") == null)
  and ($p.containers[0].args | index("runai_streamer") != null)
  and ($p.containers[0].args[($p.containers[0].args | index("--model")) + 1] | startswith("s3://"))
  and ([$p.containers[0].env[].name] | index("AWS_REGION") != null)' \
  "Deployment accepted; no init container, no models volume, s3:// with runai_streamer"

# shellcheck disable=SC2016
loader_check copy '([$p.initContainers[].name] | index("stage-weights") != null)
  and ([$p.volumes[].name] | index("models") != null)
  and ($p.containers[0].args | index("runai_streamer") == null)
  and ($p.containers[0].args[($p.containers[0].args | index("--model")) + 1] | startswith("/models/"))' \
  "Deployment accepted; stage-weights init container, models volume, --model on disk"

# ------------------------------------------------------------------ startup probe
#
# The startup probe checks every 2 s and still allows a 900 s start (ADR 0087). The
# Deployment the API server accepted in the stream loader case above is the default.

# shellcheck disable=SC2016 # $c is a jq variable, not a shell one.
if jq -e '.spec.template.spec.containers[0] as $c
     | $c.startupProbe.periodSeconds <= 2
     and ($c.startupProbe.periodSeconds * $c.startupProbe.failureThreshold) >= 900
     and $c.readinessProbe.httpGet.path == $c.startupProbe.httpGet.path' \
     "$WORK_DIR/stream.json" >/dev/null 2>&1; then
  check PASS "startup probe" "every 2 s or less, budget 900 s or more, same path as readiness"
else
  check FAIL "startup probe" "$(jq -c '.spec.template.spec.containers[0].startupProbe' "$WORK_DIR/stream.json" 2>&1 | head -c 200)"
fi

# ------------------------------------------------------------------ compile cache seed
#
# compileCache.seedPath starts the vLLM container through a shell that links a
# torch.compile cache shipped in the image into VLLM_CACHE_ROOT and then execs
# `vllm serve` (ADR 0085, 0087). The API server checks the Deployment; jq checks that
# there is no init container, that the shell gets the chart's arguments unchanged and
# that SEED is set. Then the script is taken out of the rendered Deployment and run
# with sh against a temporary tree, with a stand-in `vllm` first on PATH: a seed
# present is linked, not copied, and vLLM gets the arguments; a second start in the
# same pod links nothing again; a seed missing is not an error and vLLM still starts.

seed_doc="$WORK_DIR/inference-seed.yaml"
# shellcheck disable=SC2016 # $p and $c are jq variables, not shell ones.
if helm template t "$CHART_DIR/llm-eks-inference" --namespace "$NAMESPACE" \
     --set compileCache.seedPath=/opt/vllm-cache-seed --show-only templates/deployment.yaml >"$seed_doc" 2>"$WORK_DIR/seed.err" &&
   kubectl apply --dry-run=server --namespace "$NAMESPACE" -f "$seed_doc" -o json >"$WORK_DIR/seed.json" 2>>"$WORK_DIR/seed.err" &&
   jq -e --slurpfile plain "$WORK_DIR/stream.json" '.spec.template.spec as $p | $p.containers[0] as $c
     | ($p.initContainers // [] | length) == 0
     and $c.command[0] == "/bin/sh" and $c.command[1] == "-c"
     and ($c.command[2] | endswith("exec vllm serve \"$@\"\n"))
     and $c.args == $plain[0].spec.template.spec.containers[0].args
     and ([$c.env[] | select(.name == "SEED") | .value][0] == "/opt/vllm-cache-seed")' \
     "$WORK_DIR/seed.json" >/dev/null; then
  check PASS "compile cache seed" "Deployment accepted; no init container, sh execs vllm serve with the same args, SEED set"
else
  check FAIL "compile cache seed" "$(head -c 200 "$WORK_DIR/seed.err" | tr '\n' ' ')"
fi

seed_script="$WORK_DIR/seed.sh"
seed_tree="$WORK_DIR/seed-tree"
rm -rf "$seed_tree"
mkdir -p "$seed_tree/image/torch_compile_cache/abc/rank_0_0" "$seed_tree/home" "$seed_tree/bin"
printf 'artifact' >"$seed_tree/image/torch_compile_cache/abc/rank_0_0/model"
printf '#!/bin/sh\necho "vllm $*" >>"%s/vllm.calls"\n' "$seed_tree" >"$seed_tree/bin/vllm"
chmod +x "$seed_tree/bin/vllm"
jq -r '.spec.template.spec.containers[0].command[2]' "$WORK_DIR/seed.json" >"$seed_script" 2>/dev/null || true
linked="$seed_tree/home/vllm/torch_compile_cache/abc/rank_0_0/model"
if [ -s "$seed_script" ] &&
   PATH="$seed_tree/bin:$PATH" SEED="$seed_tree/image" VLLM_CACHE_ROOT="$seed_tree/home/vllm" \
     sh -c "$(cat "$seed_script")" start-vllm --model s3://b/m --port 8000 >"$WORK_DIR/seed-run.out" 2>&1 &&
   [ -L "$linked" ] && [ "$(cat "$linked")" = artifact ] &&
   PATH="$seed_tree/bin:$PATH" SEED="$seed_tree/image" VLLM_CACHE_ROOT="$seed_tree/home/vllm" \
     sh -c "$(cat "$seed_script")" start-vllm --again >>"$WORK_DIR/seed-run.out" 2>&1 &&
   grep -q 'already linked' "$WORK_DIR/seed-run.out" &&
   PATH="$seed_tree/bin:$PATH" SEED="$seed_tree/missing" VLLM_CACHE_ROOT="$seed_tree/home2/vllm" \
     sh -c "$(cat "$seed_script")" start-vllm --missing >>"$WORK_DIR/seed-run.out" 2>&1 &&
   [ ! -e "$seed_tree/home2" ] &&
   [ "$(cat "$seed_tree/vllm.calls")" = "$(printf 'vllm serve --model s3://b/m --port 8000\nvllm serve --again\nvllm serve --missing')" ]; then
  check PASS "compile cache seed script" "links a present seed, once per pod; with or without it execs vllm serve with the args"
else
  check FAIL "compile cache seed script" "$(head -c 200 "$WORK_DIR/seed-run.out" | tr '\n' ' ')"
fi

# ------------------------------------------------------------------ model info cache
#
# modelInfoCache.enabled ships vLLM's registry cache as a ConfigMap, mounted read-only
# outside the home volume and copied into $VLLM_CACHE_ROOT/modelinfos by the start
# shell (ADR 0087). Window 10 showed why: mounted under VLLM_CACHE_ROOT, the runtime
# created the missing parents as root inside the home emptyDir, and vLLM, running as
# 65532, died with PermissionError on its own cache. The API server checks both
# objects; jq checks that every file is the JSON vLLM writes (a 32-hex hash and a
# modelinfo with its architecture), that no mount other than the home volume itself
# sits inside the home volume, and that MODELINFOS names the read-only mount.

mi_doc="$WORK_DIR/inference-modelinfos.yaml"
# shellcheck disable=SC2016 # $c, $d, $h and $m are jq variables, not shell ones.
if helm template t "$CHART_DIR/llm-eks-inference" --namespace "$NAMESPACE" \
     --set modelInfoCache.enabled=true \
     --show-only templates/configmap-modelinfos.yaml --show-only templates/deployment.yaml >"$mi_doc" 2>"$WORK_DIR/mi.err" &&
   kubectl apply --dry-run=server --namespace "$NAMESPACE" -f "$mi_doc" -o json >"$WORK_DIR/mi.json" 2>>"$WORK_DIR/mi.err" &&
   jq -e '[.items[] | select(.kind == "ConfigMap")][0] as $m
     | [.items[] | select(.kind == "Deployment")][0].spec.template.spec as $d
     | $d.containers[0] as $c
     | ([$c.volumeMounts[] | select(.name == "home")][0].mountPath) as $h
     | ($m.data | length) >= 1
     and ([$m.data | to_entries[] | .value | fromjson
           | (.hash | test("^[0-9a-f]{32}$")) and (.modelinfo.architecture | length > 0)] | all)
     and ($m.data | has("vllm-model_executor-models-qwen2-Qwen2ForCausalLM.json"))
     and ([$c.volumeMounts[] | select(.mountPath | startswith($h + "/"))] | length == 0)
     and ([$c.volumeMounts[] | select(.name == "modelinfos")][0] as $vm
          | $vm.readOnly == true
          and $vm.mountPath == ([$c.env[] | select(.name == "MODELINFOS") | .value][0]))
     and $c.command[0] == "/bin/sh" and ($c.command[2] | endswith("exec vllm serve \"$@\"\n"))
     and ([$d.volumes[] | select(.name == "modelinfos")][0].configMap.name == $m.metadata.name)' \
     "$WORK_DIR/mi.json" >/dev/null; then
  check PASS "model info cache" "ConfigMap and Deployment accepted; vLLM-shaped JSON, read-only mount outside the home volume, copied by the start shell"
else
  check FAIL "model info cache" "$(head -c 200 "$WORK_DIR/mi.err" | tr '\n' ' ')"
fi

# The start shell against a temporary tree, as a normal user: the source directory is
# read-only, as the ConfigMap mount is; the copies must land in VLLM_CACHE_ROOT,
# writable, and vLLM must still get the arguments.
mi_tree="$WORK_DIR/mi-tree"
rm -rf "$mi_tree"
mkdir -p "$mi_tree/src" "$mi_tree/bin"
printf '{"hash":"x"}' >"$mi_tree/src/a.json"
chmod 555 "$mi_tree/src"
printf '#!/bin/sh\necho "vllm $*" >"%s/vllm.calls"\n' "$mi_tree" >"$mi_tree/bin/vllm"
chmod +x "$mi_tree/bin/vllm"
mi_script="$WORK_DIR/mi.sh"
jq -r '[.items[] | select(.kind == "Deployment")][0].spec.template.spec.containers[0].command[2]' "$WORK_DIR/mi.json" >"$mi_script" 2>/dev/null || true
if [ -s "$mi_script" ] &&
   PATH="$mi_tree/bin:$PATH" MODELINFOS="$mi_tree/src" VLLM_CACHE_ROOT="$mi_tree/home/vllm" \
     sh -c "$(cat "$mi_script")" start-vllm --port 8000 >"$WORK_DIR/mi-run.out" 2>&1 &&
   [ "$(cat "$mi_tree/home/vllm/modelinfos/a.json")" = '{"hash":"x"}' ] &&
   [ -w "$mi_tree/home/vllm/modelinfos/a.json" ] && [ ! -L "$mi_tree/home/vllm/modelinfos/a.json" ] &&
   [ "$(cat "$mi_tree/vllm.calls")" = "vllm serve --port 8000" ]; then
  check PASS "model info cache script" "copies from a read-only directory into VLLM_CACHE_ROOT/modelinfos, writable; execs vllm serve with the args"
else
  check FAIL "model info cache script" "$(head -c 200 "$WORK_DIR/mi-run.out" | tr '\n' ' ')"
fi
chmod 755 "$mi_tree/src" 2>/dev/null || true

# The real thing, in a pod: the rendered pod spec (security context, volumes, mounts,
# env, start shell) on the system node, with a small image in place of vLLM's and a
# stand-in `vllm` that does what failed in window 10, creating a directory in
# VLLM_CACHE_ROOT, and reads the copied file. Runs as the chart's user, 65532.
mi_case() {
  local ns="$NAMESPACE-mi" phase=""
  kubectl create namespace "$ns" >/dev/null 2>&1 || true
  # shellcheck disable=SC2016 # $d, $c and $s are jq variables; the sh text is for the pod.
  if ! jq -c --arg ns "$ns" '
      ([.items[] | select(.kind == "ConfigMap")][0] | .metadata.namespace = $ns) as $m
      | [.items[] | select(.kind == "Deployment")][0].spec.template.spec as $d
      | $d.containers[0] as $c
      | ($m, {apiVersion: "v1", kind: "Pod", metadata: {name: "mi-check", namespace: $ns},
          spec: {restartPolicy: "Never", nodeSelector: {"llm-eks.io/role": "system"},
            securityContext: $d.securityContext, volumes: $d.volumes,
            containers: [{name: "vllm",
              image: "docker.io/curlimages/curl:8.17.0@sha256:935d9100e9ba842cdb060de42472c7ca90cfe9a7c96e4dacb55e79e560b3ff40",
              securityContext: $c.securityContext, volumeMounts: $c.volumeMounts,
              env: ($c.env + [{name: "START", value: $c.command[2]}]),
              command: ["/bin/sh", "-c",
                ("mkdir -p /tmp/bin && printf '"'"'#!/bin/sh\nmkdir \"$VLLM_CACHE_ROOT/assets\" && grep -q hash \"$VLLM_CACHE_ROOT\"/modelinfos/*.json && echo MI-OK\n'"'"' >/tmp/bin/vllm"
                 + " && chmod +x /tmp/bin/vllm && PATH=/tmp/bin:$PATH exec sh -c \"$START\" start-vllm --port 8000")]}]}})
    ' "$WORK_DIR/mi.json" >"$WORK_DIR/mi-pod.json" 2>"$WORK_DIR/mi-pod.err" ||
     ! kubectl apply -f "$WORK_DIR/mi-pod.json" >/dev/null 2>>"$WORK_DIR/mi-pod.err"; then
    check FAIL "model info cache: pod" "$(head -c 200 "$WORK_DIR/mi-pod.err" | tr '\n' ' ')"
    kubectl delete namespace "$ns" --wait=false >/dev/null 2>&1 || true
    return
  fi
  for _ in $(seq 1 90); do
    phase="$(kubectl -n "$ns" get pod mi-check -o jsonpath='{.status.phase}' 2>/dev/null)"
    case "$phase" in Succeeded|Failed) break ;; esac
    sleep 2
  done
  if [ "$phase" = Succeeded ] && kubectl -n "$ns" logs pod/mi-check 2>/dev/null | grep -q '^MI-OK$'; then
    check PASS "model info cache: pod" "as uid 65532: the copy is read and vLLM's cache stays writable"
  else
    check FAIL "model info cache: pod" "phase ${phase:-none}: $(kubectl -n "$ns" logs pod/mi-check --tail=3 2>&1 | tr '\n' ' ' | head -c 200)"
  fi
  kubectl delete namespace "$ns" --wait=false >/dev/null 2>&1 || true
}

if command -v jq >/dev/null 2>&1; then
  mi_case
else
  check FAIL "model info cache: pod" "jq is required for the pod case"
fi

if jq -e '[.spec.template.spec.volumes[].name] | index("modelinfos") == null' "$WORK_DIR/stream.json" >/dev/null 2>&1; then
  check PASS "model info cache off" "no modelinfos volume by default"
else
  check FAIL "model info cache off" "the default Deployment mounts modelinfos"
fi

# ------------------------------------------------------------------ grafana
#
# A real Grafana from the pinned kube-prometheus-stack, with the project's own values
# file and dashboards, and nothing else of the stack. Two regressions are checked
# against it (ADR 0069):
#
#   1. Grafana keeps its Prometheus datasource plugin. In window 2, attempt 4 the
#      background plugin installer unloaded it, failed to replace it on the read-only
#      root filesystem, and every panel answered plugin.notRegistered. That happens
#      within a minute of start-up, so the check waits past it.
#   2. `mise run screenshot` refuses to render when the panels' queries fail. The
#      datasource here points at a Prometheus that does not exist, so every query
#      errors, which is the shape of the window 2 failure as the script sees it.
#
# Needs network: the chart comes from its repository and the images from Docker Hub.
GRAFANA_NS="$NAMESPACE-grafana"
GRAFANA_RELEASE="llm-eks-test"
GF_PF_PID=""

grafana_cleanup() {
  [ -n "$GF_PF_PID" ] && kill "$GF_PF_PID" 2>/dev/null || true
  helm uninstall "$GRAFANA_RELEASE" -n "$GRAFANA_NS" --wait=false >/dev/null 2>&1 || true
  kubectl delete namespace "$GRAFANA_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

grafana_case() {
  local kps repo chart version values pw port gf sa token code out rc

  kps="$("$REPO_ROOT/scripts/charts.sh" list 2>/dev/null | awk -F'\t' '$1 == "kube_prometheus_stack"')"
  if [ -z "$kps" ]; then
    check FAIL "grafana: chart version" "scripts/charts.sh list has no kube_prometheus_stack"
    return
  fi
  IFS=$'\t' read -r _ repo chart version <<<"$kps"

  # The values file is a Terraform template. Its placeholders get the same values the
  # platform module passes, as far as Grafana is concerned; anything left over fails.
  # The ${...} are Terraform's, literals to the shell, hence SC2016.
  values="$WORK_DIR/kps-values.yaml"
  # shellcheck disable=SC2016
  sed -e 's/\${prometheus_retention}/24h/' \
      -e 's/\${prometheus_storage_size}/1Gi/' \
      -e 's|\${system_label_key}|llm-eks.io/role|g' \
      -e 's/\${system_label_value}/system/g' \
      -e 's/\${grafana_admin_secret_name}/grafana-admin/' \
      -e 's/\${grafana_admin_user_key}/admin-user/' \
      -e 's/\${grafana_admin_pass_key}/admin-password/' \
      -e 's/\${image_renderer_tag}/unused/' \
      "$REPO_ROOT/infra/cluster/platform/values/kube-prometheus-stack.yaml" >"$values"
  # shellcheck disable=SC2016
  if grep -q '\${' "$values"; then
    check FAIL "grafana: values" "unrendered placeholder: $(grep -o '\${[a-z_]*}' "$values" | head -n 1)"
    return
  fi

  kubectl create namespace "$GRAFANA_NS" >/dev/null 2>&1 || true
  # `|| true`: head closing the pipe early is SIGPIPE to tr, which pipefail would report.
  pw="$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24 || true)"
  kubectl -n "$GRAFANA_NS" create secret generic grafana-admin \
    --from-literal=admin-user=admin --from-literal=admin-password="$pw" >/dev/null
  local d
  for d in "$REPO_ROOT"/infra/cluster/platform/dashboards/*.json; do
    kubectl -n "$GRAFANA_NS" create configmap "dashboard-$(basename "$d" .json)" \
      --from-file="$(basename "$d")=$d" --dry-run=client -o yaml |
      kubectl label --local -f - grafana_dashboard=1 -o yaml |
      kubectl apply -f - >/dev/null
  done

  if ! helm install "$GRAFANA_RELEASE" "$chart" --repo "$repo" --version "$version" \
       --namespace "$GRAFANA_NS" -f "$values" \
       --set prometheus.enabled=false --set alertmanager.enabled=false \
       --set prometheusOperator.enabled=false --set kubeStateMetrics.enabled=false \
       --set nodeExporter.enabled=false --set defaultRules.create=false \
       --set grafana.defaultDashboardsEnabled=false --set grafana.imageRenderer.enabled=false \
       --set grafana.serviceMonitor.enabled=false \
       --set kubeApiServer.enabled=false --set kubelet.enabled=false \
       --set kubeControllerManager.enabled=false --set coreDns.enabled=false \
       --set kubeEtcd.enabled=false --set kubeScheduler.enabled=false \
       --set kubeProxy.enabled=false \
       --wait --timeout 10m >"$WORK_DIR/grafana-install.out" 2>&1; then
    check FAIL "grafana: install $chart $version" "$(tail -c 200 "$WORK_DIR/grafana-install.out" | tr '\n' ' ')"
    return
  fi
  check PASS "grafana: install $chart $version" "project values, Grafana only"

  kubectl -n "$GRAFANA_NS" port-forward "svc/$GRAFANA_RELEASE-grafana" :80 >"$WORK_DIR/gf-pf.out" 2>&1 &
  GF_PF_PID=$!
  port=""
  for _ in $(seq 1 30); do
    port="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\).*/\1/p' "$WORK_DIR/gf-pf.out" | head -n 1)"
    [ -n "$port" ] && curl -fs -o /dev/null "http://127.0.0.1:$port/api/health" && break
    sleep 2
  done
  gf="http://127.0.0.1:$port"
  if [ -z "$port" ] || ! curl -fs -o /dev/null "$gf/api/health"; then
    check FAIL "grafana: reachable" "port-forward did not come up: $(tail -c 160 "$WORK_DIR/gf-pf.out" | tr '\n' ' ')"
    return
  fi

  # The installer starts 15-40 s after Grafana; on 2026-12-09 it had unloaded the
  # plugin within 40 s. 90 s is past that with room to spare.
  sleep 90
  code="$(curl -s -o /dev/null -w '%{http_code}' -u "admin:$pw" "$gf/api/plugins/prometheus/settings")"
  if [ "$code" = "200" ] &&
     ! kubectl -n "$GRAFANA_NS" logs "deploy/$GRAFANA_RELEASE-grafana" -c grafana 2>/dev/null |
       grep -q 'Failed to install plugin'; then
    check PASS "grafana: prometheus plugin registered" "after 90 s, no failed plugin install in the log"
  else
    check FAIL "grafana: prometheus plugin registered" "settings answered $code; see the grafana container log for 'Failed to install plugin'"
  fi

  # A Viewer token, the same kind `mise run screenshot` is documented to use. The
  # dashboards arrive through the sidecar, so wait for one.
  sa="$(curl -fs -u "admin:$pw" -H 'Content-Type: application/json' \
        -d "{\"name\":\"suite-$(date +%s)\",\"role\":\"Viewer\"}" "$gf/api/serviceaccounts" | jq -r .id)"
  token="$(curl -fs -u "admin:$pw" -H 'Content-Type: application/json' \
        -d "{\"name\":\"suite-$(date +%s)\"}" "$gf/api/serviceaccounts/$sa/tokens" | jq -r .key)"
  for _ in $(seq 1 30); do
    code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" \
      "$gf/api/dashboards/uid/llm-eks-inference")"
    [ "$code" = "200" ] && break
    sleep 2
  done
  if [ "$code" != "200" ]; then
    check FAIL "grafana: dashboards provisioned" "llm-eks-inference answered $code to a Viewer token"
    return
  fi
  check PASS "grafana: dashboards provisioned" "llm-eks-inference readable with a Viewer token"

  out="$WORK_DIR/should-not-exist.png"
  rc=0
  GRAFANA_URL="$gf" GRAFANA_TOKEN="$token" "$REPO_ROOT/scripts/screenshot.sh" \
    llm-eks-inference "$out" now-15m now >"$WORK_DIR/shot.out" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ] && [ ! -e "$out" ] && grep -q 'answered with an error' "$WORK_DIR/shot.out"; then
    check PASS "screenshot refuses failing panels" "exit $rc, no PNG written"
  else
    check FAIL "screenshot refuses failing panels" "exit $rc, png $([ -e "$out" ] && echo written || echo absent); $(tail -c 160 "$WORK_DIR/shot.out" | tr '\n' ' ')"
  fi
}

if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  grafana_case
  grafana_cleanup
else
  check FAIL "grafana" "curl and jq are required for the Grafana case"
fi

# ------------------------------------------------------------------ probe
#
# bench/probe.yaml, run for real (ADR 0073): the pod starts under the system-node
# selector and its security context, and every line it prints is JSON with the four
# fields the drill timeline is built from. There is no vLLM here, so every answer
# is "000"; that is the shape of an outage, which is the case that matters.
probe_case() {
  local ns="$NAMESPACE-probe" lines=0 _
  kubectl create namespace "$ns" >/dev/null 2>&1 || true
  sed -e "s/namespace: inference/namespace: $ns/" \
      -e "s|http://vllm.inference.svc.cluster.local:8000|http://vllm.$ns.svc.cluster.local:8000|" \
      "$REPO_ROOT/bench/probe.yaml" | kubectl apply -f - >/dev/null
  if ! kubectl -n "$ns" wait --for=condition=Ready pod/llm-eks-probe --timeout=180s >/dev/null 2>&1; then
    check FAIL "probe: running" "$(kubectl -n "$ns" get pod llm-eks-probe --no-headers 2>&1 | tr -s ' ')"
    kubectl delete namespace "$ns" --wait=false >/dev/null 2>&1 || true
    return
  fi
  check PASS "probe: running" "on a llm-eks.io/role=system node"
  for _ in $(seq 1 30); do
    lines="$(kubectl -n "$ns" logs pod/llm-eks-probe 2>/dev/null | wc -l)"
    [ "$lines" -ge 4 ] && break
    sleep 2
  done
  if [ "$lines" -ge 4 ] &&
     kubectl -n "$ns" logs pod/llm-eks-probe | jq -e -s 'length >= 4 and all(.[];
       (.time | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$"))
       and (.endpoint == "models" or .endpoint == "completions")
       and (.code | type == "string") and (.seconds | type == "number"))
       and any(.[]; .endpoint == "completions") and all(.[]; .code == "000")' >/dev/null; then
    check PASS "probe: output" "$lines JSON lines, models and completions, 000 with no server"
  else
    check FAIL "probe: output" "$(kubectl -n "$ns" logs pod/llm-eks-probe --tail=2 2>&1 | tr '\n' ' ')"
  fi
  kubectl delete namespace "$ns" --wait=false >/dev/null 2>&1 || true
}

if command -v jq >/dev/null 2>&1; then
  probe_case
else
  check FAIL "probe" "jq is required for the probe case"
fi

# ------------------------------------------------------------------ cleanup

kubectl delete namespace "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true

check_summary "integration suite"
