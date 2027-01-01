# Changelog

## 0.2.0

- `WatchtowerCrash` GDExtension (Rust, `ext/`): native crash minidumps on Android arm64, Windows, macOS, Linux; uploaded at the next launch as `event.minidump`.
- Consent switch, anonymous mode, debug builds and the editor off unless `send_in_debug`, `@tool` editor plugin instance.
- Scrubbing of home directories, URL query strings and emails; rate limit per session; offline parking of batches.
- Breadcrumbs (scene changes, HTTP path patterns), optional per-session performance summary, pause/resume safe for Quest.
- In-memory test transport; headless tests for all of it; `ext/upload-symbols.sh` for `wtctl debug-files upload`.

## 0.1.0

- GDScript addon: messages and errors over OTLP/HTTP JSON, bounded offline buffer with disk spill.
- Engine error capture via `Logger` (Godot 4.5+).
- Default redaction, `before_send` hook, `wt.*` attributes dropped, trace context link.
