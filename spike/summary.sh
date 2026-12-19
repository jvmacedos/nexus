#!/bin/sh
# Prints a compact summary of a results directory: at most 60 lines of plain text that the person can copy back from
# the cloud machine (D-02).
#
#   sh spike/summary.sh DIR
#
# It prints only fields that the stages wrote to the CSV files, so it holds no host name, user name or home path. The
# last lines are the demo sum (SC 6) and the sha256sum of each CSV, so that a pasted summary matches the committed
# files. Names of the peaks: memory_peak is the cgroup memory.peak, per_job_peak_bytes and link_peak_bytes are the max
# RSS of one rustc job and of one bin unit.
set -eu

dir="${1:-}"
[ -n "$dir" ] || {
  echo 'usage: sh spike/summary.sh DIR' >&2
  exit 1
}
[ -d "$dir" ] || {
  echo "summary: no directory $dir" >&2
  exit 1
}
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
body="$tmp/body"
foot="$tmp/foot"
: >"$body"
: >"$foot"

# ---- env facts -------------------------------------------------------------------------------------------

if [ -f "$dir/env.csv" ]; then
  for key in kernel os systemd_version swap_devices swap_total_bytes make_version java_version idle_reserve_bytes \
    agent_reserve_bytes agent_reserve_note scope_mode; do
    awk -F, -v k="$key" '$1 == k { sub(/^[^,]*,/, ""); print "env " k "=" $0; found = 1; exit } END { if (!found) print "env " k "=absent" }' \
      "$dir/env.csv" >>"$body"
  done
else
  echo 'env: no env.csv' >>"$body"
fi

# ---- calibrate -------------------------------------------------------------------------------------------

if [ -f "$dir/calibrate.csv" ]; then
  echo 'calibrate: workload,wall_s,memory_peak(cgroup memory.peak),per_job_peak_bytes(rustc max RSS),link_peak_bytes(bin max RSS)' >>"$body"
  awk -F, 'NR > 1 { print "cal " $2 "," $5 "," $8 "," $11 "," $12 }' "$dir/calibrate.csv" | tail -n 4 >>"$body"
else
  echo 'calibrate: no calibrate.csv' >>"$body"
fi

# ---- arms ------------------------------------------------------------------------------------------------

if [ -f "$dir/arms.csv" ]; then
  awk -F, '
    $2 == "fitcheck" {
      n++
      if (match($NF, /verdict=[a-z_]+/)) v[substr($NF, RSTART + 8, RLENGTH - 8)]++
    }
    END {
      line = "fitcheck: " n + 0 " rows"
      for (k in v) line = line " " k "=" v[k]
      print line
    }' "$dir/arms.csv" >>"$body"
  echo 'arms: arm,run,workload,ladder_step,wall_s,first_kill_s,oom_kill,victim,victim_source,cap,tokens,stopped_after_kill,notes' >>"$body"
  awk -F, 'NR > 1 && $2 != "fitcheck" && $2 != "gap" {
    note = ""
    if (match($NF, /var=[A-Za-z_]+ var_source=[A-Za-z_]+/)) note = substr($NF, RSTART, RLENGTH)
    if ($NF ~ /timed_out=1/) note = note (note == "" ? "" : " ") "timed_out=1"
    print "arm " $2 "," $3 "," $4 "," $22 "," $14 "," $15 "," $16 "," $17 "," $18 "," $7 "," $9 "," $21 "," note
  }' "$dir/arms.csv" >>"$body"
  awk -F, '$2 == "gap" { print "gap " $NF }' "$dir/arms.csv" >>"$body"
else
  echo 'arms: no arms.csv' >>"$body"
fi

# ---- protocol --------------------------------------------------------------------------------------------

if [ -f "$dir/protocol.csv" ]; then
  awk -F, 'NR > 1 { n++; r[$11]++ } END {
    line = "protocol: " n + 0 " rows"
    for (k in r) line = line " " k "=" r[k]
    print line
  }' "$dir/protocol.csv" >>"$body"
  awk -F, 'NR > 1 && $11 == "fail" { print "protocol fail: " $1 "," $2 "," $3 }' "$dir/protocol.csv" | head -n 5 >>"$body"
  awk -F, '$1 == "winner" || $1 == "proof_choice" || $1 == "signal_choice" {
    notes = $13
    print $1 ": " $2 " (" $11 ", " $4 ") " substr(notes, 1, 90)
  }' "$dir/protocol.csv" >>"$body"
else
  echo 'protocol: no protocol.csv' >>"$body"
fi

# ---- agent_env -------------------------------------------------------------------------------------------

if [ -f "$dir/agent_env.csv" ]; then
  awk '{ print "agent_env " substr($0, 1, 100) }' "$dir/agent_env.csv" | head -n 7 >>"$body"
fi

# ---- footer: demo sum and checksums ----------------------------------------------------------------------

if [ -f "$dir/arms.csv" ]; then
  awk -F, '
    NR > 1 && $3 == 1 && $22 == 0 && ($2 == "none" || $2 == "static" || $2 == "sched") && $14 ~ /^[0-9.]+$/ && !($2 in w) {
      w[$2] = $14 + 0
    }
    END {
      miss = ""
      sum = 0
      split("none static sched", a, " ")
      for (i = 1; i <= 3; i++) {
        if (a[i] in w) sum += w[a[i]]
        else miss = miss " " a[i]
      }
      if (miss != "") printf "demo_sum_s= fits_2h=no (no run 1 row for:%s)\n", miss
      else printf "demo_sum_s=%.2f fits_2h=%s (none run 1 ends at the kill plus the grace period)\n", sum, (sum <= 7200) ? "yes" : "no"
    }' "$dir/arms.csv" >>"$foot"
else
  echo 'demo_sum_s= fits_2h=no (no arms.csv)' >>"$foot"
fi

if command -v sha256sum >/dev/null 2>&1; then
  sum_cmd='sha256sum'
elif command -v shasum >/dev/null 2>&1; then
  sum_cmd='shasum -a 256'
else
  sum_cmd=
fi
for name in env.csv calibrate.csv protocol.csv arms.csv proofs.csv fifo_signal.csv agent_env.csv; do
  [ -f "$dir/$name" ] || continue
  if [ -n "$sum_cmd" ]; then
    (cd "$dir" && $sum_cmd "$name") | sed 's/^/sha256 /' >>"$foot"
  else
    echo "sha256 absent $name" >>"$foot"
  fi
done

# ---- print, at most 60 lines -----------------------------------------------------------------------------

foot_n=$(wc -l <"$foot" | tr -d ' ')
body_n=$(wc -l <"$body" | tr -d ' ')
room=$((60 - foot_n))
if [ "$body_n" -le "$room" ]; then
  cat "$body"
else
  head -n "$((room - 1))" "$body"
  echo "(summary: $((body_n - room + 1)) lines left out; read the CSV files)"
fi
cat "$foot"
