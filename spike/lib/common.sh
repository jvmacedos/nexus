#!/bin/sh
# Shared functions of the build-pool spike harness. Source this file; do not run it.
#
#   . "$here/lib/common.sh"
#
# The caller sets these variables first (run.sh does):
#
#   SPIKE_LABEL  name of the machine run (for example wsl or cloud)
#   SPIKE_OUT    the results directory of this label
#   SPIKE_SRC    the repository root that builds are run in
#   SPIKE_WORK   scratch directory outside the repository (build logs, target dirs)
#   SPIKE_CPUS   optional taskset CPU list for the payload of a scope
#
# Result files never hold the home path, the user name or the host name: spike_csv_append and spike_log
# pass every line through spike_sanitize.

# ---- messages and clocks ---------------------------------------------------------------------------------

spike_die() {
  printf 'spike: %s\n' "$*" >&2
  exit 1
}

# Message to stderr, and one line with the UTC time to $SPIKE_OUT/run.log.
spike_log() {
  _sl_msg=$(printf '%s' "$*" | spike_sanitize)
  printf 'spike: %s\n' "$_sl_msg" >&2
  if [ -n "${SPIKE_OUT:-}" ] && [ -d "$SPIKE_OUT" ]; then
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_sl_msg" >>"$SPIKE_OUT/run.log"
  fi
}

# Seconds since boot, two decimals: the same clock for every file.
spike_now() {
  read -r _sn_t _ </proc/uptime
  printf '%s\n' "$_sn_t"
}

# ---- memory and cgroup helpers ---------------------------------------------------------------------------

# MemTotal in bytes.
spike_mem_total() {
  # %.0f, not %d: mawk (the awk of Debian images) caps %d at 2147483647.
  awk '$1 == "MemTotal:" { printf "%.0f\n", $2 * 1024 }' /proc/meminfo
}

# The memory limit of a limit scope in bytes: SPIKE_LIMIT_BYTES when the person set it, else MemTotal minus 1 GiB
# (D-03). It sets SPIKE_LIMIT_SOURCE to `person` or `default`. A call inside $(...) cannot export that name, so
# run.sh calls this once with no capture.
spike_limit_bytes() {
  if [ -n "${SPIKE_LIMIT_BYTES:-}" ]; then
    SPIKE_LIMIT_SOURCE=person
    export SPIKE_LIMIT_SOURCE
    printf '%s\n' "$SPIKE_LIMIT_BYTES"
  else
    SPIKE_LIMIT_SOURCE=default
    export SPIKE_LIMIT_SOURCE
    _sb_total=$(spike_mem_total)
    printf '%s\n' "$((_sb_total - 1073741824))"
  fi
}

# The cgroup directory of this process: /sys/fs/cgroup plus the path of the `0::` line of /proc/self/cgroup.
spike_cg_self() {
  _sc_path=
  while IFS= read -r _sc_line; do
    case $_sc_line in
      0::*)
        _sc_path=${_sc_line#0::}
        break
        ;;
    esac
  done </proc/self/cgroup
  [ -n "$_sc_path" ] || return 1
  [ "$_sc_path" = / ] && _sc_path=
  printf '%s%s\n' /sys/fs/cgroup "$_sc_path"
}

# Copies the cgroup files that matter into DEST. A missing file gets a DEST file with the single word `absent`.
# Call it before the payload of a scope exits: the scope's cgroup goes away with its last process.
spike_snapshot_cg() {
  _ss_cg=$1
  _ss_dest=$2
  mkdir -p "$_ss_dest"
  for _ss_f in memory.events memory.peak memory.stat memory.max memory.swap.max memory.pressure; do
    if [ -r "$_ss_cg/$_ss_f" ] && cat "$_ss_cg/$_ss_f" >"$_ss_dest/$_ss_f.tmp" 2>/dev/null; then
      mv "$_ss_dest/$_ss_f.tmp" "$_ss_dest/$_ss_f"
    else
      rm -f "$_ss_dest/$_ss_f.tmp"
      printf 'absent\n' >"$_ss_dest/$_ss_f"
    fi
  done
}

# ---- privacy ---------------------------------------------------------------------------------------------

# Filter: replaces $HOME with ~, the user name with <user> and the host name (and its first label) with <host>.
# It replaces literal text, not a pattern, because a host name can hold `.` and `-`.
spike_sanitize() {
  _SPIKE_S_HOME=${HOME:-} _SPIKE_S_USER=$(id -un 2>/dev/null || true) _SPIKE_S_HOST=$(hostname 2>/dev/null || true) \
    awk '
      function rep(s, from, to,   out, i) {
        if (from == "" || index("<user><host>~", from) > 0) return s
        out = ""
        while ((i = index(s, from)) > 0) {
          out = out substr(s, 1, i - 1) to
          s = substr(s, i + length(from))
        }
        return out s
      }
      BEGIN {
        home = ENVIRON["_SPIKE_S_HOME"]
        user = ENVIRON["_SPIKE_S_USER"]
        host = ENVIRON["_SPIKE_S_HOST"]
        short = host
        i = index(host, ".")
        if (i > 0) short = substr(host, 1, i - 1)
        if (home == "/") home = ""
      }
      {
        s = rep($0, home, "~")
        s = rep(s, host, "<host>")
        s = rep(s, short, "<host>")
        s = rep(s, user, "<user>")
        print s
      }
    '
}

# spike_csv_append FILE HEADER ROW
# Writes HEADER first when FILE is absent, then appends ROW (after spike_sanitize) with one printf, so each sample
# is flushed alone (D-05).
spike_csv_append() {
  _sa_file=$1
  _sa_header=$2
  _sa_row=$(printf '%s\n' "$3" | spike_sanitize)
  [ -f "$_sa_file" ] || printf '%s\n' "$_sa_header" >"$_sa_file"
  printf '%s\n' "$_sa_row" >>"$_sa_file"
}

# ---- workloads -------------------------------------------------------------------------------------------

# Prints the build command of workload NAME. smoke runs in $SPIKE_WORK/smoke, every other one in $SPIKE_SRC.
spike_workload_cmd() {
  case ${1:-} in
    host) printf '%s\n' 'cargo build --locked --offline --profile host -p nexus-host' ;;
    test) printf '%s\n' 'cargo test --no-run --locked --offline -p nexus-host' ;;
    more) printf '%s\n' 'cargo test --no-run --locked --offline -p nexus-host -p nexus-workbench' ;;
    smoke) printf '%s\n' 'cargo build --offline' ;;
    cmd)
      [ -n "${SPIKE_WORKLOAD_CMD:-}" ] || spike_die 'SPIKE_WORKLOAD_CMD is empty'
      printf '%s\n' "$SPIKE_WORKLOAD_CMD"
      ;;
    *) spike_die "unknown workload ${1:-}" ;;
  esac
}

# ---- scopes ----------------------------------------------------------------------------------------------

# spike_scope KIND RUN_ID CMD...
# Runs CMD in a fresh scope and returns its exit code. KIND is `measure` (no memory property, as in production,
# D-03) or `limit` (MemoryMax and MemorySwapMax=0). The payload gets its environment through `env`, because
# `sudo` resets it: every exported SPIKE_* variable, then HOME, PATH, CARGO_HOME, RUSTUP_HOME and
# CARGO_BUILD_JOBS when set. A stage that sets a SPIKE_* value for its payload exports it before this call.
spike_scope() {
  _sp_kind=$1
  _sp_id=$2
  shift 2
  if [ -z "${SPIKE_SCOPE_MODE:-}" ] && [ -f "${SPIKE_OUT:-/nonexistent}/preflight.env" ]; then
    . "$SPIKE_OUT/preflight.env"
    export SPIKE_SCOPE_MODE SPIKE_OOM_POLICY
  fi
  [ -n "${SPIKE_SCOPE_MODE:-}" ] || spike_die 'spike_scope ran before spike_preflight'
  case $_sp_kind in
    measure | limit) ;;
    *) spike_die "spike_scope: KIND is measure or limit, not $_sp_kind" ;;
  esac

  # CMD is in "$@". Put taskset in front of it, append the NAME=VALUE words, then rotate CMD to the end.
  if [ -n "${SPIKE_CPUS:-}" ]; then
    command -v taskset >/dev/null 2>&1 || spike_die 'taskset not found (SPIKE_CPUS is set)'
    set -- taskset -c "$SPIKE_CPUS" "$@"
  fi
  _sp_n=$#
  _sp_names=$(env | awk -F= '/^SPIKE_[A-Za-z0-9_]*=/ { print $1 }')
  for _sp_name in $_sp_names HOME PATH CARGO_HOME RUSTUP_HOME CARGO_BUILD_JOBS; do
    eval "_sp_isset=\${$_sp_name+x}"
    [ -n "$_sp_isset" ] || continue
    eval "_sp_value=\${$_sp_name}"
    set -- "$@" "$_sp_name=$_sp_value"
  done
  _sp_i=0
  while [ "$_sp_i" -lt "$_sp_n" ]; do
    set -- "$@" "$1"
    shift
    _sp_i=$((_sp_i + 1))
  done
  set -- env "$@"

  case $SPIKE_SCOPE_MODE in
    container)
      if [ -e /tmp/spike-scope-used ]; then
        printf 'spike: container mode allows one scoped run per container (fresh cgroup per run, D-03)\n' >&2
        exit 3
      fi
      : >/tmp/spike-scope-used
      ;;
    systemd | sudo)
      if [ "$SPIKE_SCOPE_MODE" = systemd ]; then
        _sp_pre="systemd-run --user --scope -q"
      else
        _sp_pre="sudo -n systemd-run --scope -q --uid=$(id -u) --gid=$(id -g)"
      fi
      set -- -- "$@"
      if [ "$_sp_kind" = limit ]; then
        _sp_limit=$(spike_limit_bytes)
        set -- -p "MemoryMax=$_sp_limit" -p MemorySwapMax=0 "$@"
      fi
      if [ "${SPIKE_OOM_POLICY:-}" = supported ]; then
        set -- -p OOMPolicy=continue "$@"
      else
        spike_log_once 'OOMPolicy unsupported; systemd may stop the scope at the first kill'
      fi
      # shellcheck disable=SC2086
      set -- $_sp_pre "--unit=spike-$_sp_id" "$@"
      ;;
    *) spike_die "unknown scope mode $SPIKE_SCOPE_MODE" ;;
  esac
  _sp_rc=0
  "$@" || _sp_rc=$?
  return "$_sp_rc"
}

# Logs MESSAGE once per run directory (a marker file keeps it from repeating).
spike_log_once() {
  _so_mark=${SPIKE_OUT:-/tmp}/.logged-$(printf '%s' "$1" | cksum | cut -d ' ' -f 1)
  [ -f "$_so_mark" ] && return 0
  : >"$_so_mark"
  spike_log "$1"
}

# ---- preflight -------------------------------------------------------------------------------------------

# Writes $SPIKE_OUT/preflight.csv from the _pf_* variables of spike_preflight (D-04, D-05).
spike__pf_write() {
  rm -f "$SPIKE_OUT/preflight.csv"
  for _pw_kv in \
    "scope_mode,$_pf_mode" \
    "user_controllers,$_pf_ctl" \
    "probe_memory_max,$_pf_probe" \
    "oom_policy,$_pf_oom" \
    "env_passthrough,$_pf_env" \
    "systemd_version,$_pf_sd" \
    "sudo_used,$_pf_sudo"; do
    spike_csv_append "$SPIKE_OUT/preflight.csv" 'key,value' "$_pw_kv"
  done
}

# The probe payload prints memory.max of its own cgroup. $1... is the launcher, for example `systemd-run --user
# --scope -q`.
spike__pf_memory_max() {
  "$@" -p MemoryMax=268435456 -- sh -c 'cg=/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup); cat "$cg/memory.max"' \
    2>/dev/null || true
}

# Checks the scope launcher (D-04) and proves the environment hand-over. Sets and exports SPIKE_SCOPE_MODE and
# SPIKE_OOM_POLICY. Exit 2: no memory controller and no sudo scope. Exit 5: the payload lost a variable.
spike_preflight() {
  _pf_uid=$(id -u)
  _pf_gid=$(id -g)
  : "${XDG_RUNTIME_DIR:=/run/user/$_pf_uid}"
  export XDG_RUNTIME_DIR
  _pf_want=${SPIKE_SCOPE:-}
  case $_pf_want in
    '' | systemd | sudo | container) ;;
    *) spike_die "SPIKE_SCOPE is systemd, sudo or container, not $_pf_want" ;;
  esac
  _pf_mode=
  _pf_ctl=na
  _pf_probe=na
  _pf_oom=na
  _pf_env=na
  _pf_sudo=no
  _pf_sd=$(systemctl --version 2>/dev/null | head -n 1) || true
  [ -n "$_pf_sd" ] || _pf_sd=absent
  _pf_stamp=$(date -u +%Y%m%dT%H%M%SZ)

  if [ "$_pf_want" = container ] || { [ -z "$_pf_want" ] && [ -e /.dockerenv ]; }; then
    _pf_mode=container
    _pf_line=
    read -r _pf_line </proc/self/cgroup || true
    if [ "$_pf_line" = '0::/' ] && [ -r /sys/fs/cgroup/memory.max ]; then
      read -r _pf_probe </sys/fs/cgroup/memory.max
      _pf_env=direct
    else
      spike__pf_write
      printf 'spike: container mode needs "0::/" in /proc/self/cgroup and a readable /sys/fs/cgroup/memory.max; record this gap in the #1711 comment (D-04)\n' >&2
      exit 2
    fi
  else
    # The user manager's own controllers: the scope inherits what the manager delegates.
    if [ "$_pf_want" != sudo ]; then
      _pf_ctlfile=/sys/fs/cgroup/user.slice/user-$_pf_uid.slice/user@$_pf_uid.service/cgroup.controllers
      [ -r "$_pf_ctlfile" ] && read -r _pf_ctl <"$_pf_ctlfile" || true
      [ -n "$_pf_ctl" ] || _pf_ctl=absent
      case " $_pf_ctl " in
        *' memory '*)
          _pf_seen=$(spike__pf_memory_max systemd-run --user --scope -q)
          if [ "$_pf_seen" = 268435456 ]; then
            _pf_mode=systemd
            _pf_probe=$_pf_seen
          fi
          ;;
      esac
    fi
    if [ -z "$_pf_mode" ] && [ "$_pf_want" != systemd ]; then
      _pf_seen=$(spike__pf_memory_max sudo -n systemd-run --scope -q "--uid=$_pf_uid" "--gid=$_pf_gid")
      if [ "$_pf_seen" = 268435456 ]; then
        _pf_mode=sudo
        _pf_probe=$_pf_seen
        _pf_sudo=yes
      fi
    fi
    if [ -z "$_pf_mode" ]; then
      _pf_mode=none
      spike__pf_write
      if [ -n "$_pf_want" ]; then
        printf 'spike: SPIKE_SCOPE=%s did not give the probe scope its MemoryMax; record this gap in the #1711 comment (D-04)\n' "$_pf_want" >&2
      else
        printf 'spike: the user scope has no memory controller and sudo systemd-run failed; record this gap in the #1711 comment (D-04)\n' >&2
      fi
      exit 2
    fi
    # OOMPolicy for scopes: probe once with the launcher that won.
    if [ "$_pf_mode" = systemd ]; then
      systemd-run --user --scope -q -p OOMPolicy=continue -- true >/dev/null 2>&1 && _pf_oom=supported || _pf_oom=unsupported
    else
      sudo -n systemd-run --scope -q "--uid=$_pf_uid" "--gid=$_pf_gid" -p OOMPolicy=continue -- true >/dev/null 2>&1 \
        && _pf_oom=supported || _pf_oom=unsupported
    fi
  fi

  SPIKE_SCOPE_MODE=$_pf_mode
  SPIKE_OOM_POLICY=$_pf_oom
  export SPIKE_SCOPE_MODE SPIKE_OOM_POLICY

  if [ "$_pf_mode" != container ]; then
    # Prove the hand-over through the real launcher, not only that a scope exists.
    _pf_payload='m=; for n in SPIKE_OUT SPIKE_WORK SPIKE_SRC SPIKE_LABEL HOME PATH; do eval "v=\${$n:-}"; if [ -z "$v" ]; then echo "missing $n"; m=1; fi; done; if [ -n "$m" ]; then exit 1; fi; echo "env ok"'
    _pf_rc=0
    _pf_out=$(spike_scope measure "preflight-$_pf_stamp" sh -c "$_pf_payload" 2>/dev/null) || _pf_rc=$?
    if [ "$_pf_rc" -eq 0 ] && [ "$_pf_out" = 'env ok' ]; then
      _pf_env=ok
    else
      _pf_names=$(printf '%s\n' "$_pf_out" | awk '$1 == "missing" { printf "%s%s", sep, $2; sep = " " }')
      if [ -n "$_pf_names" ]; then
        _pf_env=$_pf_names
        spike__pf_write
        printf 'spike: the scope payload did not receive %s; spike_scope must pass them\n' "$_pf_names" >&2
      else
        _pf_env="probe failed (exit $_pf_rc)"
        spike__pf_write
        printf 'spike: the environment probe scope failed (exit %s); spike_scope could not prove the hand-over\n' "$_pf_rc" >&2
      fi
      exit 5
    fi
  fi

  spike__pf_write
  printf 'SPIKE_SCOPE_MODE=%s\nSPIKE_OOM_POLICY=%s\n' "$_pf_mode" "$_pf_oom" >"$SPIKE_OUT/preflight.env"
}
