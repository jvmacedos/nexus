#!/bin/sh
# Variable matrix cases of the protocol stage (SPK-03, SPK-04, D-17). stages/protocol.sh sources this file; do not run
# it. It defines functions only. The helpers (proto_record, proto_cargo_run and the rest) are in protocol/common.sh.
#
#   matrix   seven variable sets, each with no flag, `-j 8` and CARGO_BUILD_JOBS=8 (21 `matrix` rows), then the
#            `matrix_make` rows per set (m1: make -j4; m2: a build script that runs make -j4; m3: plain make, an
#            addition to the plan), then the `winner` row, which reads m1 and m2 only
#   confirm  the cloud case, run only when --cases names it: one --vars value, its two `matrix_make` rows and the
#            `winner` row for that variable. It reads the join, empty and flags rows of the same protocol.csv, so run
#            it after them.
#
# The variable sets. A combined set points each variable at its own fifo with a different token count, so the overlap
# shows which variable cargo used. The crate hypothesis (a hypothesis, not a result): cargo reads the first set
# variable in the order CARGO_MAKEFLAGS, MAKEFLAGS, MFLAGS and does not fall back when that one holds no jobserver.
#
#   1  CARGO_MAKEFLAGS alone (2 tokens)        5  all three (0, 3 and 6 tokens)
#   2  MAKEFLAGS alone (2 tokens)              6  CARGO_MAKEFLAGS (6 tokens) with MAKEFLAGS=-k (no jobserver-auth)
#   3  MFLAGS alone (2 tokens)                 7  an empty CARGO_MAKEFLAGS with MAKEFLAGS (6 tokens)
#   4  CARGO_MAKEFLAGS (0) and MAKEFLAGS (3)
#
# A matrix row records what cargo did: `used=` names the variable whose token count plus the implicit token equals
# the overlap, `order=match` says the hypothesis held. The row result is `pass` when the build and every server
# ended cleanly. A row that differs from the hypothesis is still a result.

# ---- several servers at once -----------------------------------------------------------------------------------

# mx_serve_start SLOT TOKENS: starts `serve` on a fresh fifo, with its stdin on fd 7, 8 or 9 for SLOT 1, 2 or 3.
# The slot file holds `pid fifo out tokens`. Returns 1 when serve does not say `ready`.
mx_serve_start() {
  _ms_slot=$1
  PROTO_SEQ=$((${PROTO_SEQ:-0} + 1))
  _ms_dir=$PROTO_DIR/mx$PROTO_SEQ
  _ms_fifo=$_ms_dir/fifo
  _ms_sin=$PROTO_DIR/msin$PROTO_SEQ
  _ms_out=$PROTO_DIR/msout$PROTO_SEQ
  mkfifo "$_ms_sin"
  # The other slots' stdin descriptors must not leak into this serve, or those servers never see EOF.
  "$RIG" serve --fifo "$_ms_fifo" --tokens "$2" <"$_ms_sin" >"$_ms_out" 2>"$_ms_out.err" 7>&- 8>&- 9>&- &
  _ms_pid=$!
  proto_track "$_ms_pid"
  case $_ms_slot in
    1) exec 7>"$_ms_sin" ;;
    2) exec 8>"$_ms_sin" ;;
    3) exec 9>"$_ms_sin" ;;
    *) spike_die "mx_serve_start: no slot $_ms_slot" ;;
  esac
  printf '%s %s %s %s\n' "$_ms_pid" "$_ms_fifo" "$_ms_out" "$2" >"$PROTO_DIR/mxslot-$_ms_slot"
  proto_wait_for "$_ms_out" '^ready$'
}

# mx_serve_stop SLOT: closes the stdin of that serve, waits up to 10 s, and sets MX_ONE_RETURNED and MX_ONE_TOKENS.
mx_serve_stop() {
  read -r _mp_pid _mp_fifo _mp_out _mp_tok <"$PROTO_DIR/mxslot-$1"
  case $1 in
    1) exec 7>&- ;;
    2) exec 8>&- ;;
    3) exec 9>&- ;;
  esac
  _mp_i=0
  while kill -0 "$_mp_pid" 2>/dev/null; do
    _mp_i=$((_mp_i + 1))
    if [ "$_mp_i" -gt 100 ]; then
      kill -9 "$_mp_pid" 2>/dev/null || true
      break
    fi
    sleep 0.1
  done
  wait "$_mp_pid" 2>/dev/null || true
  proto_untrack "$_mp_pid"
  MX_ONE_RETURNED=$(sed -n 's/^returned=\([0-9][0-9]*\) .*/\1/p' "$_mp_out")
  [ -n "$MX_ONE_RETURNED" ] || MX_ONE_RETURNED=na
  MX_ONE_TOKENS=$_mp_tok
}

# mx_up WORD...: starts one server for each `VAR:N` word and keeps `VAR=VALUE` words as they are. Sets MX_W1 to MX_W3
# (the environment words for the build), MX_NS (servers), MX_TOK (the token counts, for example 0/3/6), MX_CANDS (the
# `VAR:N` words) and MX_OK. Call mx_down afterwards, also when MX_OK is `no`.
mx_up() {
  MX_NS=0
  MX_NW=0
  MX_TOK=
  MX_CANDS=
  MX_W1=
  MX_W2=
  MX_W3=
  MX_OK=yes
  for _mu_w in "$@"; do
    case $_mu_w in
      *=*) _mu_word=$_mu_w ;;
      *)
        _mu_var=${_mu_w%%:*}
        _mu_n=${_mu_w#*:}
        MX_NS=$((MX_NS + 1))
        if ! mx_serve_start "$MX_NS" "$_mu_n"; then
          MX_OK=no
          return 0
        fi
        read -r _mu_pid _mu_fifo _mu_out _mu_tok <"$PROTO_DIR/mxslot-$MX_NS"
        _mu_word="$_mu_var=-j --jobserver-auth=fifo:$_mu_fifo"
        MX_CANDS="$MX_CANDS $_mu_var:$_mu_n"
        MX_TOK=${MX_TOK:+$MX_TOK/}$_mu_n
        ;;
    esac
    MX_NW=$((MX_NW + 1))
    case $MX_NW in
      1) MX_W1=$_mu_word ;;
      2) MX_W2=$_mu_word ;;
      3) MX_W3=$_mu_word ;;
    esac
  done
}

# mx_down: stops every server that mx_up started. Sets MX_RET (what each returned, for example 0/3/6) and MX_RET_OK
# (`yes` when every server got all its tokens back).
mx_down() {
  MX_RET=
  MX_RET_OK=yes
  _md_slot=1
  while [ "$_md_slot" -le "$MX_NS" ]; do
    mx_serve_stop "$_md_slot"
    MX_RET=${MX_RET:+$MX_RET/}$MX_ONE_RETURNED
    [ "$MX_ONE_RETURNED" = "$MX_ONE_TOKENS" ] || MX_RET_OK=no
    _md_slot=$((_md_slot + 1))
  done
  [ "$MX_NS" -gt 0 ] || MX_RET=na
}

# mx_hyp WORD...: sets MX_HYP to the variable that the crate order says cargo reads, or `none` when that variable
# holds no jobserver. MX_HYP_TOK is its token count.
mx_hyp() {
  MX_HYP=none
  MX_HYP_TOK=na
  for _mh_v in CARGO_MAKEFLAGS MAKEFLAGS MFLAGS; do
    for _mh_w in "$@"; do
      case $_mh_w in
        "$_mh_v":*)
          MX_HYP=$_mh_v
          MX_HYP_TOK=${_mh_w#*:}
          return 0
          ;;
        "$_mh_v"=*)
          return 0
          ;;
      esac
    done
  done
}

# mx_used OVERLAP DEFAULT: the variables whose token count plus one equals OVERLAP, joined with `|`. `none` joins them
# when OVERLAP equals the overlap of a build with no jobserver (DEFAULT), because both give the same count, and it
# stands alone when no variable fits.
mx_used() {
  _mu_found=
  for _mu_c in $MX_CANDS; do
    if [ "$((${_mu_c#*:} + 1))" -eq "$1" ]; then
      _mu_found=${_mu_found:+$_mu_found|}${_mu_c%%:*}
    fi
  done
  if [ -z "$_mu_found" ] || [ "$1" = "$2" ]; then
    _mu_found=${_mu_found:+$_mu_found|}none
  fi
  printf '%s\n' "$_mu_found"
}

# ---- make fixtures ---------------------------------------------------------------------------------------------

# mx_write_makefile DIR: four targets that each log start and end to $(SPIKE_TRACE) and sleep 1 s.
mx_write_makefile() {
  _mw_mf=$1/Makefile
  printf '.PHONY: all t1 t2 t3 t4\nall: t1 t2 t3 t4\n' >"$_mw_mf"
  for _mw_t in t1 t2 t3 t4; do
    printf '%s:\n' "$_mw_t" >>"$_mw_mf"
    printf '\t@echo start $$(date +%%s%%N) %s >> $(SPIKE_TRACE); sleep 1; echo end $$(date +%%s%%N) %s >> $(SPIKE_TRACE)\n' \
      "$_mw_t" "$_mw_t" >>"$_mw_mf"
  done
}

# mx_prepare: writes the Makefile (m1) and the crate whose build script runs make (m2), once per stage run. The build
# script writes make's exit code and stderr into the Makefile's directory, so the case can read them.
mx_prepare() {
  if [ -f "$PROTO_DIR/mkdir/Makefile" ]; then
    return 0
  fi
  mkdir -p "$PROTO_DIR/mkdir" "$PROTO_DIR/mkfix/src"
  mx_write_makefile "$PROTO_DIR/mkdir"
  printf '[package]\nname = "mkfix"\nversion = "0.0.0"\nedition = "2021"\nbuild = "build.rs"\n\n[workspace]\n' \
    >"$PROTO_DIR/mkfix/Cargo.toml"
  printf 'pub fn total() -> u64 {\n    0\n}\n' >"$PROTO_DIR/mkfix/src/lib.rs"
  cat >"$PROTO_DIR/mkfix/build.rs" <<'BUILD_RS'
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=SPIKE_MAKE_DIR");
    let dir = std::env::var("SPIKE_MAKE_DIR").expect("SPIKE_MAKE_DIR");
    let out = Command::new("make")
        .arg("--no-print-directory")
        .arg("-j4")
        .arg("-C")
        .arg(&dir)
        .output()
        .expect("run make");
    let code = out.status.code().unwrap_or(-1);
    std::fs::write(format!("{dir}/exit"), format!("{code}\n")).expect("write exit");
    std::fs::write(format!("{dir}/stderr"), &out.stderr).expect("write stderr");
}
BUILD_RS
}

# ---- matrix ----------------------------------------------------------------------------------------------------

# mx_defaults: sets MX_DEF0, the overlap of a build with no jobserver and no flag, and MX_DEF8, the overlap with
# CARGO_BUILD_JOBS=8 (the baseline row when it exists, else 8). A matrix row compares its overlap with these.
mx_defaults() {
  PROTO_CARGO_FLAGS=
  PROTO_FIX_OVERRIDE=
  proto_cargo_run matrix-default
  MX_DEF0=$PROTO_OVERLAP
  MX_DEF8=
  if [ -f "$SPIKE_OUT/protocol.csv" ]; then
    MX_DEF8=$(awk -F, '$1 == "baseline" && $6 ~ /^[0-9]+$/ { print $6; exit }' "$SPIKE_OUT/protocol.csv")
  fi
  [ -n "$MX_DEF8" ] || MX_DEF8=8
}

# mx_matrix_row LABEL MODE WORD...: one matrix row. MODE is none, `-j 8` or CARGO_BUILD_JOBS=8.
mx_matrix_row() {
  _mr_label=$1
  _mr_mode=$2
  shift 2
  mx_hyp "$@"
  mx_up "$@"
  if [ "$MX_OK" != yes ]; then
    mx_down
    proto_record matrix "$_mr_label" "$_mr_mode" "$MX_TOK" na na na na na fail 'serve did not start'
    return 0
  fi
  PROTO_CARGO_FLAGS=
  PROTO_FIX_OVERRIDE=
  _mr_extra=
  _mr_def=$MX_DEF0
  case $_mr_mode in
    '-j 8')
      PROTO_CARGO_FLAGS='-j 8'
      _mr_def=$MX_DEF8
      ;;
    CARGO_BUILD_JOBS=8)
      _mr_extra=CARGO_BUILD_JOBS=8
      _mr_def=$MX_DEF8
      ;;
  esac
  proto_cargo_run "matrix-$PROTO_SEQ" ${MX_W1:+"$MX_W1"} ${MX_W2:+"$MX_W2"} ${MX_W3:+"$MX_W3"} ${_mr_extra:+"$_mr_extra"}
  PROTO_CARGO_FLAGS=
  mx_down
  _mr_used=$(mx_used "$PROTO_OVERLAP" "$_mr_def")
  case "|$_mr_used|" in
    *"|$MX_HYP|"*) _mr_order=match ;;
    *) _mr_order=differs ;;
  esac
  _mr_exp=na
  [ "$MX_HYP" = none ] || _mr_exp=$((MX_HYP_TOK + 1))
  _mr_result=fail
  if [ "$PROTO_RC" -eq 0 ] && [ "$MX_RET_OK" = yes ]; then
    _mr_result=pass
  fi
  proto_record matrix "$_mr_label" "$_mr_mode" "$MX_TOK" "$PROTO_OVERLAP" "$_mr_exp" "$PROTO_JOINED" "$PROTO_WARN" \
    "$PROTO_RC" "$_mr_result" \
    "used=$_mr_used order=$_mr_order hypothesis=$MX_HYP returned=$MX_RET default_overlap=$_mr_def"
}

# mx_make_one KIND LABEL WORD...: one matrix_make row. m1 runs `make -j4` on the generated Makefile. m2 runs a fixture
# build whose build.rs runs `make -j4`. m3 runs plain `make` on the Makefile. The row's exit is make's exit code, and
# its notes hold the first stderr line.
mx_make_one() {
  _mo_kind=$1
  _mo_label=$2
  shift 2
  mx_up "$@"
  if [ "$MX_OK" != yes ]; then
    mx_down
    proto_record matrix_make "$_mo_label" "$_mo_kind" "$MX_TOK" na na na na na fail 'serve did not start'
    return 0
  fi
  _mo_joined=na
  _mo_warn=na
  _mo_note=
  _mo_rc=0
  case $_mo_kind in
    m1 | m3)
      _mo_trace=$PROTO_DIR/trace-$_mo_kind-$PROTO_SEQ
      : >"$_mo_trace"
      # m1 gives -j4 on the command line. m3 gives no -j, so make takes its job count from the jobserver variable.
      _mo_jobs=-j4
      [ "$_mo_kind" = m1 ] || _mo_jobs=
      env -u CARGO_MAKEFLAGS -u MAKEFLAGS -u MFLAGS "SPIKE_TRACE=$_mo_trace" \
        ${MX_W1:+"$MX_W1"} ${MX_W2:+"$MX_W2"} ${MX_W3:+"$MX_W3"} \
        make --no-print-directory ${_mo_jobs:+"$_mo_jobs"} -C "$PROTO_DIR/mkdir" \
        >"$PROTO_DIR/mk.out" 2>"$PROTO_DIR/mk.err" 7>&- 8>&- 9>&- </dev/null || _mo_rc=$?
      _mo_overlap=$(spike_overlap "$_mo_trace")
      _mo_err=$(head -n 1 "$PROTO_DIR/mk.err")
      ;;
    m2)
      rm -f "$PROTO_DIR/mkdir/exit" "$PROTO_DIR/mkdir/stderr"
      PROTO_CARGO_FLAGS=
      PROTO_FIX_OVERRIDE=$PROTO_DIR/mkfix
      proto_cargo_run "m2-$PROTO_SEQ" "SPIKE_MAKE_DIR=$PROTO_DIR/mkdir" \
        ${MX_W1:+"$MX_W1"} ${MX_W2:+"$MX_W2"} ${MX_W3:+"$MX_W3"}
      PROTO_FIX_OVERRIDE=
      _mo_joined=$PROTO_JOINED
      _mo_warn=$PROTO_WARN
      _mo_overlap=$PROTO_OVERLAP
      _mo_cargo=$PROTO_RC
      _mo_rc=na
      [ ! -f "$PROTO_DIR/mkdir/exit" ] || read -r _mo_rc <"$PROTO_DIR/mkdir/exit"
      _mo_err=
      [ ! -f "$PROTO_DIR/mkdir/stderr" ] || _mo_err=$(head -n 1 "$PROTO_DIR/mkdir/stderr")
      _mo_note="cargo_exit=$_mo_cargo "
      ;;
  esac
  mx_down
  # The first stderr line may name the scratch directory: replace it, then cut the line short.
  _mo_err=$(printf '%s' "$_mo_err" | sed "s#$PROTO_DIR#<proto>#g" | cut -c 1-120)
  _mo_result=fail
  if [ "$_mo_rc" = 0 ] && [ "$_mo_overlap" -ge 1 ] && [ "$MX_RET_OK" = yes ]; then
    _mo_result=pass
  fi
  if [ "$_mo_kind" = m2 ] && [ "$_mo_cargo" != 0 ]; then
    _mo_result=fail
  fi
  proto_record matrix_make "$_mo_label" "$_mo_kind" "$MX_TOK" "$_mo_overlap" na "$_mo_joined" "$_mo_warn" "$_mo_rc" \
    "$_mo_result" "${_mo_note}returned=$MX_RET stderr1=${_mo_err:-none}"
}

# mx_make_rows LABEL WORD...: the m1, m2 and m3 rows of one set. Without make they are `untestable`. m3 is an addition
# to the plan: `make -j4` (m1, m2) replaces the jobserver of the environment, so it cannot show whether a make that
# reads a `fifo:` jobserver value from MAKEFLAGS runs at all. m3 is plain `make`. The winner rule reads m1 and m2 only.
mx_make_rows() {
  _mk_label=$1
  shift
  if ! command -v make >/dev/null 2>&1; then
    for _mk_kind in m1 m2 m3; do
      proto_record matrix_make "$_mk_label" "$_mk_kind" na na na na na na untestable 'make is absent'
    done
    return 0
  fi
  mx_make_one m1 "$_mk_label" "$@"
  mx_make_one m2 "$_mk_label" "$@"
  mx_make_one m3 "$_mk_label" "$@"
}

# ---- the winner ------------------------------------------------------------------------------------------------

# mx_var_passes VAR NEEDMAKE: true when VAR's join and empty rows pass, its flags rows (two or more) all pass, and,
# when NEEDMAKE is `yes`, its m1 and m2 rows exist and exit 0. It reads protocol.csv.
mx_var_passes() {
  awk -F, -v v="$1" -v need="$2" '
    $2 == v && $1 == "join" { jn++; if ($11 == "pass") jp++ }
    $2 == v && $1 == "empty" { en++; if ($11 == "pass") ep++ }
    $2 == v && $1 == "flags" { fn++; if ($11 == "pass") fp++ }
    $2 == v && $1 == "matrix_make" { mn[$3]++; if ($10 == "0") mp[$3]++ }
    END {
      ok = (jn > 0 && jp == jn && en > 0 && ep == en && fn >= 2 && fp == fn)
      if (need == "yes") {
        ok = ok && mn["m1"] > 0 && mp["m1"] == mn["m1"] && mn["m2"] > 0 && mp["m2"] == mn["m2"]
      }
      exit !ok
    }' "$SPIKE_OUT/protocol.csv"
}

# mx_write_winner SOURCE NEEDMAKE VAR...: writes the winner row, the first VAR that passes or `none`.
mx_write_winner() {
  _ww_source=$1
  _ww_need=$2
  shift 2
  _ww_win=none
  for _ww_v in "$@"; do
    if mx_var_passes "$_ww_v" "$_ww_need"; then
      _ww_win=$_ww_v
      break
    fi
  done
  _ww_result=fail
  [ "$_ww_win" = none ] || _ww_result=pass
  _ww_notes="source=$_ww_source"
  if [ "$_ww_need" = no ]; then
    _ww_notes="$_ww_notes make=absent: winner rests on join, empty and flags"
  fi
  proto_record winner "$_ww_win" none na na na na na na "$_ww_result" "$_ww_notes"
}

# ---- cases -----------------------------------------------------------------------------------------------------

proto_case_matrix() {
  proto_forget matrix_make
  proto_forget winner
  _mx_need=no
  if command -v make >/dev/null 2>&1; then
    mx_prepare
    _mx_need=yes
  fi
  mx_defaults
  for _mx_entry in \
    'CARGO_MAKEFLAGS|CARGO_MAKEFLAGS:2' \
    'MAKEFLAGS|MAKEFLAGS:2' \
    'MFLAGS|MFLAGS:2' \
    'CARGO_MAKEFLAGS+MAKEFLAGS|CARGO_MAKEFLAGS:0 MAKEFLAGS:3' \
    'CARGO_MAKEFLAGS+MAKEFLAGS+MFLAGS|CARGO_MAKEFLAGS:0 MAKEFLAGS:3 MFLAGS:6' \
    'CARGO_MAKEFLAGS+MAKEFLAGS=-k|CARGO_MAKEFLAGS:6 MAKEFLAGS=-k' \
    'CARGO_MAKEFLAGS=empty+MAKEFLAGS|CARGO_MAKEFLAGS= MAKEFLAGS:6'; do
    _mx_label=${_mx_entry%%|*}
    _mx_spec=${_mx_entry#*|}
    for _mx_mode in none '-j 8' CARGO_BUILD_JOBS=8; do
      # The spec words hold no spaces, so they split on purpose.
      # shellcheck disable=SC2086
      mx_matrix_row "$_mx_label" "$_mx_mode" $_mx_spec
    done
    # shellcheck disable=SC2086
    mx_make_rows "$_mx_label" $_mx_spec
  done
  mx_write_winner matrix "$_mx_need" CARGO_MAKEFLAGS MAKEFLAGS MFLAGS
}

proto_case_confirm() {
  # shellcheck disable=SC2086
  set -- $PROTO_VARS
  [ $# -eq 1 ] || spike_die 'confirm needs one --vars value'
  _cf_var=$1
  # Drop this variable's earlier matrix_make rows and the winner row, and keep the rest of protocol.csv.
  if [ -f "$SPIKE_OUT/protocol.csv" ]; then
    awk -F, -v v="$_cf_var" 'NR == 1 || !($1 == "winner" || ($1 == "matrix_make" && $2 == v))' \
      "$SPIKE_OUT/protocol.csv" >"$SPIKE_OUT/protocol.csv.tmp"
    mv "$SPIKE_OUT/protocol.csv.tmp" "$SPIKE_OUT/protocol.csv"
  fi
  PROTO_CARGO_FLAGS=
  PROTO_FIX_OVERRIDE=
  _cf_need=no
  if command -v make >/dev/null 2>&1; then
    mx_prepare
    mx_make_rows "$_cf_var" "$_cf_var:2"
    _cf_need=yes
  fi
  mx_write_winner confirm "$_cf_need" "$_cf_var"
}
