#!/bin/sh
# Child-fifo cases of the protocol stage (SPK-03, D-18 to D-20). stages/protocol.sh sources this file; do not run it.
# It defines functions only. The helpers (proto_serve_start, proto_record and the rest) are in protocol/common.sh.
#
#   proofs              the four death proofs against five kinds of child; writes the sidecar proofs.csv and the
#                       protocol.csv row proof_choice
#   signal              poll against FIONREAD on a child fifo before and after a holder dies; writes the sidecar
#                       fifo_signal.csv and the protocol.csv row signal_choice
#   cgroup_per_session  what one cgroup per session would change (a reading of the code, not a measurement)
#   pool                two fixture builds on one lender, each on its own child fifo, with every token reclaimed
#
# The rig prints CSV rows on stdout. A case writes them into $SPIKE_OUT through spike_sanitize, so a fifo path under
# the home directory never reaches a result file.

# The proofs that proofs.csv compares, in the order that breaks a tie.
CH_PROOFS='pgrp env fd cgroup env+fd'

# ---- proofs ----------------------------------------------------------------------------------------------------

# ch_child_script FILE: writes the script that every proofs case runs as its child. It gets the fifo, the info file,
# the leftover file and the case name. It opens fd 3 on the fifo, writes `pid pgid cgroup` to the info file, then acts
# out the case. A leftover writes its own pid to the leftover file.
ch_child_script() {
  cat >"$1" <<'CHILD'
fifo=$1
info=$2
left=$3
kind=$4
exec 3<>"$fifo"
pg=$(ps -o pgid= -p "$$" | tr -d ' ')
cg=$(cut -d: -f3 /proc/$$/cgroup)
printf '%s %s %s\n' "$$" "$pg" "$cg" >"$info.tmp"
mv "$info.tmp" "$info"
wait_left() {
  i=0
  while [ ! -s "$left" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
  done
}
case $kind in
  clean) exit 0 ;;
  kill9) exec sleep 60 ;;
  setsid_env)
    # keeps the variable, closes the fd
    setsid sh -c 'echo $$ >>"$1"; exec 3>&-; exec sleep 30' sh "$left" &
    wait_left
    exit 0
    ;;
  setsid_fd)
    # keeps the fd, drops the variable
    setsid env -i sh -c 'echo $$ >>"$1"; exec sleep 30' sh "$left" &
    wait_left
    exit 0
    ;;
  double_fork)
    # a grandchild in a process group of its own, with the variable and the fd
    python3 -I -c 'import os, sys, time; os.setpgid(0, 0); open(sys.argv[1], "a").write("%d\n" % os.getpid()); time.sleep(30)' "$left" &
    wait_left
    exit 0
    ;;
esac
CHILD
}

# ch_proof_fail CASE NOTES: one failed proofs row in protocol.csv, for a case that could not run.
ch_proof_fail() {
  proto_record proofs "$1" none na na na na na na fail "$2"
}

# ch_proof_one CASE: runs one child, finds the truth, runs the four proofs and appends the rows to proofs.csv.
# CASE is clean, kill9, setsid_env, setsid_fd or double_fork. The truth is `alive` when a leftover answers kill -0.
ch_proof_one() {
  _cp_case=$1
  if ! proto_serve_start 4; then
    proto_serve_stop
    ch_proof_fail "$_cp_case" 'serve did not start'
    return 0
  fi
  _cp_info=$PROTO_DIR/proof-$_cp_case.info
  _cp_left=$PROTO_DIR/proof-$_cp_case.left
  : >"$_cp_left"
  rm -f "$_cp_info"
  _cp_var=${PROTO_VARS%% *}
  _cp_ts=$(date -u +%Y%m%dT%H%M%SZ)

  # The child runs through env (the variable on the fifo), setsid -w (a process group of its own), and in systemd
  # mode inside its own scope, so that proof (d) has a cgroup that holds this child and nothing else.
  set -- setsid -w sh "$PROTO_DIR/proof-child.sh" "$PROTO_FIFO" "$_cp_info" "$_cp_left" "$_cp_case"
  set -- env "$_cp_var=-j --jobserver-auth=fifo:$PROTO_FIFO" "$@"
  if [ "${SPIKE_SCOPE_MODE:-}" = systemd ]; then
    set -- systemd-run --user --scope -q "--unit=spike-child-$_cp_case-$_cp_ts" -- "$@"
  fi
  "$@" </dev/null >"$PROTO_DIR/proof-$_cp_case.out" 2>&1 7>&- 8>&- 9>&- &
  _cp_job=$!
  proto_track "$_cp_job"
  _cp_pid=
  _cp_pgid=
  _cp_cg=
  if proto_wait_for "$_cp_info" '^[0-9]'; then
    read -r _cp_pid _cp_pgid _cp_cg <"$_cp_info"
    proto_track "$_cp_pid"
  fi
  if [ -z "$_cp_pid" ]; then
    kill -9 "$_cp_job" 2>/dev/null || true
    proto_untrack "$_cp_job"
    proto_serve_stop
    ch_proof_fail "$_cp_case" 'the child did not start'
    return 0
  fi
  if [ "$_cp_case" = kill9 ]; then
    kill -9 "$_cp_pid" 2>/dev/null || true
  fi
  wait "$_cp_job" 2>/dev/null || true
  proto_untrack "$_cp_job"

  _cp_lpids=$(cat "$_cp_left")
  _cp_truth=dead
  for _cp_p in $_cp_lpids; do
    proto_track "$_cp_p"
    if kill -0 "$_cp_p" 2>/dev/null; then
      _cp_truth=alive
    fi
  done
  _cp_ok=yes
  case $_cp_case in
    setsid_env | setsid_fd | double_fork)
      [ -n "$_cp_lpids" ] || _cp_ok=no
      [ "$_cp_truth" = alive ] || _cp_ok=no
      ;;
  esac

  # Proof (d) needs a cgroup that is the child's own: a scope named for this case.
  _cp_cgdir=
  if [ "${SPIKE_SCOPE_MODE:-}" = systemd ]; then
    case $_cp_cg in
      *"spike-child-$_cp_case-"*) _cp_cgdir=/sys/fs/cgroup$_cp_cg ;;
    esac
  fi

  if [ "$_cp_ok" = yes ]; then
    _cp_rc=0
    "$RIG" proof --fifo "$PROTO_FIFO" --pgid "$_cp_pgid" ${_cp_cgdir:+--cgroup "$_cp_cgdir"} \
      --ignore "$PROTO_SERVE_PID" --reps 5 >"$PROTO_DIR/proof.out" 2>"$PROTO_DIR/proof.err" 7>&- || _cp_rc=$?
    if [ "$_cp_rc" -ne 0 ]; then
      ch_proof_fail "$_cp_case" "proof exited $_cp_rc: $(head -n 1 "$PROTO_DIR/proof.err")"
    else
      awk -F, -v c="$_cp_case" -v truth="$_cp_truth" '
        function emit(p, v, ms, ps, sk,   ok) {
          ok = (v == "untestable") ? "na" : (v == truth ? "yes" : "no")
          printf "%s,%s,%s,%s,%s,%s,%s,%s\n", c, p, v, truth, ok, ms, ps, sk
        }
        { v[$1] = $2; ms[$1] = $3; ps[$1] = $4; sk[$1] = $5 }
        END {
          emit("pgrp", v["pgrp"], ms["pgrp"], ps["pgrp"], sk["pgrp"])
          emit("env", v["env"], ms["env"], ps["env"], sk["env"])
          emit("fd", v["fd"], ms["fd"], ps["fd"], sk["fd"])
          emit("cgroup", v["cgroup"], ms["cgroup"], ps["cgroup"], sk["cgroup"])
          both = (v["env"] == "alive" || v["fd"] == "alive") ? "alive" : "dead"
          emit("env+fd", both, sprintf("%.2f", ms["env"] + ms["fd"]), ps["env"], sk["env"])
        }' "$PROTO_DIR/proof.out" | spike_sanitize >>"$SPIKE_OUT/proofs.csv"
    fi
  else
    ch_proof_fail "$_cp_case" "leftover missing: truth $_cp_truth, pids '$_cp_lpids'"
  fi

  for _cp_p in $_cp_lpids; do
    kill -9 "$_cp_p" 2>/dev/null || true
    proto_untrack "$_cp_p"
  done
  kill -9 "$_cp_pid" 2>/dev/null || true
  proto_untrack "$_cp_pid"
  proto_serve_stop
}

# ch_proof_stat PROOF: prints `ok MEDIAN_MS`, `wrong`, `untestable`, `incomplete` or `absent` for one proof in
# proofs.csv. A proof is ok when it is right in all five cases. The median is the median of the five scan times.
ch_proof_stat() {
  awk -F, -v p="$1" '
    NR > 1 && $2 == p { n++; if ($5 == "no") bad++; else if ($5 == "na") na++; ms[n] = $6 + 0 }
    END {
      if (n == 0) { print "absent"; exit }
      if (bad > 0) { print "wrong"; exit }
      if (na > 0) { print "untestable"; exit }
      if (n < 5) { print "incomplete"; exit }
      for (i = 2; i <= n; i++) {
        x = ms[i]; j = i - 1
        while (j >= 1 && ms[j] > x) { ms[j + 1] = ms[j]; j-- }
        ms[j + 1] = x
      }
      printf "ok %.2f\n", ms[int((n + 1) / 2)]
    }' "$SPIKE_OUT/proofs.csv"
}

proto_case_proofs() {
  proto_forget proof_choice
  printf 'case,proof,verdict,truth,correct,scan_ms,procs_scanned,skipped\n' >"$SPIKE_OUT/proofs.csv"
  ch_child_script "$PROTO_DIR/proof-child.sh"
  for _pc_case in clean kill9 setsid_env setsid_fd double_fork; do
    ch_proof_one "$_pc_case"
  done

  # The choice: the lowest median scan time among the proofs that are right in every case. A slow proof still
  # qualifies (D-19). The strict `<` keeps the earlier proof of CH_PROOFS on a tie.
  _pc_best=none
  _pc_best_ms=
  _pc_notes=
  for _pc_proof in $CH_PROOFS; do
    _pc_stat=$(ch_proof_stat "$_pc_proof")
    _pc_notes="$_pc_notes $_pc_proof=${_pc_stat% *}"
    case $_pc_stat in
      ok*)
        _pc_ms=${_pc_stat#ok }
        _pc_notes="$_pc_notes($_pc_ms ms)"
        if [ "$_pc_best" = none ] || awk -v a="$_pc_ms" -v b="$_pc_best_ms" 'BEGIN { exit !(a + 0 < b + 0) }'; then
          _pc_best=$_pc_proof
          _pc_best_ms=$_pc_ms
        fi
        ;;
    esac
  done
  _pc_result=pass
  [ "$_pc_best" != none ] || _pc_result=fail
  proto_record proof_choice "$_pc_best" none na na na na na na "$_pc_result" \
    "sidecar=proofs.csv;$_pc_notes; scope_mode=${SPIKE_SCOPE_MODE:-unknown}"
}

# ---- demand signal ---------------------------------------------------------------------------------------------

# ch_signal_stat METHOD: ok when the method was correct in every non-latency row of fifo_signal.csv, else wrong.
ch_signal_stat() {
  awk -F, -v m="$1" '
    NR > 1 && $1 == m && $3 !~ /^latency_/ { n++; if ($6 != "yes") bad++ }
    END { print (n >= 10 && bad == 0) ? "ok" : "wrong" }' "$SPIKE_OUT/fifo_signal.csv"
}

# ch_signal_latency METHOD TICK: the median latency row of one method at one tick, in milliseconds.
ch_signal_latency() {
  awk -F, -v m="$1" -v c="latency_tick$2_median" '$1 == m && $3 == c { print $7; exit }' "$SPIKE_OUT/fifo_signal.csv"
}

proto_case_signal() {
  proto_forget signal_choice
  printf 'method,variant,case,expected,reported,correct,latency_ms\n' >"$SPIKE_OUT/fifo_signal.csv"
  _sg_rc=0
  "$RIG" signal --dir "$PROTO_DIR/signal" --reps 20 >"$PROTO_DIR/signal.out" 2>"$PROTO_DIR/signal.err" 7>&- || _sg_rc=$?
  if [ "$_sg_rc" -ne 0 ]; then
    proto_record signal_choice none none na na na na na "$_sg_rc" fail "the rig failed: $(head -n 1 "$PROTO_DIR/signal.err")"
    return 0
  fi
  spike_sanitize <"$PROTO_DIR/signal.out" >>"$SPIKE_OUT/fifo_signal.csv"
  _sg_poll=$(ch_signal_stat poll)
  _sg_fion=$(ch_signal_stat fionread)
  # On a tie, poll wins: it needs no unsafe code.
  _sg_choice=none
  [ "$_sg_fion" = ok ] && _sg_choice=fionread
  [ "$_sg_poll" = ok ] && _sg_choice=poll
  _sg_result=pass
  [ "$_sg_choice" != none ] || _sg_result=fail
  proto_record signal_choice "$_sg_choice" none na na na na na 0 "$_sg_result" \
    "sidecar=fifo_signal.csv; poll=$_sg_poll fionread=$_sg_fion; median latency ms: poll 50ms tick $(ch_signal_latency poll 50), poll 1ms tick $(ch_signal_latency poll 1), fionread 50ms tick $(ch_signal_latency fionread 50), fionread 1ms tick $(ch_signal_latency fionread 1)"
}

# ---- one cgroup per session ------------------------------------------------------------------------------------

# The row reports what the code shows. It is not a measurement, and no cloud machine ran it.
proto_case_cgroup_per_session() {
  _cg_unit=crates/nexus-cloud/scripts/cloud-image-install.sh
  _cg_spawn=crates/nexus-workbench/src/lib.rs
  _cg_rules=docs/engineering/rules.md
  for _cg_f in "$_cg_unit" "$_cg_spawn" "$_cg_rules"; do
    if [ ! -f "$SPIKE_SRC/$_cg_f" ]; then
      proto_record cgroup_per_session na none na na na na na na untestable "$_cg_f is not in this checkout"
      return 0
    fi
  done
  _cg_service=$(grep -n '^\[Service\]' "$SPIKE_SRC/$_cg_unit" | head -n 1 | cut -d: -f1)
  _cg_delegate=$(grep -n 'Delegate=' "$SPIKE_SRC/$_cg_unit" | head -n 1 | cut -d: -f1)
  _cg_site=$(grep -n 'tied_spawn::spawn_tied(' "$SPIKE_SRC/$_cg_spawn" | head -n 1 | cut -d: -f1)
  _cg_list=$(grep -n 'Cloud session code follows a spec' "$SPIKE_SRC/$_cg_rules" | head -n 1 | cut -d: -f1)
  if [ -n "$_cg_delegate" ]; then
    _cg_fact="the nexus-host unit has Delegate= at $_cg_unit:$_cg_delegate"
  else
    _cg_fact="the nexus-host unit has no Delegate= line ($_cg_unit:$_cg_service is its [Service] section)"
  fi
  proto_record cgroup_per_session na none na na na na na na info \
    "$_cg_fact. One cgroup per session made by the host itself needs Delegate=yes in that unit. That unit is a protected path: the cloud list at $_cg_rules:$_cg_list names crates/nexus-cloud. The other way is a systemd-run --user --scope wrapper at the session spawn site $_cg_spawn:$_cg_site (tied_spawn::spawn_tied). The protected list does not name that file: it names crates/nexus-workbench/src/cloud_agent/ only. This row is read from the code and not measured. Whether the user manager is reachable from the unit on a cloud machine is not checked."
}

# ---- pool ------------------------------------------------------------------------------------------------------

# ch_choice_of SCENARIO: the `var` field of the first SCENARIO row in protocol.csv, or nothing.
ch_choice_of() {
  [ -f "$SPIKE_OUT/protocol.csv" ] || return 0
  awk -F, -v s="$1" '$1 == s { print $2; exit }' "$SPIKE_OUT/protocol.csv"
}

# Two fixture builds on one lender (the child-fifo proxy): `pool --tokens 2` with a fifo per build. It passes when both
# builds exit 0 with no jobserver warning, the merged overlap is at most 2 plus 2 live children, and the summary shows
# every token back: free=2, lent_total=0, quarantined=0.
proto_case_pool() {
  _pl_var=${PROTO_VARS%% *}
  _pl_proof=$(ch_choice_of proof_choice)
  case $_pl_proof in
    pgrp | env | fd | cgroup | env+fd) ;;
    *) _pl_proof=env+fd ;;
  esac
  if [ "$_pl_proof" = cgroup ] && [ "${SPIKE_SCOPE_MODE:-}" != systemd ]; then
    _pl_proof=env+fd
  fi
  _pl_signal=$(ch_choice_of signal_choice)
  case $_pl_signal in
    poll | fionread) ;;
    *) _pl_signal=poll ;;
  esac

  proto_fixture_ready
  # One lockfile before the builds, so that the two builds do not write it at the same time.
  (cd "$PROTO_FIX" && env ${PROTO_TOOLCHAIN:+"RUSTUP_TOOLCHAIN=$PROTO_TOOLCHAIN"} cargo generate-lockfile --offline) \
    >"$PROTO_DIR/pool-lock.log" 2>&1 7>&- || true

  _pl_ts=$(date -u +%Y%m%dT%H%M%SZ)
  _pl_log=$SPIKE_WORK/pool-$_pl_ts.csv
  _pl_i=1
  set --
  while [ "$_pl_i" -le 2 ]; do
    : >"$PROTO_DIR/pool-trace-$_pl_i"
    set -- "$@" --child "cd '$PROTO_FIX' && exec env SPIKE_TRACE='$PROTO_DIR/pool-trace-$_pl_i' CARGO_TARGET_DIR='$PROTO_DIR/pool-target-$_pl_i' CARGO_TERM_COLOR=never ${PROTO_TOOLCHAIN:+RUSTUP_TOOLCHAIN=$PROTO_TOOLCHAIN} cargo build --offline >'$PROTO_DIR/pool-cargo-$_pl_i.log' 2>&1"
    _pl_i=$((_pl_i + 1))
  done
  _pl_rc=0
  "$RIG" pool --tokens 2 --dir "$PROTO_DIR/pool" --var "$_pl_var" --tick-ms 50 --signal "$_pl_signal" \
    --proof "$_pl_proof" --log "$_pl_log" "$@" >"$PROTO_DIR/pool.out" 2>"$PROTO_DIR/pool.err" 7>&- || _pl_rc=$?
  [ ! -f "$_pl_log" ] || spike_sanitize <"$_pl_log" >"$SPIKE_OUT/pool-$_pl_ts.csv"
  rm -rf "$PROTO_DIR"/pool-target-1 "$PROTO_DIR"/pool-target-2

  _pl_summary=$(tail -n 1 "$PROTO_DIR/pool.out" 2>/dev/null || true)
  _pl_warn=$(grep -h -m 1 'failed to connect to jobserver' "$PROTO_DIR"/pool-cargo-*.log 2>/dev/null | head -n 1 | tr ',' ';' | cut -c 1-160 || true)
  _pl_joined=yes
  [ -z "$_pl_warn" ] || _pl_joined=no
  [ -n "$_pl_warn" ] || _pl_warn=none
  cat "$PROTO_DIR/pool-trace-1" "$PROTO_DIR/pool-trace-2" >"$PROTO_DIR/pool-trace-all"
  _pl_overlap=$(spike_overlap "$PROTO_DIR/pool-trace-all")
  _pl_ok=yes
  [ "$_pl_rc" -eq 0 ] || _pl_ok=no
  [ "$_pl_joined" = yes ] || _pl_ok=no
  [ "$_pl_overlap" -ge 1 ] && [ "$_pl_overlap" -le 4 ] || _pl_ok=no
  case $_pl_summary in
    *' free=2 lent_total=0 '*' quarantined=0') ;;
    *) _pl_ok=no ;;
  esac
  _pl_result=fail
  [ "$_pl_ok" = yes ] && _pl_result=pass
  proto_record pool "$_pl_var" none 2 "$_pl_overlap" 4 "$_pl_joined" "$_pl_warn" "$_pl_rc" "$_pl_result" \
    "$_pl_summary; proof=$_pl_proof signal=$_pl_signal; sidecar=pool-$_pl_ts.csv"
}
