#!/usr/bin/env bash
# scripts/charts.sh list | check
#
# Every remote Helm chart the platform installs is downloaded by Terraform's helm
# provider during the platform plan, which is the fourth confirmation of window-up,
# about 40 minutes and one EKS cluster after the timer was armed. If a chart
# repository cannot be reached at that point, the window has paid for a cluster that
# cannot get its platform, and the abort rule tears it down (window 2 attempt 2,
# 2026-12-04: the KEDA chart from kedacore.github.io, connection reset). ADR 0067.
#
#   list    print repository, chart and version of every remote helm_release in
#           infra/cluster/platform, read from the Terraform itself. No network.
#   check   helm pull each of them into a throwaway directory, with retries. No AWS
#           call; it only proves the repositories answer from this host right now.
#
# The list is read from the .tf files rather than written down here, so a chart bump
# cannot leave this check testing the old version. A version must be a variable with a
# literal default in variables.tf; infra/cluster passes none of them through, and the
# parser refuses anything it cannot resolve rather than skipping it.

set -euo pipefail

# shellcheck source=scripts/lib/common.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

PLATFORM_DIR="$REPO_ROOT/infra/cluster/platform"
ATTEMPTS="${CHARTS_ATTEMPTS:-3}"

# Prints "<release>\t<repository>\t<chart>\t<version>" per remote helm_release.
list_charts() {
  local rows release repo chart var version
  rows="$(awk '
    /^resource "helm_release" "/ { if (name != "") out(); split($0, a, "\""); name = a[4]; repo = ""; chart = ""; ver = ""; next }
    /^resource |^data |^module |^locals|^variable / { if (name != "") out(); name = ""; next }
    name != "" && /^  repository *=/ { v = $0; sub(/^[^=]*= */, "", v); gsub(/"/, "", v); repo = v }
    name != "" && /^  chart *=/      { v = $0; sub(/^[^=]*= */, "", v); gsub(/"/, "", v); chart = v }
    name != "" && /^  version *=/    { v = $0; sub(/^[^=]*= */, "", v); gsub(/"/, "", v); ver = v }
    function out() { if (repo != "") printf "%s\t%s\t%s\t%s\n", name, repo, chart, ver }
    END { if (name != "") out() }
  ' "$PLATFORM_DIR"/*.tf)"
  [ -n "$rows" ] || die "found no remote helm_release in $PLATFORM_DIR. The parser and the Terraform have drifted apart; fix the parser."

  while IFS=$'\t' read -r release repo chart var; do
    case "$var" in
      var.*) ;;
      *) die "helm_release.$release: version is '$var', not var.<name>. Teach this script to resolve it before relying on the check." ;;
    esac
    var="${var#var.}"
    version="$(awk -v v="$var" '
      $0 ~ "^variable \"" v "\"" { inside = 1; next }
      inside && /^}/ { exit }
      inside && /^  default *=/ { d = $0; sub(/^[^=]*= */, "", d); gsub(/"/, "", d); print d; exit }
    ' "$PLATFORM_DIR"/variables.tf)"
    [ -n "$version" ] || die "helm_release.$release: no literal default for var.$var in variables.tf."
    printf '%s\t%s\t%s\t%s\n' "$release" "$repo" "$chart" "$version"
  done <<<"$rows"
}

cmd_list() {
  list_charts
}

cmd_check() {
  require_cmd helm
  local tmp failed=0 release repo chart version n ok charts
  # Resolved before the loop, not in a process substitution: a parser failure there
  # would exit only the subshell, and an empty list would pass.
  charts="$(list_charts)"
  tmp="$(mktemp -d)"
  # Helm's cache and repository config go into the throwaway directory too: the
  # check must not depend on, or leave behind, anything in the user's helm setup.
  # Expanded now, on purpose: tmp is local and is gone when the EXIT trap runs.
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  export HELM_CACHE_HOME="$tmp/cache" HELM_CONFIG_HOME="$tmp/config" HELM_DATA_HOME="$tmp/data"
  mkdir -p "$tmp/out"   # helm pull -d does not create it

  while IFS=$'\t' read -r release repo chart version; do
    ok=0
    for n in $(seq 1 "$ATTEMPTS"); do
      case "$repo" in
        oci://*) helm pull "$repo/$chart" --version "$version" -d "$tmp/out" >"$tmp/log" 2>&1 && ok=1 ;;
        *)       helm pull "$chart" --repo "$repo" --version "$version" -d "$tmp/out" >"$tmp/log" 2>&1 && ok=1 ;;
      esac
      [ "$ok" -eq 1 ] && break
      [ "$n" -lt "$ATTEMPTS" ] && sleep $((n * 5))
    done
    if [ "$ok" -eq 1 ]; then
      check PASS "chart $chart $version" "$repo"
    else
      check FAIL "chart $chart $version" "$repo, $ATTEMPTS attempts: $(tail -n 1 "$tmp/log")"
      failed=$((failed + 1))
    fi
  done <<<"$charts"

  [ "$failed" -eq 0 ] || die "$failed chart(s) could not be downloaded from this host. The platform plan would fail the same way, after the cluster is paid for."
}

case "${1:-}" in
  list)  cmd_list ;;
  check) cmd_check ;;
  *)     die "usage: scripts/charts.sh list | check" ;;
esac
