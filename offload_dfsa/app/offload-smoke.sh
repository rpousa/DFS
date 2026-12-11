#!/bin/bash
# offload-smoke.sh [N] - offload_dfsa step 1: a first end-to-end check of the three
# placements, run on the CENTRALOFFICE (or from the core: ./testbed-ctl.sh offload-smoke,
# from the PC: bash testbed.sh offload-smoke). Sends only app traffic, changes nothing.
#   app RTT from the UE to each server, through its slice (ping op, no compute)
#   calibration: ms per unit of work on the UE app's core and on app_co's (full speed)
#   N tasks per placement (default 20), for two workloads:
#     sha  40 MiB hashed per task (~100 ms on a 1.9 GHz Xeon D core), 100 kB payload
#     yolo YOLOX-tiny on a 640x480 JPEG frame
#   placements: ue (in ue_app, locally), co (app_co via eMBB, 192.168.72.135),
#               edge (app_e via URLLC, 192.168.82.135)
# Results: DFS/results/data/offload_smoke_<date>/ (one CSV per placement and workload).
# The edge placement is only "near" when the UE is served by cuup_e (3586): with cuup_co
# its URLLC traffic goes edge -> centraloffice -> edge. testbed-ctl.sh records which one.
set -u
HERE=$(cd "$(dirname "$0")" && pwd); DFS=$(cd "$HERE/../.." && pwd)
N=${1:-20}; NAME=offload_smoke_$(date +%Y%m%d_%H%M%S); OUT=$DFS/results/data/$NAME; mkdir -p "$OUT"
say() { echo "[offload-smoke] $*"; }
for c in ue_app app_co; do
  [ "$(docker inspect -f '{{.State.Running}}' $c 2>/dev/null)" = true ] \
    || { say "$c is not running (bash testbed.sh up, or ./testbed-ctl.sh app-build first)"; exit 1; }
done
B="python3 /app/offload_bench.py"
U="docker exec -u $(id -u):$(id -g) ue_app $B"
CO_SRV="--server 192.168.72.135:5555 --dev oaitun_ue1"
EDGE_SRV="--server 192.168.82.135:5555 --dev oaitun_ue1p2"

say "app RTT (UE -> server through the slice, no compute)"
$U ping $CO_SRV --n 20 2>&1 | sed 's/^/  co   /' | tee "$OUT/ping_co.txt"
$U ping $EDGE_SRV --n 20 2>&1 | sed 's/^/  edge /' | tee "$OUT/ping_edge.txt"

say "calibration at full speed"
docker exec ue_app $B calibrate --kind sha --work 16 --seconds 2 > "$OUT/calibrate_ue.json" 2>&1
docker exec app_co $B calibrate --kind sha --work 16 --seconds 2 > "$OUT/calibrate_co.json" 2>&1
docker exec ue_app $B calibrate --kind yolo --model yolox_tiny --seconds 3 >> "$OUT/calibrate_ue.json" 2>&1
docker exec app_co $B calibrate --kind yolo --model yolox_tiny --seconds 3 >> "$OUT/calibrate_co.json" 2>&1
sed 's/^/  ue   /' "$OUT/calibrate_ue.json"; sed 's/^/  co   /' "$OUT/calibrate_co.json"

say "$N tasks per placement"
for wl in "sha --work 40 --payload 100000" "yolo --model yolox_tiny --resize 640x480"; do
  k=${wl%% *}
  for p in ue co edge; do
    case $p in ue) srv="--server local" ;; co) srv=$CO_SRV ;; edge) srv=$EDGE_SRV ;; esac
    $U client $srv --placement $p --kind $wl --n "$N" --warmup 3 --timeout 10 \
       --out "/results/$NAME/${p}_$k.csv" --tag smoke 2>&1 | sed 's/^/  /'
  done
done
say "files in $OUT"
