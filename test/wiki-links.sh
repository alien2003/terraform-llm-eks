#!/usr/bin/env bash
# scripts/lib/wiki-links.sh (ADR 0074). No network, no wiki clone: strings in, strings out.
# Run by `mise run lint` and the CI job "window script units".

set -euo pipefail

# shellcheck source=scripts/lib/common.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../scripts" && pwd)/lib/common.sh"
# shellcheck source=scripts/lib/wiki-links.sh
. "$REPO_ROOT/scripts/lib/wiki-links.sh"

B=https://github.com/o/r/wiki
failures=0

case_eq() {
  local name="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then
    check PASS "$name" "$got"
  else
    check FAIL "$name" "got '$got', want '$want'"
    failures=$((failures + 1))
  fi
}
rw() { printf '%s\n' "$1" | wiki_rewrite_links "$B"; }

case_eq "same directory"   "$(rw '[C](conventions.md)')"            "[C]($B/conventions)"
case_eq "subdirectory"     "$(rw '[A](adr/README.md)')"             "[A]($B/README)"
# shellcheck disable=SC2016 # literal backticks, nothing to expand
case_eq "parent directory" "$(rw '[`c`](../conventions.md)')"       "[\`c\`]($B/conventions)"
case_eq "anchor kept"      "$(rw '[x](conventions.md#changes)')"    "[x]($B/conventions#changes)"
case_eq "two on a line"    "$(rw '[a](a.md) and [b](b/c.md)')"      "[a]($B/a) and [b]($B/c)"
case_eq "full URL alone"   "$(rw '[k](https://example.com/x.md)')"  "[k](https://example.com/x.md)"
case_eq "bare anchor"      "$(rw '[r](#results)')"                  "[r](#results)"
case_eq "not markdown"     "$(rw '[l](../LICENSE)')"                "[l](../LICENSE)"

case_eq "remote ssh"   "$(wiki_url_base git@github.com:o/r.git)"     "$B"
case_eq "remote https" "$(wiki_url_base https://github.com/o/r.git)" "$B"
if wiki_url_base https://example.com/o/r.git >/dev/null; then
  check FAIL "remote elsewhere" "accepted a non-GitHub remote"; failures=$((failures + 1))
else
  check PASS "remote elsewhere" "refused"
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/llm-eks-wiki-links.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/adr" "$work/.git"
printf '[c](../conventions.md)\n' >"$work/adr/0001-x.md"
printf '[c](conventions.md)\n' >"$work/.git/HEAD.md"
wiki_rewrite_tree "$work" "$B"
case_eq "tree, subdirectory file" "$(cat "$work/adr/0001-x.md")" "[c]($B/conventions)"
case_eq "tree, .git untouched"    "$(cat "$work/.git/HEAD.md")"   "[c](conventions.md)"

info ""
if [ "$failures" -gt 0 ]; then
  die "wiki links: $failures case(s) failed"
fi
info "wiki links: all cases passed"
