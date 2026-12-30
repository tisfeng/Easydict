---
name: easydict-plugin
description: Scaffold, implement, validate, pack, and debug Easydict JavaScript plugins (Service, Dictionary, Streaming, Action) using the official SDK specs and tisfeng/easydict-plugins CLI.
---

# Easydict Plugin Development Skill

Use this skill whenever creating, updating, validating, or debugging an Easydict plugin.

## Authoritative References

Always read these repository specs before writing plugin code:

- Single-page developer guide: [docs/plugins/README.md](../../../docs/plugins/README.md)
- TypeScript runtime API contract: [docs/plugins/easydict.d.ts](../../../docs/plugins/easydict.d.ts)
- Manifest JSON Schema: [docs/plugins/manifest.schema.json](../../../docs/plugins/manifest.schema.json)
- Official plugin registry, reference examples, and CLI: [tisfeng/easydict-plugins](https://github.com/tisfeng/easydict-plugins)

## Workflow

### 1. Scaffold

Create a valid starting folder with the zero-dependency CLI:

```bash
python3 scripts/easydict-plugin.py init <plugin-dir> --template <service|dictionary|action|streaming>
```

Templates:
- `service`: HTTPS translation service with Keychain Bearer auth.
- `dictionary`: Structured dictionary service returning `phonetics` (strip leading/trailing `/`), `definitions`, and `forms`.
- `streaming`: `async function* translate(query)` yielding `{ delta }` via `easydict.http.stream(...)` (e.g. local Ollama loopback).
- `action`: Post-processing Action plugin with `when: { hasResult, queryType }`, `easydict.storage`, and `easydict.ui.showToast`.

### 2. Implement Safely

Follow these hard runtime & security rules:

- **Single self-contained `main.js`**: Runs in macOS native `JavaScriptCore` inside sandboxed `PluginRunner.xpc` (ES2022+). No `require`, no Node.js built-ins (`fs`, `Buffer`, `crypto`, `process`), no DOM (`window`, `document`, `localStorage`, `WebSocket`).
- **Least-privilege `manifest.json`**:
  - Declare every outbound origin, HTTP method, and path prefix in `permissions.network`.
  - For `loopback` (`localhost`/`127.0.0.1`) or `intranet` origins, set `scope`, provide `reason`, and include an explicit port on plain `http://`. Easydict's own `VaporServer` port is always hard-blocked.
  - Enable only required Phase 3 flags (`storage`, `clipboard`, `context`, `ui`, `services`, `vocabulary`).
- **Secrets**:
  - Declare credentials as `type: "secret"` in `options` (never set `default`).
  - Prefer `fetch` `auth` (`bearer` / `header` / `query`) or `easydict.crypto` (`{ secretRef }`) so plaintext secrets never enter JavaScript.
- **Cancellation & Errors**:
  - Always forward `query.signal` / `context.signal` to `fetch` and `easydict.http.stream`.
  - Throw concise, actionable `Error` messages on non-2xx responses and log structured diagnostics via `easydict.log`.

### 3. Validate & Type-Check

Run both the CLI validator and TypeScript JS checking before packing:

```bash
python3 scripts/easydict-plugin.py validate <plugin-dir>
tsc --noEmit --allowJs --checkJs --lib es2022 --target es2022 <plugin-dir>/main.js
```

Tip: include `/// <reference path="<relative-path>/easydict.d.ts" />` at the top of `main.js` during development (or verify against `docs/plugins/easydict.d.ts`) so `tsc --checkJs` catches type mismatches.

### 4. Pack for Distribution

Generate a clean `.edictplugin` ZIP archive (automatically excludes `.DS_Store`, rejects symlinks and path traversal, and re-validates the archive):

```bash
python3 scripts/easydict-plugin.py pack <plugin-dir> -o <out.edictplugin>
```

### 5. Debug Checklist

- **Network request blocked**: Verify exact `origin` (scheme + host + port, no trailing slash), `methods`, `paths`, and any HTTP redirect destination.
- **Timeout / watchdog kill**: Ensure no synchronous busy loops and pass `signal` into `fetch` / `easydict.http.stream`.
- **Action not visible**: Check `actions[].contexts` and host-evaluated `actions[].when` (`hasResult`, `queryType`).
- **Plugin logs**: Inspect `~/Library/Application Support/<bundle-id>/logs/plugins/<plugin-id>/` (or `easydict.log` output).
