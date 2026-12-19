#!/bin/sh
# Checks of the jobserver rig in spike/jobserver/. selftest.sh runs this file. It needs no cgroup and no scope.
#
#   sh spike/tests/check_jobserver.sh
#
# Checks, in this order:
#   1. Every package in spike/jobserver/Cargo.lock, except spike-jobserver, has the same name, version and checksum in
#      the root Cargo.lock (T-01-SC). This compares a mirror with its source.
#   2. `cargo check` of the rig passes. The compiler enforces the unsafe rule through `#![deny(unsafe_code)]`, so no
#      script reads the source for unsafe code.
#   3. `cargo fmt --check` of the rig passes (R12). A root `cargo fmt` does not reach a crate outside the workspace.
#   4. spike_overlap counts intervals that only touch as no overlap.
#
# Every cargo command runs from the repository root, so rust-toolchain.toml and rustfmt.toml apply.
#
# Prints `check_jobserver: OK`, or one `check_jobserver: FAIL ...` line and exits 1.
set -eu

here="$(cd "$(dirname "$0")/.." && pwd)"
root="$(cd "$here/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cd "$root"

# rustup's cargo is often on the PATH of a login shell only.
case ":$PATH:" in
  *":$HOME/.cargo/bin:"*) ;;
  *) [ -d "$HOME/.cargo/bin" ] && PATH="$HOME/.cargo/bin:$PATH" ;;
esac
export PATH

. "$here/lib/common.sh"
. "$here/lib/fixture.sh"

fail() {
  echo "check_jobserver: FAIL $*"
  exit 1
}

command -v cargo >/dev/null 2>&1 || fail 'cargo not found'

# ---- 1. the rig lock is a subset of the root lock --------------------------------------------------------------

# One `name version checksum` line per package.
lock_lines() {
  awk '
    function flush() { if (name != "") print name, version, sum; name = version = sum = "" }
    /^\[\[package\]\]/ { flush(); next }
    /^name = / { name = $3; gsub(/"/, "", name) }
    /^version = / { version = $3; gsub(/"/, "", version) }
    /^checksum = / { sum = $3; gsub(/"/, "", sum) }
    END { flush() }
  ' "$1"
}

[ -f spike/jobserver/Cargo.lock ] || fail 'spike/jobserver/Cargo.lock is missing'
lock_lines Cargo.lock | LC_ALL=C sort >"$tmp/root.lines"
lock_lines spike/jobserver/Cargo.lock | LC_ALL=C sort >"$tmp/rig.lines"
while IFS= read -r line; do
  case $line in
    'spike-jobserver '*) continue ;;
  esac
  grep -Fxq -- "$line" "$tmp/root.lines" || fail "the rig lock has a package that the root lock lacks: ${line%% *}"
done <"$tmp/rig.lines"

# ---- 2. cargo check: the compiler enforces the unsafe rule -----------------------------------------------------

work="${SPIKE_WORK:-$HOME/spike-work}"
if ! cargo check --offline --locked --manifest-path spike/jobserver/Cargo.toml --target-dir "$work/rig-target" \
  >"$tmp/check.log" 2>&1; then
  spike_sanitize <"$tmp/check.log" | tail -n 30
  fail 'cargo check of spike/jobserver'
fi

# ---- 3. rustfmt (R12) ------------------------------------------------------------------------------------------

if ! cargo fmt --manifest-path spike/jobserver/Cargo.toml --check >"$tmp/fmt.log" 2>&1; then
  grep '^Diff in ' "$tmp/fmt.log" | spike_sanitize || true
  fail 'cargo fmt --manifest-path spike/jobserver/Cargo.toml --check (run it without --check from the repository root)'
fi

# ---- 4. spike_overlap ------------------------------------------------------------------------------------------

# a and b only touch at 200: no overlap. The lines are out of order on purpose.
printf 'start 200 b\nend 300 b\nend 200 a\nstart 100 a\n' >"$tmp/touch.trace"
[ "$(spike_overlap "$tmp/touch.trace")" -eq 1 ] || fail 'spike_overlap counts touching intervals as an overlap'
# a and b share 150 to 200: overlap 2.
printf 'end 250 b\nstart 150 b\nend 200 a\nstart 100 a\n' >"$tmp/cross.trace"
[ "$(spike_overlap "$tmp/cross.trace")" -eq 2 ] || fail 'spike_overlap misses an overlap'

echo 'check_jobserver: OK'
