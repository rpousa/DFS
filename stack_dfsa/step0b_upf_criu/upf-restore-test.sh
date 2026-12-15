#!/bin/bash
# upf-restore-test.sh - step 0b(2) of offload_dfsa, run on the CENTRALOFFICE:
#   from the core: ./testbed-ctl.sh upf-restore      from the PC: bash testbed.sh upf-restore
#   here:          bash offload_dfsa/step0b_upf_criu/upf-restore-test.sh
#
# Can the running UPF (upf_co) be checkpointed and restored? A real checkpoint this time:
# upf_co stops, then Docker restores it from the checkpoint on the same host. This needs
# the holder layout (upf_co in the netns of upf_co_net, docker-compose-centraloffice.yml).
#
# The netns, and with it the UPF's interfaces, addresses and published ports, stays with
# the holder. The UPF's tun device does not: it belongs to the UPF process, disappears
# when the process stops, unless it is persistent (the OAI UPF's tun0 is: "persist on", so it
# stays in the holder's netns with its address and routes). Stock CRIU cannot restore it at all ("No tun device for
# file tun0": it looks for the device among the links of a namespace it did not dump);
# CRIU with the fix in ../criu_tun re-creates it, but without addresses and routes. So the
# UPF's links, addresses and routes are recorded before, and whatever the restored tun
# lacks is put back right after the restore (REPAIR=0 skips that) and reported.
#
# Measures, with 100 pings/s on eMBB through upf_co: checkpoint and restore time, frozen
# time, checkpoint size, ping gap and loss, the UPF's PID inside its namespace, its links
# and routes after, eMBB after, CRIU's errors, the UPF's own log. testbed-ctl.sh adds the
# SMF's log (on the core): whether the PFCP association to the UPF survived.
# If upf_co is not back and forwarding at the end, it is recreated (RECOVER=0 skips that),
# but the SMF has dropped it by then (no PFCP heartbeat for ~25 s) and associates only at
# its own start: the testbed then needs a redeploy (testbed.sh up --fresh).
# Results: DFS/results/data/upf_restore_<time>/ (summary.txt and the raw files).
set -u
HERE=$(cd "$(dirname "$0")" && pwd); DFS=$(cd "$HERE/../.." && pwd); DEPLOY=${HERE%/*}
CT=${CT:-upf_co}; IFACE=${IFACE:-oaitun_ue1}; TGT=${TGT:-192.168.72.135}
NAME=upfrest$(date +%H%M%S); OUT="$DFS/results/data/upf_restore_$(date +%Y%m%d_%H%M%S)"; mkdir -p "$OUT"
say() { echo "[upf-restore] $*"; }
now() { date +%s.%N; }
dt() { awk -v a="$1" -v b="$2" 'BEGIN {printf "%.2f", b - a}'; }
netsnap() {   # links, addresses and routes of the UPF's netns, its processes, its PID inside and outside
  local pid; pid=$(docker inspect -f '{{.State.Pid}}' "$CT" 2>/dev/null)
  [ -n "$pid" ] && [ "$pid" != 0 ] || { echo "(no process)"; return; }
  echo "links:";  sudo -n nsenter -t "$pid" -n ip -br link 2>&1 | sed 's/^/  /'
  echo "addrs:";  sudo -n nsenter -t "$pid" -n ip -o addr 2>&1 | awk '{print "  " $2, $3, $4}'
  echo "routes:"; sudo -n nsenter -t "$pid" -n ip route 2>&1 | sed 's/^/  /'
  echo "tun details:"; sudo -n nsenter -t "$pid" -n ip -d link show type tun 2>&1 | sed 's/^/  /'
  echo "processes:"; docker top "$CT" -eo pid,comm 2>/dev/null | sed 's/^/  /'
  echo "NSpid:"; grep NSpid "/proc/$pid/status" 2>/dev/null | sed 's/^/  /'
}
pings_ok() { docker exec ue_0 ping -c 5 -W 2 -I "$IFACE" "$TGT" 2>/dev/null | grep -oE "[0-9]+ received" | cut -d' ' -f1; }

# ---- checks ----
sudo -n true 2>/dev/null || { say "needs passwordless sudo (ssh-setup.sh --sudo on the core)"; exit 1; }
[ "$(docker inspect -f '{{.State.Status}}' "$CT" 2>/dev/null)" = running ] || { say "$CT is not running"; exit 1; }
nm=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$CT")
case $nm in container:*) ;; *) say "$CT owns its network ($nm): Docker cannot restore it. Deploy the holder layout first (upf_co_net; git pull, then testbed.sh up --fresh)"; exit 1 ;; esac
[ "$(docker version -f '{{.Server.Experimental}}' 2>/dev/null)" = true ] || { say "Docker experimental is off (needed for docker checkpoint)"; exit 1; }
command -v criu >/dev/null || { say "criu is not installed"; exit 1; }
grep -qx file-locks /etc/criu/runc.conf 2>/dev/null || { say "file-locks is not in /etc/criu/runc.conf (the UPF holds a lock): see step 0b(1)"; exit 1; }
grep -q '^log-file' /etc/criu/runc.conf 2>/dev/null || { say "no log-file in /etc/criu/runc.conf: a failed restore would leave no CRIU log. Add it:"
  say "  echo 'log-file /var/log/criu-runc.log' | sudo tee -a /etc/criu/runc.conf"; exit 1; }
[ "$(pings_ok)" -ge 3 ] 2>/dev/null || { say "no eMBB traffic from ue_0 ($IFACE -> $TGT): bring the UE up first"; exit 1; }

ID=$(docker inspect -f '{{.Id}}' "$CT"); PID=$(docker inspect -f '{{.State.Pid}}' "$CT")
netsnap > "$OUT/net_before.txt"
{ echo "container $CT  id ${ID:0:12}  pid $PID  netns of ${nm#container:}"; cat "$OUT/net_before.txt"; } > "$OUT/before.txt"
# the tun device(s) of the UPF and their settings, for the comparison (and the repair)
TUNS=$(sudo -n nsenter -t "$PID" -n ip -br link 2>/dev/null | awk '{sub(/@.*/, "", $1)} $1 ~ /^tun/ {print $1}')
say "$CT pid $PID, netns of ${nm#container:}, tun device(s): ${TUNS:-none}"

# ---- ping eMBB through the UPF, checkpoint (stops it), restore ----
CRLOG=/var/log/criu-runc.log; crlog_off=$(sudo -n stat -c %s "$CRLOG" 2>/dev/null || echo 0)
touch "$OUT/.stamp"
docker exec ue_0 sh -c "ping -D -i 0.01 -W 1 -I $IFACE $TGT" > "$OUT/ping.txt" 2>&1 &
PING=$!
sleep 4
say "checkpoint $CT -> $NAME (it stops)"
t0=$(now)
docker checkpoint create "$CT" "$NAME" > "$OUT/checkpoint.txt" 2>&1; rc_dump=$?
t1=$(now)
rc_rest=skipped
if [ $rc_dump = 0 ]; then
  size=$(sudo -n du -sm "/var/lib/docker/containers/$ID/checkpoints/$NAME" 2>/dev/null | cut -f1)
  say "restore $CT from $NAME"
  for try in 1 2 3; do              # containerd "already exists" race right after a dump (moby #42900)
    docker start --checkpoint "$NAME" "$CT" > "$OUT/restore.txt" 2>&1; rc_rest=$?
    [ $rc_rest = 0 ] && break
    grep -q "already exists" "$OUT/restore.txt" || break
    say "restore attempt $try: containerd 'already exists' race, retrying"; sleep 0.2
  done
else
  say "checkpoint FAILED ($rc_dump)"
  log=$(grep -o '/run/containerd/[^ ]*criu-dump.log' "$OUT/checkpoint.txt" | head -1)
  [ -n "$log" ] && sudo -n cp "$log" "$OUT/criu-dump.log" 2>/dev/null
  [ "$(docker inspect -f '{{.State.Running}}' "$CT")" = true ] || docker start "$CT" >> "$OUT/restore.txt" 2>&1
fi
t2=$(now)
netsnap > "$OUT/net_after_restore.txt"

# ---- the tun's address and routes, if the restore lost them ----
# A CRIU with the external-netns tun fix (../criu_tun) re-creates the UPF's tun0 but cannot
# know its addresses and routes (the namespace is not in the checkpoint): put them back
# right away, from the record made before the checkpoint.
repaired=no; t_rep=""
missing=$(diff <(grep -E "^  (tun|.* dev tun)" "$OUT/net_before.txt" | grep -v "^  tun.* \(UP\|UNKNOWN\|DOWN\)" ) \
               <(grep -E "^  (tun|.* dev tun)" "$OUT/net_after_restore.txt" | grep -v "^  tun.* \(UP\|UNKNOWN\|DOWN\)") | grep '^<' | cut -c3-)
if [ "$rc_rest" = 0 ] && [ -n "$missing" ] && [ -n "$TUNS" ] && [ "${REPAIR:-1}" = 1 ]; then
  pid2=$(docker inspect -f '{{.State.Pid}}' "$CT")
  say "the restored tun has lost its settings: putting them back"
  { for d in $TUNS; do
      echo "+ ip link set $d up"; sudo -n nsenter -t "$pid2" -n ip link set "$d" up 2>&1
      grep -E "^  $d inet" "$OUT/net_before.txt" | while read -r dev fam addr; do
        echo "+ ip addr replace $addr dev $dev"; sudo -n nsenter -t "$pid2" -n ip addr replace "$addr" dev "$dev" 2>&1; done
    done
    sed -n '/^routes:/,/^tun details/p' "$OUT/net_before.txt" | grep ' dev tun' | sed 's/^  //' | while read -r r; do
      echo "+ ip route replace $r"; sudo -n nsenter -t "$pid2" -n ip route replace $r 2>&1; done
  } > "$OUT/repair.txt"
  t_rep=$(dt "$t2" "$(now)"); repaired=yes
  netsnap > "$OUT/net_after_repair.txt"
fi
sleep 1
after=$(pings_ok); after=${after:-0}
sleep 8                              # ping on, past a PFCP heartbeat or two
t_end=$(now); docker exec ue_0 pkill -INT -f "ping -D -i 0.01" 2>/dev/null; wait $PING 2>/dev/null
netsnap > "$OUT/net_after.txt"

# ---- what happened ----
state=$(docker inspect -f '{{.State.Status}}' "$CT" 2>/dev/null)
sudo -n tail -c +$((crlog_off + 1)) "$CRLOG" > "$OUT/criu-runc.log" 2>/dev/null
# CRIU's own dump.log / restore.log: runc leaves them in the checkpoint folder or containerd's task dirs
sudo -n find /var/lib/docker/containers/$ID/checkpoints /var/lib/containerd /run/containerd -newer "$OUT/.stamp" \
     \( -name 'dump.log' -o -name 'restore.log' -o -name 'criu-dump.log' -o -name '*.log' -path '*criu*' \) 2>/dev/null \
  | while read -r f; do sudo -n cp "$f" "$OUT/criu_$(echo "${f#/}" | tr / _)"; done
sudo -n chown "$(id -u):$(id -g)" "$OUT"/criu_* 2>/dev/null
docker checkpoint rm "$CT" "$NAME" >/dev/null 2>&1
docker logs --since "$(date -d @"${t0%.*}" -Is)" "$CT" > "$OUT/upf_log.txt" 2>&1
gap=$(awk -F'[][]' '/bytes from/ {t=$2; if (p) {d=t-p; if (d>m) m=d}; p=t} END {printf "%.3f", m}' "$OUT/ping.txt")
last=$(awk -F'[][]' '/bytes from/ {t=$2} END {print t}' "$OUT/ping.txt")
recv=$(grep -c "bytes from" "$OUT/ping.txt"); sent=$(grep -oE "^[0-9]+ packets transmitted" "$OUT/ping.txt" | cut -d' ' -f1)
echo "mode=upf-restore t0=$t0 t1=$t1 t2=$t2 t_end=$t_end" > "$OUT/times.env"
pids_in() { sed -n '/^processes/,/^NSpid/p' "$1" | awk 'NR>2 && $1 ~ /^[0-9]+$/ {print $2}' | sort | tr '\n' ' '; }

verdict="restore OK"
[ $rc_dump != 0 ] && verdict="checkpoint FAILED (rc $rc_dump)"
[ $rc_dump = 0 ] && [ "$rc_rest" != 0 ] && verdict="restore FAILED (rc $rc_rest)"
[ "$state" != running ] && verdict="$verdict; $CT is ${state:-gone}"
[ "$after" -lt 3 ] && verdict="$verdict; eMBB does NOT pass"
[ "$after" -ge 3 ] && [ $repaired = yes ] && verdict="$verdict, with the tun's addresses and routes put back"
{
  echo "container      $CT  state ${state:-gone}  (netns of ${nm#container:})"
  echo "checkpoint     rc $rc_dump  $(dt "$t0" "$t1") s   ${size:-?} MB"
  echo "restore        rc $rc_rest  $(dt "$t1" "$t2") s   frozen (checkpoint start -> restored) $(dt "$t0" "$t2") s"
  [ $repaired = yes ] && echo "tun repair     done ${t_rep} s after the restore   (repair.txt)"
  echo "ping gap       $gap s   (sent ${sent:-?}, replies $recv, lost $(( ${sent:-$recv} - recv )))   at 100/s on eMBB"
  echo "since last reply $(dt "${last:-$t0}" "$t_end") s at the end (> ~1 s: eMBB never came back; the gap above is then between replies only)"
  echo "after          $after/5 pings through $CT"
  echo "tun devices    before: ${TUNS:-none}"
  echo "tun settings missing right after the restore:"; [ -n "$missing" ] && echo "$missing" | sed 's/^/  /' || echo "  none"
  echo "process names  before: $(pids_in "$OUT/net_before.txt")"
  echo "               after:  $(pids_in "$OUT/net_after.txt")"
  echo "criu errors:"; grep -hE "Error|Unsupported|unsupported|Can't|No tun" "$OUT/criu-runc.log" "$OUT"/criu_* "$OUT/checkpoint.txt" "$OUT/restore.txt" 2>/dev/null | head -15 | sed 's/^/  /'
  echo "upf log since the checkpoint (errors, PFCP, heartbeat):"
  grep -iE "error|fail|assert|abort|heartbeat|pfcp|association|terminat|tun" "$OUT/upf_log.txt" | tail -12 | sed 's/^/  /'
  echo "VERDICT        $verdict"
} | tee "$OUT/summary.txt"

if [ "$state" != running ] || [ "$after" -lt 3 ]; then
  # The SMF drops a UPF that misses its PFCP heartbeats (every 10 s, 2 retries: ~25 s)
  # and associates only at its own start, so a new upf_co alone brings no sessions back.
  if [ "${RECOVER:-1}" = 1 ]; then
    say "recreating $CT (the holder stays) so the layout is clean"
    ( cd "$DEPLOY" && ./dc.sh -f docker-compose-centraloffice.yml up -d --force-recreate --no-deps "$CT" ) > "$OUT/recover.txt" 2>&1
  fi
  say "eMBB is down: the SMF has dropped upf_co and does not take it back by itself. Redeploy: bash testbed.sh up --fresh (PC)"
  echo "RECOVERY       redeploy needed: bash testbed.sh up --fresh" >> "$OUT/summary.txt"
fi
say "files in $OUT"
