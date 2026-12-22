#!/usr/bin/env bash
# Stubbed checks for deploy/release-100.sh that need no container, no Proxmox host and
# no root: `ssh` and `scp` are replaced by stubs that record the remote body the script
# handed over and answer the few queries it reads back, and the script is sourced with
# its top-level `main "$@"` line dropped so single functions can be called.
#
#   deploy/test-release-100.sh
#
# Covered here: the stamp and the caddy-validate-before-reload ordering do_rollback
# emits, do_rollback's handling of a swap that failed before the tree moved,
# deploy_failed attempting both restores when the first fails, a failed rollback body
# reaching deploy_failed as ROLLBACK FAILED, the four paths require_fresh_backups
# checks, the quoting push_artifact hands the remote shell, the SITE preflight_binary
# passes, and the order of SWAPPED and the phase-2 gate in main.
#
# Not covered, because they need the real CT 100: swap() stopping nodus-ssr and moving
# /srv/nodus and the binary, a failed swap rolling back, caddy validate against the
# live /etc/caddy/Caddyfile, and the served-wasm content-encoding probe.
set -Eeuo pipefail

RELEASE_DIR=$(
    unset CDPATH
    cd -- "$(dirname -- "$0")" && pwd
)
RELEASE=$RELEASE_DIR/release-100.sh
WORK=$(mktemp -d -t nodus-release-100-test.XXXXXX)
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
*systemctl\ is-active*) printf '%s\n' "${STUB_UNIT_STATE:-active}" ;;
*127.0.0.1:8080/healthz*) printf '%s\n' "${STUB_HEALTH_CODE:-200}" ;;
*sha256sum*) printf '%s\n' "${STUB_SHA:-}" ;;
esac
exit 0
STUB
cat >"$WORK/bin/scp" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$WORK/bin/ssh" "$WORK/bin/scp"
export PATH=$WORK/bin:$PATH

export STUB_DIR=$WORK/calls
reset_stub() {
    rm -rf "$STUB_DIR"
    mkdir -p "$STUB_DIR"
    unset STUB_FAIL_MATCH STUB_SHA STUB_UNIT_STATE STUB_HEALTH_CODE
}

# main runs on the last line at the top level; drop that one line so the functions can
# be called on their own.
grep -qxF 'main "$@"' "$RELEASE" || fail "$RELEASE has no top-level main call to drop"
grep -vxF 'main "$@"' "$RELEASE" >"$WORK/release-100.functions.sh"
# shellcheck source=/dev/null
. "$WORK/release-100.functions.sh"

# Line number of an exact line in the release script, or empty.
line_of() {
    { grep -nxF -- "$2" "$1" || true; } | head -1 | cut -d: -f1
}

# host_run %q-quotes every variable it exports, so STAMP has to exist before a release
# sets it. The do_rollback check below runs with this global set and passes a different
# stamp, so it proves the argument wins.
STAMP=global-stamp

# --- do_rollback honors its $1 and validates caddy before reloading it -------------
reset_stub
do_rollback rollback-stamp >"$WORK/rollback.log" 2>&1 || fail "do_rollback rollback-stamp exited non-zero"
restore=$STUB_DIR/1.script
# host_run exports the global STAMP first; the function's own argument must override it.
passed_stamp=$(grep '^STAMP=' "$restore" | tail -1)
[ "$passed_stamp" = 'STAMP=rollback-stamp' ] ||
    fail "do_rollback left the remote shell with $passed_stamp instead of its argument rollback-stamp"
validate_line=$(grep -n 'caddy validate --config' "$restore" | head -1 | cut -d: -f1)
reload_line=$(grep -n 'systemctl reload caddy' "$restore" | head -1 | cut -d: -f1)
[ -n "$validate_line" ] || fail "do_rollback never runs caddy validate"
[ -n "$reload_line" ] || fail "do_rollback never reloads caddy"
[ "$validate_line" -lt "$reload_line" ] || fail "do_rollback reloads caddy before validating it"
# swap stops the unit before it moves the tree, so a swap that failed ahead of that `mv`
# leaves no tree backup while the live tree is still the previous release. The rollback
# must restore the caddy config and unit in that case instead of aborting on the backup.
grep -qF '[ -d "$bak" ] || { echo "missing tree backup $bak" >&2; exit 1; }' "$restore" &&
    fail "do_rollback aborts on a missing tree backup, leaving the installed caddy config and unit behind"
grep -qF 'elif [ -d "$live" ]; then' "$restore" ||
    fail "do_rollback has no branch for a swap that failed before the tree moved"

# deploy_failed reads SWAPPED, CADDY_INSTALLED, UNIT_INSTALLED and STAMP from the
# sourced release script, and exits when it is done. $3 is SWAPPED.
run_deploy_failed() (
    # shellcheck disable=SC2034 # read by the sourced deploy_failed, not by this file
    local SWAPPED=${3:-0} CADDY_INSTALLED=1 UNIT_INSTALLED=1 STAMP="$1"
    deploy_failed "$2"
)

# --- deploy_failed attempts restore_unit even when restore_caddy fails -------------
reset_stub
export STUB_FAIL_MATCH='install -o root -g root -m 644 "$bak" "$conf"'
rc=0
run_deploy_failed restore-test 7 >"$WORK/deploy-failed-both.log" 2>&1 || rc=$?
unset STUB_FAIL_MATCH
[ "$rc" = 2 ] || fail "deploy_failed exited $rc when the caddy restore failed, want 2"
grep -q 'could not restore /etc/caddy/nodus.caddy' "$WORK/deploy-failed-both.log" ||
    fail "the stubbed caddy restore did not fail; the rest of this check proves nothing"
unit_restore=''
for f in "$STUB_DIR"/*.script; do
    if grep -qF 'install -o root -g root -m 644 "$bak" "$live"' "$f"; then
        unit_restore=$f
    fi
done
[ -n "$unit_restore" ] ||
    fail "deploy_failed did not attempt restore_unit after restore_caddy failed"
grep -q 'nodus-ssr.service' "$unit_restore" || fail "the restore_unit call names no unit path"

# --- deploy_failed with both restores successful exits with the deploy's code -----
reset_stub
rc=0
run_deploy_failed restore-ok 7 >"$WORK/deploy-failed-ok.log" 2>&1 || rc=$?
[ "$rc" = 7 ] || fail "deploy_failed exited $rc when both restores succeeded, want 7"
grep -q 'nothing to roll back' "$WORK/deploy-failed-ok.log" ||
    fail "deploy_failed did not report the live tree untouched when both restores succeeded"

# --- deploy_failed reports a rejected rollback caddy validate as a failure ---------
# With SWAPPED=1 the rollback body restores nodus-ssr before it validates the restored
# caddy config, so the wait_active and /healthz probes the stub answers still pass. Bash
# ignores `set -e` for the command list of an `if` test, so a rollback body that fails
# there has to fail do_rollback itself or deploy_failed reports ROLLBACK COMPLETE.
reset_stub
export STUB_FAIL_MATCH='caddy validate --config "$main"'
rc=0
run_deploy_failed rollback-reject-test 7 1 >"$WORK/deploy-failed-rollback.log" 2>&1 || rc=$?
unset STUB_FAIL_MATCH
[ "$rc" = 2 ] ||
    fail "deploy_failed exited $rc when the rollback body failed its caddy validate, want 2"
grep -q 'ROLLBACK FAILED' "$WORK/deploy-failed-rollback.log" ||
    fail "deploy_failed did not report ROLLBACK FAILED when the rollback body failed"
if grep -q 'ROLLBACK COMPLETE' "$WORK/deploy-failed-rollback.log"; then
    fail "deploy_failed reported ROLLBACK COMPLETE although the rollback body's caddy validate never ran"
fi
failed_body=$(cat "$STUB_DIR/failed" 2>/dev/null || true)
[ -n "$failed_body" ] || fail "the stubbed rollback body never failed; this check proves nothing"
grep -qF 'caddy validate --config' "$STUB_DIR/$failed_body.script" ||
    fail "remote body $failed_body failed, not the rollback body carrying the caddy validate"

# --- push_artifact quotes the staging path it hands the remote shell ---------------
reset_stub
src=$WORK/nodus-web-server
printf '#!/bin/sh\ntrue\n' >"$src"
export STUB_SHA=$(sha256sum "$src" | cut -d' ' -f1)
dest='/root/nodus $HOME web.new'
push_artifact "$src" "$dest" >"$WORK/push.log" 2>&1 || fail "push_artifact failed with a path needing quotes"
unset STUB_SHA
with_dest=$(grep -l '^DEST=' "$STUB_DIR"/*.script | wc -l || true)
[ "$with_dest" -ge 3 ] || fail "push_artifact emitted $with_dest scripts carrying a DEST assignment, want 3"
for f in "$STUB_DIR"/*.script; do
    if grep -q '^DEST=' "$f"; then
        dest_line=$(grep -m1 '^DEST=' "$f")
        got=$(bash -c 'set -euo pipefail; eval "$1"; printf %s "$DEST"' _ "$dest_line")
        [ "$got" = "$dest" ] || fail "$f hands the remote shell DEST=$got, want the literal $dest"
    fi
done

# --- require_fresh_backups checks all four .bak<stamp> paths ------------------------
reset_stub
STAMP=stamp-check
require_fresh_backups
body=$STUB_DIR/1.script
grep -qxF "STAMP=$STAMP" "$body" || fail "require_fresh_backups did not pass STAMP=$STAMP"
for path in /srv/nodus /usr/local/bin/nodus-server /etc/caddy/nodus.caddy /etc/systemd/system/nodus-ssr.service; do
    grep -qF -- "$path" "$body" || fail "require_fresh_backups does not check $path"
done
grep -q 'already exists; refusing to overwrite a previous release' "$body" ||
    fail "require_fresh_backups does not refuse an existing backup"
grep -q 'exit 1' "$body" || fail "require_fresh_backups does not fail the release on a used stamp"

# --- preflight_binary passes the configured SITE, not a hardcoded host -------------
reset_stub
SITE=example.test
preflight_binary || fail "preflight_binary failed with the stubbed ssh"
body=$STUB_DIR/1.script
grep -qxF "SITE=$SITE" "$body" || fail "preflight_binary did not pass SITE=$SITE"
grep -qF 'NODUS_INSTANCE_HOST=$site' "$body" || fail "preflight_binary does not set NODUS_INSTANCE_HOST from \$site"
grep -qF '"$SITE"' "$body" || fail "preflight_binary does not pass SITE to the container shell"
if grep -qF 'NODUS_INSTANCE_HOST=nodus.luxuride.eu' "$body"; then
    fail "preflight_binary still hardcodes nodus.luxuride.eu"
fi

# --- main sets SWAPPED before swap, and gates backups before phase 2 writes any -----
swapped_line=$(line_of "$RELEASE" '    SWAPPED=1')
swap_line=$(line_of "$RELEASE" '    swap')
[ -n "$swapped_line" ] && [ -n "$swap_line" ] || fail "could not find SWAPPED=1 and the swap call in $RELEASE"
[ "$swapped_line" -lt "$swap_line" ] ||
    fail "SWAPPED=1 (line $swapped_line) must precede swap (line $swap_line): a failed swap leaves production half-swapped"
gate_line=$(line_of "$RELEASE" '    require_fresh_backups')
first_backup_line=$(line_of "$RELEASE" '    backup_binary')
[ -n "$gate_line" ] && [ -n "$first_backup_line" ] || fail "could not find the phase-2 gate and backup_binary in $RELEASE"
[ "$gate_line" -lt "$first_backup_line" ] ||
    fail "require_fresh_backups (line $gate_line) must run before backup_binary (line $first_backup_line)"

printf 'ok: release-100.sh stubbed checks passed\n'
