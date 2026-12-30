# AGENTS.md — Nodus Workspace Guide

This file records the repository boundaries, lint/CI rules, runtime invariants, and deployment guardrails for agents and contributors working across the Nodus superproject.

## 1. Repository Map & Boundaries

| Path | Repo | Edition | Role |
| --- | --- | --- | --- |
| `.` | `nodus` | — | Superproject, devcontainer, integration lab, deploy scripts, CI. |
| `sdk/` | `nodus-sdk` | 2024 | Nodus-first client SDK: canonical HTTP/WS/SSE transport (`nodus-protocol`), thin Mastodon/Misskey adapters (`default = ["mastodon", "misskey"]`), `AppState` & `Command` state machine (`LinkedChunk`, LRU cache, `SendQueue`, `SyncService`, `WeakSdk`). |
| `server-sdk/` | `nodus-server-sdk` | 2024 | Server-side ActivityPub core, federation, extensions, service auth. |
| `nodus-backend/` | `nodus-backend` | **2021** | Instance server API, auth/OIDC, storage/migrations, gRPC services, federation & backfill. |
| `web/` | `nodus-web` | 2024 | Leptos SSR/CSR frontend (`nodus-web-server` + `nodus-web-client` wasm32). Renders SDK state; owns no scoring logic. |
| `docs/` | `nodus-docs` | Astro 7 / Deno 2 | 5-book Astro Starlight MDX portal (About Nodus, Hosting, Protocols, Backend, Frontend/APIs/SDK) + XML spec compiler emitting `protocol.json` verified by Rust tests in `server-sdk` and `nodus-backend`. |
| `../nodus-aio/` | `nodus-aio` | 2024 | All-in-one master container orchestrating sibling role containers. |

Key rules:
- **`nodus-backend` is Rust edition 2021**: do **not** use `let` chains (`if let ... && ...`); use nested `if let`.
- **Legacy recommender retired**: `recommender/` (`nodus-recommender`, `nodus-feed` / `nodus-calc`) is archived and removed from this superproject pending a redesign; do not add it back to scripts, deploy, CI, or docs as an active service.
- **Dependency push order**: always push `sdk/` and `server-sdk/` **before** `nodus-backend/` and `web/` (downstream CI workflows check out `sdk@main`, `server-sdk@main`, and `nodus-backend@main`).
- **Root git cleanliness**: in the root `nodus` repo, never commit `.devcontainer/devcontainer.json`, `.devcontainer/devcontainer.json.bak`, or accidental submodule gitlink changes unless explicitly asked.

## 2. Strict Lint, Format, Test & CI Policy

- Every workspace sets `warnings = { level = "deny", priority = -1 }` in `Cargo.toml` and `RUSTFLAGS: -D warnings` in CI.
- Every CI workflow enforces `cargo fmt --all -- --check` and `cargo clippy -- -D warnings` (plus `--target wasm32-unknown-unknown` clippy for `nodus-web-client`).
- Keep `#[cfg(test)] mod tests` at the **bottom** of Rust source files (Rust 1.101 `clippy::items_after_test_module`).
- All GitHub Actions and Docker base images in `.github/workflows/*.yml` must use verified latest **version tags** (never 40-char commit hashes or `@sha256:` digests). Use `Swatinem/rust-cache` for incremental Rust build caching.
- **Never** run `cargo test -p nodus-server-api` without `--lib` (integration tests require a live Postgres database); run targeted `--lib` filters instead.
- Standard local checks:
  - `sdk`: `cargo fmt --all -- --check && RUSTFLAGS="-D warnings" cargo clippy --workspace --all-targets --all-features -- -D warnings && RUSTFLAGS="-D warnings" cargo clippy -p nodus-client-sdk --no-default-features --all-targets -- -D warnings && RUSTFLAGS="-D warnings" cargo clippy -p nodus-protocol --features wasm --target wasm32-unknown-unknown -- -D warnings && cargo test --workspace --all-features`
  - `server-sdk`: `cargo fmt --all -- --check && RUSTFLAGS="-D warnings" cargo clippy --workspace --all-targets --all-features -- -D warnings && cargo test --workspace --all-features`
  - `nodus-backend`: `cargo fmt --all -- --check && RUSTFLAGS="-D warnings" cargo clippy --workspace --lib --bins -- -D warnings`
  - `web`: `cargo fmt --all -- --check && RUSTFLAGS="-D warnings" cargo clippy --workspace --exclude nodus-web-client -- -D warnings && RUSTFLAGS="-D warnings" cargo clippy -p nodus-web-client --target wasm32-unknown-unknown -- -D warnings`
- Known pre-existing unrelated test failures (do not confuse with regressions):
  - `nodus-route`: `route::screens::settings::tests::appearance_gates_the_layout_editor_on_the_extension_surface`
  - `nodus-web-server`: `document::tests::a_hydrated_card_carries_the_client_controls`, `pages::painting::the_appearance_page_links_to_the_layout_editor_only_where_nodus_is_served`

## 3. Frontend (`web/`) Invariants

- **Core-first SSR & CSR — zero passive `"Loading…"` transitions**:
  - Both signed-in and signed-out SSR render local and remote threads (`/@user@host/{id}`) and profiles (`/@user@host`), emitting `#nodus-page` JSON islands (`home`/`local`/`federated`, `thread`, `account`, `public_account`, `notifications`, `conversations`, `lists`, `scheduled`, `directory`, `search`, `favourites`, `bookmarks`).
  - `crates/web-client/src/state/bridge/seed.rs` adopts `#nodus-page` before mount (`adopt_pending()`), populating `PUBLIC_STATUS`, `PUBLIC_ACCOUNT`, `THREAD_CONTEXT`, and the SDK store.
  - `crates/web-client/src/router/prefetch.rs` commits synchronously in 0 ms on cache hits (including Feed `PostItem`s cached via `cache_feed_posts`), and fetches **only** the core entity (2.5 s bounded timeout, stale-click cancellation via `NAV_SEQ`) on cold links before swapping routes.
  - `web/` consumes `nodus-protocol` directly (zero `nodus-mastodon` references) while keeping full Mastodon & Misskey support; uses `WebPersistence` (`VersionedPersistence<BrowserPersistence>` under `nodus-sdk-cache:v1:`), `WeakSdk` stream sinks, `online`/`offline` send-queue flushing, and SDK-owned page/timeline in-flight dedup.
  - Paginate by `10` with pure `aria-hidden="true"` `StatusCardSkeletonList` / `AccountRowSkeletonList` placeholders (`data-skeleton="account"`) on cold/backfill SSR, never-unmount filter bars, and real account totals (e.g. `10 of 3338 loaded`).
  - Keyboard Tab a11y: inset `focus-visible` rings on media/overlays, non-interactive blurred tiles behind `SensitiveOverlay` with `request_animation_frame` focus handoff after uncensoring, and `Escape` + outside `pointerdown` dismissal for reaction/emoji pickers.
  - Do not add passive `"Loading thread…"`, `"Loading replies…"`, `"Loading older posts…"`, or `"Loading followers…"` transition banners/spinners. Keep spinners only for explicit user actions (e.g., sign-in submit, media upload).
- **Mobile performance**:
  - Memoize (`Memo::new`) reactive reads driven by global `revision()` counters (`StatusCard`, `TimelineScreen`, `bridge`, `provider`, `misskey::reactions`).
  - Avoid double-mounting newly scrolled-in `StatusCard`s after initial hydration (`HYDRATED` flag in `crates/web-client/src/routes/status/mod.rs`).
  - Cache 12×12 blurhash placeholders in `nodus-ui::blurhash` and precompute original post HTML once in `StatusBody`.
  - Keep sticky/fixed mobile top & bottom bars opaque without `backdrop-blur` and keep `[contain:layout_style]` on status cards.
- **Sensitive content reveal persistence**: `nodus-ui::sensitive` remembers per-status reveal/hide state across card/body/quote remounts on `wasm32` while remaining pure and stateless on SSR.
- **Media & translation**:
  - Images render at natural aspect ratios (`aspect-ratio: auto W / H; object-contain`) with `meta.original` / `meta.small` dimension parsing in `sdk`.
  - Translation uses piece-based HTML tokenization + batched `format: "text"` requests with alternatives (preserving links, mentions, and custom emoji) and prunable Postgres caching (`0087_translations.sql`).
- **UI guards**: preserve the daisyUI theme and `nodus-ui` a11y, button, and typography guard tests (`cargo test -p nodus-ui`).

## 4. Backend (`nodus-backend/`) Invariants

- **Services & images**: 8 published role images — `api`, `media`, `scan`, `prune`, `docs` (OpenAPI/API documentation), `propagator` (internal gRPC push/propagation between services), `sync-provider` (Nodus Sync Protocol v1 provider HTTP/SSE/WS service on `:3010`), and `sync-listener` (Nodus Sync Protocol v1 subscriber worker with gRPC control) — plus the `nodus` umbrella binary (`services/nodus`).
- **Nodus Sync Protocol v1 (`nodus.sync.v1`)**:
  - Shared wire DTOs, SHA-256 bucket digests, catch-up coalescer, and `GapTracker` live in `server-sdk/crates/sync-protocol` (re-exported via `nodus-server-sdk` feature `sync`).
  - Storage & compaction (`0097_nodus_sync_protocol.sql`, `crates/store/src/sync.rs`, `crates/prune/src/run.rs`): `sync_meta`, `sync_entity_version`, `sync_event` (7-day retention via `NODUS_SYNC_EVENT_RETENTION_SECS`, compacting `log_floor_seq`), `sync_lease`, `sync_subscription`, and `sync_remote_version`.
  - AP ↔ NSP dedup: `suppress_ap_push` skips redundant outbound AP pushes for public `Create`/`Update`/`Delete` scopes covered by an active lease (control & non-public activities always stay on AP); `_nodus_sync_version` tags outbound public AP objects and guards inbound updates against stale overwrites.
  - Default `full_sync_policy` is `"allowlist"` (`NODUS_SYNC_FULL_POLICY`, `NODUS_SYNC_FULL_ALLOWLIST`). Never expose non-public statuses/data in `sync_event`, `/snapshot`, `/reconcile/*`, or `/fetch`.
- **Auth, invites, OIDC & session security**:
  - Built-in OAuth 2.1 + optional custom OIDC provider and account invitations/approvals (`0086_invites_and_oidc.sql`).
  - Extract real client IPs only through `NODUS_TRUSTED_PROXIES`.
  - Privacy-preserving session IP profile & suspicious-revocation analysis lives in `crates/auth/src/security.rs` (`0088_session_security.sql`).
- **Profile filtering, sorting & pagination**:
  - `GET /api/v1/accounts/:id/statuses` supports SQL-backed `only_media`, `exclude_replies`, `exclude_reblogs`, `only_replies`, `sort` (`newest`/`oldest`/`liked`/`boosted`), and `offset:` cursors (`account_statuses_page`).
  - `GET /api/v1/accounts/:id/{followers,following}` supports SQL-backed `q`, `filter` (`all`/`mutuals`/`follows_you`/`you_follow`/`local`/`remote`), `sort`, and `offset:` cursors (`follow_page_filtered`).
  - Synchronous first-page remote graph backfill fetches `10` items (`SYNC_MAX_ITEMS = 10`, `MISSKEY_SYNC_LIMIT = 10`) while keeping background catchup polite at `100`/page + `1.2s` delay.
- **Remote follower/following graph backfill** (`crates/api/src/backfill/graph.rs`, `0089_account_graph_backfill.sql`):
  - Persist `(account_id, kind, next_cursor, completed_at)` in `account_graph_backfill`.
  - Prefer Misskey native `POST /api/users/{followers,following}` (100 full user records per page, `untilId` pagination); fall back to ActivityPub `OrderedCollection`.
  - **Never** diff-stop until `completed_at IS NOT NULL`.
  - Resolve local-domain users via `accounts::by_handle(pool, username, None)` instead of `upsert_remote`.
  - Emit `x-nodus-backfill: pending` header while a background graph walk is active.
  - Serialize background walks per remote host (max 1 active walk/host, `1.2s` between pages, `30` pages/burst, `2` concurrent ActivityPub actor fetches with `250ms` delay) and honor `429`/`503` + `Retry-After` host cooldowns (clamped `30s..=900s`).

## 5. Production Deployment Guardrails

Production lives on `root@hyper.luxuride.eu` (`https://nodus.luxuride.eu`):
- **CT 118**: `docker-compose -f /etc/nodus/compose.yml` running 8 containers (`api`, `api2`, `media`, `media2`, `scan`, `prune`, `docs`, `propagator`).
  - Disk `/` is only ~7.8 GB: prune unused images (`docker image prune -f`) before/after pulls.
  - **Never** extract the `nodus-web` Docker image onto CT 118 `/`.
- **CT 100**: `nodus-ssr.service` executes **`/usr/local/bin/nodus-server`** (`root:root 0755`) and serves `/srv/nodus/` (`caddy:caddy`).
  - Note: `hyper`'s default login shell is `fish`; wrap multi-line SSH commands in `ssh root@hyper.luxuride.eu bash -s <<'EOF'`.
  - Always stream `/usr/local/bin/nodus-web-server` and `/srv/nodus` out of CT 118 via `docker cp "$cid:..." -` to `hyper:/tmp/nodus-web-extract`, atomically swap the extracted binary into **`/usr/local/bin/nodus-server`** (keeping a timestamped backup) and `/srv/nodus`, restart `nodus-ssr.service`, verify `active` + clean `journalctl`, prune `ghcr.io/nodus-social/nodus-web:main` on CT 118, and remove `/tmp/nodus-web-extract` on `hyper`.
- **CT 103**: LibreTranslate (`http://10.0.1.20:5000/translate`).
- **CT 119**: Postgres (`10.0.1.8`; reachable via `psql "$NODUS_DATABASE_URL"` from CT 118 after sourcing `/etc/nodus-backend.env`).
