# KoniX Warshati — Tauri shell

Tauri v2 replacement for the Electron shell, **keeping embedded
PostgreSQL**. The existing `app/` (React UI + Electron) and `db/` are
untouched; this folder is a parallel shell reusing both.

## Architecture

- `src/main.rs` — everything, mirroring `app/electron/main.cjs`:
  - Spawns the PostgreSQL binaries as a child process on
    `127.0.0.1:55432`, data in `<app-data>/postgres-data`,
    secrets in `<app-data>/db-secret.json` (same `{owner, ui}` shape).
  - `initdb --encoding=UTF8 --locale=C` when the data dir is fresh
    (Arabic-safe), owner password via a temporary `--pwfile`,
    `--auth=scram-sha-256`.
  - Creates `garage_manager` (UTF8/template0/C collation) if missing;
    same non-UTF8 recreation guard as Electron: recreate only when
    `app.customers` is absent/empty, otherwise refuse with a clear error.
  - Migrations `db/postgres/001–020` embedded at compile time
    (`include_str!`), applied in order, tracked by
    `app.settings.schema_version`, bumped with `GREATEST` after each file.
  - Session timezone `Africa/Algiers`; startup `api.verify_all()` check
    reported, never silently fixed; DB failure still opens the UI with
    `status()` reporting the error.
  - Tauri commands = the 7 bridge methods: `view`, `call`, `backup`,
    `status`, `print_pdf`, `save_photo`, `read_photo`. `window.garage`
    is injected by an initialization script with the same signatures as
    `app/electron/preload.cjs`, so the React UI needs no changes.
  - `view`/`call` validate names against allowlists derived from
    `app/src` usage (stricter than Electron's `^[a-z_]+$` regex) and run
    as `garage_ui`. Arguments are rendered as escaped SQL literals with
    the same jsonb/array rules as `main.cjs` (objects and arrays of
    objects → `::jsonb`, plain arrays → `ARRAY[...]`, e.g. uuid[]).
  - Backup: SQL data dump of `app.*` (generated columns skipped,
    identity `OVERRIDING SYSTEM VALUE` + `setval`, `ON CONFLICT DO
    NOTHING`, `session_replication_role=replica`) + sibling
    `-photos/` folder copy + set rotation honoring
    `backup_destination`/`backup_keep` (default Documents/GarageBackup,
    keep 14). Auto-backup on window close with a 15s bound, then
    postgres is stopped and the app exits. Backup stamp is epoch
    seconds (Electron uses an ISO stamp; set shape/rotation identical).
  - Photos under `<app-data>/photos`, sha256-16 filename prefix, 25 MB
    cap, read path traversal guard identical to Electron.
- `tauri.conf.json` — maximized light window, `frontendDist:
  ../app/dist`, NSIS bundle, PG binaries as bundle resources.

## PostgreSQL binaries

They come from the npm package already used by Electron:
`app/node_modules/@embedded-postgres/<platform>/native`
(`bin/postgres`, `bin/initdb`, `bin/pg_ctl`, `lib/`, `share/`).
`tauri.conf.json` maps the `windows-x64` folder to resources `pg/`;
at runtime the shell looks in `<resource-dir>/pg/bin` first, then falls
back to the dev path under `app/node_modules` for the host platform.
Run `npm install` in `app/` on Windows first so the `windows-x64`
binaries exist before bundling.

## Build on Windows

Prerequisites:

1. Rust (stable, MSVC toolchain) — https://rustup.rs
2. Microsoft C++ Build Tools (Desktop development with C++)
3. WebView2 runtime (preinstalled on Windows 10/11; the NSIS installer
   can bootstrap it)
4. Node.js, then `cd app && npm install` (UI build + PG binaries)

Then:

```
cd tauri-app
cargo install tauri-cli --version "^2"   (once)
cargo tauri build
```

Installer lands in `target/release/bundle/nsis/`.

## Expected size

Tauri shell itself: a few MB (uses system WebView2, no Chromium).
PostgreSQL binaries dominate: ~61 MB uncompressed (measured on the
Linux package), so expect roughly a **35–60 MB NSIS installer** and
~80–120 MB installed — versus ~80–130 MB installer / 200–300 MB
installed for Electron. Estimates until a Windows build is measured.

## Known gaps / unverified

- **Compiled and run on Linux (2026-12-19).** After installing Tauri's
  GUI dev libraries, `cargo build` succeeded and the app ran headless:
  embedded PostgreSQL started, migrations 001-020 applied
  (schema_version 20, UTF8, verify_all clean), UI window opened.
  That run caught and fixed a duplicate `main` window label panic and a
  `to_regclass` deserialization panic. Windows compile/installer still
  unverified - first Windows build is on the user's machine.
- `print_pdf` returns `null` (UI treats it as canceled): Tauri has no
  `printToPDF` equivalent. Invoice printing still works through the
  webview print dialog (`window.print`, print CSS unchanged); saving a
  PDF file directly needs a plugin or headless render step.
- No dev demo seed (`GM_SEED_DEMO`) yet; Electron has it.
  Single-instance lock added 2026-12-23 (`tauri-plugin-single-instance`
  2.x, registered first; second launch shows/unminimizes/focuses the
  `main` window). Not yet Windows-verified.
- Postgres shutdown on close (2026-12-23): after the auto-backup
  attempt, `pg_ctl stop -m fast -t 8 -w` (CREATE_NO_WINDOW kept), then
  a 5s wait for the child; hard kill only as fallback. Not yet
  Windows-verified.
- App icon regenerated 2026-12-23: white W + wrench badge on Silwane
  blue; `icons/icon-1024.png` is the source master, `icons/icon.ico`
  carries 16/24/32/48/64/128/256, PNGs 32/128/256/512 wired in
  `tauri.conf.json`. Regenerate with `icons/generate_icons.py` (Pillow).
- Window is created in code (for the bridge injection script); the
  window entry in `tauri.conf.json` documents the same settings.
