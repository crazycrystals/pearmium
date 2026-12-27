# Brave Containers (Vendored, MPL-2.0)

This directory contains unmodified Brave Containers source files vendored directly from upstream [`brave/brave-core`](https://github.com/brave/brave-core) at commit `5485bedf8f4ffe17e082e31e023e69269a2b46ad` (excluding test, Android, iOS, and mock files).

## License

These files are licensed under the **Mozilla Public License, v. 2.0 (MPL-2.0)**. See [`LICENSE`](./LICENSE) in this directory for the full license text. None of the vendored files contain Exhibit B ("Incompatible With Secondary Licenses").

- Every original MPL-2.0 copyright and license header is preserved intact.
- Any modifications made inside files in this directory remain under MPL-2.0.
- Pearmium's own integration glue, build wiring, and UI remain under Pearmium's license (`LICENSE.md`).
- **Source availability (MPL-2.0 §3.2):** Source code for these files is available from upstream `brave/brave-core` at commit `5485bedf8f4ffe17e082e31e023e69269a2b46ad` and in the Pearmium repository under `third_party/brave_containers/`.

## Scope

- `browser/containers/` — container storage-partition helpers, service factory/delegate, tab tracker
- `browser/ui/containers/` — container model, icon generator, menu models
- `components/containers/` — buildflags, core service/preferences/types, content navigation/storage helpers
