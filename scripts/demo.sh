#!/usr/bin/env bash
# mise run demo
#
# Records the README demo with vhs. The tape is scripts/demo.tape and the recording
# is the local checks running — nothing in it touches AWS, for two reasons: it would
# fail on any machine without credentials, and on a machine with them it would put an
# account id into a picture destined for a public README.
#
# Safe to run twice; it overwrites its own output.

set -euo pipefail

# shellcheck source=scripts/lib/common.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

require_cmd vhs ffmpeg

TAPE="${LLM_EKS_DEMO_TAPE:-$REPO_ROOT/scripts/demo.tape}"

[ -f "$TAPE" ] || die "no tape at $TAPE"

# The tape names its own output path, and it is relative to the working directory.
# Running from anywhere else silently writes the GIF somewhere else.
OUTPUT="$(sed -n 's/^Output[[:space:]]\+//p' "$TAPE" | head -n 1)"
[ -n "$OUTPUT" ] || die "$TAPE has no Output line, so there is nothing to record to."

heading "demo — $TAPE → $OUTPUT"

mkdir -p "$REPO_ROOT/$(dirname "$OUTPUT")"

# vhs is not asked for the GIF. Its own encoder runs ffmpeg in one pass (split,
# palettegen, paletteuse), which holds every frame in memory until the palette is
# done: 2.4 GiB for this tape, enough to get the whole session
# OOM-killed on a small machine. So vhs writes the PNG frame sequence it records anyway
# (`Output <dir>/`), and the GIF is encoded here in two streaming passes: the palette
# into a file, then the frames through it. Run it under a memory cap regardless:
#   systemd-run --user --scope -p MemoryMax=2500M -p MemorySwapMax=0 mise run demo
# https://github.com/charmbracelet/vhs#output
WORK="$(mktemp -d "${TMPDIR:-/tmp}/llm-eks-demo.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FRAMES="$WORK/frames"
sed "0,/^Output[[:space:]].*/s||Output \"$FRAMES/\"|" "$TAPE" >"$WORK/demo.tape"

if ! env -C "$REPO_ROOT" vhs "$WORK/demo.tape"; then
  die "vhs failed. It needs a terminal it can drive and ttyd and ffmpeg on PATH; check 'vhs doctor'."
fi
[ -f "$FRAMES/frame-text-00001.png" ] || die "vhs reported success but wrote no frames to $FRAMES."

# vhs keeps the text and the cursor on two layers per frame. Overlay them, add the
# tape's padding in the default theme's background colour (#171717, read off a frame),
# and encode. -nostdin: ffmpeg otherwise reads keys from the terminal, and run from a
# background process group (timeout, a job) it stops on SIGTTIN and never finishes.
FPS="$(sed -n 's/^Set[[:space:]]\+Framerate[[:space:]]\+\([0-9]\+\).*/\1/p' "$TAPE" | head -n 1)"
PAD="$(sed -n 's/^Set[[:space:]]\+Padding[[:space:]]\+\([0-9]\+\).*/\1/p' "$TAPE" | head -n 1)"
FPS="${FPS:-50}"
PAD="${PAD:-0}"
LAYERS=(-framerate "$FPS" -i "$FRAMES/frame-text-%05d.png" -framerate "$FPS" -i "$FRAMES/frame-cursor-%05d.png")
GRAPH="[0][1]overlay,pad=iw+2*$PAD:ih+2*$PAD:$PAD:$PAD:color=0x171717"
ffmpeg -nostdin -v error -y "${LAYERS[@]}" -filter_complex "$GRAPH,palettegen=stats_mode=diff" "$WORK/palette.png" ||
  die "ffmpeg could not build the palette from $FRAMES."
ffmpeg -nostdin -v error -y "${LAYERS[@]}" -i "$WORK/palette.png" \
  -filter_complex "${GRAPH}[v];[v][2]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle" \
  -loop 0 "$REPO_ROOT/$OUTPUT" || die "ffmpeg could not encode $OUTPUT."

[ -f "$REPO_ROOT/$OUTPUT" ] || die "ffmpeg reported success but $OUTPUT is not there."

info ""
check PASS "recorded" "$OUTPUT ($(du -h "$REPO_ROOT/$OUTPUT" | cut -f1))"

cat >&2 <<EOF

Before this goes anywhere public, watch it through once. A recording is a screenshot
that moves, and the same rule applies: no account id, no ARN, no email address, no
key id. If the terminal showed a prompt with a hostname or a path you would rather
not publish, re-record with a plainer prompt rather than cropping.
EOF
