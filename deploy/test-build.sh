#!/usr/bin/env bash
# Stubbed checks for deploy/build.sh that need no container, no toolchain and no real
# build: `docker` and `objdump` are replaced by stubs, and the test runs a fixture
# superproject whose four gitlinks point at tiny local submodule repositories.
#
#   deploy/test-build.sh
#
# Covered here: --worktree skips the HEAD pin gate and builds a staged copy of the
# working trees (uncommitted edits and untracked non-ignored files, not ignored build
# output) without touching the checkout; pins mode still runs the gate, archives the
# gitlinks into a context under NODUS_BUILD_CACHE instead of TMPDIR/`/tmp`, and stages
# nothing from the dirty worktree; a failing pin gate still stops a pins build before
# any output directory is created.
#
# Not covered: real cargo/node/trunk builds, the real precompress run, the glibc gate
# against real ELF binaries, and the release scripts that consume the artifacts.
set -Eeuo pipefail

BUILD_DIR=$(
    unset CDPATH
    cd -- "$(dirname -- "$0")" && pwd
)
BUILD=$BUILD_DIR/build.sh
WORK=$(mktemp -d -t nodus-build-test.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# Isolate git from the invoking user's config (signing, default branch, hooks).
export GIT_CONFIG_GLOBAL=$WORK/gitconfig
export GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_NOSYSTEM=1
git config --file "$GIT_CONFIG_GLOBAL" user.name 'build test'
git config --file "$GIT_CONFIG_GLOBAL" user.email 'build-test@example.invalid'
git config --file "$GIT_CONFIG_GLOBAL" commit.gpgsign false
git config --file "$GIT_CONFIG_GLOBAL" init.defaultBranch main

# --- stubs ---------------------------------------------------------------------------

mkdir -p "$WORK/bin"
cat >"$WORK/bin/docker" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
cmd=${1:-}
shift || true
case $cmd in
image)
    # Every image exists; the test never builds one.
    exit 0
    ;;
create)
    mkdir -p "$STUB_DIR"
    n=$(( $(cat "$STUB_DIR/count" 2>/dev/null || echo 0) + 1 ))
    printf '%s\n' "$n" >"$STUB_DIR/count"
    cid=step-$n
    printf '%s\n' "$@" >"$STUB_DIR/create.$cid.args"
    script=${!#}
    printf '%s\n' "$script" >"$STUB_DIR/create.$cid.script"
    src=''
    prev=''
    for arg in "$@"; do
        if [ "$prev" = -e ]; then
            case $arg in
            SRC=*) src=${arg#SRC=} ;;
            esac
        fi
        prev=$arg
    done
    if [ -n "$src" ] && [ -d "$src" ]; then
        cp -a "$src" "$STUB_DIR/src.$cid"
    fi
    printf '%s\n' "$cid"
    ;;
start)
    cid=${!#}
    : >"$STUB_DIR/started.$cid"
    ;;
cp)
    spec=$1
    dest=$2
    cid=${spec%%:*}
    script=$(cat "$STUB_DIR/create.$cid.script")
    mkdir -p "$dest"
    case $script in
    *"trunk build --release"*)
        mkdir -p "$dest/dist"
        printf 'index\n' >"$dest/dist/index.html"
        printf 'zstd\n' >"$dest/dist/app.wasm.zst"
        ;;
    *"nodus-web-server"*)
        printf 'server\n' >"$dest/nodus-web-server"
        ;;
    *"nodus-api"*)
        for role in api media scan prune docs propagator sync-provider sync-listener; do
            printf '%s\n' "$role" >"$dest/nodus-$role"
        done
        ;;
    esac
    ;;
*)
    exit 0
    ;;
esac
STUB
cat >"$WORK/bin/objdump" <<'STUB'
#!/usr/bin/env bash
# A bookworm-compatible dynamic symbol table for the glibc ceiling check.
printf '0000000000000000      DF *UND*  0000000000000000 (GLIBC_2.34) puts\n'
STUB
chmod +x "$WORK/bin/docker" "$WORK/bin/objdump"
export PATH=$WORK/bin:$PATH

export STUB_DIR=$WORK/calls
export CHECK_PINS_STUB_LOG=$WORK/check-pins.ran
reset_stub() {
    rm -rf "$STUB_DIR"
    mkdir -p "$STUB_DIR"
    rm -f "$CHECK_PINS_STUB_LOG"
    unset CHECK_PINS_STUB_STATUS
}

export NODUS_BUILD_CACHE=$WORK/cache
export CARGO_HOME=$WORK/cargo
export TMPDIR=$WORK/tmp
mkdir -p "$TMPDIR"

# --- fixture superproject with four local submodule repositories --------------------

SUBMODULES="nodus-backend sdk server-sdk web"
FIX=$WORK/fixture
mkdir -p "$FIX/deploy"
cp "$BUILD" "$BUILD_DIR/pins.sh" "$BUILD_DIR/precompress-bundle.sh" "$FIX/deploy/"
chmod +x "$FIX/deploy/build.sh"
cat >"$FIX/deploy/check-pins.sh" <<'STUB'
#!/usr/bin/env bash
printf 'check-pins stub ran\n' >>"$CHECK_PINS_STUB_LOG"
exit "${CHECK_PINS_STUB_STATUS:-0}"
STUB
chmod +x "$FIX/deploy/check-pins.sh"

for sub in $SUBMODULES; do
    mkdir -p "$FIX/$sub"
    git init -q "$FIX/$sub"
    printf '%s pinned\n' "$sub" >"$FIX/$sub/src.txt"
done
printf 'node_modules/\ntarget/\ndist/\n*.ignored\n' >"$FIX/web/.gitignore"
printf 'pinned delete\n' >"$FIX/web/delete-me.txt"
for sub in $SUBMODULES; do
    git -C "$FIX/$sub" add -A
    git -C "$FIX/$sub" commit -q -m "fixture $sub"
done

git init -q "$FIX"
git -C "$FIX" add deploy
for sub in $SUBMODULES; do
    sha=$(git -C "$FIX/$sub" rev-parse HEAD)
    git -C "$FIX" update-index --add --cacheinfo "160000,$sha,$sub"
done
git -C "$FIX" commit -q -m 'fixture superproject'

# A working-tree edit that is not committed: --worktree must stage it, pins mode must not.
printf '\n# worktree marker\n' >>"$FIX/deploy/precompress-bundle.sh"

status_snapshot() {
    for sub in $SUBMODULES; do
        printf '[%s]\n' "$sub"
        git -C "$FIX/$sub" status --porcelain
    done
    printf '[root]\n'
    git -C "$FIX" status --porcelain
}

src_from_create_args() {
    grep -h '^SRC=' "$STUB_DIR"/create.*.args | head -1 | sed 's/^SRC=//'
}

# --- --worktree skips the pin gate and stages a copy of the working trees ----------
reset_stub
printf 'working tree edit\n' >"$FIX/web/src.txt"
printf 'untracked work\n' >"$FIX/web/new.txt"
rm -f "$FIX/web/delete-me.txt"
mkdir -p "$FIX/web/node_modules/pkg"
printf 'ignored module\n' >"$FIX/web/node_modules/pkg/index.js"
printf 'ignored build\n' >"$FIX/web/cache.ignored"

before_status=$(status_snapshot)
export CHECK_PINS_STUB_STATUS=1
rc=0
"$FIX/deploy/build.sh" backend "$WORK/out-worktree" --worktree \
    >"$WORK/worktree.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || fail "--worktree build exited $rc: $(cat "$WORK/worktree.log")"
[ ! -e "$CHECK_PINS_STUB_LOG" ] ||
    fail "--worktree ran deploy/check-pins.sh although HEAD pins do not describe the worktree"
grep -qF 'check-pins: skipped (--worktree builds the working trees, not the pinned commits)' \
    "$WORK/worktree.log" ||
    fail "--worktree did not report that it skipped the pin gate"
grep -qxF 'source=worktree' "$WORK/out-worktree/BUILD-INFO" ||
    fail "--worktree BUILD-INFO does not say source=worktree"

src=$(src_from_create_args)
case $src in
"$NODUS_BUILD_CACHE"/ctx.*) ;;
*) fail "--worktree staged SRC=$src, want a context under $NODUS_BUILD_CACHE, not the checkout" ;;
esac
case $src in
"$FIX" | "$FIX"/*) fail "--worktree bound the checkout itself ($src) instead of a staged context" ;;
esac

snapshot=$STUB_DIR/src.step-1
[ -d "$snapshot" ] || fail "--worktree did not stage a context for docker to mount"
for sub in $SUBMODULES; do
    [ -f "$snapshot/$sub/src.txt" ] || fail "--worktree did not stage $sub/src.txt"
done
[ "$(cat "$snapshot/web/src.txt")" = 'working tree edit' ] ||
    fail "--worktree staged the committed web source instead of the working-tree edit"
[ "$(cat "$snapshot/web/new.txt" 2>/dev/null || true)" = 'untracked work' ] ||
    fail "--worktree did not stage untracked web/new.txt"
[ ! -e "$snapshot/web/delete-me.txt" ] ||
    fail "--worktree staged a file deleted from the web working tree"
[ ! -e "$snapshot/web/node_modules" ] ||
    fail "--worktree staged ignored web/node_modules"
[ ! -e "$snapshot/web/cache.ignored" ] ||
    fail "--worktree staged ignored web/cache.ignored"
[ ! -e "$snapshot/web/.git" ] ||
    fail "--worktree staged web/.git"
grep -qF '# worktree marker' "$snapshot/deploy/precompress-bundle.sh" ||
    fail "--worktree did not stage the uncommitted deploy/ edit"
[ -f "$snapshot/deploy/build.sh" ] || fail "--worktree did not stage deploy/build.sh"
[ -z "$(find "$NODUS_BUILD_CACHE" -maxdepth 1 -name 'ctx.*' -print)" ] ||
    fail "--worktree left its staged context behind"

after_status=$(status_snapshot)
[ "$before_status" = "$after_status" ] ||
    fail "--worktree changed the fixture checkout's git status"

# --- pins mode still runs the gate and stages the gitlinks under the cache --------
reset_stub
export CHECK_PINS_STUB_STATUS=0
rc=0
"$FIX/deploy/build.sh" backend "$WORK/out-pins" >"$WORK/pins.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || fail "pins build exited $rc: $(cat "$WORK/pins.log")"
[ -f "$CHECK_PINS_STUB_LOG" ] ||
    fail "pins mode did not run deploy/check-pins.sh"
if grep -qF 'check-pins: skipped' "$WORK/pins.log"; then
    fail "pins mode skipped the pin gate"
fi
grep -qxF 'source=pins' "$WORK/out-pins/BUILD-INFO" ||
    fail "pins BUILD-INFO does not say source=pins"

src=$(src_from_create_args)
case $src in
"$NODUS_BUILD_CACHE"/ctx.*) ;;
*) fail "pins mode staged SRC=$src, want a context under $NODUS_BUILD_CACHE, not ${TMPDIR:-/tmp}" ;;
esac
case $src in
"$TMPDIR" | "$TMPDIR"/*) fail "pins mode staged under TMPDIR ($src), which is RAM-backed on the build host" ;;
esac

snapshot=$STUB_DIR/src.step-1
[ -d "$snapshot" ] || fail "pins mode did not stage a context for docker to mount"
[ "$(cat "$snapshot/web/src.txt")" = 'web pinned' ] ||
    fail "pins mode staged the web working tree instead of its gitlink"
[ ! -e "$snapshot/web/new.txt" ] ||
    fail "pins mode staged untracked web/new.txt from the working tree"
[ -f "$snapshot/web/delete-me.txt" ] ||
    fail "pins mode did not stage the pinned web/delete-me.txt"
[ ! -e "$snapshot/web/node_modules" ] ||
    fail "pins mode staged ignored web/node_modules"
if grep -qF '# worktree marker' "$snapshot/deploy/precompress-bundle.sh"; then
    fail "pins mode staged the uncommitted deploy/ edit"
fi
[ -z "$(find "$NODUS_BUILD_CACHE" -maxdepth 1 -name 'ctx.*' -print)" ] ||
    fail "pins mode left its staged context behind"

# --- a failing pin gate still aborts a pins build before the output directory ------
reset_stub
export CHECK_PINS_STUB_STATUS=1
rc=0
"$FIX/deploy/build.sh" backend "$WORK/out-gate" >"$WORK/gate.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || fail "pins mode exited 0 although deploy/check-pins.sh failed"
grep -qF 'the pinned submodules do not compose; deploy/check-pins.sh named the workspace' \
    "$WORK/gate.log" ||
    fail "a failing pin gate did not name the composition failure"
[ ! -e "$WORK/out-gate" ] ||
    fail "a failing pin gate created the output directory before aborting"
if compgen -G "$STUB_DIR/create.*.args" >/dev/null; then
    fail "a failing pin gate still ran a container step"
fi

printf 'ok: build.sh stubbed checks passed\n'
