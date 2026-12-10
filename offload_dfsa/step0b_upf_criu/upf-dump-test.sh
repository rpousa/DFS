#!/bin/bash
# upf-dump-test.sh - step 0b(1) of offload_dfsa, run on the CENTRALOFFICE from DFS:
#   bash offload_dfsa/step0b_upf_criu/upf-dump-test.sh
# or from the core: ./testbed-ctl.sh upf-dump, from the PC: bash testbed.sh upf-dump
#
# Can CRIU checkpoint the running UPF (upf_co, OAI UPF, simpleswitch)? This step only
# DUMPS it and lets it run on (docker checkpoint create --leave-running): the UPF is
# frozen for the dump, nothing is restored, the checkpoint is deleted afterwards.
# Restoring needs the holder layout (like cuup_co_net) and is step 0b(2).
#
# Effect on the testbed: eMBB traffic (anchored at upf_co) stops while the UPF is frozen,
# about as long as the dump (~0.5 s for the CU-UP). Risk: a process that does not expect
# interrupted system calls can crash under CRIU (the FlexRIC E2 agent did: EINTR). If
# upf_co is gone afterwards, the script says so and how to recover.
#
# Measures, with 100 pings/s on eMBB through upf_co: dump result and time, checkpoint
# size, the ping gap, whether the UPF still runs (same PID) and still forwards, CRIU's own
# errors, and what can stop a plain dump: established TCP connections ("Connected TCP
# socket ... --tcp-established") and file locks ("Some file locks are hold ...
# --file-locks"). Both are CRIU options, given to it through /etc/criu/runc.conf.
# Results: DFS/results/data/upf_dump_<time>/ (summary.txt and the raw files).
set -u
HERE=$(cd "$(dirname "$0")" && pwd); DFS=$(cd "$HERE/../.." && pwd)
CT=${CT:-upf_co}; IFACE=${IFACE:-oaitun_ue1}; TGT=${TGT:-192.168.72.135}
NAME=upfdump$(date +%H%M%S); OUT="$DFS/results/data/upf_dump_$(date +%Y%m%d_%H%M%S)"; mkdir -p "$OUT"
say() { echo "[upf-dump] $*"; }
now() { date +%s.%N; }
dt() { awk -v a="$1" -v b="$2" 'BEGIN {printf "%.2f", b - a}'; }

# ---- checks ----
sudo -n true 2>/dev/null || { say "needs passwordless sudo (ssh-setup.sh --sudo on the core)"; exit 1; }
[ "$(docker inspect -f '{{.State.Status}}' "$CT" 2>/dev/null)" = running ] || { say "$CT is not running"; exit 1; }
[ "$(docker version -f '{{.Server.Experimental}}' 2>/dev/null)" = true ] || { say "Docker experimental is off (needed for docker checkpoint)"; exit 1; }
command -v criu >/dev/null || { say "criu is not installed"; exit 1; }
docker exec ue_0 ping -c 3 -W 2 -I "$IFACE" "$TGT" >/dev/null 2>&1 || { say "no eMBB traffic from ue_0 ($IFACE -> $TGT): bring the UE up first"; exit 1; }

PID=$(docker inspect -f '{{.State.Pid}}' "$CT"); ID=$(docker inspect -f '{{.Id}}' "$CT")
{
  echo "container $CT  id ${ID:0:12}  pid $PID  image $(docker inspect -f '{{.Config.Image}}' "$CT")"
  echo "processes:"; ps -o pid,ppid,nlwp,rss,cmd --ppid "$PID" -p "$PID" | sed 's/^/  /'
  echo "sockets (netns of $CT):"; sudo -n nsenter -t "$PID" -n ss -tuanpw 2>/dev/null | sed 's/^/  /'
  echo "tun devices:"; sudo -n nsenter -t "$PID" -n ip -br link 2>/dev/null | grep -i tun | sed 's/^/  /'
  echo "/etc/criu/runc.conf:"; sed 's/^/  /' /etc/criu/runc.conf 2>/dev/null || echo "  (none)"
  echo "file locks:"; for p in $(cat "/sys/fs/cgroup/system.slice/docker-$ID.scope/cgroup.procs" 2>/dev/null); do   # keep last: read below
    sudo -n lslocks -n -p "$p" -o COMMAND,PID,TYPE,MODE,PATH 2>/dev/null; done | sed 's/^/  /'
} > "$OUT/before.txt"
est=$(sudo -n nsenter -t "$PID" -n ss -tnH state established 2>/dev/null | wc -l)
tcpopt=$(grep -qx 'tcp-established' /etc/criu/runc.conf 2>/dev/null && echo yes || echo no)
lockopt=$(grep -qx 'file-locks' /etc/criu/runc.conf 2>/dev/null && echo yes || echo no)
locks=$(sed -n '/^file locks:/,$p' "$OUT/before.txt" | tail -n +2 | grep -c .)
say "$CT pid $PID: $est established TCP connection(s), $locks file lock(s); runc.conf: tcp-established $tcpopt, file-locks $lockopt"

# ---- ping eMBB through the UPF, dump, let it run on ----
CRLOG=/var/log/criu-runc.log; crlog_off=$(sudo -n stat -c %s "$CRLOG" 2>/dev/null || echo 0)
docker exec ue_0 sh -c "ping -D -i 0.01 -W 1 -I $IFACE $TGT" > "$OUT/ping.txt" 2>&1 &
PING=$!
sleep 3
say "dump $CT (leave running) -> $NAME"
t0=$(now)
docker checkpoint create --leave-running "$CT" "$NAME" > "$OUT/checkpoint.txt" 2>&1; rc=$?
t1=$(now)
sleep 5
t_end=$(now); docker exec ue_0 pkill -INT -f "ping -D -i 0.01" 2>/dev/null; wait $PING 2>/dev/null

# ---- what happened ----
state=$(docker inspect -f '{{.State.Status}}' "$CT" 2>/dev/null); pid2=$(docker inspect -f '{{.State.Pid}}' "$CT" 2>/dev/null)
size=$(sudo -n du -sm "/var/lib/docker/containers/$ID/checkpoints/$NAME" 2>/dev/null | cut -f1)
sudo -n tail -c +$((crlog_off + 1)) "$CRLOG" > "$OUT/criu-runc.log" 2>/dev/null
docker checkpoint rm "$CT" "$NAME" >/dev/null 2>&1
after=$(docker exec ue_0 ping -c 5 -W 2 -I "$IFACE" "$TGT" 2>/dev/null | grep -oE "[0-9]+ received" | cut -d' ' -f1)
docker logs --since "$(date -d @"${t0%.*}" -Is)" "$CT" > "$OUT/upf_log.txt" 2>&1
gap=$(awk -F'[][]' '/bytes from/ {t=$2; if (p) {d=t-p; if (d>m) m=d}; p=t} END {printf "%.3f", m}' "$OUT/ping.txt")
recv=$(grep -c "bytes from" "$OUT/ping.txt"); sent=$(grep -oE "^[0-9]+ packets transmitted" "$OUT/ping.txt" | cut -d' ' -f1)
echo "mode=upf-dump t0=$t0 t1=$t1 t_end=$t_end" > "$OUT/times.env"

verdict="dump OK"
[ $rc != 0 ] && verdict="dump FAILED (rc $rc)"
[ "$state" != running ] && verdict="$verdict; $CT is $state: it did NOT survive"
[ "$state" = running ] && [ "$pid2" != "$PID" ] && verdict="$verdict; $CT was restarted (pid $PID -> $pid2)"
[ "${after:-0}" -lt 3 ] && verdict="$verdict; eMBB traffic does NOT pass any more"
{
  echo "container      $CT  (pid before $PID, after ${pid2:-none}, state ${state:-gone})"
  echo "dump           rc $rc   $(dt "$t0" "$t1") s   ${size:-?} MB   (--leave-running, deleted afterwards)"
  echo "ping gap       $gap s   (sent ${sent:-?}, replies $recv, lost $(( ${sent:-$recv} - recv )))   at 100/s on eMBB"
  echo "after          ${after:-0}/5 pings through $CT"
  echo "TCP            $est established connection(s) at the start; tcp-established in runc.conf: $tcpopt"
  echo "file locks     $locks held at the start; file-locks in runc.conf: $lockopt"
  sed -n '/^file locks:/,$p' "$OUT/before.txt" | tail -n +2 | head -5
  echo "checkpoint.txt $(head -c 400 "$OUT/checkpoint.txt" | tr '\n' ' ')"
  echo "criu errors:"; grep -E "Error|error|Unsupported|unsupported|Can't" "$OUT/criu-runc.log" 2>/dev/null | head -15 | sed 's/^/  /'
  echo "upf log since the dump (errors, PFCP, heartbeat):"
  grep -iE "error|fail|assert|abort|heartbeat|pfcp|association|terminat" "$OUT/upf_log.txt" | tail -10 | sed 's/^/  /'
  echo "VERDICT        $verdict"
} | tee "$OUT/summary.txt"

if [ "$state" != running ] || [ "${after:-0}" -lt 3 ]; then
  echo
  say "recover: from the core, ./testbed-ctl.sh deploy --fresh   (or on this host: cd ${HERE%/*} && ./dc.sh -f docker-compose-centraloffice.yml up -d $CT && ./deploy-ue.sh --restart)"
fi
if grep -q "tcp-established\|Connected TCP socket" "$OUT/criu-runc.log" "$OUT/checkpoint.txt" 2>/dev/null && [ "$tcpopt" = no ]; then
  say "CRIU stopped at an established TCP connection: add the line 'tcp-established' to /etc/criu/runc.conf and run this again"
fi
if grep -q "file locks are hold\|--file-locks" "$OUT/criu-runc.log" "$OUT/checkpoint.txt" 2>/dev/null && [ "$lockopt" = no ]; then
  say "CRIU stopped at file locks held by the UPF (listed above): add the line 'file-locks' to /etc/criu/runc.conf and run this again:"
  say "  grep -qx file-locks /etc/criu/runc.conf || echo file-locks | sudo tee -a /etc/criu/runc.conf"
fi
say "files in $OUT"
