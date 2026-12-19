#!/bin/sh
# Time and fit rules of the heavy stage. Source this file; do not run it. It needs nothing else.
#
#   . "$here/lib/fit.sh"
#
# The session has SPIKE_SESSION_BUDGET_S seconds (default 7200, the 2-hour limit). SPIKE_SETUP_S (default 900)
# is the part that env, calibrate and protocol take before the heavy stage. All times are whole seconds.

# The seconds that the heavy stage may spend: budget minus setup.
spike__heavy_budget() {
  printf '%s\n' "$((${SPIKE_SESSION_BUDGET_S:-7200} - ${SPIKE_SETUP_S:-900}))"
}

# spike_fit_check T
# T is the wall time of one calibration build. The three demo arms cost at most 9 x T: 3 x T each, because three
# builds share the same CPUs. This is a conservative bound, not a measurement. Prints
# `demo_est_s=N budget_s=N verdict=fits|refused|forced` (D-05). `forced` is a refusal that SPIKE_FORCE_FIT=1 overrode.
spike_fit_check() {
  awk -v t="$1" -v b="$(spike__heavy_budget)" -v f="${SPIKE_FORCE_FIT:-0}" 'BEGIN {
    e = 9 * t
    est = int(e)
    if (est < e) est++
    v = "fits"
    if (e > b) v = (f == 1) ? "forced" : "refused"
    printf "demo_est_s=%d budget_s=%d verdict=%s\n", est, b, v
  }'
}

# spike_fit_precheck CALCSV WORKLOAD
# The same rule on a calibrate.csv, for a calibration from another machine (Plan 07 runs it on the WSL file before
# the cloud run). It takes the latest row with that workload, exit 0 and `cpus` 4. Prints
# `wall_s=T threshold_s=N verdict=fits|refused|missing`. threshold_s is budget / 9 by integer division: 700 with the
# defaults.
spike_fit_precheck() {
  _fp_b=$(spike__heavy_budget)
  if [ ! -f "$1" ]; then
    printf 'wall_s=na threshold_s=%d verdict=missing\n' "$((_fp_b / 9))"
    return 0
  fi
  awk -F, -v w="$2" -v b="$_fp_b" '
    NR > 1 && $2 == w && $6 == 0 && $3 == 4 { t = $5; found = 1 }
    END {
      thr = int(b / 9)
      if (!found) {
        printf "wall_s=na threshold_s=%d verdict=missing\n", thr
        exit
      }
      printf "wall_s=%s threshold_s=%d verdict=%s\n", t, thr, (9 * t > b) ? "refused" : "fits"
    }' "$1"
}

# spike_arm_estimate ARM ARMSCSV WORKLOAD T CAP
# The seconds that a run of ARM is expected to take. It is the largest numeric wall_s of an earlier row of the same
# arm and workload in ARMSCSV. Without one: 3 x T for none, static and sched, 5 x T for five, and
# T x ceil(nproc / CAP) for mismatch.
spike_arm_estimate() {
  _ae_nproc=$(nproc 2>/dev/null || echo 1)
  _ae_file=$2
  [ -f "$_ae_file" ] || _ae_file=/dev/null
  awk -F, -v arm="$1" -v w="$3" -v t="$4" -v cap="${5:-1}" -v np="$_ae_nproc" '
    NR > 1 && $2 == arm && $4 == w && $14 ~ /^[0-9]+(\.[0-9]+)?$/ { if ($14 + 0 > m) m = $14 + 0; found = 1 }
    END {
      if (found) e = m
      else if (arm == "five") e = 5 * t
      else if (arm == "mismatch") {
        c = cap + 0
        if (c < 1) c = 1
        k = int(np / c)
        if (k * c < np) k++
        e = t * k
      } else e = 3 * t
      est = int(e)
      if (est < e) est++
      printf "%d\n", est
    }' "$_ae_file"
}

# spike_time_left HEAVY_START_EPOCH
# The seconds left in the session. With SPIKE_SESSION_START (epoch seconds): the budget minus the seconds since then.
# Without it: the budget minus the setup time minus the seconds since the heavy stage started. May be negative.
spike_time_left() {
  _tl_now=$(date +%s)
  if [ -n "${SPIKE_SESSION_START:-}" ]; then
    printf '%s\n' "$((${SPIKE_SESSION_BUDGET_S:-7200} - (_tl_now - SPIKE_SESSION_START)))"
  else
    printf '%s\n' "$(($(spike__heavy_budget) - (_tl_now - $1)))"
  fi
}

# spike_ladder_missed OOM FIRST_KILL_S
# Exit 0 when a none run missed the target: no kill, or a first kill later than SPIKE_KILL_TARGET_S (default 600).
spike_ladder_missed() {
  case $1 in
    '' | *[!0-9]* | 0) return 0 ;;
  esac
  case $2 in
    '' | *[!0-9.]*) return 0 ;;
  esac
  awk -v a="$2" -v t="${SPIKE_KILL_TARGET_S:-600}" 'BEGIN { exit !(a + 0 > t + 0) }'
}

# spike_ladder RUNFN OOM FIRST_KILL_S [START_STEP]
# The D-10 ladder. OOM and FIRST_KILL_S describe the none run that missed. Step 1 is `cargo test --no-run -p
# nexus-host` (workload test), step 2 adds nexus-workbench (workload more). RUNFN WORKLOAD STEP runs one none run
# and sets HEAVY_OOM and HEAVY_FIRST. START_STEP (default 1) is the first step to run; 3 runs none and goes to
# the decision. The ladder stops at the first step that reaches the limit in time. It never lowers the limit:
# step 3 needs the person (exit 6).
spike_ladder() {
  _ld_fn=$1
  _ld_oom=$2
  _ld_first=$3
  _ld_step=${4:-1}
  while [ "$_ld_step" -le 2 ]; do
    spike_ladder_missed "$_ld_oom" "$_ld_first" || return 0
    if [ "$_ld_step" -eq 1 ]; then
      _ld_w=test
    else
      _ld_w=more
    fi
    "$_ld_fn" "$_ld_w" "$_ld_step"
    _ld_oom=$HEAVY_OOM
    _ld_first=$HEAVY_FIRST
    _ld_step=$((_ld_step + 1))
  done
  if spike_ladder_missed "$_ld_oom" "$_ld_first"; then
    printf "spike: ladder step 3 (a lower MemoryMax) needs the person's decision (D-10)\n" >&2
    exit 6
  fi
  return 0
}
