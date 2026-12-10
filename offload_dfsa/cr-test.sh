#!/bin/bash
# cr-test.sh [container] [ping-iface] [ping-target]
# Phase 1 of the CU-UP container migration work (claude/cuup-container-migration-plan.md):
# checkpoint and restore a CU-UP container on the SAME host with CRIU, while the
# UE pings through it, and report what broke and for how long.
#   default: cuup_co, eMBB (oaitun_ue1 -> ext_dn_co 192.168.72.135); run on the centraloffice.
# Needs: criu on the host (criu check --all), Docker with "experimental": true,
# ue_0 attached and served by this CU-UP (reloc-ctl /status: "cuup": 3585).
#
# MODE=reloc: the same ping measurement around an E1 CU-UP relocation instead
# (reloc-ctl "Relocate now", POST /now), for the comparison. TARGET= the CU-UP ID
# to move to (default: the other one, 3585 <-> 3586), RELOC_UE= the CU-CP UE id (default: the one reloc-ctl shows as served),
# CUR= the CU-UP serving it now (testbed-ctl.sh takes UE and CU-UP from the CU-CP log).
# Every run appends one line to ../results/data/runs.csv (DFS/results/data).
set -u
cd "$(dirname "$0")"
CT=${1:-cuup_co}; IFACE=${2:-oaitun_ue1}; TGT=${3:-192.168.72.135}
CORE=${CORE_IP:-192.168.1.210}
RESULTS=${RESULTS_DIR:-../results/data}   # DFS/results/data: all results of the testbed
NAME=cr$(date +%H%M%S); OUT=$RESULTS/cr_${NAME}; mkdir -p "$OUT"
say() { echo "[cr-test] $*"; }

MODE=${MODE:-cr}
CSV=$RESULTS/runs.csv
[ -f "$CSV" ] || echo "name,mode,from,to,step1_s,step2_s,step3_s,gap_s,sent,lost,extra" > "$CSV"
if [ "$MODE" != reloc ]; then
command -v criu >/dev/null || { say "criu not installed (sudo apt install criu, from ppa:criu/ppa)"; exit 1; }
[ "$(docker info -f '{{.ExperimentalBuild}}' 2>/dev/null)" = "true" ] \
  || { say "Docker experimental is off: add \"experimental\": true to /etc/docker/daemon.json, restart docker"; exit 1; }
docker inspect -f '{{.State.Running}}' "$CT" 2>/dev/null | grep -q true || { say "$CT is not running"; exit 1; }
fi
say "serving CU-UP per reloc-ctl: $(curl -s -m 3 http://$CORE:8095/status | grep -o '"cuup": [0-9]*' | head -1)"

# 100 pings/s through the CU-UP, timestamped (-D), for the gap measurement
docker exec ue_0 sh -c "ping -D -i 0.01 -W 1 -I $IFACE $TGT" > "$OUT/ping.txt" 2>&1 &
PING=$!
sleep 3

ping_stats() {  # sets gap recv sent lost tail_dead maxseq from $OUT/ping.txt and $t_end
  gap=$(awk -F'[][]' '/bytes from/ {t=$2; if (p) {d=t-p; if (d>m) m=d}; p=t} END {printf "%.3f", m}' "$OUT/ping.txt")
  recv=$(grep -c "bytes from" "$OUT/ping.txt")
  sent=$(grep -oE "^[0-9]+ packets transmitted" "$OUT/ping.txt" | cut -d' ' -f1)
  lost=$(( ${sent:-$recv} - recv ))
  lastok=$(awk -F'[][]' '/bytes from/ {t=$2} END {print t}' "$OUT/ping.txt")
  [ -z "$lastok" ] && { lastok=$t_end; echo "  !! no ping replies at all: ue_0 down or $IFACE missing? see $OUT/ping.txt" >&2; }
  tail_dead=$(awk -v a="${lastok:-0}" -v b="$t_end" 'BEGIN {printf "%.2f", b - a}')
  maxseq=$(grep -o "icmp_seq=[0-9]*" "$OUT/ping.txt" | cut -d= -f2 | sort -n | tail -1)
}
dt() { awk -v a="$1" -v b="$2" 'BEGIN {printf "%.2f", b - a}'; }
stop_ping() {   # SIGINT inside ue_0 so ping prints its statistics
  t_end=$(date +%s.%N)
  docker exec ue_0 pkill -INT -f "ping -D -i 0.01" 2>/dev/null
  wait $PING 2>/dev/null
}

if [ "$MODE" = reloc ]; then
  # ---- E1 CU-UP relocation through reloc-ctl, same ping measurement ----
  st=$(curl -s -m 3 "http://$CORE:8095/status")
  # current CU-UP: the target of the newest completed relocation if that is newer
  # than reloc-ctl's "serving" (which needs DL volume in the CU-UP KPM and stays
  # put with ping-only traffic: DRB.PdcpSduVolumeDL rounds to 0)
  cur=${CUR:-$(echo "$st" | python3 -c '
import sys, json
d = json.load(sys.stdin)
sv = (d.get("serving") or [{}])[0]
best = (sv.get("since") or 0, sv.get("cuup"))
for r in d.get("runs") or []:
    if r.get("complete") and r.get("to_cuup") and r["complete"] > best[0]:
        best = (r["complete"], r["to_cuup"])
print(best[1] or "")' 2>/dev/null)}
  TARGET=${TARGET:-$([ "$cur" = 3585 ] && echo 3586 || echo 3585)}
  # the CU-CP UE id changes with every attach: take the served UE from reloc-ctl
  RELOC_UE=${RELOC_UE:-$(echo "$st" | python3 -c 'import sys,json; s=json.load(sys.stdin).get("serving") or []; print(s[0]["ue"] if s else 1)' 2>/dev/null || echo 1)}
  last_id=$(echo "$st" | python3 -c 'import sys,json; r=json.load(sys.stdin).get("runs") or []; print(r[0]["id"] if r else 0)' 2>/dev/null || echo 0)
  say "relocate UE $RELOC_UE: CU-UP $cur -> $TARGET (reloc-ctl /now)"
  t0=$(date +%s.%N)
  curl -s -m 5 -X POST -H 'Accept: application/json' "http://$CORE:8095/now?ue=$RELOC_UE&target=$TARGET" > "$OUT/reloc_now.json"
  # wait (max 180 s) until reloc-ctl has the CU-CP "complete" event: the trigger
  # fires on a DU KPM report and the CONTROL to the CU-CP can take another 20 s+,
  # so the ping must keep running until the move has really happened
  rs=""
  for i in $(seq 900); do
    curl -s -m 2 "http://$CORE:8095/status" > "$OUT/reloc_status.json"
    rs=$(python3 - "$OUT/reloc_status.json" "$last_id" <<'PY'
import json, sys
runs = json.load(open(sys.argv[1])).get("runs") or []
new = [r for r in runs if r["id"] > int(sys.argv[2])]
if new:
    r = max(new, key=lambda r: r["id"])
    print(r["id"], r["state"], r.get("complete") is not None)
PY
)
    case "$rs" in
      *" True"|*" failed "*|*" timeout "*|*" stopped "*|*"given up"*) break ;;
    esac
    sleep 0.2
  done
  t1=$(date +%s.%N)
  say "reloc-ctl run: ${rs:-none}"
  case "$rs" in
    *" True") ;;
    *) # never fired (no DU KPM report for the UE?) or failed: do not leave a trigger armed
       say "relocation did not complete: stopping the armed trigger (POST /stop)"
       curl -s -m 5 -X POST -H 'Accept: application/json' "http://$CORE:8095/stop" > "$OUT/reloc_stop.json" ;;
  esac
  sleep 10
  stop_ping; ping_stats
  echo "mode=reloc t0=$t0 t1=$t1 t_end=$t_end" > "$OUT/times.env"   # for ../results/cuup_results.py
  python3 - "$OUT/reloc_status.json" "$last_id" > "$OUT/reloc_run.txt" <<'PY'
import json, sys
runs = json.load(open(sys.argv[1])).get("runs") or []
new = [r for r in runs if r["id"] > int(sys.argv[2])]
if not new:
    print("no new run in reloc-ctl"); sys.exit()
r = max(new, key=lambda r: r["id"])
d = lambda a, b: f"{(r[b] - r[a]):.3f} s" if r.get(a) and r.get(b) else "-"
print(f"run {r['id']}  state {r['state']}  CU-UP {r.get('from_cuup')} -> {r.get('to_cuup')}")
print(f"procedure_ms {r.get('procedure_ms')}  forwarding {r.get('forwarding')}  fwd_sdus {r.get('fwd_sdus')}  held_sdus {r.get('held_sdus')}")
print(f"started->fired {d('started','fired')}  fired->acked {d('fired','acked')}  started->complete {d('started','complete')}")
PY
  proc=$(grep -o "procedure_ms [0-9.]*" "$OUT/reloc_run.txt" | awk '{print $2}')
  {
    echo "mode           reloc (reloc-ctl /now)"
    sed 's/^/  /' "$OUT/reloc_run.txt"
    echo "wait for run   $(dt "$t0" "$t1") s  (POST /now until the CU-CP reported complete; the ping ran 10 s past that)"
    echo "longest gap    $gap s   between replies (sent ${sent:-?}, replies $recv, lost $lost, highest replied icmp_seq ${maxseq:-0})"
    echo "since last reply ${tail_dead} s  at the end of the test (> ~1 s means traffic never came back)"
  } | tee "$OUT/summary.txt"
  echo "$NAME,reloc,$cur,$TARGET,$(dt "$t0" "$t1"),${proc:-},,${gap},${sent:-},${lost},$(echo "${rs:-}" | tr ' ,' '_;')" >> "$CSV"
  say "all files in $OUT ; CU-CP side: docker logs --since 2m cucp | grep -iE 'reloc|CU-UP|complete'  (on the core)"
  exit 0
fi

touch "$OUT/.stamp"
# CRIU's own log, if /etc/criu/runc.conf sets "log-file /var/log/criu-runc.log":
# remember where it ends now, copy only what this checkpoint adds
CRLOG=/var/log/criu-runc.log; crlog_off=$(sudo stat -c %s "$CRLOG" 2>/dev/null || echo 0)
# HOLD=1 (default): close E1 first (cuup-ctl.sh hold = SIGUSR1, openair2/E1AP/e1ap.c), CRIU cannot dump SCTP
HOLD=${HOLD:-1}; rc_hold=-; rc_resume=-
if docker exec "$CT" sh -c 'cat /proc/net/sctp/assocs 2>/dev/null' | awk 'NR>1' | grep -q .; then
  say "SCTP associations in $CT before the hold:"; docker exec "$CT" cat /proc/net/sctp/assocs | sed 's/^/    /'
fi
n_assoc=$(docker exec "$CT" sh -c 'cat /proc/net/sctp/assocs 2>/dev/null' | awk 'NR>1' | wc -l)
th=$(date +%s.%N)
if [ "$HOLD" = 1 ]; then
  say "E1 hold"
  ./cuup-ctl.sh "$CT" hold > "$OUT/hold.txt" 2>&1; rc_hold=$?
  sed 's/^/    /' "$OUT/hold.txt"
  if [ $rc_hold -ne 0 ]; then
    say "WARNING: SCTP still open, the dump will fail (remote 38462 = E1, 36421 = E2; image without the hold?)"
    docker exec "$CT" cat /proc/net/sctp/assocs | awk 'NR>1 {print "    local port " $12 " -> remote port " $13}'
  fi
fi
t0=$(date +%s.%N)
say "checkpoint $CT -> $NAME"
docker checkpoint create "$CT" "$NAME" > "$OUT/checkpoint.txt" 2>&1; rc_dump=$?
t1=$(date +%s.%N)
if [ $rc_dump -eq 0 ]; then
  say "restore $CT from $NAME"
  # Docker 29 / containerd 2.3 sometimes refuse a restore right after the dump
  # ("failed to upload checkpoint to containerd: ... already exists", moby #42900):
  # retry, the second attempt goes through
  for try in 1 2 3; do
    docker start --checkpoint "$NAME" "$CT" > "$OUT/restore.txt" 2>&1; rc_rest=$?
    [ $rc_rest -eq 0 ] && break
    grep -q "already exists" "$OUT/restore.txt" || break
    say "restore attempt $try: containerd 'already exists' race, retrying"
    cat "$OUT/restore.txt" >> "$OUT/restore_retries.txt"; sleep 0.2
  done
  [ -s "$OUT/restore_retries.txt" ] && echo "retries: $(grep -c . "$OUT/restore_retries.txt")" >> "$OUT/restore.txt"
  t2r=$(date +%s.%N)
  if [ "$HOLD" = 1 ] && [ $rc_rest -eq 0 ]; then
    say "E1 resume"
    EXPECT=$n_assoc ./cuup-ctl.sh "$CT" resume > "$OUT/resume.txt" 2>&1; rc_resume=$?
    sed 's/^/    /' "$OUT/resume.txt"
  fi
else
  rc_rest=skipped
  say "checkpoint FAILED ($rc_dump): $CT left as it is (not restarted)"
  # the CRIU log path is in the error message; runc may delete it soon
  log=$(grep -o '/run/containerd/[^ ]*criu-dump.log' "$OUT/checkpoint.txt" | head -1)
  [ -n "$log" ] && sudo cp "$log" "$OUT/criu-dump.log" 2>/dev/null
  [ "$(docker inspect -f '{{.State.Running}}' "$CT")" = true ] || docker start "$CT" > "$OUT/restore.txt" 2>&1
  # resume even if the hold reported leftovers (E2): E1 itself may be held
  [ "$HOLD" = 1 ] && { say "E1 resume (after the failed dump)"; EXPECT=$n_assoc ./cuup-ctl.sh "$CT" resume > "$OUT/resume.txt" 2>&1; rc_resume=$?; }
fi
t2=$(date +%s.%N)
sleep 10
# what a failed dump can leave behind: frozen cgroup, CRIU network lock, stopped threads
{
  id=$(docker inspect -f '{{.Id}}' "$CT"); pid=$(docker inspect -f '{{.State.Pid}}' "$CT")
  echo "state: $(docker inspect -f '{{.State.Status}} paused={{.State.Paused}} pid={{.State.Pid}} started={{.State.StartedAt}}' "$CT")"
  for f in /sys/fs/cgroup/system.slice/docker-$id.scope/cgroup.freeze /sys/fs/cgroup/system.slice/docker-$id.scope/cgroup.events; do
    [ -r "$f" ] && echo "$f: $(tr '\n' ' ' < "$f")"; done
  echo "process states:"; ps -L -o tid,stat,comm -p "$pid" 2>/dev/null | awk 'NR==1 || $2 !~ /^[SR]/' | head -20
  echo "netns firewall (look for CRIU):"
  sudo nsenter -t "$pid" -n iptables-save 2>/dev/null | grep -iE "criu|^\*|DROP" | head -20
  sudo nsenter -t "$pid" -n nft list ruleset 2>/dev/null | grep -iE "criu|table|drop" | head -20
} > "$OUT/state_after.txt" 2>&1
stop_ping
[ -n "$crlog_off" ] && sudo tail -c +$((crlog_off + 1)) "$CRLOG" > "$OUT/criu-runc.log" 2>/dev/null

# CRIU's own logs (runc keeps them in the containerd task dir)
sudo find /var/lib/containerd /run/containerd /var/lib/docker -newer "$OUT/.stamp" \
     \( -name 'dump.log' -o -name 'restore.log' -o -name 'criu-dump.log' -o -name '*.log' -path '*criu*' \) 2>/dev/null \
  | while read -r f; do sudo cp "$f" "$OUT/$(echo "$f" | tr / _)"; done
sudo chown -R "$(id -u):$(id -g)" "$OUT" 2>/dev/null
# the CU-UP's stdout is tee'd to logs/<ct>/<ct>_stdout.log (compose); docker logs as fallback
if [ -f "logs/$CT/${CT}_stdout.log" ]; then tail -n 300 "logs/$CT/${CT}_stdout.log" > "$OUT/cuup_after.txt"
else docker logs --since 60s "$CT" > "$OUT/cuup_after.txt" 2>&1; fi

ping_stats
echo "mode=cr th=$th t0=$t0 t1=$t1 t_rest=${t2r:-$t2} t_end=$t_end" > "$OUT/times.env"   # for ../results/cuup_results.py
{
  echo "container      $CT"
  echo "e1 hold rc     $rc_hold  ($(dt "$th" "$t0") s)   resume rc $rc_resume"
  echo "checkpoint rc  $rc_dump  ($(dt "$t0" "$t1") s)"
  echo "restore rc     $rc_rest  ($(dt "$t1" "${t2r:-$t2}") s)"
  echo "longest gap    $gap s   between replies (sent ${sent:-?}, replies $recv, lost $lost, highest replied icmp_seq ${maxseq:-0})"
  echo "since last reply ${tail_dead} s  at the end of the test (> ~1 s means traffic never came back)"
  echo "criu errors:"; grep -hiE "error|fail|unsupported|can't|sctp" "$OUT"/*criu* "$OUT/checkpoint.txt" "$OUT/restore.txt" 2>/dev/null | head -15 | sed 's/^/  /'
  echo "after:"; sed 's/^/  /' "$OUT/state_after.txt"
  for f in criu-dump.log criu-runc.log; do
    [ -s "$OUT/$f" ] && { echo "$f (errors):"; grep -E "Error|error|Unsupported|unsupported|Can't" "$OUT/$f" | head -15 | sed 's/^/  /'; }
  done
  [ -d "$OUT" ] && sudo du -sh /var/lib/docker/containers/$(docker inspect -f '{{.Id}}' "$CT")/checkpoints/$NAME 2>/dev/null | awk '{print "checkpoint size " $1}'
  echo "cuup log (E1 lines, last 300 lines):";  grep -iE "E1|SCTP|setup|assoc|hold|resume|keeping" "$OUT/cuup_after.txt" | tail -8 | sed 's/^/  /'
} | tee "$OUT/summary.txt"
size=$(sudo du -sm /var/lib/docker/containers/$(docker inspect -f '{{.Id}}' "$CT")/checkpoints/$NAME 2>/dev/null | cut -f1)
echo "$NAME,cr,$CT,$CT,$(dt "$th" "$t0"),$(dt "$t0" "$t1"),$(dt "$t1" "${t2r:-$t2}"),${gap},${sent:-},${lost},rc=$rc_hold/$rc_dump/$rc_rest/$rc_resume;${size:-?}MB" >> "$CSV"
say "all files in $OUT ; CU-CP side: docker logs --since 2m cucp | grep -iE 'CU-UP|E1|rebound|gone'  (on the core)"
