#!/bin/sh
# Helpers that the protocol cases share. stages/protocol.sh sources this file; do not run it. It defines functions
# only, and it sets nothing when sourced.
#
# The dispatcher sets RIG (the spike-jobserver binary), PROTO_DIR (scratch under $SPIKE_WORK, removed at exit),
# PROTO_VARS (the jobserver variables to try) and PROTO_HEADER (the protocol.csv header).
#
# One server at a time: the stdin of the running `serve` is held open on file descriptor 7. A case starts a server
# with proto_serve_start, may start holders, and ends with proto_serve_stop. Never call these helpers inside $(...),
# because they set variables for the caller.

# ---- facts and rows --------------------------------------------------------------------------------------------

# Sets PROTO_TOOLCHAIN (the toolchain that rust-toolchain.toml pins, found from the repository root, unless
# SPIKE_PROTO_TOOLCHAIN names one), PROTO_MAKE (the first line of `make --version`, or `absent`) and PROTO_CARGO. The
# cargo version is the one that runs the fixture.
proto_env_facts() {
  PROTO_TOOLCHAIN=${SPIKE_PROTO_TOOLCHAIN:-}
  if [ -z "$PROTO_TOOLCHAIN" ] && command -v rustup >/dev/null 2>&1; then
    PROTO_TOOLCHAIN=$( (cd "$SPIKE_SRC" && rustup show active-toolchain 2>/dev/null) | awk 'NR == 1 { print $1 }')
  fi
  PROTO_MAKE=$(make --version 2>/dev/null | awk 'NR == 1 { print }')
  [ -n "$PROTO_MAKE" ] || PROTO_MAKE=absent
  PROTO_CARGO=$( (cd "$PROTO_DIR" && env ${PROTO_TOOLCHAIN:+"RUSTUP_TOOLCHAIN=$PROTO_TOOLCHAIN"} cargo --version) |
    awk 'NR == 1 { print $2 }')
  [ -n "$PROTO_CARGO" ] || PROTO_CARGO=unknown
}

# proto_record SCENARIO VAR FLAGS TOKENS OVERLAP EXPECTED JOINED WARNING EXIT RESULT NOTES
# Appends one protocol.csv row. When the baseline row marked the bound vacuous, every later row becomes `untestable`.
proto_record() {
  _pr_result=${10}
  _pr_notes=$(printf '%s' "${11}" | tr ',\n' ';;')
  if [ "$1" != baseline ] && [ -f "$PROTO_DIR/baseline_low" ]; then
    _pr_result=untestable
    _pr_notes="baseline overlap too low; $_pr_notes"
  fi
  spike_csv_append "$SPIKE_OUT/protocol.csv" "$PROTO_HEADER" \
    "$1,$2,$3,$PROTO_MAKE,$4,$5,$6,$7,$8,$9,$_pr_result,$PROTO_CARGO,$_pr_notes"
}

# proto_forget CASE: drops the rows of CASE from protocol.csv, so a rerun replaces them. The header stays.
proto_forget() {
  [ -f "$SPIKE_OUT/protocol.csv" ] || return 0
  awk -F, -v c="$1" 'NR == 1 || $1 != c' "$SPIKE_OUT/protocol.csv" >"$SPIKE_OUT/protocol.csv.tmp"
  mv "$SPIKE_OUT/protocol.csv.tmp" "$SPIKE_OUT/protocol.csv"
}

# ---- processes -------------------------------------------------------------------------------------------------

# The dispatcher's cleanup trap kills every pid listed in $PROTO_DIR/pids.
proto_track() {
  printf '%s\n' "$1" >>"$PROTO_DIR/pids"
}

proto_untrack() {
  grep -vx "$1" "$PROTO_DIR/pids" >"$PROTO_DIR/pids.tmp" || true
  mv "$PROTO_DIR/pids.tmp" "$PROTO_DIR/pids"
}

# proto_wait_for FILE PATTERN: waits up to 10 s until FILE has a line that matches PATTERN (grep -E).
proto_wait_for() {
  _pw_i=0
  until grep -Eq "$2" "$1" 2>/dev/null; do
    _pw_i=$((_pw_i + 1))
    [ "$_pw_i" -le 100 ] || return 1
    sleep 0.1
  done
}

# proto_serve_start TOKENS
# Starts `serve` on a fresh fifo in its own directory, with its stdin on fd 7. Sets PROTO_FIFO, PROTO_SERVE_PID,
# PROTO_DIRMODE and PROTO_FIFOMODE (stat -c %a, read while serve runs). Returns 1 when serve does not say `ready`.
proto_serve_start() {
  PROTO_SEQ=$((${PROTO_SEQ:-0} + 1))
  _ps_dir=$PROTO_DIR/js$PROTO_SEQ
  PROTO_FIFO=$_ps_dir/fifo
  PROTO_SIN=$PROTO_DIR/sin$PROTO_SEQ
  PROTO_SOUT=$PROTO_DIR/sout$PROTO_SEQ
  mkfifo "$PROTO_SIN"
  # serve opens its stdin fifo for reading, which blocks until this shell opens the write end on fd 7.
  "$RIG" serve --fifo "$PROTO_FIFO" --tokens "$1" <"$PROTO_SIN" >"$PROTO_SOUT" 2>"$PROTO_SOUT.err" &
  PROTO_SERVE_PID=$!
  proto_track "$PROTO_SERVE_PID"
  exec 7>"$PROTO_SIN"
  if ! proto_wait_for "$PROTO_SOUT" '^ready$'; then
    spike_log "serve did not say ready: $(head -n 1 "$PROTO_SOUT.err" 2>/dev/null)"
    return 1
  fi
  PROTO_DIRMODE=$(stat -c %a "$_ps_dir")
  PROTO_FIFOMODE=$(stat -c %a "$PROTO_FIFO")
}

# proto_serve_stop
# Closes the stdin of serve, waits up to 10 s for it to exit, and sets PROTO_SERVE_RC and PROTO_RETURNED (the
# `returned=` count, or `na`).
proto_serve_stop() {
  exec 7>&-
  _pp_i=0
  while kill -0 "$PROTO_SERVE_PID" 2>/dev/null; do
    _pp_i=$((_pp_i + 1))
    if [ "$_pp_i" -gt 100 ]; then
      kill -9 "$PROTO_SERVE_PID" 2>/dev/null || true
      break
    fi
    sleep 0.1
  done
  PROTO_SERVE_RC=0
  wait "$PROTO_SERVE_PID" || PROTO_SERVE_RC=$?
  proto_untrack "$PROTO_SERVE_PID"
  PROTO_RETURNED=$(sed -n 's/^returned=\([0-9][0-9]*\) .*/\1/p' "$PROTO_SOUT")
  [ -n "$PROTO_RETURNED" ] || PROTO_RETURNED=na
}

# proto_hold_start K: starts `hold --take K` on the running server's fifo and waits until it says `held`. Sets
# PROTO_HOLD_PID. It does not inherit fd 7, so it cannot keep the stdin of serve open.
proto_hold_start() {
  _ph_out=$PROTO_DIR/hold$PROTO_SEQ.out
  "$RIG" hold --fifo "$PROTO_FIFO" --take "$1" >"$_ph_out" 2>&1 7>&- &
  PROTO_HOLD_PID=$!
  proto_track "$PROTO_HOLD_PID"
  proto_wait_for "$_ph_out" '^held '
}

# ---- cargo runs ------------------------------------------------------------------------------------------------

# Writes the 8-leaf fixture once per stage run. It sets PROTO_FIX.
proto_fixture_ready() {
  PROTO_FIX=$PROTO_DIR/fixture
  [ -d "$PROTO_FIX" ] || spike_fixture "$PROTO_FIX" 8
}

# proto_cargo_run TAG [NAME=VALUE]...
# Builds the fixture offline in a fresh CARGO_TARGET_DIR. It clears every jobserver variable and CARGO_BUILD_JOBS
# first, then sets the NAME=VALUE words, and adds the words of PROTO_CARGO_FLAGS to the cargo command line. It builds
# the 8-leaf fixture, or the workspace in PROTO_FIX_OVERRIDE when that is set. Sets
# PROTO_RC, PROTO_OVERLAP, PROTO_JOINED (yes or no) and PROTO_WARN (the first `failed to connect to jobserver` line,
# or `none`). The cargo log stays in $PROTO_DIR and goes with it: it holds absolute paths.
proto_cargo_run() {
  _pc_tag=$1
  shift
  if [ -n "${PROTO_FIX_OVERRIDE:-}" ]; then
    PROTO_FIX=$PROTO_FIX_OVERRIDE
  else
    proto_fixture_ready
  fi
  _pc_trace=$PROTO_DIR/trace-$_pc_tag
  _pc_target=$PROTO_DIR/target-$_pc_tag
  _pc_log=$PROTO_DIR/cargo-$_pc_tag.log
  : >"$_pc_trace"
  PROTO_RC=0
  # PROTO_CARGO_FLAGS is a list of simple words, so it is not quoted.
  # shellcheck disable=SC2086
  (cd "$PROTO_FIX" && env -u CARGO_MAKEFLAGS -u MAKEFLAGS -u MFLAGS -u CARGO_BUILD_JOBS \
    "SPIKE_TRACE=$_pc_trace" "CARGO_TARGET_DIR=$_pc_target" CARGO_TERM_COLOR=never \
    ${PROTO_TOOLCHAIN:+"RUSTUP_TOOLCHAIN=$PROTO_TOOLCHAIN"} "$@" \
    cargo build --offline ${PROTO_CARGO_FLAGS:-}) >"$_pc_log" 2>&1 7>&- 8>&- 9>&- || PROTO_RC=$?
  PROTO_WARN=$(grep -m 1 'failed to connect to jobserver' "$_pc_log" | tr ',' ';' | cut -c 1-160 || true)
  if [ -n "$PROTO_WARN" ]; then
    PROTO_JOINED=no
  else
    PROTO_JOINED=yes
    PROTO_WARN=none
  fi
  PROTO_OVERLAP=$(spike_overlap "$_pc_trace")
  rm -rf "${_pc_target:?}"
}

# proto_bounded SCENARIO VAR TOKENS MAX BOUND FLAGS_LABEL
# One row: a host-owned fifo jobserver with TOKENS bytes, the variable VAR pointed at it, and a fixture build.
# PROTO_CARGO_FLAGS and PROTO_EXTRA_ENV (one NAME=VALUE word) add cargo arguments and one environment variable.
# Pass: cargo joined with no warning, exited 0, the overlap is at least 1 and at most MAX (exactly MAX when BOUND is
# `exact`, else BOUND is `max`), serve returned every token, and the directory is 0700 and the fifo 0600 (T-01-04).
proto_bounded() {
  _pb_scen=$1
  _pb_var=$2
  _pb_tokens=$3
  _pb_max=$4
  _pb_exact=$5
  _pb_flags=$6
  if ! proto_serve_start "$_pb_tokens"; then
    proto_serve_stop
    proto_record "$_pb_scen" "$_pb_var" "$_pb_flags" "$_pb_tokens" na "$_pb_max" na na na fail 'serve did not start'
    return 0
  fi
  proto_cargo_run "$_pb_scen-$_pb_var-$PROTO_SEQ" "$_pb_var=-j --jobserver-auth=fifo:$PROTO_FIFO" \
    ${PROTO_EXTRA_ENV:+"$PROTO_EXTRA_ENV"}
  proto_serve_stop
  _pb_ok=yes
  [ "$PROTO_JOINED" = yes ] || _pb_ok=no
  [ "$PROTO_RC" -eq 0 ] || _pb_ok=no
  [ "$PROTO_SERVE_RC" -eq 0 ] || _pb_ok=no
  [ "$PROTO_RETURNED" = "$_pb_tokens" ] || _pb_ok=no
  [ "$PROTO_DIRMODE/$PROTO_FIFOMODE" = 700/600 ] || _pb_ok=no
  [ "$PROTO_OVERLAP" -ge 1 ] || _pb_ok=no
  if [ "$_pb_exact" = exact ]; then
    [ "$PROTO_OVERLAP" -eq "$_pb_max" ] || _pb_ok=no
  else
    [ "$PROTO_OVERLAP" -le "$_pb_max" ] || _pb_ok=no
  fi
  _pb_result=fail
  [ "$_pb_ok" = yes ] && _pb_result=pass
  proto_record "$_pb_scen" "$_pb_var" "$_pb_flags" "$_pb_tokens" "$PROTO_OVERLAP" "$_pb_max" "$PROTO_JOINED" \
    "$PROTO_WARN" "$PROTO_RC" "$_pb_result" \
    "returned=$PROTO_RETURNED $_pb_exact bound serve_exit=$PROTO_SERVE_RC modes=$PROTO_DIRMODE/$PROTO_FIFOMODE"
}
