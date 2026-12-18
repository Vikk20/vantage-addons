# Vantage server-side favicon cache

Caches favicons for unknown domains on the LAN `vantage-sync` host.

## How sync works

1. **Router -> Server (`favicon-domains`):** Each router pushes the domain
   names it observed via `v1 put <router-id> favicon-domains <size> <sha256>`
   (gzipped JSON `{ "v": 1, "blob": "favicon-domains", "router": "<id>",
   "at": <unix>, "data": ["example.com", ...] }`) to
   `/var/lib/vantage-sync/<router-id>/favicon-domains.gz`.
2. **Server fetch & cache:** `vantage-favicons.py` reads all valid router
   `favicon-domains.gz` blobs, collapses each to its registrable domain,
   and for any domain not checked in the last 30 days:
   - resolves DNS once, rejects private/LAN/loopback/reserved/non-global IPs
     (SSRF guard), and pins the validated IP on the HTTPS connection;
   - fetches `https://<registrable domain>/favicon.ico`, or else parses
     `<link rel=icon>` from `https://<registrable domain>/` (same
     registrable domain only, never third-party favicon services);
   - enforces a 64 KB icon cap, strict connect/request deadlines, and max 3
     same-domain HTTPS redirects;
   - converts to 32x32 PNG if Pillow (`PIL`) is installed, otherwise keeps
     valid PNGs as-is and skips other formats.
3. **Server -> Router (`favicons`):** Outputs deterministic `index.json` and
   `<domain>.png` files under `/var/lib/vantage-sync/_shared/favicons/`,
   and publishes `/var/lib/vantage-sync/_shared/favicons.gz` (deterministic
   `.tar.gz` of `index.json` + `*.png`) and `favicons.json` manifest so
   routers pull updates over SSH into `/tmp/vantage-addons/favicons/` (RAM).

## Requirements

- Linux host with `vantage-sync` user and `/var/lib/vantage-sync` directory.
- Python 3.9+ standard library.
- Optional: `python3-pil` / `python3-pillow` so `.ico` and other raster
  favicons are converted to 32x32 PNG.

## Install

```sh
sudo install -d -o vantage-sync -g vantage-sync -m 0755 \
    /var/lib/vantage-sync/_shared \
    /var/lib/vantage-sync/_shared/favicons

sudo install -m 0755 tools/server/favicons/vantage-favicons.py \
    /usr/local/lib/vantage-sync/vantage-favicons.py

sudo install -m 0644 \
    tools/server/favicons/vantage-favicons.service \
    tools/server/favicons/vantage-favicons.timer \
    /etc/systemd/system/

sudo systemctl daemon-reload
sudo systemctl enable --now vantage-favicons.timer
```

Ensure `favicon-domains` is allowed in `/etc/vantage-sync.conf` (when using
`vantage-sync-recv`):

```ini
blobs = geo-days perf-24h perf-boots wifi-rooms sqm-tests roam-log favicon-domains
```

Run once manually to verify:

```sh
sudo -u vantage-sync /usr/local/lib/vantage-sync/vantage-favicons.py
```

## Read-only LAN serving (optional)

`/var/lib/vantage-sync/_shared/favicons/` contains only `index.json` and
`<domain>.png` with mode `0644` (while `state.json` is `0600`) and may be
exposed read-only to the LAN over HTTP if needed, though routers pull
`favicons.gz` over SSH into RAM to avoid mixed content on HTTPS LuCI.

## Tests

```sh
python3 -m unittest discover -s tests/favicons -v
```
