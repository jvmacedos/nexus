#!/bin/sh
# Token-bound cases of the protocol stage (SPK-03). stages/protocol.sh sources this file; do not run it. It defines
# functions only. The helpers (proto_bounded, proto_serve_start and the rest) are in protocol/common.sh.
#
# The fixture has 8 leaves. A leaf build script runs for 1 s, so the overlap of build-script runs is the number of
# job slots that cargo used. Each cargo run gets a fresh CARGO_TARGET_DIR under $SPIKE_WORK.
#
#   baseline  no jobserver, CARGO_BUILD_JOBS=8: the overlap must be at least 4, or the bounds below are vacuous
#   join      2 tokens, each variable: cargo joins with no warning and uses at most 3 slots
#   empty     0 tokens, each variable: exactly 1 slot, exit 0 (D-22)
#   tokens1   1 token, each variable: at most 2 slots
#   flags     1 token, `cargo build -j 8` and CARGO_BUILD_JOBS=8, each variable: at most 2 slots, so both flags lose
#   kill9     4 tokens, a holder takes 2 and gets kill -9: the server is 2 bytes short at drain

proto_case_baseline() {
  PROTO_CARGO_FLAGS=
  proto_cargo_run baseline CARGO_BUILD_JOBS=8
  _bl_result=pass
  _bl_notes='no jobserver variable'
  if [ "$PROTO_RC" -ne 0 ] || [ "$PROTO_OVERLAP" -lt 4 ]; then
    _bl_result=fail
    _bl_notes='baseline overlap too low: later rows are untestable'
    : >"$PROTO_DIR/baseline_low"
  fi
  proto_record baseline none CARGO_BUILD_JOBS=8 none "$PROTO_OVERLAP" '>=4' na "$PROTO_WARN" "$PROTO_RC" "$_bl_result" \
    "$_bl_notes"
}

proto_case_join() {
  PROTO_CARGO_FLAGS=
  PROTO_EXTRA_ENV=
  for _jn_var in $PROTO_VARS; do
    proto_bounded join "$_jn_var" 2 3 max none
  done
}

proto_case_empty() {
  PROTO_CARGO_FLAGS=
  PROTO_EXTRA_ENV=
  for _em_var in $PROTO_VARS; do
    proto_bounded empty "$_em_var" 0 1 exact none
  done
}

proto_case_tokens1() {
  PROTO_CARGO_FLAGS=
  PROTO_EXTRA_ENV=
  for _t1_var in $PROTO_VARS; do
    proto_bounded tokens1 "$_t1_var" 1 2 max none
  done
}

proto_case_flags() {
  for _fl_var in $PROTO_VARS; do
    PROTO_CARGO_FLAGS='-j 8'
    PROTO_EXTRA_ENV=
    proto_bounded flags "$_fl_var" 1 2 max '-j 8'
    PROTO_CARGO_FLAGS=
    PROTO_EXTRA_ENV=CARGO_BUILD_JOBS=8
    proto_bounded flags "$_fl_var" 1 2 max CARGO_BUILD_JOBS=8
  done
  PROTO_CARGO_FLAGS=
  PROTO_EXTRA_ENV=
}

# A holder that takes 2 of 4 tokens and dies by SIGKILL never returns them (SPK-03). The server counts what is left.
proto_case_kill9() {
  if ! proto_serve_start 4; then
    proto_serve_stop
    proto_record kill9 na none 4 na na na na na fail 'serve did not start'
    return 0
  fi
  if proto_hold_start 2; then
    _k9_held=yes
  else
    _k9_held=no
  fi
  kill -9 "$PROTO_HOLD_PID" 2>/dev/null || true
  _k9_rc=0
  wait "$PROTO_HOLD_PID" 2>/dev/null || _k9_rc=$?
  proto_untrack "$PROTO_HOLD_PID"
  proto_serve_stop
  _k9_result=fail
  if [ "$_k9_held" = yes ] && [ "$PROTO_SERVE_RC" -eq 0 ] && [ "$PROTO_RETURNED" = 2 ]; then
    _k9_result=pass
  fi
  _k9_lost=na
  [ "$PROTO_RETURNED" = na ] || _k9_lost=$((4 - PROTO_RETURNED))
  proto_record kill9 na none 4 na na na na "$PROTO_SERVE_RC" "$_k9_result" \
    "held=$_k9_held returned=$PROTO_RETURNED lost=$_k9_lost holder_exit=$_k9_rc"
}
