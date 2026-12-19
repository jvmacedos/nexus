#!/bin/sh
# Local checks of the spike harness. They need no cgroup, no scope and no network.
#
#   sh spike/tests/selftest.sh
#
# Checks: sh -n on every shell file, a Python AST parse of every Python file, spike_sanitize and
# spike_csv_append, psi_lead.py on three traces that this script writes into a temp dir, and every
# spike/tests/check_*.sh that exists (later plans add them).
#
# Prints `selftest: FAIL NAME` and exits 1 at the first failure, else `selftest: OK N checks`.
set -eu

here="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
n=0

fail() {
  echo "selftest: FAIL $1"
  exit 1
}

ok() {
  n=$((n + 1))
}

# ---- syntax ----------------------------------------------------------------------------------------------

find "$here" -name '*.sh' >"$tmp/sh.list"
while IFS= read -r f; do
  sh -n "$f" || fail "sh -n ${f#"$here"/}"
  ok
done <"$tmp/sh.list"

command -v python3 >/dev/null 2>&1 || fail 'python3 not found'
find "$here" -name '*.py' >"$tmp/py.list"
while IFS= read -r f; do
  # ast.parse, not py_compile: no __pycache__ lands under spike/.
  python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "$f" || fail "ast ${f#"$here"/}"
  ok
done <"$tmp/py.list"

if command -v shellcheck >/dev/null 2>&1; then
  while IFS= read -r f; do
    shellcheck -s sh "$f" || fail "shellcheck ${f#"$here"/}"
    ok
  done <"$tmp/sh.list"
else
  echo 'selftest: shellcheck absent'
fi

# ---- privacy and CSV helpers -----------------------------------------------------------------------------

user="$(id -un)"
host="$(hostname 2>/dev/null || true)"
cleaned="$(
  . "$here/lib/common.sh"
  printf 'a %s b %s c %s\n' "$HOME" "$user" "$host" | spike_sanitize
)"
[ "$cleaned" = 'a ~ b <user> c <host>' ] || fail "spike_sanitize (got: $cleaned)"
ok

(
  . "$here/lib/common.sh"
  spike_csv_append "$tmp/rows.csv" 'k,v' "one,$HOME"
  spike_csv_append "$tmp/rows.csv" 'k,v' "two,$user"
)
[ "$(wc -l <"$tmp/rows.csv")" -eq 3 ] || fail 'spike_csv_append writes the header once'
grep -q -F -e "$HOME" -e "$user" "$tmp/rows.csv" && fail 'spike_csv_append leaves the home path or the user name'
ok

# ---- psi_lead.py on three hand-written traces ------------------------------------------------------------

HEADER='t_up,current,anon,file,peak,oom_kill,psi_some10,psi_some_total,psi_full10,psi_full_total,sys_some10'

# row T ANON OOM SOME10 SOME_TOTAL
row() {
  printf '%s,0,%s,0,0,%s,%s,%s,0,0,0\n' "$1" "$2" "$3" "$4" "$5"
}

{
  printf '%s\n' "$HEADER"
  row 100.0 200000000 0 0 0
  row 101.0 400000000 0 0 0
  row 102.0 600000000 0 0 0
  row 103.0 700000000 0 0 0
  row 104.0 800000000 0 0 0
  row 105.0 850000000 0 0.00 0
  row 106.0 900000000 0 2.50 5000
  row 107.0 950000000 0 4.00 90000
  row 108.0 990000000 0 8.00 400000
  row 109.0 100000000 1 8.00 400000
} >"$tmp/psi_lead.csv"

{
  printf '%s\n' "$HEADER"
  row 100.0 200000000 0 0 0
  row 101.0 400000000 0 0 0
  row 102.0 600000000 0 0 0
  row 103.0 700000000 0 0 0
  row 104.0 800000000 0 0 0
  row 105.0 850000000 0 0 0
  row 106.0 900000000 0 0 0
  row 107.0 950000000 0 0 0
  row 108.0 990000000 1 0 0
  row 109.0 100000000 1 3.00 70000
} >"$tmp/psi_lag.csv"

{
  printf '%s\n' "$HEADER"
  row 100.0 200000000 0 0 0
  row 101.0 400000000 0 0 0
  row 102.0 600000000 0 0 0
  row 103.0 700000000 0 0 0
  row 104.0 800000000 0 0 0
  row 105.0 850000000 0 0 0
  row 106.0 900000000 0 0 0
  row 107.0 700000000 0 0 0
  row 108.0 500000000 0 0 0
  row 109.0 100000000 0 0 0
} >"$tmp/psi_pass.csv"

LIMIT=1000000000

out="$(python3 -I "$here/psi_lead.py" "$LIMIT" "$tmp/psi_lead.csv")" || fail 'psi_lead.py lead trace'
case "$out" in
  *'PSI moves before the kill: yes'*) ok ;;
  *) fail 'psi_lead.py: PSI moves before the kill: yes' ;;
esac

out="$(python3 -I "$here/psi_lead.py" "$LIMIT" "$tmp/psi_lag.csv")" || fail 'psi_lead.py lag trace'
case "$out" in
  *'PSI moves before the kill: no'*) ok ;;
  *) fail 'psi_lead.py: PSI moves before the kill: no' ;;
esac

out="$(python3 -I "$here/psi_lead.py" "$LIMIT" "$tmp/psi_pass.csv" "$tmp/psi_pass.csv")" || fail 'psi_lead.py pass trace'
case "$out" in
  *'no oom_kill'*'passing run:'*) ok ;;
  *) fail 'psi_lead.py: no oom_kill' ;;
esac

rc=0
python3 -I "$here/psi_lead.py" "$LIMIT" "$tmp/missing.csv" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail 'psi_lead.py exits 2 on a missing file'
ok

# ---- checks that later plans add -------------------------------------------------------------------------

for f in "$here"/tests/check_*.sh; do
  [ -f "$f" ] || continue
  sh "$f" || fail "$(basename "$f")"
  ok
done

echo "selftest: OK $n checks"
