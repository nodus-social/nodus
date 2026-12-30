#!/usr/bin/env bash
# Stubbed checks for deploy/release-118.sh that need no container, no Proxmox host and
# no root: `ssh` and `scp` are replaced by stubs that record the remote body the script
# handed over and answer the few queries it reads back, `sleep` is a no-op so the health
# polling loops finish immediately, and the script is sourced with its top-level
# `main "$@"` line dropped so single functions can be called.
#
#   deploy/test-release-118.sh
#
# Covered here: restart_twins skipping an absent twin instead of probing its port,
# restart_twins reporting a failed restart, do_rollback restarting the twins only after
# :3001/healthz answers 200, require_fresh_backups covering the binary backups and the
# database dump from phase 0, the empty-EXPECTED_FEATURES guard, and print_summary
# including :3004/:3005.
#
# Not covered, because they need the real CT 118: restoring the live binaries and
# restarting units systemd actually manages, the twin health endpoints, the database
# dump through pg_dump, and the feature count served by /api/v1/meta.
set -Eeuo pipefail

RELEASE_DIR=$(
    unset CDPATH
    cd -- "$(dirname -- "$0")" && pwd
)
RELEASE=$RELEASE_DIR/release-118.sh
WORK=$(mktemp -d -t nodus-release-118-test.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# host_run pipes the remote body on stdin. Record every body, answer the queries the
# script reads back, and fail the call when STUB_FAIL_MATCH appears in it.
mkdir -p "$WORK/bin"
cat >"$WORK/bin/ssh" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
body=$(cat)
mkdir -p "$STUB_DIR"
n=$(( $(cat "$STUB_DIR/count" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "$n" >"$STUB_DIR/count"
printf '%s\n' "$body" >"$STUB_DIR/$n.script"
if [ -n "${STUB_FAIL_MATCH:-}" ] && printf '%s\n' "$body" | grep -qF -- "$STUB_FAIL_MATCH"; then
    # Name the body that failed so a test can tell which remote command it refused.
    printf '%s\n' "$n" >"$STUB_DIR/failed"
    exit 1
fi
case $body in
*systemctl\ cat*)
    printf '%s\n' "${STUB_TWIN_STATE:-restarted}"
    ;;
*127.0.0.1:3004/healthz*)
    printf '%s\n' "${STUB_HEALTH_CODE:-200}"
    ;;
*127.0.0.1:3001/healthz*)
    printf '%s\n' "${STUB_HEALTH_CODE:-200}"
    ;;
*systemctl\ is-active*)
    printf '%s\n' "${STUB_UNIT_STATE:-active}"
    ;;
esac
exit 0
STUB
cat >"$WORK/bin/scp" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
cat >"$WORK/bin/sleep" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
cat >"$WORK/bin/pct" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$WORK/bin/ssh" "$WORK/bin/scp" "$WORK/bin/sleep" "$WORK/bin/pct"
export PATH=$WORK/bin:$PATH

export STUB_DIR=$WORK/calls
reset_stub() {
    rm -rf "$STUB_DIR"
    mkdir -p "$STUB_DIR"
    unset STUB_FAIL_MATCH STUB_TWIN_STATE STUB_HEALTH_CODE STUB_UNIT_STATE
}

# main runs on the last line at the top level; drop that one line so the functions can
# be called on their own.
grep -qxF 'main "$@"' "$RELEASE" || fail "$RELEASE has no top-level main call to drop"
grep -vxF 'main "$@"' "$RELEASE" >"$WORK/release-118.functions.sh"
unset EXPECTED_FEATURES MIGRATIONS_MAX
# No checkout for the sourced script to read the release counts from: the tests below
# run with EXPECTED_FEATURES empty, as an operator outside a checkout would.
export REPO=$WORK/no-checkout
# shellcheck source=/dev/null
. "$WORK/release-118.functions.sh"

# host_run %q-quotes every variable it exports, so STAMP has to exist before any
# function is called. The do_rollback checks below pass their own stamp.
STAMP=test-stamp

# Line number of an exact line in the release script, or empty.
line_of() {
    { grep -nxF -- "$2" "$1" || true; } | head -1 | cut -d: -f1
}

# --- restart_twins skips an absent twin instead of probing its port -----------------
reset_stub
export STUB_TWIN_STATE=absent
restart_twins >"$WORK/twins-absent.log" 2>&1 ||
    fail "restart_twins failed when both twin units were absent"
grep -q 'nodus-api2 is not installed' "$WORK/twins-absent.log" ||
    fail "restart_twins did not report nodus-api2 absent"
grep -q 'nodus-media2 is not installed' "$WORK/twins-absent.log" ||
    fail "restart_twins did not report nodus-media2 absent"
calls=$(cat "$STUB_DIR/count")
[ "$calls" = 2 ] ||
    fail "restart_twins made $calls remote calls with both twins absent, want 2 (one presence check each)"
body=$STUB_DIR/1.script
grep -qF 'systemctl cat "$NAME.service"' "$body" ||
    fail "restart_twins does not check whether the twin unit exists"
grep -qF 'echo absent' "$body" ||
    fail "restart_twins does not return absent from the remote check"
grep -qF 'systemctl restart "$NAME.service"' "$body" ||
    fail "restart_twins does not restart a present twin"
if grep -qF 'systemctl cat "$NAME.service" >/dev/null 2>&1 || exit 0' "$body"; then
    fail "restart_twins still ends the remote shell on an absent twin, leaving the local probes running"
fi
if grep -q '127.0.0.1:3004/healthz' "$STUB_DIR"/*.script; then
    fail "restart_twins probed :3004 although nodus-api2 is absent"
fi
if grep -q 'systemctl is-active' "$STUB_DIR"/*.script; then
    fail "restart_twins checked systemctl is-active although nodus-media2 is absent"
fi

# --- restart_twins restarts a present twin and polls its endpoint -------------------
reset_stub
export STUB_TWIN_STATE=restarted
export STUB_HEALTH_CODE=200
restart_twins >"$WORK/twins-present.log" 2>&1 ||
    fail "restart_twins failed when both twin units were present"
grep -q 'nodus-api2 restarted, :3004 healthz 200' "$WORK/twins-present.log" ||
    fail "restart_twins did not report nodus-api2 healthy on :3004"
grep -q 'nodus-media2 restarted' "$WORK/twins-present.log" ||
    fail "restart_twins did not report nodus-media2 restarted"
grep -q '127.0.0.1:3004/healthz' "$STUB_DIR"/*.script ||
    fail "restart_twins did not poll :3004/healthz"
media2_active=0
for f in "$STUB_DIR"/*.script; do
    if grep -qxF 'NAME=nodus-media2' "$f" && grep -q 'systemctl is-active' "$f"; then
        media2_active=1
    fi
done
[ "$media2_active" = 1 ] ||
    fail "restart_twins did not wait for nodus-media2.service to be active"

# --- restart_twins reports a failed restart instead of treating it as success -------
reset_stub
export STUB_FAIL_MATCH='systemctl restart "$NAME.service"'
rc=0
restart_twins >"$WORK/twins-fail.log" 2>&1 || rc=$?
unset STUB_FAIL_MATCH
[ "$rc" = 1 ] || fail "restart_twins exited $rc when the restart command failed, want 1"
grep -q 'nodus-api2 restart command failed' "$WORK/twins-fail.log" ||
    fail "restart_twins did not report the failed restart command"

# --- restart_twins fails when nodus-media2 never becomes active -------------------
reset_stub
export STUB_TWIN_STATE=restarted
export STUB_HEALTH_CODE=200
export STUB_FAIL_MATCH='systemctl is-active'
rc=0
restart_twins >"$WORK/twins-media2-fail.log" 2>&1 || rc=$?
unset STUB_FAIL_MATCH
[ "$rc" = 1 ] || fail "restart_twins exited $rc when nodus-media2 stayed inactive, want 1"
grep -q 'nodus-media2 is not active after restart' "$WORK/twins-media2-fail.log" ||
    fail "restart_twins did not report nodus-media2 inactive after restart"

# --- do_rollback restarts the twins only after nodus-api /healthz answers 200 -------
reset_stub
export STUB_TWIN_STATE=restarted
export STUB_HEALTH_CODE=200
do_rollback rollback-stamp >"$WORK/rollback.log" 2>&1 ||
    fail "do_rollback failed with the stubbed health checks"
grep -q 'rollback complete: all eight units restarted' "$WORK/rollback.log" ||
    fail "do_rollback did not report completion"
healthz_call=''
api2_call=''
media2_call=''
total=$(cat "$STUB_DIR/count")
for i in $(seq 1 "$total"); do
    f=$STUB_DIR/$i.script
    if grep -qF 'http://127.0.0.1:3001/healthz' "$f"; then healthz_call=$i; fi
    if grep -qxF 'NAME=nodus-api2' "$f" && grep -qF 'systemctl cat' "$f"; then api2_call=$i; fi
    if grep -qxF 'NAME=nodus-media2' "$f" && grep -qF 'systemctl cat' "$f"; then media2_call=$i; fi
done
[ -n "$healthz_call" ] || fail "do_rollback did not poll nodus-api /healthz"
[ -n "$api2_call" ] || fail "do_rollback did not restart nodus-api2"
[ -n "$media2_call" ] || fail "do_rollback did not restart nodus-media2"
[ "$healthz_call" -lt "$api2_call" ] ||
    fail "do_rollback restarted nodus-api2 (call $api2_call) before :3001/healthz (call $healthz_call) answered 200"
[ "$healthz_call" -lt "$media2_call" ] ||
    fail "do_rollback restarted nodus-media2 (call $media2_call) before :3001/healthz (call $healthz_call) answered 200"

# --- do_rollback does not restart the twins when /healthz never answers 200 ---------
reset_stub
export STUB_HEALTH_CODE=503
rc=0
do_rollback rollback-fail-stamp >"$WORK/rollback-fail.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || fail "do_rollback exited 0 although nodus-api /healthz never returned 200"
grep -q 'ROLLBACK FAILED: nodus-api /healthz is 503' "$WORK/rollback-fail.log" ||
    fail "do_rollback did not report the failed /healthz check"
if grep -q 'systemctl cat' "$STUB_DIR"/*.script; then
    fail "do_rollback restarted the twins although nodus-api /healthz never returned 200"
fi

# --- require_fresh_backups covers the binary backups and the database dump ----------
reset_stub
STAMP=stamp-check
DB_BACKUP_DIR=$WORK/backups
require_fresh_backups >"$WORK/fresh.log" 2>&1 ||
    fail "require_fresh_backups failed with the stubbed ssh"
body=$STUB_DIR/1.script
grep -qxF "STAMP=$STAMP" "$body" || fail "require_fresh_backups did not pass STAMP=$STAMP"
grep -qF '/usr/local/bin/nodus-*.bak-' "$body" ||
    fail "require_fresh_backups does not check the live binary backups"
grep -qF 'already exists; refusing to overwrite a previous release' "$body" ||
    fail "require_fresh_backups does not refuse an existing backup"
grep -qF 'dump=$DB_BACKUP_DIR/nodus-$STAMP.dump' "$body" ||
    fail "require_fresh_backups does not check the database dump path"
grep -qF 'if [ -e "$dump" ]; then' "$body" ||
    fail "require_fresh_backups does not refuse an existing database dump"
# Run the recorded host body with the fake pct: the dump exists on the host side, so
# the release has to refuse the stamp before phase 1 writes anything.
mkdir -p "$DB_BACKUP_DIR"
: >"$DB_BACKUP_DIR/nodus-stamp-check.dump"
rc=0
bash "$STUB_DIR/1.script" >"$WORK/fresh-dump.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || fail "require_fresh_backups accepted an existing database dump"
grep -q 'database dump .* already exists; refusing to overwrite a previous release' \
    "$WORK/fresh-dump.log" ||
    fail "require_fresh_backups did not report the existing database dump"
rm -f "$DB_BACKUP_DIR/nodus-stamp-check.dump"
gate_line=$(line_of "$RELEASE" '    require_fresh_backups || exit 1')
stage_line=$(line_of "$RELEASE" '    for role in "${ROLES[@]}"; do push_artifact "nodus-$role"; done')
db_line=$(line_of "$RELEASE" '    database_backup')
backup_line=$(line_of "$RELEASE" '    for role in "${ROLES[@]}"; do backup_live "nodus-$role"; done')
[ -n "$gate_line" ] && [ -n "$stage_line" ] && [ -n "$db_line" ] && [ -n "$backup_line" ] ||
    fail "could not find require_fresh_backups and the phase 1/1b/2 steps in $RELEASE"
[ "$gate_line" -lt "$stage_line" ] && [ "$gate_line" -lt "$db_line" ] && [ "$gate_line" -lt "$backup_line" ] ||
    fail "require_fresh_backups (line $gate_line) must run in phase 0, before any backup writes"

# --- an empty EXPECTED_FEATURES does not fail a healthy deploy ----------------------
guard_line=$(line_of "$RELEASE" '    if [ -n "$EXPECTED_FEATURES" ]; then')
compare_line=$(line_of "$RELEASE" '        [ "$count" = "$EXPECTED_FEATURES" ] || {')
[ -n "$guard_line" ] && [ -n "$compare_line" ] ||
    fail "main has no empty-EXPECTED_FEATURES guard around the feature count check"
[ "$guard_line" -lt "$compare_line" ] ||
    fail "the feature count comparison is not inside the EXPECTED_FEATURES guard"
[ "$(grep -cF '[ "$count" = "$EXPECTED_FEATURES" ]' "$RELEASE")" = 1 ] ||
    fail "there is an unguarded feature count comparison outside the EXPECTED_FEATURES guard"

# --- print_summary shows the twin listeners :3004 and :3005 -------------------------
reset_stub
# shellcheck disable=SC2034 # read by the sourced print_summary
declare -A INSTALLED_SHA=([api]=sha [media]=sha [scan]=sha [prune]=sha [docs]=sha [propagator]=sha [sync - provider]=sha [sync - listener]=sha)
print_summary >"$WORK/summary.log" 2>&1 || fail "print_summary failed with the stubbed ssh"
grep -q '=== listeners (3001-3010) ===' "$WORK/summary.log" ||
    fail "print_summary heading does not name 3001-3010"
grep -qF ':(300[1-9]|3010) ' "$STUB_DIR"/*.script ||
    fail "print_summary does not include the twin ports :3004 and :3005"

printf 'ok: release-118.sh stubbed checks passed\n'
