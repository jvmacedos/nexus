#!/bin/sh
# Samples one cgroup (cgroup v2) into a CSV: memory every tick, PSI every psi_every-th tick.
#
#   sampler.sh CGDIR OUT.csv [interval_s=0.1] [psi_every=10]
#
#   CGDIR     the cgroup directory to read, for example the output of spike_cg_self
#   OUT.csv   one row per tick, appended with one echo each so every sample is flushed (D-05)
#
# Columns: t_up,current,anon,file,peak,oom_kill,psi_some10,psi_some_total,psi_full10,psi_full_total,sys_some10.
# t_up is /proc/uptime, the same clock as every other spike file. psi_* come from CGDIR/memory.pressure and
# sys_some10 from /proc/pressure/memory (the whole machine). A missing file gives an empty field.
# The loop ends on TERM, or when CGDIR/cgroup.procs is gone (the scope ended).
#
# A real peak can fall between two ticks, so memory.peak is the exact cross-check for the whole cgroup.
# `anon` has no kernel high-water mark: report it as "sampled max, 100 ms".
cg="${1:?usage: sampler.sh CGDIR OUT.csv [interval_s] [psi_every]}"
out="${2:?usage: sampler.sh CGDIR OUT.csv [interval_s] [psi_every]}"
dt="${3:-0.1}"
psi_every="${4:-10}"

trap 'exit 0' TERM INT

echo 't_up,current,anon,file,peak,oom_kill,psi_some10,psi_some_total,psi_full10,psi_full_total,sys_some10' >"$out"
n=0
s10= st= f10= ft= sys10=
while [ -e "$cg/cgroup.procs" ]; do
  read -r t _ </proc/uptime
  cur= peak= anon= file= oom=
  { read -r cur <"$cg/memory.current"; } 2>/dev/null || cur=
  { read -r peak <"$cg/memory.peak"; } 2>/dev/null || peak=
  if [ -r "$cg/memory.stat" ]; then
    while read -r k v; do
      case $k in
        anon) anon=$v ;;
        file)
          file=$v
          break
          ;;
      esac
    done <"$cg/memory.stat" 2>/dev/null
  fi
  if [ -r "$cg/memory.events" ]; then
    while read -r k v; do
      if [ "$k" = oom_kill ]; then
        oom=$v
        break
      fi
    done <"$cg/memory.events" 2>/dev/null
  fi
  if [ $((n % psi_every)) -eq 0 ]; then
    s10= st= f10= ft= sys10=
    if [ -r "$cg/memory.pressure" ]; then
      {
        read -r _ s10 _ _ st
        read -r _ f10 _ _ ft
      } <"$cg/memory.pressure" 2>/dev/null
      s10=${s10#avg10=} st=${st#total=} f10=${f10#avg10=} ft=${ft#total=}
    fi
    if [ -r /proc/pressure/memory ]; then
      read -r _ sys10 _ </proc/pressure/memory
      sys10=${sys10#avg10=}
    fi
  fi
  echo "$t,$cur,$anon,$file,$peak,$oom,$s10,$st,$f10,$ft,$sys10" >>"$out"
  n=$((n + 1))
  sleep "$dt"
done
