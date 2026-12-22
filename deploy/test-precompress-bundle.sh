#!/usr/bin/env bash
# Stubbed checks for deploy/precompress-bundle.sh that need no web build: `gzip` and
# `zstd` are replaced by stubs that record the files they are handed, so the checks prove
# which assets the script compresses and that an empty bundle fails on the count check
# instead of handing gzip an empty path.
#
#   deploy/test-precompress-bundle.sh
#
# Covered here: an empty bundle directory prints `no .wasm/.js/.css files` without
# invoking a compressor, and a bundle with .wasm/.js/.css files gets both siblings while
# other files are left alone.
#
# Not covered: the real compressors' output, and the Caddy side that serves the siblings.
set -Eeuo pipefail

SCRIPT_DIR=$(
    unset CDPATH
    cd -- "$(dirname -- "$0")" && pwd
)
PRECOMPRESS=$SCRIPT_DIR/precompress-bundle.sh
WORK=$(mktemp -d -t nodus-precompress-test.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

mkdir -p "$WORK/bin"
cat >"$WORK/bin/gzip" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'gzip %s\n' "$*" >>"$STUB_LOG"
for last; do :; done
: >"$last.gz"
STUB
cat >"$WORK/bin/zstd" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'zstd %s\n' "$*" >>"$STUB_LOG"
out=''
prev=''
for arg in "$@"; do
    if [ "$prev" = -o ]; then out=$arg; fi
    prev=$arg
done
[ -n "$out" ] || {
    printf 'stub zstd: no -o output\n' >&2
    exit 1
}
: >"$out"
STUB
chmod +x "$WORK/bin/gzip" "$WORK/bin/zstd"
export STUB_LOG=$WORK/compressors.log
export PATH=$WORK/bin:$PATH

# --- an empty bundle reports the missing assets, not a gzip failure -----------------
mkdir -p "$WORK/empty"
: >"$STUB_LOG"
rc=0
sh "$PRECOMPRESS" "$WORK/empty" >"$WORK/empty.out" 2>"$WORK/empty.err" || rc=$?
[ "$rc" = 1 ] || fail "empty bundle exited $rc, want 1"
grep -qF "precompress: no .wasm/.js/.css files under $WORK/empty" "$WORK/empty.err" ||
    fail "empty bundle did not print the missing-assets error"
if [ -s "$STUB_LOG" ]; then
    fail "empty bundle invoked a compressor on an empty find: $(cat "$STUB_LOG")"
fi

# --- matching assets get both siblings; other files are untouched -------------------
mkdir -p "$WORK/bundle"
for name in app.wasm app.js app.css notes.txt; do
    printf 'content\n' >"$WORK/bundle/$name"
done
: >"$STUB_LOG"
sh "$PRECOMPRESS" "$WORK/bundle" >"$WORK/bundle.out" 2>"$WORK/bundle.err" ||
    fail "precompress failed on a bundle with three matching assets: $(cat "$WORK/bundle.err")"
grep -qxF "precompress: 3 asset(s) in $WORK/bundle now have .gz and .zst siblings" "$WORK/bundle.out" ||
    fail "precompress did not report three compressed assets"
for name in app.wasm app.js app.css; do
    [ -f "$WORK/bundle/$name.gz" ] || fail "no .gz sibling for $name"
    [ -f "$WORK/bundle/$name.zst" ] || fail "no .zst sibling for $name"
    grep -qF "gzip -9 -n -k -f $WORK/bundle/$name" "$STUB_LOG" ||
        fail "gzip was not invoked reproducibly for $name"
    grep -qF "zstd -19 -q -f $WORK/bundle/$name -o $WORK/bundle/$name.zst" "$STUB_LOG" ||
        fail "zstd was not invoked for $name"
done
[ ! -e "$WORK/bundle/notes.txt.gz" ] || fail "a non-matching file was gzipped"
[ ! -e "$WORK/bundle/notes.txt.zst" ] || fail "a non-matching file was zstd-compressed"
if grep -qF 'notes.txt' "$STUB_LOG"; then
    fail "a non-matching file reached a compressor"
fi

printf 'ok: precompress-bundle.sh stubbed checks passed\n'
