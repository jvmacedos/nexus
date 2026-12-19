#!/bin/sh
# Finds the OOM victim of one run. Source this file; do not run it.
#
#   . "$here/lib/victim.sh"
#
# The kernel journal names the victim in a line like `Memory cgroup out of memory: Killed process 4242 (rustc) ...`.
# The cargo exit code is a cross-check only (D-11).

# Prints the comm of the last `Killed process N (comm)` line on stdin, or nothing. Only lines that match the OOM
# pattern of crates/nexus-cloud/scripts/cloud-image-install.sh count. `-o cat` upstream keeps the host name out of
# the lines.
spike__victim_pick() {
  grep -E -i 'out of memory: kill|invoked oom-killer|oom-kill:|systemd-oomd\[[0-9]+\]: killed' \
    | sed -n 's/.*Killed process [0-9][0-9]* (\([^)]*\)).*/\1/p' | tail -n 1 || true
}

# The kernel journal of this boot since SINCE_EPOCH, as plain message text. Prints nothing when it cannot read it.
# $1 is the word that goes in front of journalctl, `none` or `sudo`.
spike__victim_journal() {
  if [ "$1" = sudo ]; then
    sudo -n journalctl -k -o cat --no-pager --since "@$2" 2>/dev/null || true
  else
    journalctl -k -o cat --no-pager --since "@$2" 2>/dev/null || true
  fi
}

# The kernel ring buffer lines since SINCE_EPOCH. dmesg stamps lines with seconds since boot, the same clock as
# /proc/uptime, so the epoch becomes an uptime first.
spike__victim_dmesg() {
  [ "$(cat /proc/sys/kernel/dmesg_restrict 2>/dev/null || echo 1)" = 0 ] || return 0
  command -v dmesg >/dev/null 2>&1 || return 0
  read -r _vd_up _ </proc/uptime
  _vd_now=$(date +%s)
  dmesg 2>/dev/null | awk -v up="$_vd_up" -v now="$_vd_now" -v since="$1" '
    BEGIN { from = up - (now - since) }
    {
      line = $0
      if (match(line, /^\[ *[0-9]+\.[0-9]+\]/)) {
        stamp = substr(line, RSTART + 1, RLENGTH - 2) + 0
        if (stamp < from) next
      }
      print line
    }' || true
}

# The cargo logs: `could not compile NAME` followed by `signal: 9, SIGKILL` gives the crate that rustc was building.
spike__victim_cargo() {
  for _vc_log in "$@"; do
    [ -f "$_vc_log" ] || continue
    awk '
      /could not compile `/ {
        name = $0
        sub(/^.*could not compile `/, "", name)
        sub(/`.*$/, "", name)
      }
      /signal: 9, SIGKILL/ && name != "" { print name; exit }
    ' "$_vc_log"
  done | head -n 1
}

# spike_victim SINCE_EPOCH UNIT LOG...
# Prints `victim,source`. Sources, in this order: journal, sudo_journal, dmesg, cargo_log. Else `unknown,none`.
# UNIT is the scope's unit name. It is not used to filter: the kernel line names the process, not the unit.
spike_victim() {
  _sv_since=$1
  shift 2
  _sv_text=$(spike__victim_journal none "$_sv_since")
  _sv_name=$(printf '%s\n' "$_sv_text" | spike__victim_pick)
  if [ -n "$_sv_name" ]; then
    printf '%s,journal\n' "$_sv_name"
    return 0
  fi
  _sv_text=$(spike__victim_journal sudo "$_sv_since")
  _sv_name=$(printf '%s\n' "$_sv_text" | spike__victim_pick)
  if [ -n "$_sv_name" ]; then
    printf '%s,sudo_journal\n' "$_sv_name"
    return 0
  fi
  _sv_text=$(spike__victim_dmesg "$_sv_since")
  _sv_name=$(printf '%s\n' "$_sv_text" | spike__victim_pick)
  if [ -n "$_sv_name" ]; then
    printf '%s,dmesg\n' "$_sv_name"
    return 0
  fi
  _sv_name=$(spike__victim_cargo "$@")
  if [ -n "$_sv_name" ]; then
    printf 'rustc (%s),cargo_log\n' "$_sv_name"
    return 0
  fi
  printf 'unknown,none\n'
}
