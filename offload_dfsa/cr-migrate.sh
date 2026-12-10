#!/bin/bash
# cr-migrate.sh [to-edge|back] -- run on the CENTRALOFFICE
# Phase 2 of the CU-UP container migration (claude/cuup-container-migration-plan.md):
# move the RUNNING cuup_co (CU-UP 0xe01 / 3585, its UEs and bearers) to the edge
# with CRIU, while ue_0 pings through it, and measure the interruption.
#
#   to-edge (default)  hold E1/E2 -> checkpoint here -> copy to the edge ->
#                      redirect this host's cuup_co ports to the edge ->
#                      restore on the edge -> resume E1/E2 there
#   back               the same from the edge to here
# Checkpoints stay where Docker keeps them (/var/lib/docker/containers/<id>/
# checkpoints/<name>): Docker 29 refuses "docker start --checkpoint-dir". They
# and the CU-UP's open log file are root-owned, so both hosts move them with
# sudo tar ("sudo -n tar" on the edge, see the setup below).
#
# One-time setup:
#   both hosts  criu + Docker "experimental": true (as for cr-test.sh), and
#               sudo apt install conntrack (centraloffice)
#   here        ssh-copy-id gedge@192.168.1.221        (key login to the edge)
#               docker save cuup:comnetsemu | ssh gedge@192.168.1.221 docker load
#   edge        ./cuup-mig-edge.sh prep                (holder + created cuup_co)
#   edge        echo "gedge ALL=(root) NOPASSWD: /usr/bin/tar" | sudo tee /etc/sudoers.d/crmig
#
# Env: EDGE_SSH (gedge@192.168.1.221), EDGE_IP, EDGE_DFS (path of this folder
# on the edge, relative to its home), IFACE/TGT for the ping (eMBB, ext_dn_co).
set -u
cd "$(dirname "$0")"
DIR=${1:-to-edge}
EDGE_SSH=${EDGE_SSH:-gedge@192.168.1.221}; EDGE_IP=${EDGE_IP:-192.168.1.221}
EDGE_DFS=${EDGE_DFS:-$(. ./testbed-hosts.env 2>/dev/null; echo "${TB_DFS:-Desktop/EWOC/DFS/offload_dfsa}")}   # TB_DFS of testbed-hosts.env
IFACE=${IFACE:-oaitun_ue1}; TGT=${TGT:-192.168.72.135}; CORE=${CORE_IP:-192.168.1.210}
CT=cuup_co; DROOT=/var/lib/docker/containers
RESULTS=${RESULTS_DIR:-../results/data}   # DFS/results/data: all results of the testbed
NAME=mig$(date +%H%M%S); OUT=$RESULTS/mig_${NAME}; mkdir -p "$OUT"
CSV=$RESULTS/runs.csv
[ -f "$CSV" ] || echo "name,mode,from,to,step1_s,step2_s,step3_s,gap_s,sent,lost,extra" > "$CSV"
say() { echo "[cr-migrate] $*"; }
E() { ssh -o BatchMode=yes -o ConnectTimeout=5 "$EDGE_SSH" "$@"; }
dt() { awk -v a="$1" -v b="$2" 'BEGIN {printf "%.2f", b - a}'; }
now() { date +%s.%N; }

# ---- checks ----
sudo -n true 2>/dev/null || sudo -v || exit 1   # -v alone asks for a password even with NOPASSWD (verifypw=all)
E true 2>/dev/null || { say "no key login to $EDGE_SSH: ssh-copy-id $EDGE_SSH"; exit 1; }
EHOME=$(E 'echo $HOME'); EDFS="$EHOME/$EDGE_DFS"
E "sudo -n tar --version" >/dev/null 2>&1 || { say "the edge needs passwordless 'sudo tar' (checkpoints and the log are root-owned): see the header"; exit 1; }
E "test -x $EDFS/cuup-ctl.sh" || { say "no $EDFS/cuup-ctl.sh on the edge (git pull there, or set EDGE_DFS)"; exit 1; }
img_here=$(docker image inspect -f '{{.Id}}' cuup:comnetsemu); img_edge=$(E "docker image inspect -f '{{.Id}}' cuup:comnetsemu" 2>/dev/null)
[ "$img_here" = "$img_edge" ] || { say "cuup:comnetsemu differs on the edge: docker save cuup:comnetsemu | ssh $EDGE_SSH docker load"; exit 1; }
st_here=$(docker inspect -f '{{.State.Status}}' $CT 2>/dev/null); st_edge=$(E "docker inspect -f '{{.State.Status}}' $CT" 2>/dev/null)
if [ "$DIR" = to-edge ]; then
  [ "$st_here" = running ] || { say "$CT is not running here ($st_here)"; exit 1; }
  [ "$st_edge" = created ] || [ "$st_edge" = exited ] || { say "$CT on the edge is '$st_edge': run ./cuup-mig-edge.sh prep (or reset) there"; exit 1; }
  E "docker inspect -f '{{.State.Status}}' cuup_co_net" 2>/dev/null | grep -q running || { say "holder cuup_co_net not running on the edge: ./cuup-mig-edge.sh prep"; exit 1; }
  SRC=here; DST=edge
else
  [ "$st_edge" = running ] || { say "$CT is not running on the edge ($st_edge)"; exit 1; }
  [ "$st_here" = exited ] || [ "$st_here" = created ] || { say "$CT here is '$st_here'"; exit 1; }
  SRC=edge; DST=here
fi
on() { if [ "$1" = here ]; then shift; bash -c "$*"; else shift; E "cd $EDFS && $*"; fi; }
ID_HERE=$(docker inspect -f '{{.Id}}' $CT); ID_EDGE=$(E "docker inspect -f '{{.Id}}' $CT")
[ -n "$ID_HERE" ] && [ -n "$ID_EDGE" ] || { say "cannot find the $CT container ids (here '$ID_HERE', edge '$ID_EDGE')"; exit 1; }
CDIR_HERE=$DROOT/$ID_HERE; CDIR_EDGE=$DROOT/$ID_EDGE
n_assoc=$(on $SRC "docker exec $CT sh -c 'cat /proc/net/sctp/assocs 2>/dev/null' | awk 'NR>1' | wc -l")
say "moving $CT $SRC -> $DST ($n_assoc SCTP associations), checkpoint $NAME"

# ---- ping through the CU-UP ----
docker exec ue_0 sh -c "ping -D -i 0.01 -W 1 -I $IFACE $TGT" > "$OUT/ping.txt" 2>&1 &
PING=$!
sleep 3

th=$(now)
on $SRC "./cuup-ctl.sh $CT hold" > "$OUT/hold.txt" 2>&1; rc_hold=$?
t0=$(now)
if [ $SRC = here ]; then
  docker checkpoint create $CT $NAME > "$OUT/checkpoint.txt" 2>&1; rc_dump=$?
else
  E "docker checkpoint create $CT $NAME" > "$OUT/checkpoint.txt" 2>&1; rc_dump=$?
fi
t1=$(now)
rc_copy=- rc_rest=- rc_resume=- rc_redir=-
if [ $rc_dump -eq 0 ]; then
  if [ $SRC = here ]; then
    sudo tar -C $CDIR_HERE -cf - checkpoints/$NAME | E "sudo -n tar -C $CDIR_EDGE -xf -"; rc_copy=$?
    sudo tar -C logs/$CT -cf - ${CT}_stdout.log | E "sudo -n tar -C $EDFS/logs/$CT -xf -" || rc_copy=1
  else
    E "sudo -n tar -C $CDIR_EDGE -cf - checkpoints/$NAME" | sudo tar -C $CDIR_HERE -xf -; rc_copy=$?
    E "sudo -n tar -C $EDFS/logs/$CT -cf - ${CT}_stdout.log" | sudo tar -C logs/$CT -xf - || rc_copy=1
  fi
  t2=$(now)
  if [ $DST = edge ]; then bash ./cuup-mig-net.sh redirect "$EDGE_IP" > "$OUT/redirect.txt" 2>&1; rc_redir=$?
  else bash ./cuup-mig-net.sh clear > "$OUT/redirect.txt" 2>&1; rc_redir=$?; fi
  t3=$(now)
  # restore; containerd sometimes refuses right after a dump ("already exists"): retry
  for try in 1 2 3; do
    if [ $DST = edge ]; then
      E "docker start --checkpoint=$NAME $CT" > "$OUT/restore.txt" 2>&1; rc_rest=$?
    else
      docker start --checkpoint=$NAME $CT > "$OUT/restore.txt" 2>&1; rc_rest=$?
    fi
    [ $rc_rest -eq 0 ] && break
    grep -q "already exists" "$OUT/restore.txt" || break
    say "restore attempt $try: containerd 'already exists' race, retrying"; sleep 0.2
  done
  t4=$(now)
  if [ $rc_rest -eq 0 ]; then
    on $DST "EXPECT=$n_assoc ./cuup-ctl.sh $CT resume" > "$OUT/resume.txt" 2>&1; rc_resume=$?
  else
    say "restore on $DST FAILED: rolling back (restore on $SRC, undo the redirect)"
    if [ $SRC = here ]; then bash ./cuup-mig-net.sh clear >> "$OUT/redirect.txt" 2>&1
      docker start --checkpoint=$NAME $CT >> "$OUT/rollback.txt" 2>&1
    else bash ./cuup-mig-net.sh redirect "$EDGE_IP" >> "$OUT/redirect.txt" 2>&1
      E "docker start --checkpoint=$NAME $CT" >> "$OUT/rollback.txt" 2>&1; fi
    on $SRC "EXPECT=$n_assoc ./cuup-ctl.sh $CT resume" >> "$OUT/rollback.txt" 2>&1
  fi
else
  say "checkpoint FAILED: resuming on $SRC"; t2=$t1; t3=$t1; t4=$t1
  on $SRC "./cuup-ctl.sh $CT resume" > "$OUT/resume.txt" 2>&1
fi
t5=$(now)
sleep 10

# ---- results ----
t_end=$(now); docker exec ue_0 pkill -INT -f "ping -D -i 0.01" 2>/dev/null; wait $PING 2>/dev/null
echo "mode=mig-$DIR th=$th t0=$t0 t1=$t1 t2=$t2 t3=$t3 t_rest=$t4 t5=$t5 t_end=$t_end" > "$OUT/times.env"   # for ../results/cuup_results.py
gap=$(awk -F'[][]' '/bytes from/ {t=$2; if (p) {d=t-p; if (d>m) m=d}; p=t} END {printf "%.3f", m}' "$OUT/ping.txt")
recv=$(grep -c "bytes from" "$OUT/ping.txt"); sent=$(grep -oE "^[0-9]+ packets transmitted" "$OUT/ping.txt" | cut -d' ' -f1)
lost=$(( ${sent:-$recv} - recv ))
lastok=$(awk -F'[][]' '/bytes from/ {t=$2} END {print t}' "$OUT/ping.txt"); lastok=${lastok:-$t_end}
size=$( [ $SRC = here ] && sudo du -sm $CDIR_HERE/checkpoints/$NAME | cut -f1 || sudo du -sm $CDIR_HERE/checkpoints/$NAME 2>/dev/null | cut -f1 )
{
  echo "move           $CT  $SRC -> $DST   ($NAME)"
  echo "hold           rc $rc_hold   $(dt $th $t0) s"
  echo "checkpoint     rc $rc_dump   $(dt $t0 $t1) s   ${size:-?} MB"
  echo "copy           rc $rc_copy   $(dt $t1 $t2) s"
  echo "redirect       rc $rc_redir   $(dt $t2 $t3) s"
  echo "restore        rc $rc_rest   $(dt $t3 $t4) s"
  echo "resume         rc $rc_resume   $(dt $t4 $t5) s"
  echo "hold -> resumed  $(dt $th $t5) s"
  echo "longest gap    $gap s   (sent ${sent:-?}, replies $recv, lost $lost)"
  echo "since last reply $(dt $lastok $t_end) s at the end (> ~1 s: traffic did not come back)"
  echo "errors:"; grep -hiE "error|fail|refus" "$OUT"/checkpoint.txt "$OUT"/restore.txt "$OUT"/redirect.txt "$OUT"/resume.txt 2>/dev/null | head -10 | sed 's/^/  /'
  [ -s "$OUT/rollback.txt" ] && { echo "rollback:"; sed 's/^/  /' "$OUT/rollback.txt"; }
  echo "$CT now: here $(docker inspect -f '{{.State.Status}}' $CT)  edge $(E "docker inspect -f '{{.State.Status}}' $CT")"
} | tee "$OUT/summary.txt"
echo "$NAME,mig-$DIR,$SRC,$DST,$(dt $th $t0),$(dt $t0 $t1),$(dt $t3 $t4),$gap,${sent:-},$lost,copy=$(dt $t1 $t2);redir=$(dt $t2 $t3);resume=$(dt $t4 $t5);total=$(dt $th $t5);${size:-?}MB;rc=$rc_hold/$rc_dump/$rc_copy/$rc_redir/$rc_rest/$rc_resume" >> "$CSV"
say "files in $OUT ; core: docker logs --since 3m cucp 2>&1 | grep -iE 'CU-UP|rebound|gone'"
