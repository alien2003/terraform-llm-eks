#!/usr/bin/env bash
# mise run screenshot <dashboard-uid> <output.png> [from] [to]
#
# Renders a Grafana dashboard to PNG through the image renderer. This is the machine
# half of the capture work: anything that can be produced from the environment is
# taken without asking, and only browser, phone and human-terminal shots are
# requested from the author.
#
# Server-side rendering is a GET on /render/d/<uid> with a service account token.
# width and height have documented minimums of 1000 and 500; scale asks the renderer
# for a higher device pixel ratio, which is what makes a dashboard legible when it
# ends up at half size in a blog post.
# https://grafana.com/docs/grafana/latest/dashboards/share-dashboards-panels
# https://grafana.com/docs/grafana/latest/setup-grafana/image-rendering
#
# It makes no AWS calls. Safe to run twice; it overwrites the file it is given.

set -euo pipefail

# shellcheck source=scripts/lib/common.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

require_cmd curl

MIN_WIDTH=1000
MIN_HEIGHT=500

usage() {
  cat >&2 <<'USAGE'
usage: mise run screenshot <dashboard-uid> <output.png> [<from>] [<to>]

  dashboard-uid  the uid from the dashboard URL, not its title
  output.png     where to write it. Must be outside repo/ and wiki/.
  from, to       Grafana time range, default now-1h to now

environment:
  GRAFANA_URL     required. Base URL, e.g. http://localhost:3000
  GRAFANA_TOKEN   required. A service account token with viewer rights.
  SHOT_WIDTH      default 1600, minimum 1000
  SHOT_HEIGHT     default 1250, minimum 500
  SHOT_SCALE      device pixel ratio, default 2
  SHOT_SKIP_DATA_CHECK  1 renders without first checking that the panels have data

Before rendering, every panel's queries are run through Grafana over the same range.
Any query error, or no data in any panel, stops the render.
USAGE
}

# ADR 0050: mise passes a task's arguments as one shell-quoted string, not positionals.
if [ "$#" -eq 0 ]; then
  _usage_args="$(mise_usage_arg args)"
  if [ -n "$_usage_args" ]; then
    eval "set -- $_usage_args"
  fi
fi

if [ "$#" -lt 2 ]; then
  usage
  die "a dashboard uid and an output path are both required."
fi

UID_ARG="$1"
OUT_PATH="$2"
FROM="${3:-now-1h}"
TO="${4:-now}"

: "${GRAFANA_URL:?GRAFANA_URL is not set. It is the base URL of the Grafana this project runs, reachable from here — usually through a port-forward.}"
: "${GRAFANA_TOKEN:?GRAFANA_TOKEN is not set. Create a service account token with viewer rights; do not use the admin password.}"

WIDTH="${SHOT_WIDTH:-1600}"
# Both project dashboards are 28-29 grid rows (~1180 px). At 900 the renderer
# silently cuts off the bottom row, and the PNG still passes every check below.
HEIGHT="${SHOT_HEIGHT:-1250}"
SCALE="${SHOT_SCALE:-2}"

[ "$WIDTH" -ge "$MIN_WIDTH" ] || die "SHOT_WIDTH must be at least $MIN_WIDTH; Grafana's renderer documents that as the minimum."
[ "$HEIGHT" -ge "$MIN_HEIGHT" ] || die "SHOT_HEIGHT must be at least $MIN_HEIGHT; Grafana's renderer documents that as the minimum."

# A rendered dashboard can carry a cluster name, an account id in a label, or a
# metric series that names something private. Nothing lands inside the published
# tree without a human deciding it should.
# The directory is resolved in a statement of its own. Folded into the assignment
# below it, the exit status would be basename's — always zero — so the die was
# unreachable and a missing directory silently produced /<file>.png, which the
# containment check would then have cleared as being outside the repository.
out_dir="$(cd -- "$(dirname -- "$OUT_PATH")" 2>/dev/null && pwd)" ||
  die "the directory of $OUT_PATH does not exist. Create it first; this script will not guess where you meant."
ABS_OUT="$out_dir/$(basename -- "$OUT_PATH")"

case "$ABS_OUT" in
  "$REPO_ROOT"/*)
    die "refusing to write into the repository. A render goes to materials/screenshots/<phase>/ first, is checked for account identifiers, and is copied into repo/ or wiki/ only after the author has looked at it."
    ;;
  */wiki/*)
    die "refusing to write into the wiki clone, for the same reason. Render it into materials/screenshots/<phase>/ and copy it across once it has been checked."
    ;;
esac

heading "screenshot — dashboard $UID_ARG"

BASE="${GRAFANA_URL%/}"

# ------------------------------------------------------------ do the panels get data?
#
# A render is a picture of whatever the panels returned, errors included. In window 2,
# attempt 4 (2026-12-09) both dashboards rendered to valid PNGs with every panel in an
# error state, because Grafana had lost its Prometheus plugin (ADR 0069), and every
# check below the render passed. The rehearsal on 2026-12-03 had the same blind spot:
# it proved a PNG came back, not that a panel had a series in it.
#
# So before rendering, each panel's queries are run through Grafana itself, with the
# same token and the same time range: the dashboard's JSON from /api/dashboards/uid,
# then one POST /api/ds/query per panel. That path goes through the datasource plugin,
# which is exactly what broke. Dashboard variables are widened to match anything
# (label=~".+") and $__rate_interval becomes 1m, so a panel is asked "is there any
# series at all in this range", not "is there one for the value the variable would
# have had in a browser".
#
#   any query errors      stop. A render would show error triangles, not the system.
#   no panel has a point  stop. A render would show "No data" everywhere.
#   some panels empty     warn and render. An XID panel with nothing in it is normal.
#
# SHOT_SKIP_DATA_CHECK=1 renders without asking, for a deliberately empty shot.
# https://grafana.com/docs/grafana/latest/developers/http_api/data_source/#query-a-data-source
# https://grafana.com/docs/grafana/latest/developers/http_api/dashboard/#get-dashboard-by-uid
check_panel_data() {
  local dash panels count title ds_uid ds_type exprs body errors points
  local with_data=0 empty=0 failed=0 empty_titles="" failed_titles=""

  if ! dash="$(curl -fsS --max-time 30 -H "Authorization: Bearer $GRAFANA_TOKEN" \
       "$BASE/api/dashboards/uid/$UID_ARG")"; then
    die "could not read dashboard $UID_ARG from $BASE/api/dashboards/uid. Check the uid and the token."
  fi

  # One line per panel with queries: title, datasource uid, datasource type, and a
  # JSON array of its expressions with the variables widened. Rows nest panels, so
  # the walk is recursive.
  panels="$(jq -c '
    def widen: gsub("(?<l>[A-Za-z_][A-Za-z0-9_]*)=~?\"\\$\\{?[A-Za-z_][A-Za-z0-9_]*\\}?\""; "\(.l)=~\".+\"")
             | gsub("\\$__rate_interval"; "1m") | gsub("\\$__interval"; "1m");
    [.dashboard | .. | objects | select(has("targets") and (.targets | type == "array"))
     | . as $p
     | { title: ($p.title // "untitled"),
         uid:  (($p.targets[0].datasource.uid) // ($p.datasource.uid) // ""),
         type: (($p.targets[0].datasource.type) // ($p.datasource.type) // "prometheus"),
         exprs: [ $p.targets[] | select(.expr? and (.expr | length > 0)) | .expr | widen ] }
     | select(.exprs | length > 0)] | .[]' <<<"$dash")"

  count="$(grep -c . <<<"$panels" || true)"
  [ "$count" -gt 0 ] || die "dashboard $UID_ARG has no panel with a query; there is nothing to check or render."

  while IFS= read -r panel; do
    title="$(jq -r .title <<<"$panel")"
    ds_uid="$(jq -r .uid <<<"$panel")"
    ds_type="$(jq -r .type <<<"$panel")"
    exprs="$(jq -c .exprs <<<"$panel")"

    # A partial failure is answered 207 and a total one 400 or 500, each with a body
    # that still carries .results; so the status code is not trusted either way, and
    # the body is read.
    body="$(jq -n --arg from "$FROM" --arg to "$TO" --arg uid "$ds_uid" --arg type "$ds_type" \
      --argjson exprs "$exprs" '{
        from: $from, to: $to,
        queries: [ $exprs | to_entries[] | {
          refId: ("Q" + (.key | tostring)),
          datasource: { uid: $uid, type: $type },
          expr: .value, range: true, instant: false,
          intervalMs: 15000, maxDataPoints: 500 } ] }' |
      curl -sS --max-time 60 -H "Authorization: Bearer $GRAFANA_TOKEN" \
        -H 'Content-Type: application/json' --data-binary @- "$BASE/api/ds/query" 2>&1 || true)"

    if ! jq -e '.results | type == "object"' >/dev/null 2>&1 <<<"$body"; then
      errors="$(jq -r '.message // empty' 2>/dev/null <<<"$body" || true)"
      errors="${errors:-$(head -c 160 <<<"$body" | tr '\n' ' ')}"
    else
      errors="$(jq -r '[.results[] | select(.error or ((.status // 200) >= 400)) |
        (.error // ("status " + (.status | tostring)))] | unique | join("; ")' <<<"$body")"
    fi

    if [ -n "$errors" ]; then
      failed=$((failed + 1))
      failed_titles="${failed_titles:+$failed_titles, }$title"
      check FAIL "panel data: $title" "$(head -c 160 <<<"$errors")"
      continue
    fi

    # Points = non-null values in every column after the first (the time column) of
    # every frame of every query.
    points="$(jq '[.results[].frames[]? | .data.values[1:][]? | .[]? | select(. != null)] | length' <<<"$body")"
    if [ "$points" -gt 0 ]; then
      with_data=$((with_data + 1))
      check PASS "panel data: $title" "$points points"
    else
      empty=$((empty + 1))
      empty_titles="${empty_titles:+$empty_titles, }$title"
      check WARN "panel data: $title" "no points in $FROM to $TO"
    fi
  done <<<"$panels"

  if [ "$failed" -gt 0 ]; then
    die "$failed of $count panel(s) answered with an error ($failed_titles). Not rendering: the picture would be of error triangles. Check the datasource in Grafana (Connections, Data sources, Test) and Grafana's log."
  fi
  if [ "$with_data" -eq 0 ]; then
    die "none of the $count panel(s) has a single point between $FROM and $TO. Not rendering an empty dashboard. Check the range, and that the workload was running and being scraped then."
  fi
  if [ "$empty" -gt 0 ]; then
    warn "$empty of $count panel(s) have no points in range ($empty_titles); rendering anyway."
  fi
  check PASS "panel data" "$with_data of $count panel(s) have points"
}

if [ "${SHOT_SKIP_DATA_CHECK:-0}" = "1" ]; then
  warn "SHOT_SKIP_DATA_CHECK=1: rendering without checking that the panels have data."
else
  require_cmd jq
  check_panel_data
fi
URL="$BASE/render/d/$UID_ARG/dashboard?orgId=1&from=$FROM&to=$TO&width=$WIDTH&height=$HEIGHT&scale=$SCALE&tz=UTC&kiosk"

info "GET $BASE/render/d/$UID_ARG (${WIDTH}x${HEIGHT} at ${SCALE}x, $FROM to $TO)"

status="$(curl -sS -o "$ABS_OUT" -w '%{http_code}' \
  --max-time "${SHOT_TIMEOUT:-120}" \
  -H "Authorization: Bearer $GRAFANA_TOKEN" \
  "$URL" || true)"

if [ "$status" != "200" ]; then
  rm -f "$ABS_OUT"
  case "$status" in
    401|403) die "Grafana answered $status. The token is wrong, expired, or lacks viewer rights on this dashboard." ;;
    404)     die "Grafana answered 404. Check the uid '$UID_ARG', and check that the image renderer plugin or a remote rendering service is configured — server-side rendering needs one of the two." ;;
    500)     die "Grafana answered 500. Usually the renderer timed out on a heavy dashboard; raise SHOT_TIMEOUT, or narrow the time range." ;;
    000)     die "no answer from $BASE. Is the port-forward up?" ;;
    *)       die "Grafana answered $status." ;;
  esac
fi

# A 200 is not proof of a PNG, so the bytes are checked rather than the status code.
# This is the only sound test of the two: what Grafana documents is that server-side
# rendering requires the image renderer plugin or a remote rendering service and
# fails with an error without one. It does not document which status code or body any
# particular failure produces, and this script does not guess.
# https://grafana.com/docs/grafana/latest/setup-grafana/image-rendering
if ! head -c 8 "$ABS_OUT" | grep -q 'PNG'; then
  rm -f "$ABS_OUT"
  die "the response was 200 but the body is not a PNG. Check that the image renderer plugin or a remote rendering service is configured, and look at what $BASE/render/d/$UID_ARG actually returns."
fi

size="$(du -h "$ABS_OUT" | cut -f1)"
check PASS "rendered" "$ABS_OUT ($size)"

# Every capture is a row in the shot list, mine as much as the author's.
slug="$(basename "$ABS_OUT" .png)"
cat >&2 <<EOF

Add this to materials/blog/SHOTLIST.md, or update the row that asked for it:

  | $slug | <phase> | me | grafana | dashboard $UID_ARG, $FROM to $TO | $ABS_OUT | <post> | done |

Then look at it before it goes anywhere. Panel titles and legend labels are the usual
place an account id or a private hostname turns up in a render.
EOF
