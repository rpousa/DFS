#!/bin/bash
# netem.sh on MS [JITTER_MS] | off | status   - emulated distance between the centraloffice
# and the edge (offload_dfsa, plan section 2). Run on BOTH hosts (./testbed-ctl.sh netem
# does): each delays every packet it sends to the other by MS ms, so the round trip between
# them grows by 2*MS. That is the F1-U path from the DU (edge) to a CU-UP at the
# centraloffice, N3 between them and N4 from the edge's side; the radio and every other
# host are untouched. A prio qdisc with 4 bands replaces this LAN interface's root qdisc:
# bands 1-3 carry everything as before, band 4 (netem) only what the filter sends there.
# "off" deletes the root qdisc, which puts the interface's default back.
set -u
cd "$(dirname "$0")"
. ./testbed-hosts.env
ME=""; for ip in $(hostname -I); do case $ip in "$CO_IP") ME=co ;; "$EDGE_IP") ME=edge ;; esac; done
case $ME in co) PEER=$EDGE_IP ;; edge) PEER=$CO_IP ;; *) echo "[netem] not the centraloffice or the edge"; exit 1 ;; esac
DEV=$(ip route get "$PEER" | grep -oP 'dev \K\S+')
say() { echo "[netem] $ME ($DEV -> $PEER): $*"; }
case "${1:-status}" in
  on)
    MS=${2:?delay in ms}; JIT=${3:-}
    sudo -n tc qdisc replace dev "$DEV" root handle 1: prio bands 4 priomap 1 2 2 2 1 2 0 0 1 1 1 1 1 1 1 1 || exit 1
    sudo -n tc qdisc replace dev "$DEV" parent 1:4 handle 40: netem delay "${MS}ms" ${JIT:+"${JIT}ms"} || exit 1
    sudo -n tc filter del dev "$DEV" parent 1: 2>/dev/null
    sudo -n tc filter add dev "$DEV" parent 1: protocol ip prio 1 u32 match ip dst "$PEER/32" flowid 1:4 || exit 1
    say "on, ${MS} ms${JIT:+ ± ${JIT} ms} one way" ;;
  off)
    sudo -n tc qdisc del dev "$DEV" root 2>/dev/null
    say "off" ;;
  status)
    d=$(tc qdisc show dev "$DEV" | grep -oP 'netem .*delay \K[0-9.]+[mu]?s( +[0-9.]+[mu]?s)?')
    if [ -n "$d" ]; then say "delay $d one way"; else say "off"; fi
    tc -s qdisc show dev "$DEV" | grep -A2 netem | sed 's/^/  /' ;;
  *) sed -n 2,11p "$0"; exit 1 ;;
esac
