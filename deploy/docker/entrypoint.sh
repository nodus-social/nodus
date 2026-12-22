#!/usr/bin/env bash
# Start a complete single-container instance: Postgres, the server, the shell and Caddy.
set -euo pipefail

export NODUS_DOMAIN="${NODUS_DOMAIN:-localhost}"
# Nothing inside the container listens on a port: the ingress and the two processes meet on
# sockets in one shared directory, which is also where the API asks itself for telemetry.
APP_RUN="/var/run/app"
export NODUS_LISTEN="${NODUS_LISTEN:-unix:${APP_RUN}/shell.sock}"
# Every service answers about itself on its own socket, and the API is the one that asks:
# the list is how it knows what should be there, so a missing worker shows up as dead
# instead of absent.
export NODUS_TELEMETRY="${NODUS_TELEMETRY:-media=unix:${APP_RUN}/media-telemetry.sock,feed=unix:${APP_RUN}/feed-telemetry.sock,scan=unix:${APP_RUN}/scan.sock,prune=unix:${APP_RUN}/prune.sock,calc=unix:${APP_RUN}/calc.sock}"
export NODUS_BASE_URL="${NODUS_BASE_URL:-http://localhost:8080}"
DB_PASSWORD_FILE="/var/lib/nodus/db-password"

# Debian keeps the cluster binaries out of PATH: /usr/lib/postgresql/<major>/bin.
for candidate in /usr/lib/postgresql/*/bin; do
    if [[ -x "${candidate}/initdb" ]]; then
        export PATH="${candidate}:${PATH}"
        break
    fi
done

log() { printf '[aio] %s\n' "$*"; }

# Percent-encode a value for the userinfo component of a URL: bash's ${var/pattern/replacement}
# expands `&` in a replacement, and `/` or `@` in a password would otherwise move the URL's
# field boundaries.
urlencode() {
    local LC_ALL=C
    local value="$1" char code i
    for ((i = 0; i < ${#value}; i++)); do
        char="${value:i:1}"
        case "${char}" in
            [a-zA-Z0-9._~-]) printf '%s' "${char}" ;;
            *) printf -v code '%d' "'${char}"; printf '%%%02X' "${code}" ;;
        esac
    done
}

# Run psql as the postgres superuser with the database password in a psql variable, so the
# value never becomes part of SQL text or of a shell command line.
psql_postgres() {
    su -s /bin/bash -c 'exec psql -v ON_ERROR_STOP=1 --set=pw="$1" "${@:2}"' -- postgres bash "${NODUS_DB_PASSWORD}" "$@"
}

# The database password is generated once and kept beside the volume, so a restart keeps
# working against the cluster it already initialised.
if [[ -z "${NODUS_DB_PASSWORD:-}" ]]; then
    if [[ -f "${DB_PASSWORD_FILE}" ]]; then
        NODUS_DB_PASSWORD="$(cat "${DB_PASSWORD_FILE}")"
    else
        NODUS_DB_PASSWORD="$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9')"
        install -m 0600 -o nodus -g nodus /dev/null "${DB_PASSWORD_FILE}"
        printf '%s' "${NODUS_DB_PASSWORD}" >"${DB_PASSWORD_FILE}"
    fi
fi

if [[ ! -s "${PGDATA}/PG_VERSION" ]]; then
    log "initialising the cluster in ${PGDATA}"
    install -d -o postgres -g postgres "${PGDATA}"
    su postgres -c "initdb -D ${PGDATA} --auth-local=trust --auth-host=scram-sha-256" >/dev/null
fi

# The ingress writes temporary bodies, and the services create their sockets here; a killed
# process leaves its socket behind, so the directory starts empty.
install -d -m 0775 -o nodus -g nodus "${APP_RUN}"
install -d -m 0755 /var/lib/nodus/caddy
rm -f "${APP_RUN}"/*.sock

log "starting postgres"
su postgres -c "pg_ctl -D ${PGDATA} -l /var/lib/postgresql/postgres.log -o '-c listen_addresses=127.0.0.1' start" >/dev/null
until su postgres -c "pg_isready -h 127.0.0.1" >/dev/null 2>&1; do sleep 0.2; done

if ! psql_postgres -tA -c "SELECT 1 FROM pg_roles WHERE rolname='nodus'" | grep -qx 1; then
    log "creating the nodus role and database"
    psql_postgres -q <<'SQL' >/dev/null
CREATE ROLE nodus LOGIN PASSWORD :'pw';
SQL
    psql_postgres -q -c 'CREATE DATABASE nodus OWNER nodus' >/dev/null
    # The migrations create citext and pg_trgm; both are trusted extensions, so the database
    # owner may install them without superuser.
    psql_postgres -q -d nodus -c 'CREATE EXTENSION IF NOT EXISTS citext' >/dev/null
    psql_postgres -q -d nodus -c 'CREATE EXTENSION IF NOT EXISTS pg_trgm' >/dev/null
fi
psql_postgres -q <<'SQL' >/dev/null
ALTER ROLE nodus PASSWORD :'pw';
SQL

if [[ "${NODUS_DATABASE_URL}" == "postgres://nodus@"* ]]; then
    NODUS_DATABASE_URL="postgres://nodus:$(urlencode "${NODUS_DB_PASSWORD}")@${NODUS_DATABASE_URL#postgres://nodus@}"
fi
export NODUS_DATABASE_URL

pids=()
cleanup() {
    log "stopping"
    for pid in "${pids[@]}"; do kill -TERM "${pid}" 2>/dev/null || true; done
    wait || true
    su postgres -c "pg_ctl -D ${PGDATA} stop -m fast" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

ROLES="${NODUS_ROLES:-api,media,feed,scan,prune,calc}"
TOKEN_KEY_FILE="/var/lib/nodus/token-enc-key"

# The calculator seals and opens sync tokens, and the feed serves the sync surface. A key
# generated here is a key that survives a restart because it is kept beside the volume, and
# a deployment that already has one in its environment is never overridden.
if [[ ",${ROLES}," == *,calc,* || ",${ROLES}," == *,feed,* ]] && [[ -z "${TOKEN_ENC_KEY:-}" ]]; then
	if [[ -f "${TOKEN_KEY_FILE}" ]]; then
		export TOKEN_ENC_KEY="$(cat "${TOKEN_KEY_FILE}")"
	else
		export TOKEN_ENC_KEY="$(head -c 32 /dev/urandom | base64 | tr -d '\n')"
		install -m 0600 -o nodus -g nodus /dev/null "${TOKEN_KEY_FILE}"
		printf '%s' "${TOKEN_ENC_KEY}" >"${TOKEN_KEY_FILE}"
		log "generated a token sealing key in ${TOKEN_KEY_FILE}"
	fi
fi

# Each service is its own process and its own unit in a spread-out deployment; here they
# share one container, one database and one socket directory, and talk over gRPC.
spawn() {
	local name="$1"
	local binary="$2"
	shift 2
	log "starting ${name}"
	# Each assignment reaches env as its own argv element, so no shell parses a secret;
	# su carries the environment across to the service process.
	env RUST_LOG="${RUST_LOG:-info}" "$@" \
		su nodus -s /bin/bash -c "exec /usr/local/bin/${binary}" &
	pids+=("$!")
}

if [[ ",${ROLES}," == *,api,* ]]; then
	spawn api nodus-api \
		"NODUS_NODE_NAME=api" \
		"NODUS_BIND=unix:${APP_RUN}/api.sock" \
		"NODUS_TELEMETRY_SOCKET=unix:${APP_RUN}/api-telemetry.sock" \
		"NODUS_DATABASE_URL=${NODUS_DATABASE_URL}"
fi
# The ingress routes `/media/*` to this socket, so a container that answers pages needs it
# even when the role list does not name it.
if [[ ",${ROLES}," == *,media,* || ",${ROLES}," == *,api,* ]]; then
	spawn media nodus-media \
		"NODUS_NODE_NAME=media" \
		"NODUS_BIND=unix:${APP_RUN}/media.sock" \
		"NODUS_TELEMETRY_SOCKET=unix:${APP_RUN}/media-telemetry.sock" \
		"NODUS_DATABASE_URL=${NODUS_DATABASE_URL}" \
		"NODUS_MEDIA_DIR=/var/lib/nodus/media" \
		"NODUS_MEDIA_VARIANTS_DIR=/var/lib/nodus/media/variants"
fi
if [[ ",${ROLES}," == *,feed,* ]]; then
	spawn feed nodus-feed \
		"NODUS_NODE_NAME=feed" \
		"NODUS_BIND=unix:${APP_RUN}/feed.sock" \
		"NODUS_TELEMETRY_SOCKET=unix:${APP_RUN}/feed-telemetry.sock" \
		"NODUS_DATABASE_URL=${NODUS_DATABASE_URL}" \
		"TOKEN_ENC_KEY=${TOKEN_ENC_KEY}"
fi
if [[ ",${ROLES}," == *,scan,* ]]; then
	spawn scan nodus-scan \
		"NODUS_NODE_NAME=scan" \
		"NODUS_TELEMETRY_SOCKET=unix:${APP_RUN}/scan.sock" \
		"NODUS_DATABASE_URL=${NODUS_DATABASE_URL}"
fi
if [[ ",${ROLES}," == *,prune,* ]]; then
	spawn prune nodus-prune \
		"NODUS_NODE_NAME=prune" \
		"NODUS_TELEMETRY_SOCKET=unix:${APP_RUN}/prune.sock" \
		"NODUS_DATABASE_URL=${NODUS_DATABASE_URL}" \
		"NODUS_MEDIA_DIR=/var/lib/nodus/media" \
		"NODUS_MEDIA_VARIANTS_DIR=/var/lib/nodus/media/variants"
fi
if [[ ",${ROLES}," == *,calc,* ]]; then
	spawn calc nodus-calc \
		"NODUS_NODE_NAME=calc" \
		"NODUS_TELEMETRY_SOCKET=unix:${APP_RUN}/calc.sock" \
		"NODUS_DATABASE_URL=${NODUS_DATABASE_URL}" \
		"TOKEN_ENC_KEY=${TOKEN_ENC_KEY}"
fi

# A container that names roles without `api` is a worker: it has no pages to serve and
# nothing to publish, so the shell and the ingress stay out of its process table.
if [[ ",${ROLES}," == *,api,* ]]; then
	log "starting the shell"
	su nodus -s /bin/bash -c "exec /usr/local/bin/nodus-web-server" &
	pids+=("$!")

	# A typo in the routing should be a log line and a stopped container, not a listener that
	# answers the wrong process.
	if ! caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null; then
		log "the ingress configuration is not valid"
		caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile || true
		exit 1
	fi
	log "starting caddy on 8080"
	caddy run --config /etc/caddy/Caddyfile --adapter caddyfile &
	pids+=("$!")
	log "started as ${ROLES}"
else
	log "no ingress in this container: roles=${ROLES}"
fi

# tini forwards the stop signal; the first child to exit ends the container so a crash is
# visible in the exit code instead of a half-running instance.
wait -n
