#!/bin/sh
# Prints the environment host-side `cargo test` needs.
#
#   eval "$(integration/scripts/test-db.sh)"     # export DOCKER_HOST + DATABASE_URL
#   integration/scripts/test-db.sh --url         # print only the URL
#   integration/scripts/test-db.sh --version 15  # the PostgreSQL 15 sibling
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

mode=export
version=17
while [ $# -gt 0 ]; do
    case $1 in
    --url) mode=url ;;
    --version)
        version=${2:-}
        shift
        ;;
    *)
        printf 'usage: %s [--url] [--version 15|17]\n' "$0" >&2
        exit 2
        ;;
    esac
    shift
done

case $version in
17)
    CONTAINER=nodus-test-pg
    PORT=55432
    LABEL='pgvector:pg17'
    NOTE='Production runs PostgreSQL 15.19: this proves migrations on 17. Run
    check-migrations-pg15.sh for the major version production runs.'
    ;;
15)
    # check-migrations-pg15.sh creates this one; it is the maintained PG 15
    # server. The ad-hoc `nodus-pg15` on 55433 is not, so it is not offered.
    CONTAINER=nodus-pg15-check
    PORT=55435
    LABEL='pgvector:pg15'
    NOTE="This is the major version production runs; the lab and the default
    scratch server are 17."
    ;;
*)
    printf 'test-db: unknown PostgreSQL version %s (expected 15 or 17).\n' "$version" >&2
    exit 2
    ;;
esac

if [ "$(engine inspect --format '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)" != true ]; then
    printf 'test-db: %s is not running.\n' "$CONTAINER" >&2
    if [ "$version" = 15 ]; then
        printf '  Create it with integration/scripts/check-migrations-pg15.sh.\n' >&2
    else
        printf '  It is a scratch container; nothing in integration/ starts it.\n' >&2
    fi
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
    "test-db: server $CONTAINER ($LABEL) on 127.0.0.1:$PORT." \
    '  Not owned by integration/compose.yml; reset.sh does not touch it.' \
    "  $NOTE" >&2
