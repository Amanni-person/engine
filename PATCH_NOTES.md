# Local Engine Patch Notes (no git)

Base: Lightpanda source snapshot extracted directly into `engine/` (no `.git`).

## Removed (non-runtime & unused engine modules)
- `.github/`, `nix/`, `orderfile/`, `scripts/`, `tests/`
- `Dockerfile`, `CLA.md`, `CONTRIBUTING.md`, `SECURITY.md`, `AGENTS.md`, `CLAUDE.md`, `README.md`, `flake.nix`, `flake.lock`, `.plumber.yaml`
- `src/agent/`, `src/mcp/`, `src/mcp.zig`, `src/server/bidi/`, `src/Cloud.zig`, `src/Updater.zig`, `src/completion.zig`, `src/docs.zig`, `src/main_docs.zig`, `src/main_skills.zig`
- Unused CDP domains in `src/server/cdp/domains/`: `accessibility.zig`, `audits.zig`, `browser.zig`, `console.zig`, `css.zig`, `debugger.zig`, `dom.zig`, `dom_storage.zig`, `input.zig`, `inspector.zig`, `lp.zig`, `performance.zig`, `runtime.zig`, `security.zig`
- Test fixtures & runners (`6.8M+`): `src/browser/tests/`, `src/TestHTTPServer.zig`, `src/TestWSServer.zig`, `src/test_routes.zig`, `src/test_runner.zig`, `src/testing.zig`, `src/main_test_server.zig`, `src/server/cdp/testing.zig`
- Dead `build.zig` targets: `test-server`, `skills`, `docs`, `test`, `coverage`
- Removed legacy `data/web_index.{json,npz}` (replaced by `data/frontier.{json,npz}`)
- Removed `.bidi` protocol plumbing from `Driver.zig`, `Link.zig`, `Inbox.zig`, `Server.zig`, `http.zig`, `HttpClient.zig`
- Removed `.mcp`, `.agent`, `.run`, `.completion` commands from `Config.zig` and `main.zig`
- Removed `Cloud` from `App.zig` and `Updater`/`Agent`/`mcp`/`completion`/`docs` from `lightpanda.zig`

## Replaced
- `src/telemetry/lightpanda.zig`: zero-network no-op (no telemetry phone-home).
- `build.zig` `findPrebuiltV8`: reads prebuilt V8 directly from `.lp-cache/prebuilt-v8/v0.6.7/`.

## Added / Modified
- `src/server/cdp/domains/world.zig`: flat direct CDP domain (`World.*`) with zero `sessionId`, zero JS injection, zero modes:
  - `World.version`
  - `World.nav` (`target?`, `url`, `waitMs?`)
  - `World.targets`
  - `World.close` (`target`)
  - `World.snapshot` (`target?`, `maxNodes?`, `vw?`, `vh?`) — native Zig DOM walk, `NodeRegistry` `u32` handles, real `<img>` src/alt/w/h, resolved `href`, style hints (`fg_lum`, `bg_lum`, `font_px`, `is_bold`, `is_mono`), bounding boxes
  - `World.act` (`target?`, `handle`, `kind`, `value?`, `x?`, `y?`) — executes native `click`/`fill`/`press`/`scroll` on live DOM node, returns & emits `World.delta` (`added`, `updated`, `removed`)
  - `World.media` (`url`, `maxBytes?`) — native `HttpClient` image fetch returning base64
- `src/server/cdp/CDP.zig`: `dispatchCommand` routes **only** `World.*` (stripped dispatch for `Audits`, `Console`, `CSS`, `Debugger`, `DOMStorage`, `Emulation`, `Inspector`, `IO`, `Log`, `Performance`, `Security`, `Storage`, `WebMCP`, `Accessibility`, `Fetch`, `Network`, `Page`, `Runtime`, `Target`, `Browser`, `DOM`, `Input`, `LP`).
