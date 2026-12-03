#!/bin/sh
# Prints the environment host-side `cargo test` needs.
#
#   eval "$(integration/scripts/test-db.sh)"     # export DOCKER_HOST + DATABASE_URL
#   integration/scripts/test-db.sh --url         # print only the URL
#
# `sqlx::test` creates and drops one database per test, so DATABASE_URL must
# name a server where the login role has CREATEDB. The lab cannot be used for
# that: `nodus-lab-postgres` publishes no host port (by design, compose.yml),
# and its `nodus` role is not a superuser and does not have CREATEDB.
#
# The host-side server is `nodus-test-pg`, a scratch pgvector:pg17 container on
# 127.0.0.1:55432 with a `postgres` superuser. No compose project owns it;
# `reset.sh` neither starts nor stops it, and its password is not in
# integration/.env. Read the password from the container itself:
#
#   docker inspect nodus-test-pg --format '{{range .Config.Env}}{{println .}}{{end}}'
#
# The version split matters: production runs PostgreSQL 15.19, the lab and this
# scratch server run pgvector:pg17. A migration proven here is proven on 17,
# not on the major version production runs.
set -eu

SCRIPT_DIR=$(
    unset CDPATH
    cd -- "$(dirname -- "$0")" && pwd
)
# shellcheck source=common.sh disable=SC1091
. "$SCRIPT_DIR/common.sh"

CONTAINER=nodus-test-pg
PORT=55432

case ${1:-} in
--url) mode=url ;;
'') mode=export ;;
*)
    printf 'usage: %s [--url]\n' "$0" >&2
    exit 2
    ;;
esac

if [ "$(engine inspect --format '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)" != true ]; then
    printf 'test-db: %s is not running.\n' "$CONTAINER" >&2
    printf '  It is a scratch container; nothing in integration/ starts it.\n' >&2
    exit 1
fi

password=$(engine inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$CONTAINER" |
    sed -n 's/^POSTGRES_PASSWORD=//p')
if [ -z "$password" ]; then
    printf 'test-db: %s has no POSTGRES_PASSWORD in its environment.\n' "$CONTAINER" >&2
    exit 1
fi

url="postgres://postgres:${password}@127.0.0.1:${PORT}/postgres"
if [ "$mode" = url ]; then
    printf '%s\n' "$url"
    exit 0
fi

[ -n "${DOCKER_HOST:-}" ] && printf "export DOCKER_HOST='%s'\n" "$DOCKER_HOST"
printf "export DATABASE_URL='%s'\n" "$url"
printf '%s\n' \
    "test-db: scratch server $CONTAINER (pgvector:pg17) on 127.0.0.1:$PORT." \
    '  Not owned by integration/compose.yml; reset.sh does not touch it.' \
    '  Production runs PostgreSQL 15.19: this proves migrations on 17.' >&2
