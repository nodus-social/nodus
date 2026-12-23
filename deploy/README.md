# Deploy

`release-118.sh` installs the six backend binaries on LXC 118; `release-100.sh` installs the
web shell, wasm bundle, systemd unit (`ct100/nodus-ssr.service`) and Caddy site block on
LXC 100. Both consume artifacts that `deploy/build.sh` produces, and both install them
with a stamp so the previous set can be restored with `--rollback <stamp>`.

The one-host Nextcloud-AIO-style installer lives in
[`nodus-social/nodus-aio`](https://github.com/nodus-social/nodus-aio): its master container
orchestrates the published backend and web images as sibling containers behind one Caddy
ingress, with the shared Unix-socket volume described in `distributed/README.md`.

The unit ships from the repo, not from the container, so its environment is reviewed like
the code: `NODUS_TRY_HYDRATE=1` turns on the server-painted first page. To switch it off
without a release, `systemctl edit nodus-ssr` and add `[Service]` plus
`Environment=NODUS_TRY_HYDRATE=0`; the drop-in wins over the unit and survives restarts.

Production runs PostgreSQL 15.19. The integration lab and the host-side test server run
`pgvector:pg17`, so a migration proven in either is proven on 17 — not on the major
version production runs. `integration/scripts/check-migrations-pg15.sh` proves the
migration set on a real PostgreSQL 15 instead (a script-owned `nodus-pg15-check`
container, empty database, every migration through `nodus-api --migrate-only`).
The release scripts do **not** run it automatically: it needs the host's podman CLI and
may pull `pgvector:pg15`, so it is deliberately outside `deploy/build.sh`'s critical
path. It is a `ci.sh pg15` mode and a manual step, listed below.

## Release sequence

`<stamp>` is any `[A-Za-z0-9._-]` suffix, usually a date. `OUT` is an artifact directory;
a non-empty one is only reused when `build.sh` wrote it (it must contain `BUILD-INFO`).

```sh
# 0. prove the pins compose: each workspace that consumes the SDK is `cargo check`ed
#    against git ls-tree HEAD + git archive. `build.sh` runs this first too in pins mode
#    (it skips the gate under `--worktree`, which builds a working tree, not the pins).
#    This is the standalone, seconds-long answer. Re-run it after committing a gitlink
#    bump: it reads HEAD, so before the bump it proves nothing about the commit you are
#    pinning.
deploy/check-pins.sh

# 0b. required for a release that adds a migration: prove every migration on
#     PostgreSQL 15, the version CT 118 runs. Not part of the artifact build; it
#     builds nodus-api and creates/reuses the local pg15 container.
integration/scripts/check-migrations-pg15.sh

# 1. artifacts, from the submodule commits the superproject records (git ls-tree HEAD)
#    --worktree builds the working trees instead; either way the commits are printed
#    and the source is staged into a throwaway context under ~/.cache.
deploy/build.sh all ~/.cache/nodus-artifacts/2026-11-23

OUT=~/.cache/nodus-artifacts/2026-11-23
STAMP=2026-11-23

# 2. backend: six binaries to CT 118, health-checked role by role
deploy/release-118.sh "$OUT" "$STAMP"

# 3. web: binary + dist to CT 100, Caddy config validated and reloaded
deploy/release-100.sh "$OUT/nodus-web-server" "$OUT/dist" "$STAMP"

# 4. verify the live services
ssh root@hyper.luxuride.eu 'pct exec 118 -- curl -fsS http://127.0.0.1:3001/api/v1/meta | jq ".features|length"'
curl -fsS -o /dev/null -w '%{http_code}\n' https://nodus.luxuride.eu/healthz
curl -fsS -o /dev/null -D - -H 'Accept-Encoding: zstd' \
  https://nodus.luxuride.eu/nodus-web-*.js | grep -i '^content-encoding: zstd'

# 5. rollback, if a release must be undone: same stamp, previous set goes back
deploy/release-118.sh --rollback "$STAMP"
deploy/release-100.sh --rollback "$STAMP"
```

The release scripts also verify the artifact set itself: `BUILD-INFO` must name the right
`target` (`backend`/`web`/`all`) and `SHA256SUMS` must match the files. A directory without
`BUILD-INFO` is treated as hand-built — one line in the log says the pins are unverified,
and the release proceeds.

Every release leaves a record under `deploy/releases/` (pins, what landed where, backups,
rollback), and the newest one is the first thing to read before the next: the current
newest is [`deploy/releases/2026-12-04.md`](releases/2026-12-04.md).

## Backups

`release-118.sh` now dumps the production database before it installs anything. It reads
`NODUS_DATABASE_URL` from `/etc/nodus-backend.env` on CT 118 and dumps **that** server: the
postgres inside 118 is a leftover holding a stale `nodus` (18 migrations) the API never
opens, while production is on CT 106 (`10.0.1.8`, PostgreSQL 15.20). The dump is
`pg_dump -Fc` to `/var/backups/nodus-host/nodus-<stamp>.dump` on the hypervisor, verified
by `pg_restore --list` (it must read, carry table data, and list at least
`MIN_DB_OBJECTS`, 100 by default). A release whose checkout carries a migration the
database has not applied cannot skip it; `SKIP_DB_BACKUP=1` is the documented bypass and
is refused in exactly that case.

The physical chain on CT 106 is real but easy to misread. `archive_mode = off` is
deliberate: WAL leaves through a `pg_receivewal` slot (`pg_receivewal_service`) into
`/var/backups/postgresql/15-main/wal` and is shipped to the Hetzner Storage Box
(`/mnt/pg_archive/wal`), so `pg_stat_archiver` reporting 0 archived segments says nothing
about safety, and the 49 local `.gz` segments are that receiver's buffer, not an archive
without a base. Base backups exist too — `pg-basebackup-hetzner.timer` writes weekly into
`/mnt/pg_archive/basebackup` (two retained, `20261123T014645` and `20261130T014844`, each
with a `backup_manifest` that `pg_hetzner_retention.sh` reads). The gaps that do matter:
the newest base backup is up to a week old, and `pg_dump@15-main.timer` is masked, so the
only logical dump is the one the release takes. Do not rely on the physical chain for a
single-table restore; use the release dump.

## Build notes

- `deploy/check-pins.sh` is the composition gate. Every recorded gitlink can match its
  submodule and the set still fail to compile together — an SDK error variant leaves an
  exhaustive `match` downstream non-exhaustive (`E0004`) — so `build.sh` runs the gate
  before writing `BUILD-INFO` or an artifact; it skips the gate under `--worktree`, where
  there is no pin set to check. The gate checks `sdk`, `recommender`,
  `nodus-backend` and `web` with `cargo check --workspace` (plus `nodus-web-client` for
  `wasm32-unknown-unknown`); tests and examples are outside it. The pinned context and
  target directory persist under `~/.cache/nodus-check-pins`, never `/tmp`, so a warm run
  is seconds. **A matching pin is not the same as a composing pin.**

  The gate reads the pins the superproject records (`git ls-tree HEAD`, via
  `deploy/pins.sh`), never the working tree and never a submodule's checked-out `HEAD`.
  A green run before you bump a gitlink says nothing about the commit you are about to
  pin; it tells the truth only after the bump is committed. That is how a `web` commit
  that did not compile under `--target wasm32-unknown-unknown` reached a pin while four
  workers measured around it. Bump, then re-run `deploy/check-pins.sh` before building.

  (Unrelated: `integration/scripts/check-pins.sh` compares running images'
  `nodus.pins` labels.)
- Everything is built in `rust:1-bookworm` (glibc 2.36) because CT 118 and CT 100 run
  Debian 12. `build.sh` also reads each binary's highest `GLIBC_2.x` symbol and refuses a
  build that would need a newer one, so the release scripts' glibc gate is a second fence,
  not the first.
- The source context is staged under `~/.cache/nodus-release-build/ctx.XXXXXX`, never
  `/tmp`, which is RAM-backed on this host. Pins mode `git archive`s each submodule at its
  gitlink plus `deploy/`; `--worktree` copies the working trees (tracked and untracked
  non-ignored files). Neither mode writes to the checkout. Build output lands on the host
  by `docker cp`, owned by the invoking user.
- The builder image (node, pinned trunk and wasm-opt, `wasm32-unknown-unknown`) is cached
  by a hash of its Dockerfile. Cargo reuses the host `CARGO_HOME` registry and a per-target
  cache under `~/.cache/nodus-release-build`, so a second build is minutes.
- `dist/` ships `.gz`/`.zst` siblings written by `deploy/precompress-bundle.sh`; the release
  scripts refuse a bundle whose wasm is not served with `content-encoding: zstd`.
