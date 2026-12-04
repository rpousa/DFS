#!/bin/bash
# cr-test.sh [container] [ping-iface] [ping-target]
# Phase 1 of the CU-UP container migration work (claude/cuup-container-migration-plan.md):
# checkpoint and restore a CU-UP container on the SAME host with CRIU, while the
# UE pings through it, and report what broke and for how long.
#   default: cuup_co, eMBB (oaitun_ue1 -> ext_dn_co 192.168.72.135); run on the centraloffice.
# Needs: criu on the host (criu check --all), Docker with "experimental": true,
# ue_0 attached and served by this CU-UP (reloc-ctl /status: "cuup": 3585).
set -u
cd "$(dirname "$0")"
CT=${1:-cuup_co}; IFACE=${2:-oaitun_ue1}; TGT=${3:-192.168.72.135}
CORE=${CORE_IP:-192.168.1.210}
NAME=cr$(date +%H%M%S); OUT=results/cr_${NAME}; mkdir -p "$OUT"
say() { echo "[cr-test] $*"; }

command -v criu >/dev/null || { say "criu not installed (sudo apt install criu, from ppa:criu/ppa)"; exit 1; }
[ "$(docker info -f '{{.ExperimentalBuild}}' 2>/dev/null)" = "true" ] \
  || { say "Docker experimental is off: add \"experimental\": true to /etc/docker/daemon.json, restart docker"; exit 1; }
docker inspect -f '{{.State.Running}}' "$CT" 2>/dev/null | grep -q true || { say "$CT is not running"; exit 1; }
say "serving CU-UP per reloc-ctl: $(curl -s -m 3 http://$CORE:8095/status | grep -o '"cuup": [0-9]*' | head -1)"

# 100 pings/s through the CU-UP, timestamped (-D), for the gap measurement
docker exec ue_0 sh -c "ping -D -i 0.01 -W 1 -I $IFACE $TGT" > "$OUT/ping.txt" 2>&1 &
PING=$!
sleep 3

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
# stop ping inside ue_0 with SIGINT so it prints its statistics (packets transmitted)
t_end=$(date +%s.%N)
docker exec ue_0 pkill -INT -f "ping -D -i 0.01" 2>/dev/null
wait $PING 2>/dev/null
[ -n "$crlog_off" ] && sudo tail -c +$((crlog_off + 1)) "$CRLOG" > "$OUT/criu-runc.log" 2>/dev/null

# CRIU's own logs (runc keeps them in the containerd task dir)
sudo find /var/lib/containerd /run/containerd /var/lib/docker -newer "$OUT/.stamp" \
     \( -name 'dump.log' -o -name 'restore.log' -o -name 'criu-dump.log' -o -name '*.log' -path '*criu*' \) 2>/dev/null \
  | while read -r f; do sudo cp "$f" "$OUT/$(echo "$f" | tr / _)"; done
sudo chown -R "$(id -u):$(id -g)" "$OUT" 2>/dev/null
# the CU-UP's stdout is tee'd to logs/<ct>/<ct>_stdout.log (compose); docker logs as fallback
if [ -f "logs/$CT/${CT}_stdout.log" ]; then tail -n 300 "logs/$CT/${CT}_stdout.log" > "$OUT/cuup_after.txt"
else docker logs --since 60s "$CT" > "$OUT/cuup_after.txt" 2>&1; fi

# Gap: largest time between consecutive replies, lost count
gap=$(awk -F'[][]' '/bytes from/ {t=$2; if (p) {d=t-p; if (d>m) m=d}; p=t} END {printf "%.3f", m}' "$OUT/ping.txt")
recv=$(grep -c "bytes from" "$OUT/ping.txt")
sent=$(grep -oE "^[0-9]+ packets transmitted" "$OUT/ping.txt" | cut -d' ' -f1)
lastok=$(awk -F'[][]' '/bytes from/ {t=$2} END {print t}' "$OUT/ping.txt")
tail_dead=$(awk -v a="${lastok:-0}" -v b="$t_end" 'BEGIN {printf "%.2f", b - a}')
maxseq=$(grep -o "icmp_seq=[0-9]*" "$OUT/ping.txt" | cut -d= -f2 | sort -n | tail -1)
dt() { awk -v a="$1" -v b="$2" 'BEGIN {printf "%.2f", b - a}'; }
{
  echo "container      $CT"
  echo "e1 hold rc     $rc_hold  ($(dt "$th" "$t0") s)   resume rc $rc_resume"
  echo "checkpoint rc  $rc_dump  ($(dt "$t0" "$t1") s)"
  echo "restore rc     $rc_rest  ($(dt "$t1" "${t2r:-$t2}") s)"
  echo "longest gap    $gap s   between replies (sent ${sent:-?}, replies $recv, lost $(( ${sent:-$recv} - recv )), highest replied icmp_seq ${maxseq:-0})"
  echo "since last reply ${tail_dead} s  at the end of the test (> ~1 s means traffic never came back)"
  echo "criu errors:"; grep -hiE "error|fail|unsupported|can't|sctp" "$OUT"/*criu* "$OUT/checkpoint.txt" "$OUT/restore.txt" 2>/dev/null | head -15 | sed 's/^/  /'
  echo "after:"; sed 's/^/  /' "$OUT/state_after.txt"
  for f in criu-dump.log criu-runc.log; do
    [ -s "$OUT/$f" ] && { echo "$f (errors):"; grep -E "Error|error|Unsupported|unsupported|Can't" "$OUT/$f" | head -15 | sed 's/^/  /'; }
  done
  [ -d "$OUT" ] && sudo du -sh /var/lib/docker/containers/$(docker inspect -f '{{.Id}}' "$CT")/checkpoints/$NAME 2>/dev/null | awk '{print "checkpoint size " $1}'
  echo "cuup log (E1 lines, last 300 lines):";  grep -iE "E1|SCTP|setup|assoc|hold|resume|keeping" "$OUT/cuup_after.txt" | tail -8 | sed 's/^/  /'
} | tee "$OUT/summary.txt"
say "all files in $OUT ; CU-CP side: docker logs --since 2m cucp | grep -iE 'CU-UP|E1|rebound|gone'  (on the core)"
