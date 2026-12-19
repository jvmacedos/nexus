#!/bin/sh
# Protocol stage dispatcher: jobserver protocol tests (SPK-03). It parses arguments, builds the rig and runs cases.
#
#   sh spike/run.sh protocol [--cases LIST] [--vars LIST]
#
#   --cases LIST  comma-separated case names, run in the order given (default: every defined case, in the fixed
#                 order below). A name with no function exits 1 with `spike: no protocol case NAME`.
#   --vars LIST   the jobserver variables the cases try (default CARGO_MAKEFLAGS,MAKEFLAGS,MFLAGS)
#
# Each case is a shell function `proto_case_<name>`, defined in a file under spike/stages/protocol/. This file sources
# every one of them, so a later plan adds cases by adding a file and does not edit this one. The `confirm` case runs
# only when --cases names it.
#
# Primary result file: protocol.csv (D-05). Every row goes through spike_csv_append, which sanitizes it. Rerunning a
# case replaces that case's earlier rows. A row with result `fail` is a result, not a stage error: the stage exits 0
# when it recorded the rows, and prints a one-line count at the end.
#
# The stage owns the shared state: the PROTO_DIR scratch directory under $SPIKE_WORK, the protocol.csv header and
# the cleanup trap. Every serve and hold process that a case starts dies at stage exit, also on failure, and the
# directory goes with it (T-01-18).
#
# Environment (all optional):
#
#   SPIKE_PROTO_TOOLCHAIN  rustup toolchain for the fixture builds (default: the one rust-toolchain.toml pins)
set -eu

here="$(cd "$(dirname "$0")/.." && pwd)"
: "${SPIKE_OUT:?run this stage through spike/run.sh}"
: "${SPIKE_WORK:?run this stage through spike/run.sh}"
: "${SPIKE_SRC:?run this stage through spike/run.sh}"
. "$here/lib/common.sh"
. "$here/lib/rig.sh"
. "$here/lib/fixture.sh"

# The fixed default order. Plan 02 defines the first six; Plan 03 defines the rest in its own files.
PROTO_DEFAULT_CASES='baseline join empty tokens1 flags kill9 proofs signal cgroup_per_session pool matrix'
PROTO_HEADER='scenario,var,flags,make_version,tokens,max_overlap,expected_max,joined,warning,exit,result,cargo_version,notes'

cases=
vars=CARGO_MAKEFLAGS,MAKEFLAGS,MFLAGS
while [ $# -gt 0 ]; do
  case $1 in
    --cases)
      [ $# -ge 2 ] || spike_die '--cases needs a list'
      cases=$2
      shift 2
      ;;
    --vars)
      [ $# -ge 2 ] || spike_die '--vars needs a list'
      vars=$2
      shift 2
      ;;
    *) spike_die "protocol: unknown argument $1" ;;
  esac
done

PROTO_VARS=$(printf '%s' "$vars" | tr ',' ' ')
for v in $PROTO_VARS; do
  case $v in
    '' | *[!A-Z0-9_]*) spike_die "--vars holds a bad name: $v" ;;
  esac
done
[ -n "$PROTO_VARS" ] || spike_die '--vars is empty'

for f in "$here/stages/protocol/"*.sh; do
  [ -f "$f" ] || continue
  . "$f"
done

# Validate before the rig build, so a typo fails fast.
if [ -n "$cases" ]; then
  run_list=$(printf '%s' "$cases" | tr ',' ' ')
  for c in $run_list; do
    case $c in
      '' | *[!a-z0-9_]*) spike_die "no protocol case $c" ;;
    esac
    command -v "proto_case_$c" >/dev/null 2>&1 || spike_die "no protocol case $c"
  done
else
  run_list=$PROTO_DEFAULT_CASES
fi

PROTO_DIR="$SPIKE_WORK/proto-$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir -p "$PROTO_DIR"
: >"$PROTO_DIR/pids"

proto_cleanup() {
  _pc_rc=$?
  trap - EXIT
  exec 7>&-
  if [ -f "$PROTO_DIR/pids" ]; then
    while read -r _pc_pid; do
      [ -n "$_pc_pid" ] && kill -9 "$_pc_pid" 2>/dev/null || true
    done <"$PROTO_DIR/pids"
  fi
  rm -rf "${PROTO_DIR:?}"
  exit "$_pc_rc"
}
trap proto_cleanup EXIT
trap 'exit 130' HUP INT TERM

RIG=$(spike_rig_build)
[ -x "$RIG" ] || spike_die 'the rig binary is missing after the build'
proto_env_facts
spike_log "protocol: rig built; make $PROTO_MAKE, cargo $PROTO_CARGO"

for c in $run_list; do
  if command -v "proto_case_$c" >/dev/null 2>&1; then
    spike_log "protocol: case $c"
    proto_forget "$c"
    "proto_case_$c"
  else
    spike_log "case $c not defined yet"
  fi
done

if [ -f "$SPIKE_OUT/protocol.csv" ]; then
  awk -F, 'NR > 1 { rows++; if ($11 == "fail") bad++; if ($11 == "untestable") skip++ }
    END { printf "protocol: %d rows, %d fail, %d untestable\n", rows, bad, skip }' "$SPIKE_OUT/protocol.csv" |
    while IFS= read -r line; do spike_log "$line"; done
fi
