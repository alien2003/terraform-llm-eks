# 0074. wiki-sync rewrites relative links to full wiki URLs

Date: 2026-12-16

## Status

Accepted. Adds `scripts/lib/wiki-links.sh` and `test/wiki-links.sh`, and a step in `scripts/wiki-sync.sh`.

## Context

`docs/` is written to be read in the repository, where `[Conventions](conventions.md)` and
`[x](../conventions.md)` resolve to files. `mise run wiki-sync` copies it into the wiki clone as it is,
`adr/` subdirectory included.

GitHub's wiki documentation, read on 2026-12-16, describes one way to link between Markdown wiki pages:
`[Link Text](full-URL-of-wiki-page)`. It says the file name determines the page title. It says nothing
about relative links, about a `.md` suffix in a link, or about pages kept in subdirectories of the wiki
repository. Publishing four links whose behaviour is undocumented, on the one page a reader lands on, is
the wrong way round.

## Decision

After the copy, every relative link to a `.md` file in the wiki clone becomes
`https://github.com/<owner>/<repo>/wiki/<page>`: owner and repository from the `origin` remote, `<page>` the
file name with its directory and `.md` removed, an anchor kept. Links with a scheme, bare anchors and links
to anything that is not `.md` are left alone. `docs/` itself is not touched, so the repository view keeps
its relative links.

If the remote is not on github.com the sync stops instead of publishing links it cannot build.

`test/wiki-links.sh` runs thirteen cases in `mise run lint` and in the CI job `window script units`.

## Consequences

- Wiki pages link to wiki pages whatever the wiki does with relative paths.
- Two files with the same name in different directories of `docs/` would map to the same page. Today the
  only `README.md` is `docs/adr/README.md`. A second one needs a different name or a change here.
- Whether the wiki serves `adr/0001-...md` as page `0001-...` is still not documented. The first publish
  checks every page URL by hand; the result goes into an addendum here.

Sources: [Editing wiki content](https://docs.github.com/en/communities/documenting-your-project-with-wikis/editing-wiki-content),
[Adding or editing wiki pages](https://docs.github.com/en/communities/documenting-your-project-with-wikis/adding-or-editing-wiki-pages).
