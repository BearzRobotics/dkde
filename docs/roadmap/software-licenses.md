# Roadmap: free and non-free software in the Software app (dkde-store)

**Status: agreed by the owner (2026-12-23); to be built when the Software app is next worked on.**

dkbuild (the package builder) will publish `licenses.json` and `licenses.json.sig` beside `catalog.json`
(`repo/x86_64/`), signed the same way (base64 of an RSA SHA-256 signature by the key apk checks
`Packages.adb` with). One row for each package name, subpackages included:

```json
{"package": "firmware-linux", "license": "custom:linux-firmware", "status": "nonfree", "reason": "binary firmware blobs, redistributable but without source"}
```

`status` is `free`, `nonfree` or `unknown`. **`unknown` means not reviewed yet, not non-free**: never badge it as
non-free. `reason` is empty for free packages. Join to a `catalog.json` entry by `package`. The rules live in
dkbuild's `src/scripts/licenses.py`, the verdicts in its `licenses.toml`. A sample (4243 names, 8 non-free) was
made by the dkbuild session for building against.

## What the owner asked for

1. A small **"Not free software"** badge on a non-free entry, with the reason as the tooltip and in the detail view.
   Unknown: no badge for now.
2. **Sort and filter by free vs non-free**: show all, only free, hide non-free; a setting for the default.
3. A **licence summary page** for each package, so users can make an informed choice, in the manner of
   <https://choosealicense.com/licenses/>: what the licence is called, in a few plain lines what it permits,
   requires and forbids (commercial use, modification, distribution, patent grant, same licence for changes,
   source must be shared), and a link to the full text. Written once for the common licences (GPL-2.0, GPL-3.0,
   LGPL, AGPL, MIT, BSD-2/3, Apache-2.0, MPL-2.0, ISC, CC0, public domain, zlib), and for `custom:*` it shows the
   `reason` and says the terms are the package's own.

## Design notes

- A missing `licenses.json` (an older repository) means no badges and no filter; a bad signature is treated like a
  bad `catalog.json` (the file is ignored and the app says so).
- The licence summaries are static data inside dkde (no network), keyed by SPDX identifier; the `license` field
  may be an SPDX expression (`MIT OR Apache-2.0`): show a summary for each part.
- Tests: parse and join, signature check (bad, truncated, missing), filter and sort, the summary table covers each
  identifier dkbuild's recipes use (fuzz the licence-expression parser).
- Do not decide what is free in dkde: the verdict comes from dkbuild; dkde only shows it.
