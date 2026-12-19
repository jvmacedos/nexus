#!/bin/sh
# Arm helpers of the heavy stage. Source this file; do not run it.
#
#   . "$here/lib/arms.sh"
#
# The arithmetic functions (spike_static_cap, spike_pool_capacity) need nothing else. spike_arm_launch needs
# lib/common.sh. For the sched arm the caller builds the rig with spike_rig_build (lib/rig.sh) before the scope,
# because a cargo build inside the memory-limited scope would count against it, and exports SPIKE_RIG. spike_sched_var
# uses spike_winner_var when lib/rig.sh is sourced.
#
# An arm is one set of builds started together inside one scope:
#
#   none      3 builds, default parallelism
#   static    3 builds, each with CARGO_BUILD_JOBS=CAP
#   five      5 builds, each with CARGO_BUILD_JOBS=CAP
#   mismatch  1 build alone with CARGO_BUILD_JOBS=CAP
#   sched     3 builds as children of one `spike-jobserver pool`

# spike_arm_cmd WORKLOAD
# Prints the build command. `hog` is a test workload, not a build: it allocates 64 MiB per step, writes it, and loops
# until the kernel kills it. It proves the kill path in seconds. Every `hog` row says workload=hog.
spike_arm_cmd() {
  case ${1:-} in
    hog)
      printf '%s\n' "python3 -c 'import itertools, time; b = []; [(b.append(bytes([1]) * 67108864), time.sleep(0.05)) for _ in itertools.count()]'"
      ;;
    *) spike_workload_cmd "${1:-}" ;;
  esac
}

# spike_static_cap LIMIT RESERVE PEAK
# Prints `cap numerator denominator note` (D-13). The cap is (LIMIT - RESERVE) / (3 x PEAK) by integer division, and
# at least 1. PEAK is per_job_peak_bytes, the max RSS of one rustc job: a token is one rustc job, so that is the
# cost of one job (the person's choice). It is not the memory.peak of a build.
# note: computed_1 when the formula gives exactly 1, clamped_to_1 when it gives 0 or less, else ok.
spike_static_cap() {
  case $3 in
    '' | *[!0-9]* | 0)
      printf 'spike: spike_static_cap: PEAK is a positive integer, not %s\n' "$3" >&2
      return 1
      ;;
  esac
  _ssc_num=$(($1 - $2))
  _ssc_den=$((3 * $3))
  _ssc_cap=$((_ssc_num / _ssc_den))
  if [ "$_ssc_cap" -lt 1 ]; then
    _ssc_cap=1
    _ssc_note=clamped_to_1
  elif [ "$_ssc_cap" -eq 1 ]; then
    _ssc_note=computed_1
  else
    _ssc_note=ok
  fi
  printf '%s %s %s %s\n' "$_ssc_cap" "$_ssc_num" "$_ssc_den" "$_ssc_note"
}

# spike_pool_capacity LIMIT RESERVE PEAK LIVE
# Prints max(0, (LIMIT - RESERVE) / PEAK - LIVE) by integer division. PEAK is the same max RSS as in
# spike_static_cap. LIVE is the number of builds that already hold one implicit slot each.
spike_pool_capacity() {
  case $3 in
    '' | *[!0-9]* | 0)
      printf 'spike: spike_pool_capacity: PEAK is a positive integer, not %s\n' "$3" >&2
      return 1
      ;;
  esac
  _spc_cap=$((($1 - $2) / $3 - $4))
  [ "$_spc_cap" -ge 0 ] || _spc_cap=0
  printf '%s\n' "$_spc_cap"
}

# The directory with the protocol.csv that names the winner: SPIKE_PROTO_DIR, else SPIKE_OUT.
spike__proto_dir() {
  printf '%s\n' "${SPIKE_PROTO_DIR:-${SPIKE_OUT:-.}}"
}

# spike_sched_var
# Prints `VAR SOURCE` for the sched arm. W is the variable of the winner row in the protocol dir, V is SPIKE_VAR.
# Exit 1 (return 1) with a message when the arm has no usable variable.
spike_sched_var() {
  _sv_dir=$(spike__proto_dir)
  _sv_w=
  if command -v spike_winner_var >/dev/null 2>&1; then
    _sv_w=$(spike_winner_var "$_sv_dir")
  elif [ -f "$_sv_dir/protocol.csv" ]; then
    # lib/rig.sh is not sourced: the same rule as spike_winner_var
    _sv_w=$(awk -F, '$1 == "winner" { print $2; exit }' "$_sv_dir/protocol.csv")
  fi
  _sv_v=${SPIKE_VAR:-}
  if [ "$_sv_w" = none ]; then
    printf 'spike: the winner row in %s is none; the sched arm has no variable (D-24)\n' "$_sv_dir" >&2
    return 1
  fi
  if [ -n "$_sv_w" ] && [ -n "$_sv_v" ] && [ "$_sv_w" != "$_sv_v" ]; then
    printf 'spike: SPIKE_VAR=%s but the winner row in %s says %s\n' "$_sv_v" "$_sv_dir" "$_sv_w" >&2
    return 1
  fi
  if [ -n "$_sv_w" ]; then
    printf '%s winner_row\n' "$_sv_w"
  elif [ -n "$_sv_v" ]; then
    printf '%s SPIKE_VAR\n' "$_sv_v"
  elif [ "${SPIKE_WORKLOAD:-}" = hog ]; then
    printf 'CARGO_MAKEFLAGS default_hog\n'
  else
    printf 'spike: no winner row in %s and SPIKE_VAR unset\n' "$_sv_dir" >&2
    return 1
  fi
}

# A field of a protocol.csv row: the second field of the row whose first field is KEY, else DEFAULT.
spike__proto_choice() {
  _pc_dir=$(spike__proto_dir)
  _pc_val=
  if [ -f "$_pc_dir/protocol.csv" ]; then
    _pc_val=$(awk -F, -v k="$1" '$1 == k { print $2; exit }' "$_pc_dir/protocol.csv")
  fi
  case $_pc_val in
    '' | none | na) _pc_val=$2 ;;
  esac
  printf '%s\n' "$_pc_val"
}

# spike_build_line RUN_ID I JOBS
# One shell line that runs build I: its own target directory, its own log outside the results, and CARGO_BUILD_JOBS
# when JOBS is not empty. The build command comes from $SPIKE_BUILD_CMD at run time, so quotes in it stay safe.
spike_build_line() {
  printf "cd '%s' && exec env CARGO_TARGET_DIR='%s'%s sh -c \"\$SPIKE_BUILD_CMD\" >'%s' 2>&1\n" \
    "$SPIKE_SRC" "$SPIKE_WORK/target-$1-b$2" "${3:+ CARGO_BUILD_JOBS=$3}" "$SPIKE_WORK/logs/$1-b$2.log"
}

# spike_arm_launch ARM RUN_ID CAP TOKENS
# Starts the builds of one arm in the background of the calling shell. It cannot print its result, because a command
# substitution would lose the background jobs. It sets:
#   SPIKE_ARM_PIDS   the process ids to wait for (the pool for sched)
#   SPIKE_ARM_NOTES  words for the notes column
# The caller exports SPIKE_BUILD_CMD first.
spike_arm_launch() {
  _al_arm=$1
  _al_id=$2
  _al_cap=$3
  _al_tokens=$4
  SPIKE_ARM_PIDS=
  SPIKE_ARM_NOTES=
  case $_al_arm in
    none)
      _al_n=3
      _al_jobs=
      ;;
    static)
      _al_n=3
      _al_jobs=$_al_cap
      ;;
    five)
      _al_n=5
      _al_jobs=$_al_cap
      ;;
    mismatch)
      _al_n=1
      _al_jobs=$_al_cap
      ;;
    sched)
      _al_n=3
      _al_jobs=
      ;;
    *)
      printf 'spike: spike_arm_launch: no arm %s\n' "$_al_arm" >&2
      return 1
      ;;
  esac
  mkdir -p "$SPIKE_WORK/logs"

  if [ "$_al_arm" = sched ]; then
    _al_sv=$(spike_sched_var) || return 1
    _al_var=${_al_sv%% *}
    _al_src=${_al_sv#* }
    _al_proof=$(spike__proto_choice proof_choice env+fd)
    _al_signal=$(spike__proto_choice signal_choice poll)
    _al_proof_note=
    if [ "$_al_proof" = cgroup ]; then
      # A cgroup proof starts each child in its own `systemd-run --user --scope`. That scope sits beside the limit
      # scope, not inside it, so the three builds would run outside MemoryMax (SPK-01 prohibition).
      _al_proof=env+fd
      _al_proof_note=' proof_note=cgroup_children_leave_the_limit_scope'
    fi
    [ -n "${SPIKE_RIG:-}" ] || {
      printf 'spike: SPIKE_RIG is not set; the heavy stage builds the rig before the scope\n' >&2
      return 1
    }
    _al_dir=$SPIKE_WORK/pool-dir-$_al_id
    rm -rf "${_al_dir:?}"
    _al_l1=$(spike_build_line "$_al_id" 1 '')
    _al_l2=$(spike_build_line "$_al_id" 2 '')
    _al_l3=$(spike_build_line "$_al_id" 3 '')
    setsid -w "$SPIKE_RIG" pool --tokens "$_al_tokens" --dir "$_al_dir" --var "$_al_var" --tick-ms 50 \
      --signal "$_al_signal" --proof "$_al_proof" --log "$SPIKE_WORK/pool-$_al_id.csv" \
      --child "$_al_l1" --child "$_al_l2" --child "$_al_l3" \
      >"$SPIKE_WORK/logs/$_al_id-pool.out" 2>&1 &
    SPIKE_ARM_PIDS=$!
    SPIKE_ARM_NOTES="var=$_al_var var_source=$_al_src proof=$_al_proof signal=$_al_signal$_al_proof_note"
    return 0
  fi

  _al_i=1
  while [ "$_al_i" -le "$_al_n" ]; do
    _al_line=$(spike_build_line "$_al_id" "$_al_i" "$_al_jobs")
    # `setsid -w` runs the build in a session of its own, so it has its own process group, and keeps its exit code.
    setsid -w sh -c "$_al_line" &
    SPIKE_ARM_PIDS="$SPIKE_ARM_PIDS $!"
    _al_i=$((_al_i + 1))
  done
}

# spike_descendants PID
# Prints every descendant of PID, one pid per line (not PID itself). It reads /proc/*/stat, so it needs no ps.
spike_descendants() {
  cat /proc/[0-9]*/stat 2>/dev/null | awk -v root="$1" '
    {
      pid = $1
      line = $0
      sub(/^.*\) /, "", line)
      split(line, f, " ")
      parent[pid] = f[2]
      all[++n] = pid
    }
    END {
      mark[root] = 1
      changed = 1
      while (changed) {
        changed = 0
        for (i = 1; i <= n; i++) {
          p = all[i]
          if (!(p in mark) && (parent[p] in mark)) {
            mark[p] = 1
            out[++m] = p
            changed = 1
          }
        }
      }
      for (i = 1; i <= m; i++) print out[i]
    }'
}

# spike_pid_alive PID: 0 while PID runs. A zombie that nobody has waited for counts as gone.
spike_pid_alive() {
  [ -r "/proc/$1/stat" ] || return 1
  _pa_line=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  _pa_rest=${_pa_line##*) }
  [ "${_pa_rest%% *}" != Z ]
}

# spike_arm_stop ARM
# Stops the builds of the arm after the first kill: TERM to every process of each build tree, KILL after 5 s. For
# sched the pool stays alive, so that it reclaims every token and writes its last log row. It stops only processes
# that descend from SPIKE_ARM_PIDS, which the caller started.
spike_arm_stop() {
  _as_all=
  for _as_p in $SPIKE_ARM_PIDS; do
    _as_all="$_as_all $(spike_descendants "$_as_p" | tr '\n' ' ')"
    [ "$1" = sched ] || _as_all="$_as_all $_as_p"
  done
  # shellcheck disable=SC2086
  [ -z "${_as_all# }" ] || kill -TERM $_as_all 2>/dev/null || true
  _as_t=0
  while [ "$_as_t" -lt 10 ]; do
    _as_live=
    for _as_p in $_as_all; do
      ! spike_pid_alive "$_as_p" || _as_live="$_as_live $_as_p"
    done
    [ -n "${_as_live# }" ] || return 0
    sleep 0.5
    _as_t=$((_as_t + 1))
  done
  _as_kill=
  for _as_p in $SPIKE_ARM_PIDS; do
    _as_kill="$_as_kill $(spike_descendants "$_as_p" | tr '\n' ' ')"
    [ "$1" = sched ] || _as_kill="$_as_kill $_as_p"
  done
  # shellcheck disable=SC2086
  [ -z "${_as_kill# }" ] || kill -KILL $_as_kill 2>/dev/null || true
}
