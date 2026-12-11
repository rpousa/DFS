#!/bin/bash
# measure.sh start TAG CT [CT...]  |  stop TAG [DEST | -]
# Per-run measurements on this host for the offload_dfsa Study A driver (app/study-a.sh):
#   sampler.csv   metrics-sampler.sh at 10 Hz: RAPL package/DRAM energy, host CPU, LAN
#                 bytes, CPU time and memory of the first container
#   perf.txt      perf stat -a, cycles and instructions per container cgroup
#                 (--for-each-cgroup), from start to stop
#   cpustat_<ct>_{before,after}.txt   the container's cgroup cpu.stat (usage, throttling)
#   containers.txt                    name -> id of each container
# start begins all of it in /tmp/tbm_TAG; stop ends it and copies the folder to DEST, or
# writes it as a tar stream to stdout with "-" (for another host to unpack).
set -u
cd "$(dirname "$0")/.."                                  # offload_dfsa
CMD=${1:?start|stop}; TAG=${2:?tag}; D=/tmp/tbm_$TAG; shift 2
cg() { local id; id=$(docker inspect -f '{{.Id}}' "$1" 2>/dev/null) && echo "system.slice/docker-$id.scope"; }
case $CMD in
  start)
    rm -rf "$D"; mkdir -p "$D"
    cgs=""
    for c in "$@"; do
      p=$(cg "$c") || { echo "[measure] no container $c here" >&2; continue; }
      echo "$c ${p#system.slice/docker-}" | sed 's/\.scope$//' >> "$D/containers.txt"
      cat "/sys/fs/cgroup/$p/cpu.stat" > "$D/cpustat_${c}_before.txt" 2>/dev/null
      cgs="${cgs:+$cgs,}$p"
    done
    sudo -n bash -c "nohup bash ./metrics-sampler.sh $D/sampler.csv 0.1 ${1:-none} >/dev/null 2>&1 </dev/null & echo \$! > $D/sampler.pid"
    if [ -n "$cgs" ] && command -v perf >/dev/null; then
      sudo -n bash -c "LC_ALL=C nohup perf stat -a -x, -e cycles,instructions --for-each-cgroup $cgs -o $D/perf.txt >/dev/null 2>$D/perf.err </dev/null & echo \$! > $D/perf.pid"
    fi ;;
  stop)
    [ -d "$D" ] || { echo "[measure] nothing started for $TAG" >&2; exit 1; }
    pids=""
    [ -f "$D/perf.pid" ] && { p=$(cat "$D/perf.pid"); sudo -n kill -INT "$p" 2>/dev/null; pids="$pids $p"; }
    [ -f "$D/sampler.pid" ] && { p=$(cat "$D/sampler.pid"); sudo -n kill -TERM "$p" 2>/dev/null; pids="$pids $p"; }
    for _ in $(seq 1 30); do                  # until both have written their last lines
      alive=0; for p in $pids; do sudo -n kill -0 "$p" 2>/dev/null && alive=1; done
      [ $alive = 0 ] && break; sleep 0.1
    done
    while read -r c id; do
      cat "/sys/fs/cgroup/system.slice/docker-$id.scope/cpu.stat" > "$D/cpustat_${c}_after.txt" 2>/dev/null
    done < "$D/containers.txt"
    sudo -n chown -R "$(id -u):$(id -g)" "$D" 2>/dev/null
    rm -f "$D"/*.pid
    case "${1:-}" in
      -) tar -C "$D" -cf - . ;;
      "") echo "$D" ;;
      *) mkdir -p "$1" && cp -a "$D"/. "$1"/ ;;
    esac
    [ -n "${1:-}" ] && rm -rf "$D" ;;
  *) sed -n 2,11p "$0"; exit 1 ;;
esac
