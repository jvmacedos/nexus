#!/bin/sh
# Checks of spike/verdict.py. selftest.sh runs this file. It needs no cgroup, no scope and no agent.
#
#   sh spike/tests/check_verdict.sh
#
# Checks, in this order:
#   1. The fixtures in tests/fixtures/verdict_fail make all three triggers fire, and the verdict is `fallback: yes`.
#   2. The untested case: a verified agent whose env row says seen_in_shell=no and that has no carry row gives
#      `trigger agent_drops_var: untested`, never `fired`. This guards the defect where a fallback came from a drop
#      that no carry method had tried. The case is built in a fresh temp dir with printf.
#   3. A carry row that says yes clears the trigger (the agent is fixed).
#   4. The real results of this checkout give exit 0 and a `fallback:` line.
#
# Prints `check_verdict: OK`, or one `check_verdict: FAIL ...` line and exits 1.
set -eu

here="$(cd "$(dirname "$0")/.." && pwd)"
verdict="$here/verdict.py"
fixture="$here/tests/fixtures/verdict_fail"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "check_verdict: FAIL $1"
  exit 1
}

# ---- 1. every trigger fires ------------------------------------------------------------------------------

python3 -I "$verdict" "$fixture" >"$tmp/out" || fail 'fixtures: verdict.py exit'
[ "$(grep -c '^trigger .*: fired (' "$tmp/out")" -eq 3 ] || fail 'fixtures: three fired lines'
grep -q '^fallback: yes$' "$tmp/out" || fail 'fixtures: fallback: yes'

# ---- 2. a drop with no carry row is untested -------------------------------------------------------------

AGENT_HEADER='agent,mode,var,verified,seen_in_shell,max_cargo_top,max_cargo_all,cargo_jobserver_warning,method,notes'
mkdir "$tmp/untested"
# A protocol.csv with a working winner and no proofs.csv, so the only open question is the agent.
{
  printf '%s\n' 'scenario,var,flags,make_version,tokens,max_overlap,expected_max,joined,warning,exit,result,cargo_version,notes'
  printf '%s\n' 'join,CARGO_MAKEFLAGS,none,GNU Make 4.4.1,2,3,3,yes,none,0,pass,1.97.1,fixture'
  printf '%s\n' 'winner,CARGO_MAKEFLAGS,none,GNU Make 4.4.1,na,na,na,na,na,na,pass,1.97.1,fixture'
} >"$tmp/untested/protocol.csv"
{
  printf '%s\n' "$AGENT_HEADER"
  printf '%s\n' 'claude,env,CARGO_MAKEFLAGS,yes,no,na,na,na,launch-env,fixture'
} >"$tmp/untested/agent_env.csv"
python3 -I "$verdict" "$tmp/untested" >"$tmp/out" || fail 'untested: verdict.py exit'
grep -q '^trigger agent_drops_var: untested' "$tmp/out" || fail 'untested: agent_drops_var is not untested'
grep -q 'agent_drops_var: fired' "$tmp/out" && fail 'untested: agent_drops_var fired without a carry attempt'
grep -q '^fallback: untested$' "$tmp/out" || fail 'untested: fallback: untested'

# ---- 3. a carry row that says yes fixes the agent --------------------------------------------------------

printf '%s\n' 'claude,carry,CARGO_MAKEFLAGS,yes,yes,na,na,na,settings-env,fixture' >>"$tmp/untested/agent_env.csv"
python3 -I "$verdict" "$tmp/untested" >"$tmp/out" || fail 'fixed: verdict.py exit'
grep -q '^trigger agent_drops_var: clear (.*fixed by settings-env' "$tmp/out" || fail 'fixed: agent_drops_var is not clear'

# ---- 4. the real results ---------------------------------------------------------------------------------

res="$here/results"
rc=0
python3 -I "$verdict" "$res/wsl" "$res/docker-make43" "$res/docker-make44" >"$tmp/out" || rc=$?
[ "$rc" -eq 0 ] || fail "real results: exit $rc"
grep -q '^fallback: ' "$tmp/out" || fail 'real results: no fallback line'

# No DIR with a protocol.csv gives exit 2.
mkdir "$tmp/empty"
rc=0
python3 -I "$verdict" "$tmp/empty" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "empty dir: exit $rc, wanted 2"

echo 'check_verdict: OK'
