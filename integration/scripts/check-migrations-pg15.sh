#!/bin/sh
# Applies every migration to an empty database on PostgreSQL 15.
#
# Production (CT 118) runs PostgreSQL 15.19; the lab, the host dev loop and
# `nodus-test-pg` run pgvector:pg17. A migration proven there is proven on 17,
# not on the major version production runs — and 0072_library.sql already uses
# `ON DELETE SET NULL (status_id)`, a column-list form PostgreSQL 15 introduced.
# This script closes that gap: it starts a pgvector:pg15 container on a loopback
# port, creates an empty database, and applies every migration to it.
#
# Driver: `nodus-api --migrate-only`, not a psql loop. That is the code path
# production's startup takes — `sqlx::migrate!` embeds the same files and
# `Store::migrate` runs them in version order, each in a transaction. A hand
# loop over `psql -f` would not prove the file set sqlx actually ships.
#
# The container is created with the podman CLI (`engine` in common.sh). A
# container created through the docker-compatible API cannot be exec'd on this
# host: the podman service runs at OOMScoreAdjust=200 and crun cannot write that
# into an exec process (`/proc/self/oom_score_adj: Permission denied`).
#
# The image tag `pg15` currently resolves to 15.20, one patch above production's
# 15.19. Patch releases do not add SQL syntax; the major version is the gate.
#
# The directory holds 71 files numbered through 0072: versions 0046 and 0049 do
# not exist upstream, so `71` in the summary is the whole set, not a shortfall.
#
# Usage:
#   integration/scripts/check-migrations-pg15.sh          # create/reuse, apply all
#   integration/scripts/check-migrations-pg15.sh --down   # remove the container
#
# The container is left running so the next run is fast. Each run drops and
# recreates database `nodus_check`, so the applied set is always from empty.
set -eu

SCRIPT_DIR=$(
    unset CDPATH
    cd -- "$(dirname -- "$0")" && pwd
)
INTEGRATION_DIR=$(
    unset CDPATH
    cd -- "$SCRIPT_DIR/.." && pwd
)
REPO_DIR=$(
    unset CDPATH
    cd -- "$INTEGRATION_DIR/.." && pwd
)
# shellcheck source=common.sh disable=SC1091
. "$SCRIPT_DIR/common.sh"

CONTAINER=nodus-pg15-check
PORT=55435
IMAGE=${PG15_IMAGE:-docker.io/pgvector/pgvector:pg15}
MIGRATIONS_DIR="$REPO_DIR/nodus-backend/crates/store/migrations"
TARGET_DIR=${NODUS_PG15_TARGET_DIR:-$INTEGRATION_DIR/state/target-dev}
DATABASE=nodus_check

[ $# -le 1 ] || {
    printf 'usage: %s [--down]\n' "$0" >&2
    exit 2
}

case ${1:-} in
--down)
    engine rm -f "$CONTAINER" >/dev/null 2>&1 || true
    printf 'check-migrations-pg15: removed %s\n' "$CONTAINER"
    exit 0
    ;;
'') ;;
-h | --help)
    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
*)
    printf 'usage: %s [--down]\n' "$0" >&2
    exit 2
    ;;
esac

if ! engine inspect "$CONTAINER" >/dev/null 2>&1; then
    printf 'check-migrations-pg15: creating %s (%s) on 127.0.0.1:%s ...\n' \
        "$CONTAINER" "$IMAGE" "$PORT" >&2
    engine run -d --name "$CONTAINER" \
        --env POSTGRES_PASSWORD="$(openssl rand -hex 24)" \
        -p "127.0.0.1:$PORT:5432" \
        "$IMAGE" >/dev/null
elif [ "$(engine inspect --format '{{.State.Running}}' "$CONTAINER")" != true ]; then
    engine start "$CONTAINER" >/dev/null
fi

password=$(engine inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$CONTAINER" |
    sed -n 's/^POSTGRES_PASSWORD=//p')
if [ -z "$password" ]; then
    printf 'check-migrations-pg15: %s has no POSTGRES_PASSWORD.\n' "$CONTAINER" >&2
    exit 1
fi

i=0
while ! engine exec "$CONTAINER" pg_isready -U postgres -q >/dev/null 2>&1; do
    i=$((i + 1))
    if [ "$i" -ge 60 ]; then
        engine logs --tail 20 "$CONTAINER" >&2 || true
        printf 'check-migrations-pg15: %s did not become ready.\n' "$CONTAINER" >&2
        exit 1
    fi
    sleep 1
done

version_num=$(engine exec "$CONTAINER" psql -U postgres -tAc 'show server_version_num')
version=$(engine exec "$CONTAINER" psql -U postgres -tAc 'show server_version')
case $version_num in
15*) ;;
*)
    printf 'check-migrations-pg15: expected PostgreSQL 15, got %s (%s).\n' \
        "$version" "$version_num" >&2
    exit 1
    ;;
esac

printf 'check-migrations-pg15: %s on 127.0.0.1:%s\n' "$version" "$PORT"

# A clean database, every run: another run may have stopped mid-migration, and
# a partial `_sqlx_migrations` table would turn a failure into a false pass.
engine exec "$CONTAINER" psql -U postgres -v ON_ERROR_STOP=1 -q \
    -c "DROP DATABASE IF EXISTS $DATABASE WITH (FORCE)" \
    -c "CREATE DATABASE $DATABASE"

printf 'check-migrations-pg15: building nodus-api ...\n' >&2
CARGO_TARGET_DIR="$TARGET_DIR" cargo build \
    --manifest-path "$REPO_DIR/nodus-backend/Cargo.toml" \
    --package nodus-api --bin nodus-api
bin="$TARGET_DIR/debug/nodus-api"

printf 'check-migrations-pg15: applying migrations to %s ...\n' "$DATABASE" >&2
if ! NODUS_DATABASE_URL="postgres://postgres:${password}@127.0.0.1:${PORT}/${DATABASE}" \
    NODUS_DATABASE_CONNECTIONS=2 "$bin" --migrate-only; then
    printf 'check-migrations-pg15: FAILED: a migration did not apply on PostgreSQL %s.\n' \
        "$version" >&2
    exit 1
fi

applied=$(engine exec "$CONTAINER" psql -U postgres -d "$DATABASE" -tAc \
    'select count(*) from _sqlx_migrations where success')
max_version=$(engine exec "$CONTAINER" psql -U postgres -d "$DATABASE" -tAc \
    'select max(version) from _sqlx_migrations')
failed=$(engine exec "$CONTAINER" psql -U postgres -d "$DATABASE" -tAc \
    'select count(*) from _sqlx_migrations where not success')
files=$(find "$MIGRATIONS_DIR" -maxdepth 1 -name '*.sql' | wc -l | tr -d ' ')

if [ "$failed" != 0 ] || [ "$applied" != "$files" ]; then
    printf 'check-migrations-pg15: FAILED: %s files, %s applied, %s failed.\n' \
        "$files" "$applied" "$failed" >&2
    exit 1
fi

printf 'check-migrations-pg15: ok: %s migrations (max version %s) on PostgreSQL %s\n' \
    "$applied" "$max_version" "$version"
