# shellcheck shell=bash
# Link rewriting for scripts/wiki-sync.sh (ADR 0074). Sourced, not run.
#
# docs/ is written to be read on GitHub in the repository, where a relative link such as
# [Conventions](conventions.md) or [x](../conventions.md) resolves to the file. GitHub's wiki
# documentation describes one form of link between Markdown pages, the full URL of the wiki
# page, and is silent on relative paths and on pages kept in subdirectories. So every
# relative link to a .md file becomes https://github.com/<owner>/<repo>/wiki/<page>, where
# <page> is the file name without its directory and without .md. An anchor is kept. A link
# with a scheme (anything containing ':') or a bare anchor is left alone.

# wiki_url_base <git remote url> -> https://github.com/<owner>/<repo>/wiki
wiki_url_base() {
  local remote="$1" path
  case "$remote" in
    git@github.com:*) path="${remote#git@github.com:}" ;;
    https://github.com/*) path="${remote#https://github.com/}" ;;
    *) return 1 ;;
  esac
  path="${path%.git}"
  case "$path" in
    */*) printf 'https://github.com/%s/wiki\n' "$path" ;;
    *) return 1 ;;
  esac
}

# wiki_rewrite_links <base url>: stdin to stdout.
wiki_rewrite_links() {
  local base="$1"
  sed -E "s|\]\(([^):#]*/)?([^/):#]+)\.md(#[^)]*)?\)|](${base}/\2\3)|g"
}

# wiki_rewrite_tree <dir> <base url>: every .md file under <dir>, in place.
wiki_rewrite_tree() {
  local dir="$1" base="$2" f tmp
  while IFS= read -r -d '' f; do
    tmp="$f.wiki-links.tmp"
    wiki_rewrite_links "$base" <"$f" >"$tmp"
    if cmp -s "$f" "$tmp"; then rm -f "$tmp"; else mv "$tmp" "$f"; fi
  done < <(find "$dir" -path "$dir/.git" -prune -o -name '*.md' -type f -print0)
}
