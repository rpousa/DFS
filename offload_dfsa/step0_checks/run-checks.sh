#!/bin/bash
# run-checks.sh - step 0 of offload_dfsa, run on the CORE (on another machine it makes
# only that machine's own report):
#   bash offload_dfsa/step0_checks/run-checks.sh [--uplink]
# or from the core: ./testbed-ctl.sh checks [--uplink], from the PC: bash testbed.sh checks [--uplink]
# Runs check-host.sh on the core, the centraloffice and the edge (over ssh, nothing to
# install there) and keeps one report per host in DFS/results/data/offload_checks_<date>/.
# --uplink also measures the UE's uplink per slice (iperf3 TCP, 10 s, UE -> eMBB and
# URLLC data networks): needs the UE attached; it only sends traffic, changes nothing.
set -u
HERE=$(cd "$(dirname "$0")" && pwd); DFS=$(cd "$HERE/../.." && pwd)
. "$HERE/../testbed-hosts.env"            # offload_dfsa/testbed-hosts.env
OUT="$DFS/results/data/offload_checks_$(date +%Y%m%d_%H%M%S)"; mkdir -p "$OUT"
SSH="ssh -o BatchMode=yes -o ConnectTimeout=8"
say() { echo "[step0] $*"; }

# which of the three is this machine? (its own report is made locally, the others over ssh)
ME=""; for ip in $(hostname -I 2>/dev/null); do
  case $ip in "$CORE_IP") ME=core ;; "$CO_IP") ME=co ;; "$EDGE_IP") ME=edge ;; esac
done
if [ -z "$ME" ]; then
  say "this machine has none of the addresses in testbed-hosts.env: it is treated as the core"
elif [ "$ME" != core ]; then
  say "this is the $ME, not the core: only the core has key login to the others."
  say "run it on the core for all three; here only this machine's own report is made."
fi
for h in core co edge; do
  case $h in core) t="$CORE_USER@$CORE_IP" ;; co) t="$CO_USER@$CO_IP" ;; edge) t="$EDGE_USER@$EDGE_IP" ;; esac
  if [ "$h" = "${ME:-core}" ]; then say "$h (this machine) ..."; bash "$HERE/check-host.sh" > "$OUT/$h.txt" 2>&1; continue; fi
  [ "$ME" = core ] || [ -z "$ME" ] || continue
  say "$h ..."
  $SSH "$t" 'bash -s' < "$HERE/check-host.sh" > "$OUT/$h.txt" 2>&1 || say "$h: ssh failed, see $OUT/$h.txt"
done

if [ "${1:-}" = --uplink ] && [ -n "$ME" ] && [ "$ME" != core ]; then
  say "--uplink skipped: it needs the core's key login to the centraloffice and the edge"
elif [ "${1:-}" = --uplink ]; then
  say "uplink per slice (10 s each)"
  co="$CO_USER@$CO_IP"; edge="$EDGE_USER@$EDGE_IP"
  {
    for s in "eMBB 12.1.1.2 192.168.72.135 ext_dn_co $co" "URLLC 13.1.1.2 192.168.82.135 ext_dn_e $edge"; do
      set -- $s
      $SSH "$5" "docker exec -d $4 iperf3 -s -1 -p 5310" && sleep 1
      r=$($SSH "$co" "docker exec ue_0 iperf3 -c $3 -B $2 -p 5310 -t 10 --json" 2>/dev/null \
          | python3 -c 'import json,sys; j=json.load(sys.stdin); print(round(j["end"]["sum_received"]["bits_per_second"]/1e6, 2))' 2>/dev/null)
      echo "uplink_${1}_mbps=${r:-failed}"
    done
  } | tee "$OUT/uplink.txt"
fi

echo
for h in core co edge; do
  [ -f "$OUT/$h.txt" ] || continue
  echo "---- $h"; sed -n '/^== summary/,$p' "$OUT/$h.txt" | tail -n +2
done
say "reports: $OUT"
