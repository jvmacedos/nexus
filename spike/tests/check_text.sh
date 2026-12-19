#!/bin/sh
# Checks of spike/r24_check.py. selftest.sh runs this file. It needs no cgroup, no scope and no network.
#
#   sh spike/tests/check_text.sh
#
# The checker runs on files that this script writes into a fresh temp dir with printf, so no fixture Markdown is
# committed (R7 does not reach it) and the real user name and host name never sit in a committed file. The one file
# on disk is tests/fixtures/sensitive_bad.txt, with a private IPv4 address and a home path. The directory scan of
# the checker skips tests/fixtures; an explicit path to the fixture is still scanned.
#
# Prints `check_text: OK`, or one `check_text: FAIL ...` line and exits 1.
set -eu

here="$(cd "$(dirname "$0")/.." && pwd)"
check="$here/r24_check.py"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "check_text: FAIL $1"
  exit 1
}

# run NAME EXPECTED_EXIT ARGS...: runs the checker, keeps stdout in $tmp/out and stderr in $tmp/err.
run() {
  _name=$1
  _want=$2
  shift 2
  _rc=0
  python3 -I "$check" "$@" >"$tmp/out" 2>"$tmp/err" || _rc=$?
  [ "$_rc" -eq "$_want" ] || fail "$_name: exit $_rc, wanted $_want"
}

# generic NAME: 0 when the checker skips the name as too generic.
generic() {
  [ "${#1}" -lt 4 ] && return 0
  case $(printf '%s' "$1" | tr 'A-Z' 'a-z') in
    root | user | ubuntu | debian | nexus | runner | admin | localhost) return 0 ;;
  esac
  return 1
}

# ---- R24 mode --------------------------------------------------------------------------------------------

long='This sentence has a great many words in it so that the check can count them and report that the total is above the limit.'
printf '%s\n' '# Bad' '' "$long" 'The design is robust.' >"$tmp/r24_bad.md"
run 'r24_bad.md' 1 "$tmp/r24_bad.md"
grep -q '25 words' "$tmp/out" || fail 'r24_bad.md: no 25 words line'
grep -q 'filler: robust' "$tmp/out" || fail 'r24_bad.md: no filler: robust line'

printf '%s\n' '# Ok' '' 'This is short. So is this.' '' '<details>' "$long" '</details>' '' '```text' "$long" '```' \
  '' '| table | row | with a very long sentence that has more than twenty words in it so that the check would flag it if it read tables |' \
  >"$tmp/r24_ok.md"
run 'r24_ok.md' 0 "$tmp/r24_ok.md"
grep -q 'r24: OK' "$tmp/out" || fail 'r24_ok.md: no r24: OK line'

# ---- sensitive mode --------------------------------------------------------------------------------------

run 'sensitive_bad.txt' 1 --sensitive "$here/tests/fixtures/sensitive_bad.txt"
grep -q 'IPv4' "$tmp/out" || fail 'sensitive_bad.txt: no IPv4 hit'
grep -q 'home path' "$tmp/out" || fail 'sensitive_bad.txt: no home path hit'

mkdir -p "$tmp/tree/tests/fixtures"
cp "$here/tests/fixtures/sensitive_bad.txt" "$tmp/tree/tests/fixtures/sensitive_bad.txt"
run 'directory scan skips tests/fixtures' 0 --sensitive "$tmp/tree"

printf '%s\n' 'kernel,6.18.58.1-microsoft-standard-WSL2' >"$tmp/kernel.txt"
run 'kernel line' 0 --sensitive "$tmp/kernel.txt"
# The planted values are built from parts: a whole address or token in this file would trip the scan of spike/.
printf 'addr,%s.%s.%s.%s\n' 192 168 1 20 >"$tmp/addr.txt"
run 'addr line' 1 --sensitive "$tmp/addr.txt"
printf '%s\n' 'a risk-free plan' >"$tmp/token.txt"
printf 'token,%s%s\n' 'ghp_' 'abcdefghijklmnopqrstuvwxyz0123' >>"$tmp/token.txt"
run 'token line' 1 --sensitive "$tmp/token.txt"
[ "$(wc -l <"$tmp/out" | tr -d ' ')" -eq 1 ] || fail 'token line: risk-free must not be a hit'

# The real names go into a generated file, never into a committed one.
user=$(id -un)
host=$(hostname)
printf '%s\n' "owner $user" "machine $host" >"$tmp/names.txt"
want=0
generic "$user" || want=1
generic "$host" || want=1
run 'names.txt' "$want" --sensitive "$tmp/names.txt"
if generic "$user"; then
  grep -q 'name not scanned: user name' "$tmp/err" || fail 'names.txt: no note for the generic user name'
else
  grep -q 'user name' "$tmp/out" || fail 'names.txt: no user name hit'
fi
if generic "$host"; then
  grep -q 'name not scanned: host name' "$tmp/err" || fail 'names.txt: no note for the generic host name'
else
  grep -q 'host name' "$tmp/out" || fail 'names.txt: no host name hit'
fi

echo 'check_text: OK'
