# Overlay patches on Vantage

Changes the add-ons need in luci-app-vantage itself, kept as patches
against the baseline in `overlay/VANTAGE_BASELINE` (never edited in place in
an upstream checkout here). They are meant to go upstream as pull
requests; until then, apply them to a checkout of that baseline:

    cd <vantage checkout at the baseline>
    git apply <this repository>/overlay/*.patch

| Patch | What |
|---|---|
| `0001-drawer-link-to-device-page.patch` | "More about this device" in the device drawer, to the add-ons' device page, shown only when that page is in the login's menu |

`tests/overlay.test.js` checks that each patch applies to the baseline
when a Vantage checkout is available (`$VANTAGE_UPSTREAM`, or
`../luci-theme-vantage` next to this repository).
