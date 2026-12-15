#!/bin/bash
# metrics-sampler.sh <out.csv> [interval_s=0.1] [container=cuup_co]
# Samples this host until SIGTERM/SIGINT, one CSV line per interval:
#   t          epoch seconds (this host's clock)
#   pkg_uj     RAPL package energy, all sockets (cumulative, wraps at max_range)
#   dram_uj    RAPL DRAM energy if the CPU exposes it
#   cpu_busy cpu_total   /proc/stat jiffies (all CPUs)
#   net_rx net_tx        bytes on the interface towards 192.168.1.0/24 (the LAN
#                        between the hosts: checkpoint copies, GTP-U, E1...)
#   ct_cpu_us ct_mem     cgroup CPU time / memory of <container> if it runs here
# Run as root (RAPL counters are root-only since 2020 kernels). Used by
# testbed-ctl.sh campaign on all three hosts.
# The loop uses bash builtins only (no fork per sample: $EPOCHREALTIME, read,
# read -t as sleep) and runs at nice 19, so it adds next to no load to the
# host it measures (the edge runs the real-time DU).
set -u
export LC_ALL=C                     # "." as decimal point in $EPOCHREALTIME
renice -n 19 $$ >/dev/null 2>&1
OUT=${1:?usage: $0 <out.csv> [interval_s] [container]}; IV=${2:-0.1}; CT=${3:-cuup_co}
pk=(); dr=(); maxr=0
for d in /sys/class/powercap/intel-rapl:[0-9]*; do
  [ -r "$d/energy_uj" ] || continue
  case "$(cat "$d/name" 2>/dev/null)" in
    package-*) pk+=("$d/energy_uj"); maxr=$(cat "$d/max_energy_range_uj" 2>/dev/null || echo 0) ;;
    dram)      dr+=("$d/energy_uj") ;;
  esac
done
IF=$(ip -o route get 192.168.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}')
cgdir() { local id; id=$(docker inspect -f '{{.Id}}' "$CT" 2>/dev/null) && echo "/sys/fs/cgroup/system.slice/docker-$id.scope"; }
CG=$(cgdir); n=0
exec {SLP}<> <(:)                   # read -t on this fd = sleep without a fork
stop=0; trap 'stop=1' TERM INT
{
  echo "# host=$(hostname) if=${IF:-?} rapl_pkg=${#pk[@]} rapl_dram=${#dr[@]} max_range_uj=$maxr container=$CT interval=$IV"
  echo "t,pkg_uj,dram_uj,cpu_busy,cpu_total,net_rx,net_tx,ct_cpu_us,ct_mem"
} > "$OUT"
while [ $stop = 0 ]; do
  t=$EPOCHREALTIME
  p=0; for f in "${pk[@]}"; do read -r v < "$f"; p=$((p+v)); done
  q=""; if [ ${#dr[@]} -gt 0 ]; then q=0; for f in "${dr[@]}"; do read -r v < "$f"; q=$((q+v)); done; fi
  read -r _ u ni s idle io irq sirq st _ < /proc/stat
  busy=$((u+ni+s+irq+sirq+st)); tot=$((busy+idle+io))
  rx=""; tx=""; [ -n "$IF" ] && { read -r rx < /sys/class/net/$IF/statistics/rx_bytes; read -r tx < /sys/class/net/$IF/statistics/tx_bytes; }
  # the container may appear later (restored here) or go away (moved off)
  n=$((n+1)); [ $((n % 50)) = 0 ] && [ ! -d "${CG:-/nonexistent}" ] && CG=$(cgdir)
  cu=""; cm=""
  if [ -n "$CG" ] && [ -r "$CG/cpu.stat" ]; then
    while read -r k v; do [ "$k" = usage_usec ] && { cu=$v; break; }; done < "$CG/cpu.stat"
    read -r cm < "$CG/memory.current"
  fi
  echo "$t,$p,$q,$busy,$tot,$rx,$tx,$cu,$cm" >> "$OUT"
  read -r -t "$IV" -u $SLP _ || true
done
