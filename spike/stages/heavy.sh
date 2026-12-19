#!/bin/sh
# Heavy stage: parallel builds in one memory-limited scope per run, until the kernel kills one (SPK-01).
#
#   sh spike/run.sh heavy --arm none|static|sched|mismatch|five [--runs N] [--ladder]
#   sh spike/run.sh heavy --sequence [--none-runs N]
#
#   --arm       one arm, --runs N times (default 1). In container mode only 1 is allowed: spike_scope enforces it.
#   --sequence  one cloud session in the person's order: none run 1, sched, static, none run 2, none run 3, then
#               mismatch and five. It needs systemd or sudo scope mode. Each run starts only when its estimate fits
#               in the time left; a run that does not fit becomes a gap row and the stage goes on (D-12, D-14).
#   --none-runs N   with --sequence: run none N times (1 to 3, default 3). Each dropped run is a gap row.
#   --ladder    with --arm none: when the run misses the limit, climb the D-10 ladder (workload test, then more).
#               A container allows one scoped run, so there each step is its own call: the stage prints the next
#               step, and `--ladder-step N` (1 or 2) runs step N alone with SPIKE_WORKLOAD=test or more.
#
# Environment (all optional):
#
#   SPIKE_WORKLOAD          host (default), test, more, or hog (a test workload that only proves the kill path)
#   SPIKE_LIMIT_BYTES       a limit lower than MemTotal minus 1 GiB, set by the person. Never raise it above the default.
#   SPIKE_SESSION_START     epoch seconds of the session start, so the time left is exact
#   SPIKE_SESSION_BUDGET_S  session length, default 7200. SPIKE_SETUP_S: setup time before this stage, default 900.
#   SPIKE_FORCE_FIT=1       run although 9 x calibration time exceeds the budget (the fitcheck row says `forced`)
#   SPIKE_CAL_WALL_S        calibration wall time to use in place of the calibrate.csv row
#   SPIKE_KILL_GRACE_S      seconds to keep the builds alive after the first kill, default 10
#   SPIKE_KILL_TARGET_S     a first kill later than this does not count as "a few minutes", default 600
#   SPIKE_RUN_TO_END=1      let the builds run to the end after a kill
#   SPIKE_RUN_MAX_S         stop the builds of one run after this many seconds. Default: 5400, and for the none arm
#                           SPIKE_KILL_TARGET_S + 120 (a kill after that does not count as "a few minutes")
#   SPIKE_VAR, SPIKE_PROTO_DIR  the sched arm's variable and the results dir with the winner row (default SPIKE_OUT)
#   SPIKE_ALLOW_LOW_HEADROOM=1  skip the headroom guard (exit 7)
#
# Exit codes: 1 error, 3 second scoped run in one container, 4 the fit check refused, 6 the person decides (ladder
# step 3, or none run 1 of --sequence did not reach the limit), 7 idle reserve above 1 GiB.
#
# Primary result file: arms.csv, with `fitcheck` and `gap` rows. Sidecars, found by the run_id of a row:
# trace-RUN_ID.csv, cg-RUN_ID/ and, for sched, pool-RUN_ID.csv (a sanitized copy of the rig's log). Build logs stay
# in $SPIKE_WORK/logs: cargo prints absolute paths that hold the home directory.
#
# The outer part runs every build in a scope through spike_scope and writes the row afterwards. The inside part
# (`heavy.sh --inside ...`) runs in the scope, starts the builds, watches memory.events, and leaves its numbers in a
# state file in $SPIKE_WORK. The scope's cgroup is gone when the payload ends, so only the inside part can read it.
set -eu

here="$(cd "$(dirname "$0")/.." && pwd)"
self="$here/stages/heavy.sh"
. "$here/lib/common.sh"
. "$here/lib/rig.sh"
. "$here/lib/arms.sh"
. "$here/lib/fit.sh"
. "$here/lib/victim.sh"

HEADER='run_id,arm,run_idx,workload,builds,jobs_env,cap,cap_note,tokens,limit_bytes,limit_source,reserve_bytes,per_job_peak_bytes,wall_s,first_kill_s,oom_kill,victim,victim_source,cargo_failures,memory_peak,stopped_after_kill,ladder_step,scope_mode,peak_basis,notes'

# ---- small helpers ---------------------------------------------------------------------------------------

# Commas and newlines would break a CSV field.
heavy_clean() {
  printf '%s' "$1" | tr ',\n' ';;'
}

# heavy_na_row RUN_ID ARM IDX NOTES: a row with `na` in every measured column (fitcheck and gap rows).
heavy_na_row() {
  _nr_cols=
  _nr_i=0
  while [ "$_nr_i" -lt 20 ]; do
    _nr_cols="$_nr_cols,na"
    _nr_i=$((_nr_i + 1))
  done
  spike_csv_append "$SPIKE_OUT/arms.csv" "$HEADER" "$1,$2,$3,$SPIKE_WORKLOAD$_nr_cols,$(heavy_clean "$4")"
}

# heavy_gap ARM IDX EST LEFT REASON: a run that does not start. A gap row is not a pass and not a fail.
heavy_gap() {
  spike_log "heavy: gap, skipped arm $1 run $2 (reason $5, estimate $3 s, time left $4 s)"
  heavy_na_row "gap-$1-$(date -u +%Y%m%dT%H%M%SZ)-r$2" gap "$2" "skipped_arm=$1 est_s=$3 left_s=$4 reason=$5"
}

# ---- inputs ----------------------------------------------------------------------------------------------

# Sets CAL_T (calibration wall time) and CAL_PEAK (per_job_peak_bytes) from the latest calibrate.csv row of
# workload $1 with exit 0. The hog workload needs no calibration: T 0 and one hog step as the per-job peak.
heavy_load_calibration() {
  CAL_T=
  CAL_PEAK=
  if [ -f "$SPIKE_OUT/calibrate.csv" ]; then
    _lc_row=$(awk -F, -v w="$1" 'NR > 1 && $2 == w && $6 == 0 { row = $5 "," $11 } END { print row }' "$SPIKE_OUT/calibrate.csv")
    if [ -n "$_lc_row" ]; then
      CAL_T=${_lc_row%%,*}
      CAL_PEAK=${_lc_row#*,}
    fi
  fi
  [ -z "${SPIKE_CAL_WALL_S:-}" ] || CAL_T=$SPIKE_CAL_WALL_S
  if [ "$1" = hog ]; then
    [ -n "$CAL_T" ] || CAL_T=0
    case $CAL_PEAK in
      '' | *[!0-9]*) CAL_PEAK=67108864 ;;
    esac
    return 0
  fi
  [ -n "$CAL_T" ] || spike_die "run calibrate with SPIKE_WORKLOAD=$1 first"
  case $CAL_PEAK in
    '' | *[!0-9]*) spike_die "the calibrate.csv row of $1 has no per_job_peak_bytes; run calibrate with python3 present" ;;
  esac
}

# The fit check (D-05). It writes the fitcheck row either way, and exits 4 on a refusal.
heavy_fit() {
  if [ "$SPIKE_WORKLOAD" = hog ]; then
    _hf_notes=verdict=skipped_hog
  else
    _hf_notes=$(spike_fit_check "$CAL_T")
  fi
  heavy_na_row "fitcheck-$(date -u +%Y%m%dT%H%M%SZ)" fitcheck 0 "$_hf_notes"
  case $_hf_notes in
    *verdict=refused*)
      spike_log "heavy: $_hf_notes; one calibration build took $CAL_T s. Set SPIKE_FORCE_FIT=1 to run anyway."
      exit 4
      ;;
    *verdict=forced*) spike_log "heavy: $_hf_notes (SPIKE_FORCE_FIT=1)" ;;
  esac
}

# Exit 7 when the idle reserve is above 1 GiB, unless the person set the limit or allowed it.
heavy_headroom() {
  case $1 in
    none | static | sched | five) ;;
    *) return 0 ;;
  esac
  if [ "$RESERVE" -gt 1073741824 ] && [ -z "${SPIKE_LIMIT_BYTES:-}" ] && [ "${SPIKE_ALLOW_LOW_HEADROOM:-0}" != 1 ]; then
    printf 'spike: idle reserve above 1 GiB; a kill may land outside the scope\n' >&2
    exit 7
  fi
}

# Sets CAP, CAP_NUM, CAP_DEN and CAP_NOTE for arm $1 (static, five and mismatch use a cap).
heavy_cap_for() {
  CAP=na
  CAP_NUM=na
  CAP_DEN=na
  CAP_NOTE=na
  case $1 in
    static | five | mismatch)
      _cf=$(spike_static_cap "$LIMIT" "$RESERVE" "$CAL_PEAK") || exit 1
      # shellcheck disable=SC2086
      set -- $_cf
      CAP=$1
      CAP_NUM=$2
      CAP_DEN=$3
      CAP_NOTE=$4
      ;;
  esac
}

# ---- one run, outer part ---------------------------------------------------------------------------------

# heavy_state FILE KEY: the value of KEY in a state file.
heavy_state() {
  awk -F= -v k="$2" '$1 == k { print substr($0, length(k) + 2); exit }' "$1"
}

# heavy_run ARM IDX [LADDER_STEP]
# Runs one arm in a fresh scope and appends one arms.csv row. Sets HEAVY_OOM and HEAVY_FIRST.
heavy_run() {
  _hr_arm=$1
  _hr_idx=$2
  _hr_step=${3:-0}
  # run_idx counts the runs of this arm and workload in arms.csv. A container allows one scoped run per call, so
  # three calls would all be run 1 without this offset.
  if [ -f "$SPIKE_OUT/arms.csv" ]; then
    _hr_off=$(awk -F, -v a="$_hr_arm" -v w="$SPIKE_WORKLOAD" 'NR > 1 && $2 == a && $4 == w && $22 == 0 { n++ } END { print n + 0 }' "$SPIKE_OUT/arms.csv")
    _hr_idx=$((_hr_idx + _hr_off))
  fi
  RUN_ID=heavy-$_hr_arm-$(date -u +%Y%m%dT%H%M%SZ)-r$_hr_idx
  heavy_cap_for "$_hr_arm"
  _hr_tokens=na
  _hr_kind=limit
  _hr_jobs=unset
  case $_hr_arm in
    none)
      _hr_builds=3
      _hr_jobs=${CARGO_BUILD_JOBS:-unset}
      ;;
    static)
      _hr_builds=3
      _hr_jobs=$CAP
      ;;
    five)
      _hr_builds=5
      _hr_jobs=$CAP
      ;;
    mismatch)
      _hr_builds=1
      _hr_kind=measure
      _hr_jobs=$CAP
      ;;
    sched)
      _hr_builds=3
      _hr_jobs=jobserver
      _hr_tokens=$(spike_pool_capacity "$LIMIT" "$RESERVE" "$CAL_PEAK" 3) || exit 1
      ;;
  esac
  if [ "$_hr_kind" = limit ]; then
    _hr_limit=$LIMIT
    _hr_limsrc=${SPIKE_LIMIT_SOURCE:-default}
  else
    _hr_limit=none
    _hr_limsrc=na
  fi

  # Each build starts from an empty target directory of its own (D-08, D-09).
  mkdir -p "$SPIKE_WORK/logs"
  _hr_i=1
  while [ "$_hr_i" -le "$_hr_builds" ]; do
    rm -rf "${SPIKE_WORK:?}/target-$RUN_ID-b$_hr_i"
    mkdir -p "$SPIKE_WORK/target-$RUN_ID-b$_hr_i"
    _hr_i=$((_hr_i + 1))
  done
  _hr_state=$SPIKE_WORK/heavy-$RUN_ID.state
  rm -f "$_hr_state"

  # The longest a run may take. The none arm exists to be killed: a kill later than SPIKE_KILL_TARGET_S does not count
  # as "a few minutes", so it stops 120 s after the target. A stalled none run is a result, not a reason to wait
  # for 90 minutes while the machine thrashes. Every other arm runs to its end, within 90 minutes.
  if [ -n "$RUN_MAX_USER" ]; then
    SPIKE_RUN_MAX_S=$RUN_MAX_USER
  elif [ "$_hr_arm" = none ]; then
    SPIKE_RUN_MAX_S=$((SPIKE_KILL_TARGET_S + 120))
  else
    SPIKE_RUN_MAX_S=5400
  fi

  # The payload reads these. spike_scope hands every exported SPIKE_* variable over, also after a sudo hop.
  export SPIKE_WORKLOAD SPIKE_KILL_GRACE_S SPIKE_KILL_TARGET_S SPIKE_RUN_TO_END SPIKE_RUN_MAX_S
  [ -z "${SPIKE_RIG:-}" ] || export SPIKE_RIG

  spike_log "heavy $RUN_ID: arm=$_hr_arm workload=$SPIKE_WORKLOAD builds=$_hr_builds cap=$CAP tokens=$_hr_tokens limit=$_hr_limit"
  _hr_since=$(date +%s)
  _hr_rc=0
  if [ "$_hr_kind" = limit ]; then
    spike_scope limit "$RUN_ID" sh "$self" --inside "$RUN_ID" "$_hr_arm" "$CAP" "$_hr_tokens" || _hr_rc=$?
  else
    # mismatch: one build alone, no limit, as in production (D-03, D-14)
    spike_scope measure "$RUN_ID" sh "$self" --inside "$RUN_ID" "$_hr_arm" "$CAP" "$_hr_tokens" || _hr_rc=$?
  fi

  if [ ! -f "$_hr_state" ]; then
    heavy_na_row "$RUN_ID" "$_hr_arm" "$_hr_idx" "payload left no state; scope exit $_hr_rc"
    spike_die "the payload of $RUN_ID left no state (scope exit $_hr_rc); see $SPIKE_WORK/logs"
  fi
  _hr_wall=$(heavy_state "$_hr_state" wall_s)
  _hr_first=$(heavy_state "$_hr_state" first_kill_s)
  _hr_oom=$(heavy_state "$_hr_state" oom_kill)
  _hr_peak=$(heavy_state "$_hr_state" memory_peak)
  _hr_fails=$(heavy_state "$_hr_state" cargo_failures)
  _hr_stopped=$(heavy_state "$_hr_state" stopped_after_kill)
  _hr_notes=$(heavy_state "$_hr_state" notes)

  case $_hr_oom in
    '' | *[!0-9]* | 0)
      _hr_victim=none
      _hr_vsrc=none
      ;;
    *)
      _hr_v=$(spike_victim "$_hr_since" "spike-$RUN_ID" "$SPIKE_WORK/logs/$RUN_ID"-b*.log)
      _hr_vsrc=${_hr_v##*,}
      _hr_victim=$(heavy_clean "${_hr_v%,*}")
      ;;
  esac

  # The cap's two sums (D-13) go in the notes when the arm has a cap.
  if [ "$CAP" != na ]; then
    _hr_notes="cap_sum=$CAP_NUM/$CAP_DEN $_hr_notes"
  fi
  spike_csv_append "$SPIKE_OUT/arms.csv" "$HEADER" \
    "$RUN_ID,$_hr_arm,$_hr_idx,$SPIKE_WORKLOAD,$_hr_builds,$_hr_jobs,$CAP,$CAP_NOTE,$_hr_tokens,$_hr_limit,$_hr_limsrc,$RESERVE,$CAL_PEAK,$_hr_wall,$_hr_first,$_hr_oom,$_hr_victim,$_hr_vsrc,$_hr_fails,$_hr_peak,$_hr_stopped,$_hr_step,$SPIKE_SCOPE_MODE,max_rss,$(heavy_clean "${_hr_notes% }")"

  if [ "$_hr_arm" = sched ] && [ -f "$SPIKE_WORK/pool-$RUN_ID.csv" ]; then
    spike_sanitize <"$SPIKE_WORK/pool-$RUN_ID.csv" >"$SPIKE_OUT/pool-$RUN_ID.csv"
  fi
  rm -f "$_hr_state"
  rm -rf "${SPIKE_WORK:?}/pool-dir-$RUN_ID"
  _hr_i=1
  while [ "$_hr_i" -le "$_hr_builds" ]; do
    rm -rf "${SPIKE_WORK:?}/target-$RUN_ID-b$_hr_i"
    _hr_i=$((_hr_i + 1))
  done
  HEAVY_OOM=$_hr_oom
  HEAVY_FIRST=$_hr_first
  spike_log "heavy $RUN_ID: wall_s=$_hr_wall oom_kill=$_hr_oom first_kill_s=$_hr_first victim=$_hr_victim ($_hr_vsrc)"
}

# heavy_ladder_run WORKLOAD STEP: one none run on a climbed workload (called by spike_ladder).
heavy_ladder_run() {
  SPIKE_WORKLOAD=$1
  export SPIKE_WORKLOAD
  spike_log "heavy: ladder step $2, workload $1"
  heavy_load_calibration "$1"
  heavy_fit
  heavy_run none 1 "$2"
}

# heavy_climb: after a none run with --ladder. The run was at step LADDER_STEP (0 is the base workload). A hit ends the
# ladder. A miss climbs to the next step. A container allows one scoped run, so there it prints the command for the
# next step and stops; after step 2, a miss is exit 6.
heavy_climb() {
  spike_ladder_missed "$HEAVY_OOM" "$HEAVY_FIRST" || return 0
  _hc_next=$((LADDER_STEP + 1))
  if [ "$SPIKE_SCOPE_MODE" != container ] || [ "$_hc_next" -gt 2 ]; then
    spike_ladder heavy_ladder_run "$HEAVY_OOM" "$HEAVY_FIRST" "$_hc_next"
    return 0
  fi
  if [ "$_hc_next" -eq 1 ]; then
    _hc_w=test
  else
    _hc_w=more
  fi
  spike_log "heavy: the run missed the limit. A container allows one scoped run: run step $_hc_next in a new container with SPIKE_WORKLOAD=$_hc_w and --arm none --ladder --ladder-step $_hc_next"
}

# heavy_step ARM IDX: the time rule and the run, with gap rows.
heavy_step() {
  _hs_arm=$1
  _hs_idx=$2
  if [ "$_hs_arm" = none ] && [ "$_hs_idx" -gt "$NONE_RUNS" ]; then
    heavy_gap none "$_hs_idx" na na person
    return 0
  fi
  if [ "$_hs_arm" = mismatch ] && [ "$SPIKE_WORKLOAD" = hog ]; then
    heavy_gap mismatch "$_hs_idx" na na hog
    return 0
  fi
  if [ "$SPIKE_SCOPE_MODE" != container ]; then
    heavy_cap_for "$_hs_arm"
    _hs_est=$(spike_arm_estimate "$_hs_arm" "$SPIKE_OUT/arms.csv" "$SPIKE_WORKLOAD" "$CAL_T" "$CAP")
    _hs_left=$(spike_time_left "$HEAVY_START")
    if [ "$_hs_est" -gt "$_hs_left" ]; then
      heavy_gap "$_hs_arm" "$_hs_idx" "$_hs_est" "$_hs_left" time
      return 0
    fi
  fi
  heavy_run "$_hs_arm" "$_hs_idx" "$LADDER_STEP"
  if [ "$_hs_arm" = none ] && [ "$LADDER" -eq 1 ]; then
    heavy_climb
  fi
  if [ "$SEQUENCE" -eq 1 ] && [ "$_hs_arm" = none ] && [ "$_hs_idx" -eq 1 ]; then
    case $HEAVY_OOM in
      '' | *[!0-9]* | 0)
        printf 'spike: none run 1 did not reach the limit; climb the ladder with --arm none --ladder, or ask the person (D-10)\n' >&2
        exit 6
        ;;
    esac
  fi
}

# ---- one run, inside part --------------------------------------------------------------------------------

# The oom_kill count of the cgroup in $1, 0 when the file is unreadable.
heavy_oom() {
  _ho=$(awk '$1 == "oom_kill" { print $2; found = 1 } END { if (!found) print 0 }' "$1/memory.events" 2>/dev/null) || _ho=0
  case $_ho in
    '' | *[!0-9]*) _ho=0 ;;
  esac
  printf '%s\n' "$_ho"
}

# heavy_since A B: seconds from uptime A to uptime B, two decimals.
heavy_since() {
  awk -v a="$1" -v b="$2" 'BEGIN { printf "%.2f", b - a }'
}

# heavy_at_least A B S: exit 0 when B - A >= S.
heavy_at_least() {
  awk -v a="$1" -v b="$2" -v s="$3" 'BEGIN { exit !(b - a >= s) }'
}

# inside RUN_ID ARM CAP TOKENS: runs in the scope. Never exits non-zero for a build that failed: a kill is a result.
inside() {
  RUN_ID=$1
  _in_arm=$2
  _in_cap=$3
  _in_tokens=$4
  SPIKE_BUILD_CMD=$(spike_arm_cmd "$SPIKE_WORKLOAD")
  export SPIKE_BUILD_CMD
  _in_cg=$(spike_cg_self) || spike_die 'no cgroup path in /proc/self/cgroup'
  _in_grace=${SPIKE_KILL_GRACE_S:-10}
  _in_max=${SPIKE_RUN_MAX_S:-5400}

  sh "$here/sampler.sh" "$_in_cg" "$SPIKE_OUT/trace-$RUN_ID.csv" &
  _in_sampler=$!
  _in_t0=$(spike_now)
  spike_arm_launch "$_in_arm" "$RUN_ID" "$_in_cap" "$_in_tokens" || {
    kill -TERM "$_in_sampler" 2>/dev/null || true
    exit 1
  }

  _in_first=none
  _in_kill_at=
  _in_stopped=0
  _in_stop_at=
  _in_timed=0
  _in_hard=0
  while :; do
    _in_alive=0
    for _in_p in $SPIKE_ARM_PIDS; do
      ! spike_pid_alive "$_in_p" || _in_alive=1
    done
    [ "$_in_alive" -eq 1 ] || break
    _in_n=$(heavy_oom "$_in_cg")
    _in_now=$(spike_now)
    if [ "$_in_first" = none ] && [ "$_in_n" -ge 1 ]; then
      _in_first=$(heavy_since "$_in_t0" "$_in_now")
      _in_kill_at=$_in_now
    fi
    if [ "$_in_stopped" -eq 0 ]; then
      if [ -n "$_in_kill_at" ] && [ "${SPIKE_RUN_TO_END:-0}" != 1 ] && heavy_at_least "$_in_kill_at" "$_in_now" "$_in_grace"; then
        spike_arm_stop "$_in_arm"
        _in_stopped=1
        _in_stop_at=$_in_now
      elif heavy_at_least "$_in_t0" "$_in_now" "$_in_max"; then
        spike_log "heavy $RUN_ID: SPIKE_RUN_MAX_S reached; stopping the builds"
        spike_arm_stop "$_in_arm"
        _in_timed=1
        _in_stopped=1
        _in_stop_at=$_in_now
      fi
    elif [ "$_in_hard" -eq 0 ] && heavy_at_least "$_in_stop_at" "$_in_now" 120; then
      # The builds did not end 120 s after the stop: KILL the arm's whole tree, the pool too.
      _in_all=$SPIKE_ARM_PIDS
      for _in_p in $SPIKE_ARM_PIDS; do
        _in_all="$_in_all $(spike_descendants "$_in_p" | tr '\n' ' ')"
      done
      # shellcheck disable=SC2086
      kill -KILL $_in_all 2>/dev/null || true
      _in_hard=1
    fi
    sleep 0.5
  done
  _in_t1=$(spike_now)

  kill -TERM "$_in_sampler" 2>/dev/null || true
  wait "$_in_sampler" 2>/dev/null || true
  _in_fails=0
  for _in_p in $SPIKE_ARM_PIDS; do
    _in_rc=0
    wait "$_in_p" || _in_rc=$?
    if [ "$_in_arm" = sched ]; then
      _in_fails=$_in_rc
    elif [ "$_in_rc" -ne 0 ]; then
      _in_fails=$((_in_fails + 1))
    fi
  done

  # Before the payload exits: the scope's cgroup is gone afterwards.
  spike_snapshot_cg "$_in_cg" "$SPIKE_OUT/cg-$RUN_ID"
  _in_oom=$(awk '$1 == "oom_kill" { print $2; found = 1 } END { if (!found) print "absent" }' "$SPIKE_OUT/cg-$RUN_ID/memory.events")
  read -r _in_peak <"$SPIKE_OUT/cg-$RUN_ID/memory.peak"
  _in_notes=$SPIKE_ARM_NOTES
  case $_in_oom in
    '' | *[!0-9]* | 0) ;;
    *)
      if [ "$_in_first" = none ]; then
        # The kill came between two 0.5 s looks. The 100 ms trace has the first row with oom_kill above 0.
        _in_first=$(awk -F, -v t0="$_in_t0" 'NR > 1 && $6 + 0 >= 1 { printf "%.2f", $1 - t0; exit }' "$SPIKE_OUT/trace-$RUN_ID.csv" 2>/dev/null) || _in_first=
        if [ -z "$_in_first" ]; then
          _in_first=$(heavy_since "$_in_t0" "$_in_t1")
          _in_notes="$_in_notes first_kill_s_is_run_end=1"
        else
          _in_notes="$_in_notes first_kill_s_from=trace"
        fi
      fi
      ;;
  esac
  [ "$_in_timed" -eq 0 ] || _in_notes="$_in_notes timed_out=1"
  _in_notes=${_in_notes# }
  {
    printf 'wall_s=%s\n' "$(heavy_since "$_in_t0" "$_in_t1")"
    printf 'first_kill_s=%s\n' "$_in_first"
    printf 'oom_kill=%s\n' "$_in_oom"
    printf 'memory_peak=%s\n' "$_in_peak"
    printf 'cargo_failures=%s\n' "$_in_fails"
    if [ "$_in_stopped" -eq 1 ] && [ "$_in_timed" -eq 0 ]; then
      printf 'stopped_after_kill=1\n'
    else
      printf 'stopped_after_kill=0\n'
    fi
    printf 'notes=%s\n' "$_in_notes"
  } >"$SPIKE_WORK/heavy-$RUN_ID.state"
  exit 0
}

# ---- main ------------------------------------------------------------------------------------------------

if [ "${1:-}" = --inside ]; then
  [ $# -eq 5 ] || spike_die 'usage: heavy.sh --inside RUN_ID ARM CAP TOKENS'
  inside "$2" "$3" "$4" "$5"
fi

ARM=
RUNS=1
SEQUENCE=0
NONE_RUNS=3
LADDER=0
LADDER_STEP=0
while [ $# -gt 0 ]; do
  case $1 in
    --arm)
      [ $# -ge 2 ] || spike_die '--arm needs a value'
      ARM=$2
      shift 2
      ;;
    --runs)
      [ $# -ge 2 ] || spike_die '--runs needs a value'
      RUNS=$2
      shift 2
      ;;
    --sequence)
      SEQUENCE=1
      shift
      ;;
    --none-runs)
      [ $# -ge 2 ] || spike_die '--none-runs needs a value'
      NONE_RUNS=$2
      shift 2
      ;;
    --ladder)
      LADDER=1
      shift
      ;;
    --ladder-step)
      [ $# -ge 2 ] || spike_die '--ladder-step needs a value'
      LADDER=1
      LADDER_STEP=$2
      shift 2
      ;;
    *) spike_die "unknown argument $1 (heavy takes --arm, --runs, --sequence, --none-runs, --ladder and --ladder-step)" ;;
  esac
done
case $ARM in
  '' | none | static | sched | mismatch | five) ;;
  *) spike_die "no arm $ARM (none, static, sched, mismatch or five)" ;;
esac
case $RUNS in
  '' | *[!0-9]* | 0) spike_die "--runs is a positive number, not $RUNS" ;;
esac
case $NONE_RUNS in
  1 | 2 | 3) ;;
  *) spike_die "--none-runs is 1, 2 or 3, not $NONE_RUNS" ;;
esac
[ -n "$ARM" ] || [ "$SEQUENCE" -eq 1 ] || spike_die 'usage: sh spike/run.sh heavy --arm ARM [--runs N] [--ladder] | --sequence [--none-runs N]'
[ -z "$ARM" ] || [ "$SEQUENCE" -eq 0 ] || spike_die 'use --arm or --sequence, not both'
if [ "$LADDER" -eq 1 ] && [ "$ARM" != none ]; then
  spike_die '--ladder runs with --arm none'
fi
case $LADDER_STEP in
  0 | 1 | 2) ;;
  *) spike_die "--ladder-step is 1 or 2, not $LADDER_STEP" ;;
esac
if [ "$SEQUENCE" -eq 1 ] && [ "$SPIKE_SCOPE_MODE" = container ]; then
  spike_die '--sequence needs systemd or sudo scope mode'
fi

SPIKE_WORKLOAD=${SPIKE_WORKLOAD:-host}
SPIKE_KILL_GRACE_S=${SPIKE_KILL_GRACE_S:-10}
SPIKE_KILL_TARGET_S=${SPIKE_KILL_TARGET_S:-600}
SPIKE_RUN_TO_END=${SPIKE_RUN_TO_END:-0}
RUN_MAX_USER=${SPIKE_RUN_MAX_S:-}
SPIKE_RUN_MAX_S=${SPIKE_RUN_MAX_S:-5400}
export SPIKE_WORKLOAD SPIKE_KILL_GRACE_S SPIKE_KILL_TARGET_S SPIKE_RUN_TO_END SPIKE_RUN_MAX_S
if [ -n "${SPIKE_PROTO_DIR:-}" ]; then
  [ -d "$SPIKE_PROTO_DIR" ] || spike_die "SPIKE_PROTO_DIR is not a directory: $SPIKE_PROTO_DIR"
  SPIKE_PROTO_DIR=$(cd "$SPIKE_PROTO_DIR" && pwd)
  export SPIKE_PROTO_DIR
fi
[ "$SPIKE_WORKLOAD" = hog ] || spike_workload_cmd "$SPIKE_WORKLOAD" >/dev/null
command -v setsid >/dev/null 2>&1 || spike_die 'setsid not found (util-linux)'
[ "$SPIKE_WORKLOAD" != hog ] || command -v python3 >/dev/null 2>&1 || spike_die 'the hog workload needs python3'

HEAVY_START=$(date +%s)
spike_limit_bytes >/dev/null
LIMIT=$(spike_limit_bytes)
[ -f "$SPIKE_OUT/env.csv" ] || spike_die 'run the env stage first (no env.csv)'
RESERVE=$(awk -F, '$1 == "idle_reserve_bytes" { print $2; exit }' "$SPIKE_OUT/env.csv")
case $RESERVE in
  '' | *[!0-9]*) spike_die 'env.csv has no numeric idle_reserve_bytes; run the env stage again' ;;
esac
heavy_load_calibration "$SPIKE_WORKLOAD"
heavy_fit

# Warm up the rustup proxy once, outside any timing. In a fresh container the first `cargo` removes a leftover
# rustup-init file, and builds that start together race on it: all but one fail with "could not remove 'setup' file".
if [ "$SPIKE_WORKLOAD" != hog ] && command -v cargo >/dev/null 2>&1; then
  (cd "$SPIKE_SRC" && cargo --version >/dev/null 2>&1) || spike_log 'cargo --version failed in the source tree'
fi

# The run list: `arm:idx` words, in order.
LIST=
if [ "$SEQUENCE" -eq 1 ]; then
  LIST='none:1 sched:1 static:1 none:2 none:3 mismatch:1 five:1'
else
  _m_i=1
  while [ "$_m_i" -le "$RUNS" ]; do
    LIST="$LIST $ARM:$_m_i"
    _m_i=$((_m_i + 1))
  done
fi
for _m_w in $LIST; do
  heavy_headroom "${_m_w%%:*}"
done

# The sched arm needs its variable (exit 1 when none fits) and the rig binary, both before the first scope.
case " $LIST " in
  *' sched:'*)
    _m_sv=$(spike_sched_var) || exit 1
    spike_log "heavy: sched arm variable ${_m_sv%% *} from ${_m_sv#* }"
    SPIKE_RIG=$(spike_rig_build)
    export SPIKE_RIG
    # A binary that this libc cannot run would end every sched run in a second; stop before the first scope.
    _m_probe=$("$SPIKE_RIG" 2>&1 </dev/null || true)
    case $_m_probe in
      *GLIBC* | *'cannot execute'* | *'not found'*) spike_die 'the rig binary does not run on this system' ;;
    esac
    ;;
esac

for _m_w in $LIST; do
  heavy_step "${_m_w%%:*}" "${_m_w#*:}"
done
exit 0
