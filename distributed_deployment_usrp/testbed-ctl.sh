#!/bin/bash
# testbed-ctl.sh <command> ...   -- run on the CORE (one-time: ./ssh-setup.sh --sudo)
#
#   deploy [--pull] [--fresh] [--no-reboot]
#        core -> centraloffice -> edge -> UE, each host's deploy script over ssh,
#        non-interactive (prompts answered "no"); --fresh tears every stack down
#        first, --pull does git pull on all three hosts, --no-reboot keeps the N310s
#   down          stop the stacks on edge, centraloffice and core
#   status        containers, where cuup_co runs, one ping per slice, reloc-ctl
#   campaign [-n REPS] [-s "SEQUENCE"] [--load RATE] [--settle S]
#        repeats SEQUENCE (default "reloc reloc cr mig back") REPS times (3);
#        every run is measured on all three hosts and collected on the
#        CENTRALOFFICE in results/campaign_<date>/ (campaign.csv, one folder per run)
#   run MODE      one measured run: reloc | cr | mig | back
#   stop          kill leftover samplers, captures and extra pings (after a Ctrl-C)
#
# Each run collects:
#   pings      eMBB (cr-test/cr-migrate) + URLLC and mIoT, 100/s each: gap, loss, RTT
#   steps      hold, checkpoint, copy, redirect, restore, resume (or relocation procedure_ms)
#   energy     RAPL package (+DRAM) on core, centraloffice, edge at 10 Hz: baseline power,
#              energy in the interruption window and the extra over baseline
#   cpu/net    host CPU, cgroup CPU of cuup_co where it runs, LAN bytes (checkpoint copy)
#   signalling SCTP packets in the CU-CP (E1/F1/NG) and FlexRIC (E2) namespaces on the core
#   load       optional iperf3 UDP downlink on eMBB (--load 50M): throughput dip and loss
# Clock offsets of the hosts vs the core are measured per run (ssh round trip).
set -u
cd "$(dirname "$0")"; HERE=$PWD
. ./testbed-hosts.env
CO="$CO_USER@$CO_IP"; EDGE="$EDGE_USER@$EDGE_IP"
SSH="ssh -o BatchMode=yes -o ConnectTimeout=5"
# "cd ... ||" and not "cd ... &&": with "&&" a trailing & would background the cd too
R() { local h=$1; shift; $SSH "$h" "cd $TB_DFS || exit 1; $*"; }
say() { echo "[testbed] $*"; }
[ "$(id -u)" = 0 ] && { echo "[testbed] run it as your user, not with sudo (the keys and sudo -n are set up for the user)"; exit 1; }
LOGS=$HERE/logs/testbed; mkdir -p "$LOGS" 2>/dev/null
[ -w "$LOGS" ] || sudo -n chown -R "$(id -un):$(id -gn)" "$LOGS" 2>/dev/null

need_access() {
  local bad=0
  sudo -n true 2>/dev/null || { say "core: no passwordless sudo"; bad=1; }
  for h in "$CO" "$EDGE"; do
    $SSH "$h" true 2>/dev/null || { say "no key login to $h"; bad=1; continue; }
    $SSH "$h" "sudo -n true" 2>/dev/null || { say "$h: no passwordless sudo"; bad=1; }
  done
  [ $bad = 0 ] || { say "run ./ssh-setup.sh --sudo first"; exit 1; }
}
filt() { grep --line-buffered -E "STAGE|WARN|ERROR|✗|All 3 slices|PDU sessions"; }

deploy() {
  local pull=0 fresh=0 nr=""
  for a in "$@"; do case $a in --pull) pull=1 ;; --fresh) fresh=1 ;; --no-reboot) nr=--no-reboot ;; esac; done
  need_access
  local ts; ts=$(date +%Y%m%d_%H%M%S)
  if [ $pull = 1 ]; then
    say "git pull on all hosts"; git pull -q; R "$CO" "git pull -q"; R "$EDGE" "git pull -q"
  fi
  [ $fresh = 1 ] && down
  say "1/4 core  (log $LOGS/deploy_${ts}_core.log)"
  ./deploy-core.sh </dev/null 2>&1 | tee "$LOGS/deploy_${ts}_core.log" | filt
  say "2/4 centraloffice"
  R "$CO" "./deploy-centraloffice.sh </dev/null" 2>&1 | tee "$LOGS/deploy_${ts}_co.log" | filt
  say "3/4 edge (N310 reboot, DU, migration target)"
  R "$EDGE" "./deploy-edge.sh $nr </dev/null" 2>&1 | tee "$LOGS/deploy_${ts}_edge.log" | filt
  say "4/4 UE"
  R "$CO" "./deploy-ue.sh $nr </dev/null" 2>&1 | tee "$LOGS/deploy_${ts}_ue.log" | filt
  status
}

down() {
  say "stopping edge, centraloffice, core"
  R "$EDGE" "docker compose -f docker-compose-edge.yml --profile migrate down" 2>&1 | tail -1
  R "$CO" "docker compose -f docker-compose-centraloffice.yml down" 2>&1 | tail -1
  docker compose -f docker-compose-core.yml down 2>&1 | tail -1
}

slice_pings() {   # one line: eMBB/URLLC/mIoT ok or FAIL
  R "$CO" 'for s in "oaitun_ue1 192.168.72.135 eMBB" "oaitun_ue1p2 192.168.82.135 URLLC" "oaitun_ue1p3 192.168.72.31 mIoT"; do
     set -- $s; docker exec ue_0 ping -c 2 -W 2 -I $1 $2 >/dev/null 2>&1 && printf "%s ok  " $3 || printf "%s FAIL  " $3; done'
}
where_cuup() {
  local a b; a=$(R "$CO" "docker inspect -f '{{.State.Status}}' cuup_co" 2>/dev/null); b=$(R "$EDGE" "docker inspect -f '{{.State.Status}}' cuup_co" 2>/dev/null)
  [ "$a" = running ] && echo co && return; [ "$b" = running ] && echo edge && return; echo none
}
status() {
  say "core:  $(docker ps -q | wc -l) containers, cucp $(docker inspect -f '{{.State.Status}}' cucp 2>/dev/null)"
  say "co:    $(R "$CO" 'docker ps -q | wc -l') containers, ue_0 $(R "$CO" "docker inspect -f '{{.State.Status}}' ue_0" 2>/dev/null)"
  say "edge:  $(R "$EDGE" 'docker ps -q | wc -l') containers, du_e1 $(R "$EDGE" "docker inspect -f '{{.State.Status}}' du_e1" 2>/dev/null)"
  say "cuup_co runs on: $(where_cuup)"
  say "slices: $(slice_pings)"
  say "reloc-ctl: $(curl -s -m 3 http://$CORE_IP:8095/status | grep -o '"cuup": [0-9]*' | head -1)"
}

offset() {        # remote clock - core clock, seconds (ssh round trip midpoint)
  local a r b; a=$(date +%s.%N); r=$($SSH "$1" 'date +%s.%N'); b=$(date +%s.%N)
  awk -v a="$a" -v r="$r" -v b="$b" 'BEGIN {printf "%.4f", r - (a + b) / 2}'
}

stop_collectors() {   # samplers, captures and the extra pings/iperf on every host
  sudo -n pkill -f "[m]etrics-sampler.sh /tmp/tb" 2>/dev/null; sudo -n pkill -f "[t]cpdump .*-w /tmp/tb" 2>/dev/null
  R "$CO" "sudo -n pkill -f '[m]etrics-sampler.sh /tmp/tb'; docker exec ue_0 pkill -INT -f 'ping -D -i 0.01'; docker exec ue_0 pkill -INT iperf3; true" 2>/dev/null
  R "$EDGE" "sudo -n pkill -f '[m]etrics-sampler.sh /tmp/tb'; true" 2>/dev/null
  sleep 1
}

CAMP=""; IDX=0; LOAD=""; SETTLE=20
run_one() {
  local m=$1 cmd dur where
  case $m in
    reloc) cmd="MODE=reloc ./cr-test.sh"; dur=100 ;;
    cr)    cmd="./cr-test.sh";            dur=30 ;;
    mig)   cmd="./cr-migrate.sh";         dur=35 ;;
    back)  cmd="./cr-migrate.sh back";    dur=35 ;;
    *) say "unknown mode $m"; return 1 ;;
  esac
  where=$(where_cuup)
  case $m in
    reloc|cr|mig) [ "$where" = co ]   || { say "skip $m: cuup_co runs on '$where', needs co"; return 1; } ;;
    back)         [ "$where" = edge ] || { say "skip $m: cuup_co runs on '$where', needs edge"; return 1; } ;;
  esac
  R "$CO" "docker exec ue_0 ping -c 2 -W 2 -I oaitun_ue1 192.168.72.135 >/dev/null" || { say "skip $m: UE eMBB has no traffic"; return 1; }
  [ -z "$CAMP" ] && CAMP=campaign_$(date +%Y%m%d_%H%M%S) && R "$CO" "mkdir -p results/$CAMP"
  IDX=$((IDX+1)); local RUN="results/$CAMP/$(printf %02d $IDX)_$m" tag="tb$(date +%H%M%S)"
  R "$CO" "mkdir -p $RUN/samplers $RUN/core"
  local oco oed; oco=$(offset "$CO"); oed=$(offset "$EDGE")
  say "run $IDX: $m   (offsets co ${oco}s edge ${oed}s)"

  trap 'say "interrupted: stopping the collectors"; stop_collectors; exit 130' INT TERM
  # samplers on the three hosts, capture of the core's SCTP in the CU-CP and FlexRIC namespaces
  sudo -n bash -c "nohup bash $HERE/metrics-sampler.sh /tmp/$tag.core.csv 0.1 cuup_co >/dev/null 2>&1 </dev/null & echo \$! > /tmp/$tag.core.pid"
  for h in co edge; do
    local hh=$CO; [ $h = edge ] && hh=$EDGE
    R "$hh" "sudo -n bash -c 'nohup bash ./metrics-sampler.sh /tmp/$tag.$h.csv 0.1 cuup_co >/dev/null 2>&1 </dev/null & echo \$! > /tmp/$tag.$h.pid'"
  done
  for c in cucp flexric; do
    local pid; pid=$(docker inspect -f '{{.State.Pid}}' $c 2>/dev/null)
    [ -n "$pid" ] && [ "$pid" != 0 ] && sudo -n bash -c "nohup nsenter -t $pid -n tcpdump -i any -nn -w /tmp/$tag.$c.pcap sctp >/dev/null 2>&1 </dev/null & echo \$! > /tmp/$tag.$c.tcpdump.pid"
  done
  # the other two slices, 100 pings/s each (stopped together with the eMBB ping by the experiment)
  R "$CO" "nohup docker exec ue_0 ping -D -i 0.01 -W 1 -I oaitun_ue1p2 192.168.82.135 > $RUN/ping_urllc.txt 2>&1 </dev/null &
           nohup docker exec ue_0 ping -D -i 0.01 -W 1 -I oaitun_ue1p3 192.168.72.31 > $RUN/ping_miot.txt 2>&1 </dev/null &"
  if [ -n "$LOAD" ]; then
    R "$CO" "docker exec -d ext_dn_co iperf3 -s -1 -p 5301; sleep 1
             nohup docker exec ue_0 iperf3 -c 192.168.72.135 -B 12.1.1.2 -p 5301 -u -b $LOAD -R -t $dur -i 0.2 --json > $RUN/iperf.json 2>/dev/null </dev/null &"
  fi
  sleep 4                                     # baseline power before the event
  local t0; t0=$(date +%s)
  R "$CO" "$cmd" 2>&1 | tee "$LOGS/$tag.exp.log" | sed -u 's/^/    /' 
  local exp; exp=$(grep -oE 'results/(cr|mig)_[A-Za-z0-9]+' "$LOGS/$tag.exp.log" | tail -1)
  sleep 2

  # stop and collect
  stop_collectors; trap - INT TERM
  [ -n "$exp" ] && R "$CO" "mv $exp $RUN/exp"
  R "$CO" "cat > $RUN/experiment.log" < "$LOGS/$tag.exp.log"
  R "$CO" "cat > $RUN/samplers/core.csv" < /tmp/$tag.core.csv
  R "$CO" "cat /tmp/$tag.co.csv > $RUN/samplers/co.csv"
  $SSH "$EDGE" "cat /tmp/$tag.edge.csv" | R "$CO" "cat > $RUN/samplers/edge.csv"
  docker logs --since "$t0" cucp 2>&1 | grep -iE "CU-UP|rebound|gone|moving|complete|lost connection|Accepting" | R "$CO" "cat > $RUN/core/cucp.txt"
  docker exec flexric sh -c 'tail -40 /usr/local/etc/flexric_logs/reloc_ctl.log' 2>/dev/null | R "$CO" "cat > $RUN/core/reloc_ctl.txt"
  { for p in 38462:E1 38472:F1 38412:NG; do
      echo "${p#*:} $(sudo -n tcpdump -nn -r /tmp/$tag.cucp.pcap 2>/dev/null | grep -cE "\.${p%:*}[ :]")"; done
    echo "E2 $(sudo -n tcpdump -nn -r /tmp/$tag.flexric.pcap 2>/dev/null | grep -cE '\.36421[ :]')"
  } | R "$CO" "cat > $RUN/core/signalling.txt"
  printf '{"mode":"%s","tag":"%s","start":%s,"load":"%s","off":{"core":0,"co":%s,"edge":%s}}\n' "$m" "$tag" "$t0" "$LOAD" "$oco" "$oed" | R "$CO" "cat > $RUN/meta.json"
  R "$CO" "python3 analyze-run.py $RUN results/$CAMP/campaign.csv" | sed 's/^/[testbed]   /'
  sudo -n rm -f /tmp/$tag.*; R "$CO" "sudo -n rm -f /tmp/$tag.*"; R "$EDGE" "sudo -n rm -f /tmp/$tag.*"
}

report() {
  R "$CO" "python3 - results/$CAMP/campaign.csv" <<'PY'
import csv, sys, statistics as st
rows = list(csv.DictReader(open(sys.argv[1])))
cols = ["embb_gap_s", "embb_lost", "urllc_gap_s", "miot_gap_s", "frozen_s", "procedure_ms", "checkpoint_mb",
        "co_e_event_extra_j", "edge_e_event_extra_j", "core_e_event_extra_j", "co_net_tx_mb_full", "sig_E1"]
f = lambda v: float(v) if v not in ("", None) else None
print(f"{'mode':7}{'n':>3}  " + "  ".join(f"{c:>20}" for c in cols))
for m in sorted({r["mode"] for r in rows}):
    rs = [r for r in rows if r["mode"] == m]
    cells = []
    for c in cols:
        v = [f(r.get(c)) for r in rs if f(r.get(c)) is not None]
        cells.append(f"{st.mean(v):>12.3f} ±{(st.stdev(v) if len(v) > 1 else 0):>6.3f}" if v else f"{'-':>20}")
    print(f"{m:7}{len(rs):>3}  " + "  ".join(cells))
PY
}

campaign() {
  local n=3 seq="reloc reloc cr mig back"
  while [ $# -gt 0 ]; do case $1 in
    -n) n=$2; shift ;; -s) seq=$2; shift ;; --load) LOAD=$2; shift ;; --settle) SETTLE=$2; shift ;; esac; shift; done
  need_access
  CAMP=campaign_$(date +%Y%m%d_%H%M%S); R "$CO" "mkdir -p results/$CAMP"
  printf '{"reps":%s,"sequence":"%s","load":"%s","settle":%s,"started":"%s","git":"%s"}\n' "$n" "$seq" "$LOAD" "$SETTLE" "$(date -Is)" "$(git rev-parse --short HEAD)" \
    | R "$CO" "cat > results/$CAMP/campaign.json"
  say "campaign $CAMP: $n x [$seq]${LOAD:+, load $LOAD}  -> centraloffice:$TB_DFS/results/$CAMP"
  for r in $(seq 1 "$n"); do
    for m in $seq; do run_one "$m"; sleep "$SETTLE"; done
  done
  say "summary (mean ± sd per mode):"; report
}

case "${1:-}" in
  deploy) shift; deploy "$@" ;;
  down) down ;;
  status) status ;;
  campaign) shift; campaign "$@" ;;
  stop) stop_collectors; say "collectors stopped on all hosts" ;;
  run) shift; need_access; run_one "${1:?mode: reloc|cr|mig|back}"; report ;;
  *) sed -n 2,30p "$0"; exit 1 ;;
esac
