#!/bin/sh
# Agent shell check of the build-pool spike (SPK-05, D-21, D-23, D-24).
#
#   bash spike/agent_env.sh AGENT MODE [VAR]
#
#   AGENT  claude, codex or opencode
#   MODE   env     start the agent with VAR in its environment and ask its shell tool to print the jobserver variables
#          carry   start the agent WITHOUT VAR, once per carry method, and ask the same question
#          count   start the agent with VAR, give it a small Rust task and count its concurrent cargo processes
#   VAR    the jobserver variable. Default: the winner that both Docker make images agree on (if they differ, the
#          WSL winner, and the notes say so).
#
# Carry methods (D-24 names none, so these come from the project research and the CLI help):
#   settings-env        claude: --settings '{"env":{VAR:VALUE}}'
#   codex-shell-policy  codex: -c shell_environment_policy.set.VAR="VALUE"
#   bash-env            every agent: BASH_ENV points at a 0600 file that exports VAR
#
# The script starts its own jobserver (two tokens) on a fifo in a 0700 directory under $SPIKE_WORK, runs the agent
# in a scratch crate in that directory, and removes the directory at the end. Agent output goes to
# $SPIKE_WORK/agent-logs (0700 directory, 0600 files), never to spike/results: it can hold paths and model text.
# One row per run goes to $SPIKE_OUT/agent_env.csv through spike_csv_append, which sanitizes it. A rerun replaces
# the earlier row of the same agent, mode and method.
#
# Known site, untested here: the terminal `PASSED` allowlist in crates/nexus-workbench/src/terminal/process.rs drops
# host-set CARGO_* variables for terminal commands. Phase 5 handles it.
#
# Environment (all optional): SPIKE_LABEL (default wsl), SPIKE_OUT, SPIKE_SRC, SPIKE_WORK.
set -eu

here="$(cd "$(dirname "$0")" && pwd)"

usage() {
  echo 'usage: bash spike/agent_env.sh claude|codex|opencode env|carry|count [VAR]' >&2
  exit 1
}

AGENT=${1:-}
MODE=${2:-}
VAR_ARG=${3:-}
case $AGENT in claude | codex | opencode) ;; *) usage ;; esac
case $MODE in env | carry | count) ;; *) usage ;; esac

SPIKE_LABEL=${SPIKE_LABEL:-wsl}
SPIKE_OUT=${SPIKE_OUT:-$here/results/$SPIKE_LABEL}
SPIKE_SRC=${SPIKE_SRC:-$here/..}
SPIKE_WORK=${SPIKE_WORK:-$HOME/spike-work}
mkdir -p "$SPIKE_OUT" "$SPIKE_WORK"
SPIKE_OUT="$(cd "$SPIKE_OUT" && pwd)"
SPIKE_SRC="$(cd "$SPIKE_SRC" && pwd)"
SPIKE_WORK="$(cd "$SPIKE_WORK" && pwd)"
export SPIKE_LABEL SPIKE_OUT SPIKE_SRC SPIKE_WORK

# rustup's cargo is often on the PATH of a login shell only.
case ":$PATH:" in
  *":$HOME/.cargo/bin:"*) ;;
  *) [ -d "$HOME/.cargo/bin" ] && PATH="$HOME/.cargo/bin:$PATH" ;;
esac
export PATH

. "$here/lib/common.sh"
. "$here/lib/rig.sh"

AE_CSV=$SPIKE_OUT/agent_env.csv
AE_HEADER='agent,mode,var,verified,seen_in_shell,max_cargo_top,max_cargo_all,cargo_jobserver_warning,method,notes'
AE_LOGS=$SPIKE_WORK/agent-logs

# The prompts are fixed here (T-01-09). The agent gets no other text.
PROMPT_ENV="Run this exact command with your shell tool and show its output verbatim: env | grep -E 'CARGO_MAKEFLAGS|MAKEFLAGS|MFLAGS'"
PROMPT_COUNT='In this crate, add a function add(a: u64, b: u64) -> u64 with one unit test in src/lib.rs. Then build it, run its tests and run clippy, the way you normally check Rust work.'

# ---- the variable ----------------------------------------------------------------------------------------

AE_VAR_NOTE=
if [ -n "$VAR_ARG" ]; then
  VAR=$VAR_ARG
else
  _w43=$(spike_winner_var "$here/results/docker-make43")
  _w44=$(spike_winner_var "$here/results/docker-make44")
  _wwsl=$(spike_winner_var "$here/results/wsl")
  if [ -n "$_w43" ] && [ "$_w43" = "$_w44" ]; then
    VAR=$_w43
  else
    VAR=$_wwsl
    AE_VAR_NOTE="docker winners differ (make43=${_w43:-none} make44=${_w44:-none}); used the wsl winner; "
  fi
fi
[ -n "$VAR" ] || spike_die 'no jobserver variable: no winner row in the results, and none given'
case $VAR in *[!A-Z_]*) spike_die "VAR is a variable name, not $VAR" ;; esac

# ---- rows ------------------------------------------------------------------------------------------------

# ae_forget METHOD: drops the earlier rows that a new row of this agent, mode and method replaces.
ae_forget() {
  [ -f "$AE_CSV" ] || return 0
  awk -F, -v a="$AGENT" -v m="$MODE" -v k="${1:-}" \
    'NR == 1 || !($1 == a && $2 == m && (k == "" || $9 == k))' "$AE_CSV" >"$AE_CSV.tmp"
  mv "$AE_CSV.tmp" "$AE_CSV"
}

# ae_row VERIFIED SEEN TOP ALL WARNING METHOD NOTES
ae_row() {
  _ar_notes=$(printf '%s' "$7" | tr ',\n\r' ';  ' | cut -c1-300)
  spike_csv_append "$AE_CSV" "$AE_HEADER" "$AGENT,$MODE,$VAR,$1,$2,$3,$4,$5,$6,$_ar_notes"
}

# ---- processes -------------------------------------------------------------------------------------------

# ae_alive PID: true while the process runs. A zombie does not count: `kill -0` succeeds for it.
ae_alive() {
  [ -r "/proc/$1/stat" ] || return 1
  ! grep -q ') Z ' "/proc/$1/stat" 2>/dev/null
}

AE_DIR=
AE_SERVE=
AE_PID=
AE_SAMPLER=
AE_RETURNED=na

ae_stop_server() {
  [ -n "$AE_SERVE" ] || return 0
  exec 7>&-
  _as_i=0
  while ae_alive "$AE_SERVE" && [ "$_as_i" -lt 100 ]; do
    sleep 0.1
    _as_i=$((_as_i + 1))
  done
  if ae_alive "$AE_SERVE"; then
    kill -9 "$AE_SERVE" 2>/dev/null || true
  fi
  wait "$AE_SERVE" 2>/dev/null || true
  _as_r=$(sed -n 's/^returned=\([0-9][0-9]*\) .*/\1/p' "$AE_DIR/sout" 2>/dev/null) || true
  AE_RETURNED=${_as_r:-na}
  AE_SERVE=
}

# Runs at exit: stops only what this script started, then removes the scratch directory. Agent logs stay.
ae_cleanup() {
  _ac_rc=$?
  trap - EXIT
  if [ -n "$AE_PID" ] && ae_alive "$AE_PID"; then
    kill -TERM -- "-$AE_PID" 2>/dev/null || kill -TERM "$AE_PID" 2>/dev/null || true
  fi
  if [ -n "$AE_SAMPLER" ] && ae_alive "$AE_SAMPLER"; then
    kill "$AE_SAMPLER" 2>/dev/null || true
  fi
  ae_stop_server
  [ -z "$AE_DIR" ] || rm -rf "$AE_DIR"
  exit "$_ac_rc"
}

# Builds the rig, makes the scratch directory and crate, and starts the jobserver with two tokens.
ae_setup() {
  mkdir -p "$AE_LOGS"
  chmod 700 "$AE_LOGS"
  AE_DIR=$SPIKE_WORK/agent-$AGENT-$(date -u +%Y%m%dT%H%M%SZ)
  mkdir -m 700 "$AE_DIR"
  trap ae_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  RIG=$(spike_rig_build)
  (cd "$AE_DIR" && cargo new --vcs none --lib probe >/dev/null 2>&1) || spike_die 'cargo new failed'
  # The agent writes the function itself: the template already holds an `add` with a test.
  printf '// probe crate\n' >"$AE_DIR/probe/src/lib.rs"
  mkfifo "$AE_DIR/sin"
  "$RIG" serve --fifo "$AE_DIR/jobserver" --tokens 2 <"$AE_DIR/sin" >"$AE_DIR/sout" 2>"$AE_DIR/serr" &
  AE_SERVE=$!
  exec 7>"$AE_DIR/sin"
  _se_i=0
  until grep -q '^ready$' "$AE_DIR/sout" 2>/dev/null; do
    _se_i=$((_se_i + 1))
    [ "$_se_i" -le 100 ] || spike_die "serve did not say ready: $(head -n 1 "$AE_DIR/serr" 2>/dev/null)"
    sleep 0.1
  done
  AE_VALUE="-j --jobserver-auth=fifo:$AE_DIR/jobserver"
  # Carry files. The BASH_ENV file holds only the spike's own variable. Both stay inside the 0700 directory.
  (umask 077 && printf "export %s='%s'\n" "$VAR" "$AE_VALUE" >"$AE_DIR/carry.sh")
  AE_SETTINGS=$(python3 -I -c 'import json, sys; print(json.dumps({"env": {sys.argv[1]: sys.argv[2]}}))' "$VAR" "$AE_VALUE")
}

# ---- the sampler -----------------------------------------------------------------------------------------

# ae_sampler_start PID: every 100 ms, walks the descendants of PID through the parent links in /proc/*/stat. A
# cargo-family process has a comm that starts with `cargo`. `top` counts those with no cargo-family ancestor inside
# the tree (D-21), `all` counts every one. The file holds the largest values: `TOP ALL SAMPLES`.
ae_sampler_start() {
  python3 -I - "$1" "$AE_DIR/sample" 7>&- <<'PYEOF' &
import os
import sys
import time

root = int(sys.argv[1])
out = sys.argv[2]
best_top = best_all = samples = 0


def snapshot():
    procs = {}
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        try:
            with open("/proc/%s/stat" % name) as f:
                text = f.read()
        except OSError:
            continue
        close = text.rfind(")")
        comm = text[text.find("(") + 1 : close]
        fields = text[close + 2 :].split()
        procs[int(name)] = (comm, int(fields[1]), fields[0])
    return procs


def save():
    tmp = out + ".tmp"
    with open(tmp, "w") as f:
        f.write("%d %d %d\n" % (best_top, best_all, samples))
    os.replace(tmp, out)


while True:
    procs = snapshot()
    me = procs.get(root)
    if me is None or me[2] == "Z":
        break
    kids = {}
    for pid, (_, ppid, _) in procs.items():
        kids.setdefault(ppid, []).append(pid)
    top = total = 0
    stack = [(k, False) for k in kids.get(root, [])]
    while stack:
        pid, under = stack.pop()
        comm, _, state = procs[pid]
        family = comm.startswith("cargo") and state != "Z"
        if family:
            total += 1
            if not under:
                top += 1
        for k in kids.get(pid, []):
            stack.append((k, under or family))
    samples += 1
    if top > best_top or total > best_all or samples == 1:
        best_top = max(best_top, top)
        best_all = max(best_all, total)
        save()
    time.sleep(0.1)
save()
PYEOF
  AE_SAMPLER=$!
}

# ---- one agent run ---------------------------------------------------------------------------------------

# ae_run LOGNAME SECS METHOD PROMPT
# Runs the agent once in the scratch crate, in a session of its own, so a timeout stops only that session. METHOD is
# launch-env (VAR in the launch environment), bash-env, settings-env or codex-shell-policy (VAR kept out of the launch
# environment). Output goes to $AE_LOGS/LOGNAME.txt, errors to LOGNAME.err. Sets AE_OUT, AE_ERR, AE_RC, AE_TIMED_OUT.
ae_run() {
  _ar_name=$1
  _ar_secs=$2
  _ar_method=$3
  _ar_prompt=$4
  AE_OUT=$AE_LOGS/$_ar_name.txt
  AE_ERR=$AE_LOGS/$_ar_name.err
  (umask 077 && : >"$AE_OUT" && : >"$AE_ERR")
  chmod 600 "$AE_OUT" "$AE_ERR"
  # No jobserver variable is inherited from the caller. The method decides what the agent gets.
  set -- env -u CARGO_MAKEFLAGS -u MAKEFLAGS -u MFLAGS -u BASH_ENV
  case $_ar_method in
    launch-env) set -- "$@" "$VAR=$AE_VALUE" ;;
    bash-env) set -- "$@" "BASH_ENV=$AE_DIR/carry.sh" ;;
  esac
  case $AGENT in
    claude)
      set -- "$@" "$AE_BIN" -p "$_ar_prompt" --allowedTools Bash --output-format stream-json --verbose
      [ "$_ar_method" != settings-env ] || set -- "$@" --settings "$AE_SETTINGS"
      ;;
    codex)
      set -- "$@" "$AE_BIN"
      [ "$_ar_method" != codex-shell-policy ] || set -- "$@" -c "shell_environment_policy.set.$VAR=\"$AE_VALUE\""
      set -- "$@" exec "$_ar_prompt"
      ;;
    opencode) set -- "$@" "$AE_BIN" run "$_ar_prompt" ;;
  esac
  rm -f "$AE_DIR/sample"
  cd "$AE_DIR/probe"
  # fd 7 is the stdin of the jobserver: the agent must not keep it open.
  setsid "$@" 7>&- </dev/null >"$AE_OUT" 2>"$AE_ERR" &
  AE_PID=$!
  [ "$MODE" != count ] || ae_sampler_start "$AE_PID"
  AE_TIMED_OUT=no
  _ar_t=0
  while ae_alive "$AE_PID"; do
    if [ "$_ar_t" -ge "$_ar_secs" ]; then
      AE_TIMED_OUT=yes
      kill -TERM -- "-$AE_PID" 2>/dev/null || kill -TERM "$AE_PID" 2>/dev/null || true
      sleep 3
      kill -KILL -- "-$AE_PID" 2>/dev/null || kill -KILL "$AE_PID" 2>/dev/null || true
      break
    fi
    sleep 1
    _ar_t=$((_ar_t + 1))
  done
  AE_RC=0
  wait "$AE_PID" || AE_RC=$?
  # Stop what the agent left behind in its own session, and nothing else.
  kill -TERM -- "-$AE_PID" 2>/dev/null || true
  if [ -n "$AE_SAMPLER" ]; then
    wait "$AE_SAMPLER" 2>/dev/null || true
    AE_SAMPLER=
  fi
  AE_PID=
  cd "$here"
}

# The first line of the stderr of the last run, else of its output (sanitized by ae_row), cut to 120 characters.
ae_first_error() {
  _fe=$(awk 'NF { print; exit }' "$AE_ERR" 2>/dev/null) || true
  [ -n "$_fe" ] || _fe=$(awk 'NF { print; exit }' "$AE_OUT" 2>/dev/null) || true
  printf '%s' "$_fe" | cut -c1-120
}

# ae_check: reads the last run. Sets AE_LAUNCH (ok or a note), AE_SEEN (yes, no or na).
# claude prints stream-json: the shell tool's own result decides, not the model's retelling of it.
ae_check() {
  AE_LAUNCH=ok
  AE_SEEN=na
  if [ "$AE_TIMED_OUT" = yes ]; then
    AE_LAUNCH="unverified: timeout"
    return 0
  fi
  if [ "$AE_RC" -ne 0 ]; then
    AE_LAUNCH="unverified: launch failed (exit $AE_RC): $(ae_first_error)"
    return 0
  fi
  _ck_want="$VAR=$AE_VALUE"
  if [ "$AGENT" = claude ]; then
    _ck=$(python3 -I - "$_ck_want" "$AE_OUT" <<'PYEOF'
import json
import sys

want, path = sys.argv[1], sys.argv[2]
seen = False
result = "none"
detail = ""
with open(path, errors="replace") as f:
    for line in f:
        try:
            event = json.loads(line)
        except ValueError:
            continue
        kind = event.get("type")
        if kind == "result":
            result = "error" if event.get("is_error") else "ok"
            detail = str(event.get("result", "")).strip().split("\n")[0][:120]
        elif kind == "user":
            content = event.get("message", {}).get("content")
            if not isinstance(content, list):
                continue
            for part in content:
                if not isinstance(part, dict) or part.get("type") != "tool_result":
                    continue
                body = part.get("content")
                if isinstance(body, list):
                    body = "\n".join(str(p.get("text", "")) for p in body if isinstance(p, dict))
                if isinstance(body, str) and any(want in text for text in body.split("\n")):
                    seen = True
print("seen=" + ("yes" if seen else "no"))
print("result=" + result)
print("detail=" + detail)
PYEOF
    ) || _ck=
    _ck_result=$(printf '%s\n' "$_ck" | sed -n 's/^result=//p')
    if [ "$_ck_result" != ok ]; then
      AE_LAUNCH="unverified: launch failed (result $_ck_result): $(printf '%s\n' "$_ck" | sed -n 's/^detail=//p')"
      return 0
    fi
    AE_SEEN=$(printf '%s\n' "$_ck" | sed -n 's/^seen=//p')
  elif grep -F -q -- "$_ck_want" "$AE_OUT"; then
    AE_SEEN=yes
  else
    AE_SEEN=no
  fi
}

# ---- modes -----------------------------------------------------------------------------------------------

ae_methods() {
  case $AGENT in
    claude) echo 'settings-env bash-env' ;;
    codex) echo 'codex-shell-policy bash-env' ;;
    opencode) echo 'bash-env' ;;
  esac
}

ae_mode_env() {
  ae_run "agent-$AGENT-env" 300 launch-env "$PROMPT_ENV"
  ae_check
  ae_forget
  if [ "$AE_LAUNCH" = ok ]; then
    ae_row yes "$AE_SEEN" na na na launch-env \
      "${AE_VAR_NOTE}known site, untested: terminal PASSED allowlist in nexus-workbench process.rs drops host CARGO_* variables"
  else
    ae_row no na na na na launch-env "$AE_VAR_NOTE$AE_LAUNCH"
  fi
}

ae_mode_carry() {
  for _m in $(ae_methods); do
    ae_run "agent-$AGENT-carry-$_m" 300 "$_m" "$PROMPT_ENV"
    ae_check
    ae_forget "$_m"
    if [ "$AE_LAUNCH" = ok ]; then
      ae_row yes "$AE_SEEN" na na na "$_m" "${AE_VAR_NOTE}VAR kept out of the launch environment"
    else
      ae_row no na na na na "$_m" "$AE_VAR_NOTE$AE_LAUNCH"
    fi
  done
}

ae_mode_count() {
  ae_run "agent-$AGENT-count" 900 launch-env "$PROMPT_COUNT"
  ae_check
  ae_stop_server
  ae_forget
  if [ "$AE_LAUNCH" != ok ]; then
    ae_row no na na na na launch-env "$AE_VAR_NOTE$AE_LAUNCH"
    return 0
  fi
  _top=na
  _all=na
  _samples=0
  if [ -f "$AE_DIR/sample" ]; then
    read -r _top _all _samples <"$AE_DIR/sample"
  fi
  _warn=no
  if grep -q 'failed to connect to jobserver' "$AE_OUT" "$AE_ERR" 2>/dev/null; then
    _warn=yes
  fi
  _note="${AE_VAR_NOTE}samples=$_samples every 100 ms; lower bound from one run of one task; serve returned=$AE_RETURNED of 2 tokens"
  if [ "$_top" = 0 ]; then
    _note="$_note; no cargo process seen"
  fi
  ae_row yes na "$_top" "$_all" "$_warn" launch-env "$_note"
}

# ---- main ------------------------------------------------------------------------------------------------

AE_BIN=$(bash -ic "command -v $AGENT" 2>/dev/null </dev/null | awk '/^\// { print; exit }') || true
if [ -z "$AE_BIN" ]; then
  AE_METHOD=launch-env
  [ "$MODE" != carry ] || AE_METHOD=na
  ae_forget "$([ "$AE_METHOD" = na ] && echo na || true)"
  ae_row no na na na na "$AE_METHOD" "unverified: not installed"
  spike_log "$AGENT $MODE: not installed"
  exit 0
fi

ae_setup
case $MODE in
  env) ae_mode_env ;;
  carry) ae_mode_carry ;;
  count) ae_mode_count ;;
esac
spike_log "$AGENT $MODE done"
