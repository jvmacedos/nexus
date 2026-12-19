#!/bin/sh
# Env stage: machine facts (SPK-04), the idle host reserve (D-15) and an agent reserve (SPK-02).
#
#   sh spike/run.sh env
#
# Writes $SPIKE_OUT/env.csv (header `key,value`), one spike_csv_append per fact (D-05). The file starts fresh on
# each run. Every value passes through spike_sanitize. A value with a comma or a quote is double-quoted.
#
# The stage only reads, except for two short measure scopes with no MemoryMax (D-03): the memory_peak_supported
# probe and the agent reserve sample. It never stops, restarts or replaces the host.
#
# It records no host name, no machine-id, no IP address, no environment variable value other than SPIKE_* and
# CARGO_BUILD_JOBS, and no unit Environment line (T-01-01). The unit properties come from an explicit
# `systemctl --user show -p NAME` list, never `systemctl cat`.
#
# The agent reserve sample starts Claude Code once with a fixed one-line prompt and no tool (T-01-19). It runs
# in an empty 0700 directory under $SPIKE_WORK. Its output stays in $SPIKE_WORK and never enters $SPIKE_OUT.
set -eu

here="$(cd "$(dirname "$0")/.." && pwd)"
self="$here/stages/env.sh"
. "$here/lib/common.sh"

OUT=$SPIKE_OUT/env.csv

# fact KEY VALUE: one line, CSV-quoted when needed, sanitized and appended with one write.
fact() {
  _fv=$(printf '%s' "$2" | tr '\n\r' '  ')
  case $_fv in
    *,* | *\"*)
      _fv=$(printf '%s' "$_fv" | sed 's/"/""/g')
      _fv="\"$_fv\""
      ;;
  esac
  spike_csv_append "$OUT" 'key,value' "$1,$_fv"
}

# The output of a command, or `absent` when it is missing or prints nothing.
or_absent() {
  _oa=$("$@" 2>/dev/null | head -n 1) || _oa=
  [ -n "$_oa" ] || _oa=absent
  printf '%s' "$_oa"
}

# memory.max of CGPATH (a path under /sys/fs/cgroup, such as /user.slice/x.service) and of each ancestor.
memory_max_chain() {
  _mp=$1
  _mo=
  while [ -n "$_mp" ] && [ "$_mp" != / ]; do
    if [ -r "/sys/fs/cgroup$_mp/memory.max" ]; then
      read -r _mv <"/sys/fs/cgroup$_mp/memory.max" || _mv=absent
    else
      _mv=absent
    fi
    _mo="$_mo${_mo:+;}$_mv"
    _mp=${_mp%/*}
  done
  [ -n "$_mo" ] || _mo=absent
  printf '%s' "$_mo"
}

# The median of the numbers on stdin, rounded to a whole number.
median() {
  sort -n | awk '{ v[NR] = $1 } END { if (NR == 0) { print 0; exit } m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2; printf "%.0f\n", m }'
}

# 10 samples, 1 s apart, of MemAvailable and of MemTotal minus MemAvailable, before any build (D-15).
idle_samples() {
  _is_file=$SPIKE_WORK/idle-samples.$$
  : >"$_is_file"
  _i=0
  while [ "$_i" -lt 10 ]; do
    awk '$1 == "MemTotal:" { t = $2 } $1 == "MemAvailable:" { a = $2 } END { printf "%.0f %.0f\n", a * 1024, (t - a) * 1024 }' \
      /proc/meminfo >>"$_is_file"
    _i=$((_i + 1))
    [ "$_i" -lt 10 ] && sleep 1
  done
  IDLE_AVAIL=$(awk '{ print $1 }' "$_is_file" | median)
  IDLE_USED=$(awk '{ print $2 }' "$_is_file" | median)
  rm -f "$_is_file"
}

# Finds the Claude Code binary: the PATH, then an interactive shell's PATH (WSL has it in ~/.npm-global/bin).
find_claude() {
  _fc=$(command -v claude 2>/dev/null || true)
  if [ -z "$_fc" ] && command -v bash >/dev/null 2>&1; then
    _fc=$(bash -ic 'command -v claude' 2>/dev/null | awk '/^\// { p = $0 } END { print p }' || true)
  fi
  if [ -n "$_fc" ] && [ -x "$_fc" ]; then
    printf '%s' "$_fc"
  fi
}

# Inside the measure scope: run the agent once with no tool, sample the scope's anon every 100 ms, and print
# `anon_max memory_peak exit` on one line for the outer part.
agent_inside() {
  _claude=$1
  cd "$SPIKE_WORK/agent-reserve"
  _cg=$(spike_cg_self)
  timeout 180 "$_claude" -p 'Reply with the single word ok.' --tools '' >"$SPIKE_WORK/agent-reserve.log" 2>&1 &
  _pid=$!
  _max=0
  while kill -0 "$_pid" 2>/dev/null; do
    _anon=0
    while read -r _k _v; do
      if [ "$_k" = anon ]; then
        _anon=$_v
        break
      fi
    done <"$_cg/memory.stat"
    if [ "$_anon" -gt "$_max" ]; then _max=$_anon; fi
    sleep 0.1
  done
  _rc=0
  wait "$_pid" || _rc=$?
  _peak=absent
  [ -r "$_cg/memory.peak" ] && read -r _peak <"$_cg/memory.peak"
  printf '%s %s %s\n' "$_max" "$_peak" "$_rc"
}

# The agent reserve: one Claude Code run with no build and no tool, in its own fresh measure scope. It adds to
# the idle host reserve and does not replace it (D-15). When it cannot run, the values are `unverified`.
agent_reserve() {
  _claude=$(find_claude)
  if [ "$SPIKE_SCOPE_MODE" = container ]; then
    fact agent_reserve_agent none
    fact agent_reserve_version na
    fact agent_reserve_bytes unverified
    fact agent_reserve_peak_bytes unverified
    fact agent_reserve_note 'unverified: container'
    return 0
  fi
  if [ -z "$_claude" ]; then
    fact agent_reserve_agent none
    fact agent_reserve_version na
    fact agent_reserve_bytes unverified
    fact agent_reserve_peak_bytes unverified
    fact agent_reserve_note 'unverified: not installed'
    return 0
  fi
  _ver=$("$_claude" --version 2>/dev/null | head -n 1) || _ver=
  [ -n "$_ver" ] || _ver=unknown
  fact agent_reserve_agent claude
  fact agent_reserve_version "$_ver"
  rm -rf "${SPIKE_WORK:?}/agent-reserve"
  mkdir -p "$SPIKE_WORK/agent-reserve"
  chmod 0700 "$SPIKE_WORK/agent-reserve"
  _rc=0
  _result=$(spike_scope measure "agent-$(date -u +%Y%m%dT%H%M%SZ)" sh "$self" --agent-inside "$_claude") || _rc=$?
  # shellcheck disable=SC2086
  set -- $_result
  if [ "$_rc" -eq 0 ] && [ $# -eq 3 ] && [ "$3" -eq 0 ] 2>/dev/null; then
    fact agent_reserve_bytes "$1"
    fact agent_reserve_peak_bytes "$2"
    fact agent_reserve_note 'measured: claude -p one-line prompt; no tools; anon sampled every 100 ms'
  else
    _exit=${3:-$_rc}
    [ "$_rc" -eq 0 ] || _exit=$_rc
    fact agent_reserve_bytes unverified
    fact agent_reserve_peak_bytes unverified
    fact agent_reserve_note "unverified: launch failed (exit $_exit)"
  fi
  rm -rf "${SPIKE_WORK:?}/agent-reserve"
}

# yes when a probe scope can read its own memory.peak (a container reads its own cgroup, with no second scope).
memory_peak_supported() {
  if [ "$SPIKE_SCOPE_MODE" = container ]; then
    if [ -r "$(spike_cg_self)/memory.peak" ]; then printf yes; else printf no; fi
    return 0
  fi
  _mp_rc=0
  _mp_out=$(spike_scope measure "peakprobe-$(date -u +%Y%m%dT%H%M%SZ)" sh -c \
    'cg=/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup); if [ -r "$cg/memory.peak" ]; then echo yes; else echo no; fi') ||
    _mp_rc=$?
  if [ "$_mp_rc" -eq 0 ] && [ -n "$_mp_out" ]; then printf '%s' "$_mp_out"; else printf 'probe failed'; fi
}

# Compiles a one-line program in $SPIKE_WORK and prints std::thread::available_parallelism() under SPIKE_CPUS.
available_parallelism() {
  command -v rustc >/dev/null 2>&1 || {
    printf absent
    return 0
  }
  printf 'fn main() {\n    println!("{}", std::thread::available_parallelism().map(|n| n.get()).unwrap_or(0));\n}\n' \
    >"$SPIKE_WORK/ap.rs"
  if (cd "$SPIKE_WORK" && rustc -o ap-bin ap.rs) >/dev/null 2>&1; then
    if [ -n "${SPIKE_CPUS:-}" ]; then
      taskset -c "$SPIKE_CPUS" "$SPIKE_WORK/ap-bin" 2>/dev/null || printf absent
    else
      "$SPIKE_WORK/ap-bin" 2>/dev/null || printf absent
    fi
  else
    printf absent
  fi
}

main() {
  rm -f "$OUT"
  mkdir -p "$SPIKE_WORK"

  fact label "$SPIKE_LABEL"
  fact time_utc "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  fact kernel "$(uname -r)"
  fact os "$( (. /etc/os-release && printf '%s' "${PRETTY_NAME:-unknown}") 2>/dev/null || printf unknown)"
  fact systemd_version "$(or_absent systemctl --version)"
  fact cgroup_fs "$(or_absent stat -fc %T /sys/fs/cgroup)"
  fact cgroup_self "$(tr '\n' ';' </proc/self/cgroup 2>/dev/null)"
  fact user_controllers "$(awk -F, '$1 == "user_controllers" { print $2 }' "$SPIKE_OUT/preflight.csv")"
  fact scope_mode "$SPIKE_SCOPE_MODE"
  fact mem_total_bytes "$(spike_mem_total)"
  fact swap_total_bytes "$(awk '$1 == "SwapTotal:" { printf "%.0f", $2 * 1024 }' /proc/meminfo)"
  _swap=
  if command -v swapon >/dev/null 2>&1; then
    _swap=$(swapon --show=NAME,TYPE,SIZE --noheadings --bytes 2>/dev/null |
      awk '{ printf "%s%s %s %s", s, $1, $2, $3; s = ";" }') || _swap=
  fi
  [ -n "$_swap" ] || _swap=none
  fact swap_devices "$_swap"
  if [ -e /sys/block/zram0 ]; then fact zram yes; else fact zram no; fi

  # The idle host reserve, once, before any build and before the agent sample (D-15).
  idle_samples
  fact mem_available_idle_bytes "$IDLE_AVAIL"
  fact idle_reserve_bytes "$IDLE_USED"
  fact top_rss "$(ps -eo comm=,rss= --sort=-rss 2>/dev/null | head -n 5 |
    awk '{ rss = $NF; $NF = ""; sub(/ +$/, ""); printf "%s%s %s", s, $0, rss; s = ";" }')"

  agent_reserve

  if [ "$(systemctl --user show nexus-host -p LoadState --value 2>/dev/null || true)" = loaded ]; then
    fact host_unit yes
    for _p in MemoryMax MemorySwapMax Slice OOMPolicy ControlGroup MemoryCurrent; do
      fact "host_$_p" "$(systemctl --user show nexus-host -p "$_p" --value 2>/dev/null || true)"
    done
    _hcg=$(systemctl --user show nexus-host -p ControlGroup --value 2>/dev/null || true)
    fact host_memory_max_chain "$(memory_max_chain "$_hcg")"
    _hpid=$(systemctl --user show nexus-host -p MainPID --value 2>/dev/null || true)
    _hexe=
    if [ -n "$_hpid" ] && [ "$_hpid" != 0 ]; then _hexe=$(readlink "/proc/$_hpid/exe" 2>/dev/null || true); fi
    if [ -n "$_hexe" ] && [ -w "$_hexe" ]; then
      fact host_exe_writable yes
    elif [ -n "$_hexe" ]; then
      fact host_exe_writable no
    else
      fact host_exe_writable absent
    fi
  else
    fact host_unit no
    fact host_memory_max_chain absent
    fact host_exe_writable absent
  fi
  _self=$(spike_cg_self 2>/dev/null || true)
  fact self_memory_max_chain "$(memory_max_chain "${_self#/sys/fs/cgroup}")"

  fact make_version "$(or_absent make --version)"
  # `java -version` prints on stderr.
  _jv=absent
  if command -v java >/dev/null 2>&1; then
    _jv=$(java -version 2>&1 | head -n 1) || _jv=absent
    [ -n "$_jv" ] || _jv=absent
  fi
  fact java_version "$_jv"
  fact cargo_version "$(cd "$SPIKE_SRC" && or_absent cargo --version)"
  fact rustc_version "$(cd "$SPIKE_SRC" && or_absent rustc --version)"
  fact nproc "$(or_absent nproc)"
  fact available_parallelism "$(available_parallelism)"
  fact python3_version "$(or_absent python3 --version)"
  if [ -r /proc/pressure/memory ]; then fact psi_memory yes; else fact psi_memory no; fi
  fact memory_peak_supported "$(memory_peak_supported)"
  if command -v docker >/dev/null 2>&1; then fact docker yes; else fact docker no; fi
  fact disk_free_work_bytes "$(df -Pk "$SPIKE_WORK" 2>/dev/null | awk 'NR == 2 { printf "%.0f", $4 * 1024 }')"
  if journalctl -k -n 1 -o cat --no-pager >/dev/null 2>&1; then fact journal_kernel_readable yes; else fact journal_kernel_readable no; fi
  fact dmesg_restrict "$(or_absent cat /proc/sys/kernel/dmesg_restrict)"
  spike_log "env: wrote $OUT"
}

case ${1:-} in
  --agent-inside) agent_inside "${2:?usage: env.sh --agent-inside CLAUDE}" ;;
  *) main ;;
esac
