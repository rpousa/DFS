#!/bin/bash
# testbed-ctl.sh <command> ...   -- run on the CORE (one-time: ./ssh-setup.sh --sudo)
#
#   deploy (or up) [--pull] [--fresh] [--no-reboot]
#        core -> centraloffice -> edge -> UE, each host's deploy script over ssh,
#        non-interactive (prompts answered "no"); --fresh tears every stack down
#        first, --pull does git pull on all three hosts, --no-reboot keeps the N310s;
#        if the UE does not get its 3 slices it is recreated up to UE_RETRIES=2 times
#   down          stop the stacks on edge, centraloffice and core, the log agents and collectors
#   status        containers, where cuup_co runs, one ping per slice, reloc-ctl
#   campaign [-n REPS] [-s "SEQUENCE"] [--load RATE] [--settle S]
#        (a UE without traffic is recreated once before a run is skipped; UE_RECOVER=0 to skip that)
#        repeats SEQUENCE (default "reloc reloc cr mig back") REPS times (3);
#        every run is measured on all three hosts and collected on the
#        CENTRALOFFICE in DFS/results/data/campaign_<date>/ (campaign.csv, one folder per run)
#   run MODE      one measured run: reloc | cr | mig | back
#   diag          why the UE has no traffic (ue_0, tunnels, cuup_co, logs)
#   stop          kill leftover samplers, captures and extra pings (after a Ctrl-C)
#   checks [--uplink]   offload_dfsa step 0: CPU/RAM/CRIU/RAPL report of the three hosts
#                 (--uplink: UE uplink per slice); kept in DFS/results/data/offload_checks_<date>
#                 on the core and copied to the centraloffice (fetch-results.sh gets it from there)
#   upf-dump      offload_dfsa step 0b(1): CRIU dump of the running upf_co on the centraloffice
#                 (eMBB stops ~0.5 s); DFS/results/data/upf_dump_<date> on the centraloffice
#   upf-restore   offload_dfsa step 0b(2): checkpoint + restore of upf_co (holder layout, eMBB
#                 stops ~1 s), with the SMF's log; DFS/results/data/upf_restore_<date> on the centraloffice
#   tun-probe     can CRIU restore a process holding a tun device in the holder layout? Two
#                 throw-away containers on the centraloffice, testbed untouched; tun_probe_<date>
#   criu-tun [--install|--status|--uninstall]   build CRIU 4.3 with the tun fix (criu_tun/)
#                 on the centraloffice and the edge, self-test it; --install puts it in /usr/local/sbin
#   app-build     build the offload-bench image (app/) on the centraloffice and the edge
#   app           the apps: ue_app, app_co, app_e running? app RTT from the UE to both servers
#   offload-smoke [N]   step 1 first check: N tasks (20) per placement (ue, co, edge), sha + yolo,
#                 with the serving CU-UP and netem recorded; results/data/offload_smoke_<date>
#   netem MS [JITTER] | off | status   emulated centraloffice <-> edge distance, MS one way (netem.sh)
#   pull          git pull on the core, the centraloffice and the edge
#   offload [--preset oat|quick] [--n N] [--reps R] [--seed S] [--only co,edge,ue]   Study A:
#                 every configuration on its placement's CU-UP, with UE quota, netem, cycles,
#                 energy; results/data/offload_studyA_<date> with summary and figures
# Stacks started from another folder (another compose project, e.g. the old
# distributed_deployment_usrp) are brought down too: compose-down.sh.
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
ANALYSIS=../results/cuup_results.py      # DFS/results, relative to this folder on every host
RES=../results/data                       # DFS/results/data: campaigns (on the centraloffice)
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
  stop_collectors                 # host processes survive a redeploy: never deploy next to a leftover sampler
  local ts; ts=$(date +%Y%m%d_%H%M%S)
  if [ $pull = 1 ]; then
    say "git pull on all hosts"; git pull -q; R "$CO" "git pull -q"; R "$EDGE" "git pull -q"
  fi
  [ $fresh = 1 ] && down
  # each step must finish (exit 0) before the next one starts; the full output is in the log
  step() { local name=$1 log=$LOGS/deploy_${ts}_$1.log; shift
    "$@" </dev/null 2>&1 | tee "$log" | filt; local rc=${PIPESTATUS[0]}
    [ "$rc" = 0 ] || say "$name: deploy exited with $rc, see $log"; return "$rc"; }
  say "1/4 core  (logs in $LOGS/deploy_${ts}_*.log)"
  step core ./deploy-core.sh || { say "stopped: the other hosts need the core"; return 1; }
  say "2/4 centraloffice"
  step co R "$CO" "./deploy-centraloffice.sh </dev/null" || { say "stopped"; return 1; }
  say "3/4 edge (N310 reboot, DU, migration target)"
  step edge R "$EDGE" "./deploy-edge.sh $nr </dev/null" || { say "stopped"; return 1; }
  say "4/4 UE"
  step ue R "$CO" "./deploy-ue.sh $nr </dev/null"
  # a first attach that fails on the radio is common: show why, then recreate the UE (up to UE_RETRIES times)
  local i
  for i in $(seq 1 "${UE_RETRIES:-2}"); do
    slice_pings | grep -q FAIL || break
    say "UE not up (try $i of ${UE_RETRIES:-2}): $(slice_pings)"; diag_radio
    step ue_retry$i R "$CO" "./deploy-ue.sh --restart </dev/null"
  done
  status
}

down() {
  stop_collectors
  say "stopping the relocation log agents"
  R "$EDGE" "bash ./reloc_agent.sh stop" 2>/dev/null; R "$CO" "bash ./reloc_agent.sh stop" 2>/dev/null; bash ./reloc_agent.sh stop 2>/dev/null
  say "stopping edge, centraloffice, core (cadvisor and node_exporter stay)"
  R "$EDGE" "bash ./compose-down.sh docker-compose-edge.yml --profile migrate --profile apps" 2>&1 | lastline
  R "$CO" "bash ./compose-down.sh docker-compose-centraloffice.yml --profile apps" 2>&1 | lastline
  bash ./compose-down.sh docker-compose-core.yml 2>&1 | lastline
}
lastline() { awk '/^\[down\]/ {print; next} {l = $0} END {if (l != "") print l}'; }

checks() {        # offload_dfsa step 0 (step0_checks/run-checks.sh), reports copied to the centraloffice
  need_access
  local before d rc; before=$(ls -d "$RES"/offload_checks_* 2>/dev/null | tail -1)
  bash step0_checks/run-checks.sh "$@"; rc=$?
  d=$(ls -d "$RES"/offload_checks_* 2>/dev/null | tail -1)
  [ -n "$d" ] && [ "$d" != "$before" ] || { say "no new report folder in $RES"; return 1; }
  R "$CO" "mkdir -p $RES" && scp -q -r -o BatchMode=yes "$d" "$CO:${TB_DFS%/*}/results/data/" \
    && R "$CO" "touch $RES/${d##*/}/DONE" \
    && say "copied to the centraloffice: DFS/results/data/${d##*/} (bash testbed.sh fetches it to the PC)" \
    || say "copy to the centraloffice failed: the reports are on the core in $d"
  return $rc
}
apps() {          # offload_dfsa apps: running, and the app RTT from the UE through each slice
  say "apps: ue_app $(cstate "$CO" ue_app), app_co $(cstate "$CO" app_co), app_e $(cstate "$EDGE" app_e)"
  R "$CO" "docker exec ue_app python3 /app/offload_bench.py ping --server 192.168.64.142:5555 --dev oaitun_ue1 --n 10 2>&1 | tail -1 | cut -c1-90" | sed 's/^/    co   (eMBB)  /'
  R "$CO" "docker exec ue_app python3 /app/offload_bench.py ping --server 192.168.82.135:5555 --dev oaitun_ue1p2 --n 10 2>&1 | tail -1 | cut -c1-90" | sed 's/^/    edge (URLLC) /'
}
offload_smoke() { # offload_dfsa step 1 first check, on the centraloffice, plus what the run depends on
  local before d sv
  before=$(R "$CO" "ls -d $RES/offload_smoke_* 2>/dev/null | tail -1")
  sv=$(cucp_serving)
  say "UE served by CU-UP ${sv#* } (3585 cuup_co, 3586 cuup_e); netem: $(R "$CO" "bash ./netem.sh status 2>&1 | head -1 | sed 's/.*: //'")"
  [ "${sv#* }" = 3585 ] && say "note: with cuup_co the edge placement's URLLC traffic goes edge -> centraloffice -> edge"
  R "$CO" "bash app/offload-smoke.sh $1"; local rc=$?
  d=$(R "$CO" "ls -d $RES/offload_smoke_* 2>/dev/null | tail -1")
  [ -n "$d" ] && [ "$d" != "$before" ] || return 1
  R "$EDGE" "docker exec app_e python3 /app/offload_bench.py calibrate --kind sha --work 16 --seconds 2; docker exec app_e python3 /app/offload_bench.py calibrate --kind yolo --model yolox_tiny --seconds 3" 2>&1 \
    | R "$CO" "cat > $d/calibrate_edge.json"
  R "$CO" "sed 's/^/  edge /' $d/calibrate_edge.json"
  printf 'serving_cuup=%s\nnetem_co=%s\nnetem_edge=%s\n' "${sv#* }" "$(R "$CO" "bash ./netem.sh status 2>&1 | head -1")" "$(R "$EDGE" "bash ./netem.sh status 2>&1 | head -1")" \
    | R "$CO" "cat > $d/context.env"
  R "$CO" "touch $d/DONE"
  return $rc
}
upf_restore() {   # offload_dfsa step 0b(2) (step0b_upf_criu/upf-restore-test.sh) on the centraloffice + the SMF's log
  need_access
  local before rc d since; before=$(R "$CO" "ls -d $RES/upf_restore_* 2>/dev/null | tail -1"); since=$(date -Is)
  R "$CO" "bash step0b_upf_criu/upf-restore-test.sh"; rc=$?
  d=$(R "$CO" "ls -d $RES/upf_restore_* 2>/dev/null | tail -1")
  [ -n "$d" ] && [ "$d" != "$before" ] || return 1
  docker logs --since "$since" smf 2>&1 | R "$CO" "cat > $d/smf_log.txt"
  say "SMF log during the test (PFCP, association, heartbeat):"
  R "$CO" "grep -iE 'pfcp|association|heartbeat|upf|error|fail' $d/smf_log.txt | tail -15" | sed 's/^/    /'
  R "$CO" "touch $d/DONE"
  return $rc
}
upf_dump() {      # offload_dfsa step 0b(1) (step0b_upf_criu/upf-dump-test.sh) on the centraloffice
  need_access
  local before rc; before=$(R "$CO" "ls -d $RES/upf_dump_* 2>/dev/null | tail -1")
  R "$CO" "bash step0b_upf_criu/upf-dump-test.sh"; rc=$?
  R "$CO" "d=\$(ls -d $RES/upf_dump_* 2>/dev/null | tail -1); [ -n \"\$d\" ] && [ \"\$d\" != '$before' ] && touch \"\$d/DONE\""
  return $rc
}

slice_pings() {   # one line: eMBB/URLLC/mIoT ok or FAIL
  R "$CO" 'for s in "oaitun_ue1 192.168.72.135 eMBB" "oaitun_ue1p2 192.168.82.135 URLLC" "oaitun_ue1p3 192.168.72.31 mIoT"; do
     set -- $s; docker exec ue_0 ping -c 2 -W 2 -I $1 $2 >/dev/null 2>&1 && printf "%s ok  " $3 || printf "%s FAIL  " $3; done'
}
where_cuup() {
  local a b; a=$(R "$CO" "docker inspect -f '{{.State.Status}}' cuup_co" 2>/dev/null); b=$(R "$EDGE" "docker inspect -f '{{.State.Status}}' cuup_co" 2>/dev/null)
  [ "$a" = running ] && echo co && return; [ "$b" = running ] && echo edge && return; echo none
}
cstate() {        # cstate <host or "" for the core> <container>: running/exited/... or absent
  local v
  if [ -n "$1" ]; then v=$(R "$1" "docker inspect -f '{{.State.Status}}' $2 2>/dev/null"); else v=$(docker inspect -f '{{.State.Status}}' "$2" 2>/dev/null); fi
  echo "${v:-absent}"
}
status() {
  say "core:  $(docker ps -q | wc -l) containers, cucp $(cstate "" cucp)"
  say "co:    $(R "$CO" 'docker ps -q | wc -l') containers, ue_0 $(cstate "$CO" ue_0)"
  say "edge:  $(R "$EDGE" 'docker ps -q | wc -l') containers, du_e1 $(cstate "$EDGE" du_e1)"
  say "cuup_co: co $(cstate "$CO" cuup_co), edge $(cstate "$EDGE" cuup_co)  -> runs on $(where_cuup)"
  say "slices: $(slice_pings)"
  say "apps: ue_app $(cstate "$CO" ue_app), app_co $(cstate "$CO" app_co), app_e $(cstate "$EDGE" app_e)"
  local left; left=$(R "$CO" "pgrep -fc '[m]etrics-sampler.sh /tmp/tb'; docker exec ue_0 pgrep -fc 'ping -D -i 0.01'" 2>/dev/null | awk '{n+=$1} END {print n+0}')
  [ "${left:-0}" -gt 0 ] 2>/dev/null && say "leftover samplers/pings on the centraloffice: $left (./testbed-ctl.sh stop)"
  say "reloc-ctl: $(curl -s -m 3 http://$CORE_IP:8095/status | grep -o '"cuup": [0-9]*' | head -1)"
}

diag() {          # why has the UE no traffic? one screen of facts
  say "diagnosis"
  R "$CO" 'echo "  ue_0:      $(docker inspect -f "{{.State.Status}} {{if .State.Running}}since {{.State.StartedAt}}{{else}}at {{.State.FinishedAt}} (exit {{.State.ExitCode}}){{end}}" ue_0 2>&1)"
     echo "  tun:       $(docker exec ue_0 sh -c "ip -br a | grep oaitun" 2>/dev/null | tr -s " " | paste -sd"|")"
     echo "  cuup_co:   $(docker inspect -f "{{.State.Status}} {{if .State.Running}}since {{.State.StartedAt}}{{else}}at {{.State.FinishedAt}} (exit {{.State.ExitCode}}){{end}}" cuup_co 2>&1), checkpoints: $(sudo -n ls /var/lib/docker/containers/$(docker inspect -f "{{.Id}}" cuup_co 2>/dev/null)/checkpoints 2>/dev/null | paste -sd" ")"
     p=$(docker inspect -f "{{.State.Pid}}" cuup_co 2>/dev/null); [ -n "$p" ] && [ "$p" != 0 ] && { r=$(sudo -n cat /proc/$p/net/sctp/assocs 2>/dev/null | awk "NR>1 {print \$13}"); e1=down; e2=down; echo "$r" | grep -qx 38462 && e1=up; echo "$r" | grep -qx 36421 && e2=up; echo "  cuup_co SCTP: E1 $e1, E2 $e2"; }
     echo "  ue_0 log:"; docker logs --tail 400 ue_0 2>&1 | grep -iE "RLF|radio link|out.of.sync|re-?establish|RRCSetup|Detach|deregist" | tail -5 | sed "s/^/    /"
     echo "  cuup_co log:"; docker logs --tail 200 cuup_co 2>&1 | grep -iE "E1|hold|error|assert" | tail -4 | sed "s/^/    /"' 2>&1
  say "  du_e1 (edge): $(R "$EDGE" "docker inspect -f '{{.State.Status}} {{if .State.Running}}since {{.State.StartedAt}}{{else}}at {{.State.FinishedAt}} (exit {{.State.ExitCode}}){{end}}' du_e1" 2>&1)"
  say "  CU-CP: $(docker logs --tail 300 cucp 2>&1 | grep -iE "CU-UP .* gone|rebound|Accepting new CU-UP|UE .* release|RLF" | tail -3 | paste -sd'|')"
  diag_core
  diag_radio
}
diag_core() {     # core side: disk, network functions, what AMF / CU-CP / FlexRIC said recently
  say "  core disk: $(df -P / /var/lib/docker 2>/dev/null | awk 'NR>1 {print $6" "$5}' | sort -u | paste -sd' ')"
  local c st down=""
  for c in mysql nrf amf smf pcf nssf udm udr ausf upf_core flexric cucp; do
    st=$(docker inspect -f '{{.State.Status}}' $c 2>/dev/null); [ "$st" = running ] || down="$down $c:${st:-absent}"
  done
  say "  core NFs not running:${down:- none}"
  say "  AMF (15 min): $(docker logs --since 15m amf 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -iE 'reject|fail|error|registration' | tail -3 | cut -c1-150 | paste -sd'|')"
  say "  CU-CP (15 min): $(docker logs --since 15m cucp 2>&1 | grep -iE 'NGAP|reject|release|InitialUE|registration' | tail -3 | cut -c1-150 | paste -sd'|')"
  say "  FlexRIC (24 h): $(docker logs --since 24h flexric 2>&1 | grep -iE 'E2 SETUP|remov|assert|segmentation|abort|error' | tail -3 | cut -c1-150 | paste -sd'|')"
}
diag_radio() {    # radio side: DU and UE falling behind their N310 (U = underflow, L = late), UL failures
  R "$EDGE" 'echo "  du_e1: U/L markers in the last 5 min: $(docker logs --since 5m du_e1 2>&1 | grep -oE "[UL]{4,}" | tr -d "\n" | wc -c)"
     docker logs -t --since 30m du_e1 2>&1 | grep -E "UL Failure|out-of-sync|release after|Remove NR rnti" | tail -3 | cut -c1-140 | sed "s/^/    /"' 2>&1
  R "$CO" 'echo "  ue_0:  U/L markers in the last 5 min: $(docker logs --since 5m ue_0 2>&1 | grep -oE "[UL]{4,}" | tr -d "\n" | wc -c)"
     docker logs -t --since 30m ue_0 2>&1 | grep -E "T300|RRCSetup|detach|Write queue|Assert|sync" | tail -3 | cut -c1-140 | sed "s/^/    /"' 2>&1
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

EXP_PID_FILE=""
on_int() {
  trap '' INT
  if [ -n "$EXP_PID_FILE" ]; then
    say "interrupted: the experiment keeps running on the centraloffice until it is done (it must not stop between checkpoint and restore); waiting"
    R "$CO" "while kill -0 \$(cat $EXP_PID_FILE) 2>/dev/null; do sleep 1; done; tail -3 ${EXP_PID_FILE%/*}/experiment.log"
  fi
  say "stopping the collectors"; stop_collectors; exit 130
}

ue_ok() { R "$CO" "docker exec ue_0 ping -c 3 -W 2 -I oaitun_ue1 ${UE_OK_TGT:-192.168.72.135} >/dev/null 2>&1"; }   # stack runs: the app (.142)

CAMP=""; IDX=0; LOAD=""; SETTLE=20
# "UE CUUP": the newest UE and the CU-UP serving it, from the CU-CP's own log. reloc-ctl's
# "serving" needs DL volume in the CU-UP KPM, so after a fresh deploy (ping-only traffic)
# it is empty and cr-test would ask for a move to the CU-UP the UE is already on.
cucp_serving() {
  docker logs cucp 2>&1 | awk '
    /Accepting new CU-UP ID/        { s = $0; sub(/.*CU-UP ID /, "", s); c = s + 0; sub(/.*assoc_id /, "", s); id[s + 0] = c; next }
    # a relocation names both CU-UPs with their assoc_ids: the map survives a truncated or rotated log
    /PDU session\(s\) from gNB-CU-UP ID/ { s = $0; sub(/.*from gNB-CU-UP ID /, "", s); a = s + 0; sub(/[^(]*\(assoc_id /, "", s); id[s + 0] = a
                                      sub(/.*to gNB-CU-UP ID /, "", s); b = s + 0; sub(/[^(]*\(assoc_id /, "", s); id[s + 0] = b; next }
    /rebound to returning CU-UP ID/ { s = $0; sub(/.*UE /, "", s); u = s + 0; sub(/.*CU-UP ID /, "", s); cur[u] = s + 0; last = u; next }
    /is already served by CU-UP ID/ { s = $0; sub(/.*UE /, "", s); u = s + 0; sub(/.*CU-UP ID /, "", s); cur[u] = s + 0; last = u; next }
    /using CU-UP assoc_id/          { s = $0; sub(/.*UE /, "", s); u = s + 0; sub(/.*assoc_id /, "", s); if ((s + 0) in id) cur[u] = id[s + 0]; last = u; next }
    /stays on gNB-CU-UP assoc_id/   { s = $0; sub(/.*UE /, "", s); u = s + 0; sub(/.*assoc_id /, "", s); if ((s + 0) in id) cur[u] = id[s + 0]; last = u; next }
    /CU-UP binding assoc_id/        { s = $0; sub(/.*UE /, "", s); u = s + 0; sub(/.*=> /, "", s); if ((s + 0) in id) cur[u] = id[s + 0]; last = u; next }
    END { if (last != "" && cur[last] != "") print last, cur[last] }'
}

run_one() {
  local m=$1 cmd dur where
  case $m in
    reloc) cmd="MODE=reloc ./cr-test.sh"; dur=100
           local sv; sv=$(cucp_serving)
           if [ -n "$sv" ]; then
             local ue cu tgt=3585; read -r ue cu <<< "$sv"; [ "$cu" = 3585 ] && tgt=3586
             cmd="RELOC_UE=$ue CUR=$cu TARGET=$tgt MODE=reloc ./cr-test.sh"
             say "CU-CP log: UE $ue is on CU-UP $cu, relocating to $tgt"
           else
             say "CU-CP log: serving CU-UP not found, cr-test asks reloc-ctl"
           fi ;;
    cr)    cmd="./cr-test.sh";            dur=30 ;;
    mig)   cmd="./cr-migrate.sh";         dur=35 ;;
    back)  cmd="./cr-migrate.sh back";    dur=35 ;;
    smig)  cmd="./stack-migrate.sh";      dur=45 ;;     # stack_dfsa b2: cuup_co + upf_co + app_co
    sback) cmd="./stack-migrate.sh back"; dur=45 ;;
    *) say "unknown mode $m"; return 1 ;;
  esac
  where=$(where_cuup)
  case $m in
    reloc|cr|mig|smig) [ "$where" = co ]   || { say "skip $m: cuup_co runs on '$where', needs co"; return 1; } ;;
    back|sback)        [ "$where" = edge ] || { say "skip $m: cuup_co runs on '$where', needs edge"; return 1; } ;;
  esac
  case $m in smig|sback) UE_OK_TGT=192.168.64.142 ;; esac     # ext_dn_co is out of reach while the stack is on the edge
  if ! ue_ok; then
    say "UE eMBB has no traffic"; diag
    if [ "${UE_RECOVER:-1}" = 1 ]; then
      say "recreating the UE (deploy-ue.sh --restart; UE_RECOVER=0 skips this)"
      R "$CO" "./deploy-ue.sh --restart </dev/null" 2>&1 | filt
      sleep 5
    fi
    ue_ok || { say "skip $m: still no traffic"; return 2; }
    say "UE back: $(slice_pings)"
  fi
  [ -z "$CAMP" ] && CAMP=campaign_$(date +%Y%m%d_%H%M%S) && R "$CO" "mkdir -p $RES/$CAMP"
  IDX=$((IDX+1)); local RUN="$RES/$CAMP/$(printf %02d $IDX)_$m" tag="tb$(date +%H%M%S)"
  R "$CO" "mkdir -p $RUN/samplers $RUN/core"
  local oco oed; oco=$(offset "$CO"); oed=$(offset "$EDGE")
  say "run $IDX: $m   (offsets co ${oco}s edge ${oed}s)"

  trap on_int INT TERM HUP        # HUP: the ssh session to the core was lost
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
  # the experiment runs detached on the centraloffice: a Ctrl-C or a dropped ssh here
  # must never stop it between checkpoint and restore; we only follow its log
  R "$CO" "nohup setsid -w bash -c '$cmd' > $RUN/experiment.log 2>&1 </dev/null & echo \$! > $RUN/experiment.pid"
  EXP_PID_FILE=$RUN/experiment.pid
  R "$CO" "tail -n +1 -f --pid=\$(cat $RUN/experiment.pid) $RUN/experiment.log" 2>&1 | tee "$LOGS/$tag.exp.log" | sed -u 's/^/    /'
  EXP_PID_FILE=
  local exp; exp=$(grep -oE '[^ ]*results/data/(cr|mig)_[A-Za-z0-9]+' "$LOGS/$tag.exp.log" | tail -1)
  sleep 2

  # stop and collect
  stop_collectors; trap - INT TERM HUP
  if [ -z "$exp" ] || ! R "$CO" "test -f $exp/times.env"; then
    say "run $IDX ($m) failed: no results from the experiment, see ${RUN}_failed/experiment.log (not added to campaign.csv)"
    R "$CO" "mv $RUN ${RUN}_failed"; sudo -n rm -f /tmp/$tag.*; R "$CO" "sudo -n rm -f /tmp/$tag.*"; R "$EDGE" "sudo -n rm -f /tmp/$tag.*"
    return 1
  fi
  R "$CO" "mv $exp $RUN/exp"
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
  R "$CO" "python3 $ANALYSIS analyze $RUN --csv $RES/$CAMP/campaign.csv" | sed 's/^/[testbed]   /'
  sudo -n rm -f /tmp/$tag.*; R "$CO" "sudo -n rm -f /tmp/$tag.*"; R "$EDGE" "sudo -n rm -f /tmp/$tag.*"
}

finish() {        # the campaign's results are complete: summary, plots, then the DONE marker
  [ -n "$CAMP" ] || return 0
  R "$CO" "test -s $RES/$CAMP/campaign.csv" || { say "no finished run in $RES/$CAMP: nothing saved (no DONE)"; return 0; }
  say "summary (mean ± sd (runs) per mode):"
  if R "$CO" "python3 -c 'import matplotlib' 2>/dev/null"; then
    R "$CO" "python3 $ANALYSIS plot $RES/$CAMP" || say "plotting failed (the results are complete anyway)"
  else
    R "$CO" "python3 $ANALYSIS summary $RES/$CAMP --out $RES/$CAMP/plots"
    say "plots skipped: matplotlib missing on the centraloffice (sudo apt install -y python3-matplotlib)"
  fi
  # fetch-results.sh (on your PC) only copies campaigns that have this file
  R "$CO" "printf 'finished %s\nruns %s\nfailed %s\n' \"\$(date -Is)\" \"\$(ls -d $RES/$CAMP/[0-9]*_* 2>/dev/null | grep -vc _failed)\" \"\$(ls -d $RES/$CAMP/*_failed 2>/dev/null | wc -l)\" > $RES/$CAMP/DONE"
  say "saved: centraloffice:DFS/results/data/$CAMP (DONE written)"
}

campaign() {
  local n=3 seq="reloc reloc cr mig back" skips=0 rc
  while [ $# -gt 0 ]; do case $1 in
    -n) n=$2; shift ;; -s) seq=$2; shift ;; --load) LOAD=$2; shift ;; --settle) SETTLE=$2; shift ;; esac; shift; done
  need_access
  CAMP=campaign_$(date +%Y%m%d_%H%M%S); R "$CO" "mkdir -p $RES/$CAMP"
  printf '{"reps":%s,"sequence":"%s","load":"%s","settle":%s,"started":"%s","git":"%s"}\n' "$n" "$seq" "$LOAD" "$SETTLE" "$(date -Is)" "$(git rev-parse --short HEAD)" \
    | R "$CO" "cat > $RES/$CAMP/campaign.json"
  say "campaign $CAMP: $n x [$seq]${LOAD:+, load $LOAD}  -> centraloffice:DFS/results/data/$CAMP"
  for r in $(seq 1 "$n"); do
    for m in $seq; do
      run_one "$m"; rc=$?                     # 2 = the UE has no traffic; 1 = this mode failed or does not fit
      if [ $rc = 2 ]; then skips=$((skips+1)); else skips=0; fi
      [ $skips -ge 2 ] && { say "the UE has had no traffic twice in a row: campaign stopped"; break 2; }
      sleep "$SETTLE"
    done
  done
  finish
}

# one experiment or deploy at a time: two at once share the UE, its CPU and the servers
case "${1:-}" in
  deploy|up|campaign|run|offload|offload-smoke|upf-restore|upf-dump|checks)
    # A pid file, not flock on an fd: background processes started meanwhile would inherit
    # the fd and keep the lock after this script ended. The lock holds while that pid is
    # alive and is still a testbed-ctl.sh; TESTBED_FORCE=1 ignores it.
    LOCK=$LOGS/.testbed-ctl.lock.pid
    if [ "${TESTBED_FORCE:-0}" != 1 ] && read -r lpid lrest 2>/dev/null < "$LOCK" && [ "$lpid" != $$ ] \
       && kill -0 "$lpid" 2>/dev/null && tr '\0' ' ' < "/proc/$lpid/cmdline" 2>/dev/null | grep -q testbed-ctl; then
      say "another testbed-ctl.sh is running an experiment or a deploy: pid $lpid, $lrest"
      say "wait for it, or stop it: kill $lpid (on the core)"
      exit 1
    fi
    # a full disk empties the lock file (and two runs then start together, as on 15 Dec):
    # refuse below 2 GB free, and write the lock atomically or not at all
    free_kb=$(df --output=avail -k "$LOGS" 2>/dev/null | tail -1)
    if [ "${free_kb:-0}" -lt 2000000 ] 2>/dev/null; then
      say "only $((free_kb / 1024)) MB free on the core's disk: free some space first (docker system df; du -sh logs/*)"
      exit 1
    fi
    { echo "$$ $* (since $(date '+%d %b %H:%M'))" > "$LOCK.tmp" && mv -f "$LOCK.tmp" "$LOCK"; } 2>/dev/null \
      || { say "cannot write the lock file $LOCK (disk full?)"; exit 1; } ;;
esac
case "${1:-}" in
  deploy|up) shift; deploy "$@" ;;
  down) down ;;
  status) status ;;
  campaign) shift; campaign "$@" ;;
  stop) stop_collectors; say "collectors stopped on all hosts" ;;
  run) shift; need_access; run_one "${1:?mode: reloc|cr|mig|back|smig|sback}"; finish ;;
  diag) diag ;;
  checks) shift; checks "$@" ;;
  upf-dump) upf_dump ;;
  upf-restore) upf_restore ;;
  tun-probe) need_access; R "$CO" "bash step0b_upf_criu/tun-probe.sh"; rc=$?
             R "$CO" "d=\$(ls -d $RES/tun_probe_* 2>/dev/null | tail -1); [ -n \"\$d\" ] && touch \"\$d/DONE\""; exit $rc ;;
  criu-tun) shift; need_access; rc=0
            for h in "$CO" "$EDGE"; do say "== $h"; R "$h" "bash criu_tun/build-criu.sh $*" || rc=1; done; exit $rc ;;
  app-build) need_access; rc=0
             R "$CO" "./dc.sh -f docker-compose-centraloffice.yml --profile apps build ue_app 2>&1 | tail -5" || rc=1
             R "$EDGE" "./dc.sh -f docker-compose-edge.yml --profile apps build app_e 2>&1 | tail -5" || rc=1; exit $rc ;;
  app) apps ;;
  offload-smoke) shift; need_access; offload_smoke "${1:-20}" ;;
  netem) shift; need_access; for h in "$CO" "$EDGE"; do R "$h" "bash ./netem.sh ${*:-status}"; done ;;
  offload) shift; . ./app/study-a.sh; offload_study "$@" ;;
  pull) need_access; say "git pull: core"; git pull -q; say "centraloffice"; R "$CO" "git pull -q"; say "edge"; R "$EDGE" "git pull -q"
        say "at $(git rev-parse --short HEAD) / $(R "$CO" "git rev-parse --short HEAD") / $(R "$EDGE" "git rev-parse --short HEAD")" ;;
  *) sed -n 2,50p "$HERE/${0##*/}"; exit 1 ;;
esac
