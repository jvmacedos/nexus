#!/bin/sh
# Entry script of the build-pool spike. One stage per run, or `all`.
#
#   sh spike/run.sh STAGE [ARGS...]
#
#   STAGE  preflight   check the scope launcher and the environment hand-over (D-04)
#          env         machine facts, idle host reserve and agent reserve (SPK-04)
#          calibrate   one measured build in a fresh scope (SPK-01, SPK-02)
#          protocol    jobserver protocol tests
#          heavy       the three-build arms in a memory-limited scope (SPK-01); see stages/heavy.sh
#          all         env, calibrate, protocol and heavy in that order; a stage without a file is skipped
#
# Environment (all optional):
#
#   SPIKE_LABEL     machine label (default local); names the results directory
#   SPIKE_OUT       results directory (default spike/results/$SPIKE_LABEL); reused across sessions
#   SPIKE_SRC       the repository to build (default: the repository root)
#   SPIKE_WORK      scratch directory outside the repository (default $HOME/spike-work)
#   SPIKE_CPUS      taskset CPU list for the payload of a scope (default: all CPUs)
#   SPIKE_SCOPE     systemd, sudo or container (default: detect)
#   SPIKE_WORKLOAD  host, test, more, smoke or cmd (calibrate; default host); heavy also takes hog (a test workload)
#
# Exit codes: 1 error, 2 no memory controller for a scope (D-04), 3 second scoped run in one container,
# 4 the heavy stage refused (fit check), 5 the scope payload lost a required variable, 6 the heavy stage needs the
# person's decision, 7 idle reserve above 1 GiB (heavy).
set -eu

here="$(cd "$(dirname "$0")" && pwd)"

stage="${1:-}"
[ -n "$stage" ] || {
  echo 'usage: sh spike/run.sh preflight|env|calibrate|protocol|heavy|all [ARGS...]' >&2
  exit 1
}
shift
case "$stage" in
  preflight | env | calibrate | protocol | heavy | all) ;;
  *)
    echo "spike: no stage $stage" >&2
    exit 1
    ;;
esac
case "$stage" in
  preflight | all) ;;
  *) [ -f "$here/stages/$stage.sh" ] || {
    echo "spike: no stage $stage" >&2
    exit 1
  } ;;
esac

SPIKE_LABEL="${SPIKE_LABEL:-local}"
SPIKE_OUT="${SPIKE_OUT:-$here/results/$SPIKE_LABEL}"
SPIKE_SRC="${SPIKE_SRC:-$here/..}"
SPIKE_WORK="${SPIKE_WORK:-$HOME/spike-work}"
SPIKE_CPUS="${SPIKE_CPUS:-}"
mkdir -p "$SPIKE_OUT" "$SPIKE_WORK"
SPIKE_OUT="$(cd "$SPIKE_OUT" && pwd)"
SPIKE_SRC="$(cd "$SPIKE_SRC" && pwd)"
SPIKE_WORK="$(cd "$SPIKE_WORK" && pwd)"
export SPIKE_LABEL SPIKE_OUT SPIKE_SRC SPIKE_WORK SPIKE_CPUS

# rustup's cargo is often on the PATH of a login shell only.
case ":$PATH:" in
  *":$HOME/.cargo/bin:"*) ;;
  *) [ -d "$HOME/.cargo/bin" ] && PATH="$HOME/.cargo/bin:$PATH" ;;
esac
export PATH

. "$here/lib/common.sh"

# One line per call: the UTC time, the stage and its exit code. The trap also covers a failed preflight.
trap '_rc=$?; printf "%s run.sh stage=%s exit=%s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$stage" "$_rc" | spike_sanitize >>"$SPIKE_OUT/run.log"' EXIT

spike_preflight
spike_limit_bytes >/dev/null

[ "$stage" != preflight ] || exit 0

rc=0
if [ "$stage" = all ]; then
  for s in env calibrate protocol heavy; do
    if [ -f "$here/stages/$s.sh" ]; then
      sh "$here/stages/$s.sh" "$@" || {
        rc=$?
        break
      }
    else
      spike_log "all: no stages/$s.sh yet; skipped"
    fi
  done
else
  sh "$here/stages/$stage.sh" "$@" || rc=$?
fi
exit "$rc"
