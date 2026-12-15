#!/bin/bash
# stack-migrate.sh [to-edge|back] -- run on the CENTRALOFFICE (stack_dfsa, Study B step b2, "M")
# Moves the RUNNING stack {cuup_co, upf_co, app_co} to the edge with CRIU, while the UE
# pings the app and runs offload tasks against it, and measures the interruption.
# The generalisation of cr-migrate.sh (the CU-UP alone) to the three containers of the
# stack network (cuup_net 192.168.64.128/26: CU-UP .140, UPF .141, app .142):
#
#   hold E1/E2 of cuup_co -> checkpoint the three in parallel -> one copy to the edge ->
#   redirect this host's F1-U, N3 and N4 ports to the edge (cuup-mig-net.sh
#   redirect-stack) -> restore the three in parallel on the edge -> resume E1/E2 there
#   back: the same from the edge to here (and the redirect removed)
#
# Inside the stack nothing changes: same addresses, same bridge, on either host. From
# outside, the SMF (N4), cuup_e (eMBB N3) and the DU (F1-U) still send to this host,
# which forwards to the edge holders' ports (2173/2174 CU-UP, 2175 UPF N3, 8815 UPF N4).
# The app's TCP connection to the UE is carried over (CRIU tcp-established): the client
# only sees a stall. After a move to the edge, eMBB traffic to ext_dn_co (on this host)
# no longer works; the app at .142 does.
#
# One-time setup (besides cr-migrate.sh's: criu with the tun fix, Docker experimental,
# conntrack, key login to the edge, passwordless "sudo tar" there):
#   both hosts  /etc/criu/runc.conf with the lines file-locks, tcp-established and
#               log-file /var/log/criu-runc.log
#   images      identical on both hosts (CRIU restores into the target's image files):
#               docker save cuup:comnetsemu upf_1:comnetsemu offload-bench:latest |
#                 ssh gedge@192.168.1.221 docker load
#   edge        ./cuup-mig-edge.sh prep   (holders .140/.141/.142, the three created;
#               the edge deploy runs it)
#
# Env: EDGE_SSH, EDGE_IP, EDGE_DFS as cr-migrate.sh; APP_WORK (MiB, default 2.4) and
# APP_PAYLOAD (bytes, default 1000) of the tasks run during the move; POST (s after the
# resume, default 10).
# Results: DFS/results/data/mig_smig<time>/ (summary.txt, times.env, ping.txt, tasks.csv,
# the raw outputs) and a line in results/data/runs.csv.
set -u
cd "$(dirname "$0")"
DIR=${1:-to-edge}
case $DIR in to-edge|back) ;; -h|--help) sed -n 2,33p "$0"; exit 0 ;; *) sed -n 2,33p "$0"; exit 1 ;; esac
. ./testbed-hosts.env 2>/dev/null
EDGE_IP=${EDGE_IP:-192.168.1.221}; EDGE_SSH=${EDGE_SSH:-gedge@$EDGE_IP}
EDGE_DFS=${EDGE_DFS:-${TB_DFS:-Desktop/EWOC/DFS/stack_dfsa}}
CTS="cuup_co upf_co app_co"; HOLDERS="cuup_co_net upf_co_net app_co_net"
IMAGES="cuup:comnetsemu upf_1:comnetsemu offload-bench:latest"
APP=192.168.64.142; IFACE=oaitun_ue1
APP_WORK=${APP_WORK:-2.4}; APP_PAYLOAD=${APP_PAYLOAD:-1000}; POST=${POST:-10}
DROOT=/var/lib/docker/containers
RESULTS=${RESULTS_DIR:-../results/data}
NAME=smig$(date +%H%M%S); OUT=$RESULTS/mig_${NAME}; mkdir -p "$OUT"
CSV=$RESULTS/runs.csv
[ -f "$CSV" ] || echo "name,mode,from,to,step1_s,step2_s,step3_s,gap_s,sent,lost,extra" > "$CSV"
say() { echo "[stack-migrate] $*"; }
E() { ssh -o BatchMode=yes -o ConnectTimeout=5 "$EDGE_SSH" "$@"; }
dt() { awk -v a="$1" -v b="$2" 'BEGIN {printf "%.2f", b - a}'; }
now() { date +%s.%N; }

# ---- checks ----
sudo -n true 2>/dev/null || sudo -v || exit 1
E true 2>/dev/null || { say "no key login to $EDGE_SSH: ssh-copy-id $EDGE_SSH"; exit 1; }
EHOME=$(E 'echo $HOME'); EDFS="$EHOME/$EDGE_DFS"
E "sudo -n tar --version" >/dev/null 2>&1 || { say "the edge needs passwordless 'sudo tar': see cr-migrate.sh"; exit 1; }
E "test -x $EDFS/cuup-ctl.sh" || { say "no $EDFS/cuup-ctl.sh on the edge (git pull there, or set EDGE_DFS)"; exit 1; }
for o in file-locks tcp-established; do
  grep -qx "$o" /etc/criu/runc.conf 2>/dev/null || { say "'$o' missing in /etc/criu/runc.conf here: echo $o | sudo tee -a /etc/criu/runc.conf"; exit 1; }
  E "grep -qx $o /etc/criu/runc.conf" || { say "'$o' missing in /etc/criu/runc.conf on the edge"; exit 1; }
done
for img in $IMAGES; do
  a=$(docker image inspect -f '{{.Id}}' "$img" 2>/dev/null); b=$(E "docker image inspect -f '{{.Id}}' $img" 2>/dev/null)
  [ -n "$a" ] && [ "$a" = "$b" ] || { say "image $img differs on the edge (or is missing): docker save $img | ssh $EDGE_SSH docker load"; exit 1; }
done
for h in $HOLDERS; do
  [ "$(docker inspect -f '{{.State.Status}}' $h 2>/dev/null)" = running ] || { say "holder $h not running here"; exit 1; }
  E "docker inspect -f '{{.State.Status}}' $h" 2>/dev/null | grep -q running || { say "holder $h not running on the edge: ./cuup-mig-edge.sh prep there"; exit 1; }
done
declare -A ID_HERE ID_EDGE
for c in $CTS; do
  sh=$(docker inspect -f '{{.State.Status}}' $c 2>/dev/null); se=$(E "docker inspect -f '{{.State.Status}}' $c" 2>/dev/null)
  if [ "$DIR" = to-edge ]; then
    [ "$sh" = running ] || { say "$c is not running here ($sh)"; exit 1; }
    [ "$se" = created ] || [ "$se" = exited ] || { say "$c on the edge is '$se': ./cuup-mig-edge.sh prep (or reset) there"; exit 1; }
  else
    [ "$se" = running ] || { say "$c is not running on the edge ($se)"; exit 1; }
    [ "$sh" = exited ] || [ "$sh" = created ] || { say "$c here is '$sh'"; exit 1; }
  fi
  ID_HERE[$c]=$(docker inspect -f '{{.Id}}' $c); ID_EDGE[$c]=$(E "docker inspect -f '{{.Id}}' $c")
  [ -n "${ID_HERE[$c]}" ] && [ -n "${ID_EDGE[$c]}" ] || { say "cannot find the $c container ids"; exit 1; }
done
if [ "$DIR" = to-edge ]; then SRC=here; DST=edge; else SRC=edge; DST=here; fi
on() { if [ "$1" = here ]; then shift; bash -c "$*"; else shift; E "cd $EDFS && $*"; fi; }
n_assoc=$(on $SRC "docker exec cuup_co sh -c 'cat /proc/net/sctp/assocs 2>/dev/null' | awk 'NR>1' | wc -l")
say "moving {$CTS} $SRC -> $DST ($n_assoc SCTP associations of cuup_co), checkpoint $NAME"

# ---- traffic: 100 pings/s to the app, offload tasks against it ----
docker exec ue_0 sh -c "ping -D -i 0.01 -W 1 -I $IFACE $APP" > "$OUT/ping.txt" 2>&1 &
PING=$!
NT=$(awk -v p="$POST" 'BEGIN {printf "%d", (p + 25) * 20}')      # one task every 50 ms: covers the move and POST
docker exec ue_app sh -c "rm -f /tmp/$NAME.csv; python3 /app/offload_bench.py client --server $APP:5555 --dev $IFACE \
    --placement co --kind sha --work $APP_WORK --payload $APP_PAYLOAD --n $NT --warmup 3 --interval 0.05 --give-up 60 \
    --tag $NAME --out /tmp/$NAME.csv" > "$OUT/client.txt" 2>&1 &
CLIENT=$!
sleep 4

# ---- the move ----
crlog_off=$(sudo -n stat -c %s /var/log/criu-runc.log 2>/dev/null || echo 0)
th=$(now)
on $SRC "./cuup-ctl.sh cuup_co hold" > "$OUT/hold.txt" 2>&1; rc_hold=$?
t0=$(now)
rc_dump=0
for c in $CTS; do
  ( if [ $SRC = here ]; then docker checkpoint create $c $NAME; else E "docker checkpoint create $c $NAME"; fi ) > "$OUT/checkpoint_$c.txt" 2>&1 &
done
for j in $(jobs -p); do [ "$j" = "$PING" ] || [ "$j" = "$CLIENT" ] || { wait "$j" || rc_dump=1; }; done
for c in $CTS; do [ -s "$OUT/checkpoint_$c.txt" ] && grep -qiE "error|fail" "$OUT/checkpoint_$c.txt" && rc_dump=1; done
t1=$(now)
rc_copy=- rc_rest=- rc_resume=- rc_redir=- bytes=0
restore_all() {   # restore_all HOST: the three in parallel, each with the containerd race retry
  local h=$1 c rc=0
  for c in $CTS; do
    ( for try in 1 2 3; do
        if [ "$h" = edge ]; then E "docker start --checkpoint=$NAME $c"; else docker start --checkpoint=$NAME $c; fi > "$OUT/restore_$c.$try.txt" 2>&1 && exit 0
        grep -q "already exists" "$OUT/restore_$c.$try.txt" || exit 1
        sleep 0.2
      done; exit 1 ) &
  done
  for c in $(jobs -p); do [ "$c" = "$PING" ] || [ "$c" = "$CLIENT" ] || { wait "$c" || rc=1; }; done
  return $rc
}
if [ $rc_dump -eq 0 ]; then
  # one copy: the three checkpoints and the files the processes keep open in bind mounts
  if [ $SRC = here ]; then
    for c in $CTS; do bytes=$((bytes + $(sudo du -sb $DROOT/${ID_HERE[$c]}/checkpoints/$NAME | cut -f1))); done
    rc_copy=0
    for c in $CTS; do
      sudo tar -C $DROOT/${ID_HERE[$c]} -cf - checkpoints/$NAME | E "sudo -n tar -C $DROOT/${ID_EDGE[$c]} -xf -" || rc_copy=1
    done
    sudo tar -C logs/cuup_co -cf - cuup_co_stdout.log | E "sudo -n tar -C $EDFS/logs/cuup_co -xf -" || rc_copy=1
    sudo tar -C logs/upf_co -cf - . | E "sudo -n mkdir -p $EDFS/logs/upf_co && sudo -n tar -C $EDFS/logs/upf_co -xf -" || rc_copy=1
  else
    for c in $CTS; do bytes=$((bytes + $(E "sudo -n du -sb $DROOT/${ID_EDGE[$c]}/checkpoints/$NAME" | cut -f1))); done
    rc_copy=0
    for c in $CTS; do
      E "sudo -n tar -C $DROOT/${ID_EDGE[$c]} -cf - checkpoints/$NAME" | sudo tar -C $DROOT/${ID_HERE[$c]} -xf - || rc_copy=1
    done
    E "sudo -n tar -C $EDFS/logs/cuup_co -cf - cuup_co_stdout.log" | sudo tar -C logs/cuup_co -xf - || rc_copy=1
    E "sudo -n tar -C $EDFS/logs/upf_co -cf - ." | sudo tar -C logs/upf_co -xf - || rc_copy=1
  fi
  t2=$(now)
  if [ $DST = edge ]; then bash ./cuup-mig-net.sh redirect-stack "$EDGE_IP" > "$OUT/redirect.txt" 2>&1; rc_redir=$?
  else bash ./cuup-mig-net.sh clear > "$OUT/redirect.txt" 2>&1; rc_redir=$?; fi
  t3=$(now)
  restore_all $DST; rc_rest=$?
  t4=$(now)
  if [ $rc_rest -eq 0 ]; then
    on $DST "EXPECT=$n_assoc ./cuup-ctl.sh cuup_co resume" > "$OUT/resume.txt" 2>&1; rc_resume=$?
  else
    say "restore on $DST FAILED: rolling back (stop what came up there, restore on $SRC, undo the redirect)"
    for c in $CTS; do on $DST "docker stop -t 1 $c" >> "$OUT/rollback.txt" 2>&1; done
    if [ $SRC = here ]; then bash ./cuup-mig-net.sh clear >> "$OUT/redirect.txt" 2>&1
    else bash ./cuup-mig-net.sh redirect-stack "$EDGE_IP" >> "$OUT/redirect.txt" 2>&1; fi
    restore_all $SRC >> "$OUT/rollback.txt" 2>&1
    on $SRC "EXPECT=$n_assoc ./cuup-ctl.sh cuup_co resume" >> "$OUT/rollback.txt" 2>&1
  fi
else
  say "checkpoint FAILED: restarting what stopped on $SRC from its checkpoint, resuming"
  t2=$t1; t3=$t1; t4=$t1
  for c in $CTS; do
    [ "$(on $SRC "docker inspect -f '{{.State.Running}}' $c")" = true ] && continue
    on $SRC "docker start --checkpoint=$NAME $c || docker start $c" >> "$OUT/rollback.txt" 2>&1
  done
  on $SRC "./cuup-ctl.sh cuup_co resume" > "$OUT/resume.txt" 2>&1
fi
t5=$(now)
sleep "$POST"

# ---- results ----
t_end=$(now); docker exec ue_0 pkill -INT -f "ping -D -i 0.01" 2>/dev/null; wait $PING 2>/dev/null
# the client has NT tasks: give it up to 60 s more to finish (it retries a broken connection)
for i in $(seq 1 60); do kill -0 $CLIENT 2>/dev/null || break; sleep 1; done
kill -0 $CLIENT 2>/dev/null && { docker exec ue_app python3 -c "import os, signal
for p in filter(str.isdigit, os.listdir('/proc')):
    try:
        if int(p) != os.getpid() and b'$NAME' in open('/proc/%s/cmdline' % p, 'rb').read(): os.kill(int(p), signal.SIGINT)
    except OSError: pass" 2>/dev/null; sleep 2; }      # the image has no pkill; rows are written as they come
wait $CLIENT 2>/dev/null
docker cp ue_app:/tmp/$NAME.csv "$OUT/tasks.csv" >/dev/null 2>&1
sudo -n tail -c +$((crlog_off + 1)) /var/log/criu-runc.log > "$OUT/criu-runc.log" 2>/dev/null
echo "mode=smig-$DIR th=$th t0=$t0 t1=$t1 t2=$t2 t3=$t3 t_rest=$t4 t5=$t5 t_end=$t_end" > "$OUT/times.env"
gap=$(awk -F'[][]' '/bytes from/ {t=$2; if (p) {d=t-p; if (d>m) m=d}; p=t} END {printf "%.3f", m}' "$OUT/ping.txt")
recv=$(grep -c "bytes from" "$OUT/ping.txt"); sent=$(grep -oE "^[0-9]+ packets transmitted" "$OUT/ping.txt" | cut -d' ' -f1)
lost=$(( ${sent:-$recv} - recv ))
lastok=$(awk -F'[][]' '/bytes from/ {t=$2} END {print t}' "$OUT/ping.txt"); lastok=${lastok:-$t_end}
app=$(python3 - "$OUT/tasks.csv" <<'EOF' 2>/dev/null
import csv, sys
r = [x for x in csv.DictReader(open(sys.argv[1])) if x.get("warmup") == "0"]
ok = [x for x in r if x["ok"] == "1"]
if not ok:
    print("no tasks"); sys.exit()
ends = sorted(float(x["t_submit"]) + float(x["t_total"]) for x in ok)
gap = max((b - a for a, b in zip(ends, ends[1:])), default=0)
worst = max(float(x["t_total"]) for x in ok)
print("tasks %d ok %d, retries %d, longest gap between results %.3f s, slowest task %.3f s"
      % (len(r), len(ok), sum(int(x["retries"] or 0) for x in r), gap, worst))
EOF
)
{
  echo "move           {$CTS}  $SRC -> $DST   ($NAME)"
  echo "hold           rc $rc_hold   $(dt $th $t0) s"
  echo "checkpoint x3  rc $rc_dump   $(dt $t0 $t1) s   $(awk -v b=$bytes 'BEGIN {printf "%.1f", b / 1048576}') MB over the LAN"
  echo "copy           rc $rc_copy   $(dt $t1 $t2) s"
  echo "redirect       rc $rc_redir   $(dt $t2 $t3) s"
  echo "restore x3     rc $rc_rest   $(dt $t3 $t4) s"
  echo "resume         rc $rc_resume   $(dt $t4 $t5) s"
  echo "hold -> resumed  $(dt $th $t5) s"
  echo "ping UE->app   longest gap $gap s   (sent ${sent:-?}, replies $recv, lost $lost)"
  echo "since last reply $(dt $lastok $t_end) s at the end (> ~1 s: traffic did not come back)"
  echo "app            ${app:-no task file (see client.txt)}"
  echo "errors:"; grep -hiE "error|fail|refus" "$OUT"/checkpoint_*.txt "$OUT"/restore_*.txt "$OUT"/redirect.txt "$OUT"/resume.txt 2>/dev/null | head -10 | sed 's/^/  /'
  [ -s "$OUT/rollback.txt" ] && { echo "rollback:"; sed 's/^/  /' "$OUT/rollback.txt" | head -20; }
  for c in $CTS; do echo "$c now: here $(docker inspect -f '{{.State.Status}}' $c)  edge $(E "docker inspect -f '{{.State.Status}}' $c")"; done
} | tee "$OUT/summary.txt"
echo "$NAME,smig-$DIR,$SRC,$DST,$(dt $th $t0),$(dt $t0 $t1),$(dt $t3 $t4),$gap,${sent:-},$lost,copy=$(dt $t1 $t2);redir=$(dt $t2 $t3);resume=$(dt $t4 $t5);total=$(dt $th $t5);bytes=$bytes;rc=$rc_hold/$rc_dump/$rc_copy/$rc_redir/$rc_rest/$rc_resume" >> "$CSV"
for c in $CTS; do on here "docker checkpoint rm $c $NAME" >/dev/null 2>&1; E "docker checkpoint rm $c $NAME" >/dev/null 2>&1; done
say "files in $OUT"
