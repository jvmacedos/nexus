#!/bin/sh
# Calibration stage: one measured build in a fresh scope with no memory limit (D-03), one row in calibrate.csv.
#
#   sh spike/run.sh calibrate        (SPIKE_WORKLOAD=host|test|more|smoke|cmd, default host)
#
# The outer part fetches the crates once (D-09), starts an empty target directory and launches the inside part in
# a new scope: `calibrate.sh --inside RUN_ID`. The inside part runs the build and reads the scope's own cgroup
# files before the payload exits, because the scope and its cgroup go away with its last process.
#
# Primary result file: calibrate.csv. Sidecars, found by the run_id of a row: trace-RUN_ID.csv (sampler.sh at 100 ms),
# peaks-RUN_ID.csv (max RSS per rustc call, rustc_peak.py) and cg-RUN_ID/ (cgroup snapshot).
#
# Three peaks, three names: memory_peak is the scope's memory.peak file (the SPK-02 figure); per_job_peak_bytes and
# link_peak_bytes are max RSS from wait4, and peak_basis says so.
#
# Build logs stay in $SPIKE_WORK/logs: cargo prints absolute paths that hold the home directory.
set -eu

here="$(cd "$(dirname "$0")/.." && pwd)"
self="$here/stages/calibrate.sh"
. "$here/lib/common.sh"

HEADER='run_id,workload,cpus,jobs_env,wall_s,exit,oom_kill,memory_peak,memory_max,anon_max_sampled,per_job_peak_bytes,link_peak_bytes,scope_mode,command,peak_basis'

# A three-crate workspace with no dependencies: a build that takes a second, to prove the scope path.
smoke_workspace() {
  _w=$SPIKE_WORK/smoke
  rm -rf "${SPIKE_WORK:?}/smoke"
  mkdir -p "$_w/a/src" "$_w/b/src" "$_w/c/src"
  printf '[workspace]\nmembers = ["a", "b", "c"]\nresolver = "2"\n' >"$_w/Cargo.toml"
  for _c in a b c; do
    printf '[package]\nname = "smoke-%s"\nversion = "0.0.0"\nedition = "2021"\n' "$_c" >"$_w/$_c/Cargo.toml"
    printf 'pub fn value() -> u64 {\n    (1..=1000u64).sum()\n}\n' >"$_w/$_c/src/lib.rs"
  done
}

# Once per SPIKE_WORK and Cargo.lock: download the locked crates, outside any timing (D-09).
fetch_once() {
  [ -f "$SPIKE_SRC/Cargo.lock" ] || return 0
  _sum=$(sha256sum "$SPIKE_SRC/Cargo.lock" | cut -d ' ' -f 1)
  _marker=$SPIKE_WORK/.fetched-$_sum
  [ -f "$_marker" ] && return 0
  spike_log 'cargo fetch --locked, outside any timing'
  (cd "$SPIKE_SRC" && cargo fetch --locked --manifest-path "$SPIKE_SRC/Cargo.toml") ||
    spike_die 'cargo fetch --locked failed'
  : >"$_marker"
}

outer() {
  command -v cargo >/dev/null 2>&1 || spike_die 'cargo not found'
  SPIKE_WORKLOAD="${SPIKE_WORKLOAD:-host}"
  export SPIKE_WORKLOAD
  spike_workload_cmd "$SPIKE_WORKLOAD" >/dev/null
  mkdir -p "$SPIKE_WORK/logs"
  if [ "$SPIKE_WORKLOAD" = smoke ]; then
    smoke_workspace
  else
    fetch_once
    # rust-toolchain.toml: let rustup install the pinned toolchain now, not inside the timed build.
    (cd "$SPIKE_SRC" && cargo --version >/dev/null) || spike_die 'cargo does not start in the source tree'
  fi
  RUN_ID="cal-$SPIKE_WORKLOAD-$(date -u +%Y%m%dT%H%M%SZ)"
  rm -rf "${SPIKE_WORK:?}/target-$RUN_ID"
  mkdir -p "$SPIKE_WORK/target-$RUN_ID"
  spike_log "calibrate $RUN_ID: $(spike_workload_cmd "$SPIKE_WORKLOAD")"
  _rc=0
  spike_scope measure "$RUN_ID" sh "$self" --inside "$RUN_ID" || _rc=$?
  exit "$_rc"
}

inside() {
  RUN_ID=$1
  _cmd=$(spike_workload_cmd "$SPIKE_WORKLOAD")
  _dir=$SPIKE_SRC
  [ "$SPIKE_WORKLOAD" = smoke ] && _dir=$SPIKE_WORK/smoke
  CARGO_TARGET_DIR=$SPIKE_WORK/target-$RUN_ID
  export CARGO_TARGET_DIR
  _cg=$(spike_cg_self)
  _log=$SPIKE_WORK/logs/$RUN_ID.log

  # Sidecars of the calibrate row, named by its run_id: the 100 ms trace and the max RSS of each rustc call.
  _trace=$SPIKE_OUT/trace-$RUN_ID.csv
  _peaks=$SPIKE_OUT/peaks-$RUN_ID.csv
  sh "$here/sampler.sh" "$_cg" "$_trace" &
  _sampler=$!
  if command -v python3 >/dev/null 2>&1; then
    printf '%s\n' 't_start,t_end,crate_name,crate_type,max_rss_kib,exit' >"$_peaks"
    RUSTC_WRAPPER=$here/rustc_peak.py
    SPIKE_PEAKS=$_peaks
    export RUSTC_WRAPPER SPIKE_PEAKS
  else
    spike_log 'python3 absent; per-job peak not measured'
  fi

  _t0=$(spike_now)
  _rc=0
  (cd "$_dir" && sh -c "$_cmd") >"$_log" 2>&1 || _rc=$?
  _t1=$(spike_now)

  kill -TERM "$_sampler" 2>/dev/null || true
  wait "$_sampler" 2>/dev/null || true

  # Before the payload exits: the scope's cgroup is gone afterwards.
  _snap=$SPIKE_OUT/cg-$RUN_ID
  spike_snapshot_cg "$_cg" "$_snap"
  # The same `oom_kill <n>` line that oom_kills_in in crates/nexus-host/src/cloud.rs parses.
  _oom=$(awk '$1 == "oom_kill" { print $2; found = 1 } END { if (!found) print "absent" }' "$_snap/memory.events")
  read -r _peak <"$_snap/memory.peak"
  read -r _max <"$_snap/memory.max"
  _wall=$(awk -v a="$_t0" -v b="$_t1" 'BEGIN { printf "%.2f", b - a }')
  _cpus=$(nproc)
  _jobs=${CARGO_BUILD_JOBS:-unset}
  _command=$(printf '%s' "$_cmd" | tr ',' ' ')

  # The largest sampled anon (sampled max, 100 ms; anon has no kernel high-water mark).
  _anon=$(awk -F, 'NR > 1 && $3 + 0 > m { m = $3 + 0 } END { if (m > 0) printf "%.0f", m; else printf "na" }' "$_trace")
  # The per-job cost: the largest max RSS of one rustc job that is not a bin unit (wait4, not memory.peak).
  # The link-step peak: the same maximum over bin units (thin LTO and the link), kept apart (D-15).
  _perjob=na
  _link=na
  if [ -f "$_peaks" ]; then
    _perjob=$(awk -F, 'NR > 1 && $3 != "-" && $4 !~ /(^|\+)bin(\+|$)/ && $5 + 0 > m { m = $5 + 0 }
      END { if (m > 0) printf "%.0f", m * 1024; else printf "na" }' "$_peaks")
    _link=$(awk -F, 'NR > 1 && $3 != "-" && $4 ~ /(^|\+)bin(\+|$)/ && $5 + 0 > m { m = $5 + 0 }
      END { if (m > 0) printf "%.0f", m * 1024; else printf "na" }' "$_peaks")
  fi

  spike_csv_append "$SPIKE_OUT/calibrate.csv" "$HEADER" \
    "$RUN_ID,$SPIKE_WORKLOAD,$_cpus,$_jobs,$_wall,$_rc,$_oom,$_peak,$_max,$_anon,$_perjob,$_link,$SPIKE_SCOPE_MODE,$_command,max_rss"
  exit "$_rc"
}

if [ "${1:-}" = --inside ]; then
  inside "${2:?usage: calibrate.sh --inside RUN_ID}"
else
  outer
fi
