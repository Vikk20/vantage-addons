# vantage-addons-icons

Brand icons for the Vantage add-on pages. Data
only: no service, no rpcd object, no ACL.

Installed under `/www/luci-static/resources/vantage-addons/icons/`:

| File | Content |
|------|---------|
| `a.json.gz` … `z.json.gz`, `0.json.gz` | `{ "slug": ["RRGGBB", "<svg path d>"] }`, slugs by first character (digits in `0`) |
| `map.json`, `map.json.gz` | `{ "v": 1, "release": "…", "app": { id: slug }, "dom": { suffix: slug } }` |
| `ICONS-LICENSE` | source, release, tarball SHA-256, CC0 and trademark notes, icons with their own licence |

All paths use a 24×24 viewBox. Shards are shipped gzip only: the full
set is about 4.8 MB as plain JSON and about 2 MB gzipped, and the
package budget is 2.5 MB. A page fetches the shard it needs once, inflates it
with `DecompressionStream('gzip')`, and caches it. `dom` keys are domain
suffixes matched on label boundaries, so the longest one wins
(`figma.com` covers `www.figma.com`).

## Where the map comes from

- Each icon's `source` URL host, plus its registrable domain, counted
  only when the domain's main label matches the slug, title or an alias.
  Sources often point at a parent company or a hosting site.
- A denylist drops hosts that name many brands, such as GitHub, the
  wikis, design and file sharing sites, app stores, social networks and
  CDNs. Figma community paths are also dropped, as are multi-tenant
  suffixes like `github.io`.
- Titles and aliases that are domain names (`Last.fm`).
- The optional `--catalogue` (flows `apps.json`, or
  `{ "app": {id: slug}, "dom": {domain: slug} }`), which wins over the
  derived entries. An app's slug is its `icon`, else its id, else its
  normalised name, if Simple Icons has it.

## Updating

```sh
tools/icons-build --check                    # latest release from npm
tools/icons-build --release 16.41.0 --check  # a pinned release
tools/icons-build --tarball simple-icons-16.41.0.tgz --catalogue apps.json --check
```

The npm tarball is checked against the registry's sha512 integrity.
The output is deterministic, with sorted keys and gzip mtime 0. Then
set `ICONS_RELEASE` in the Makefile, bump `PKG_VERSION`, and commit the
regenerated `htdocs/`. `--raw` also writes plain shard JSON for
inspection. Do not commit those files.

Tests: `node --test tests/icons-build.test.js` (fixture release under
`tests/fixtures/icons/`, no network).
