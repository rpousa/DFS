#!/bin/bash
# tun-probe.sh - can Docker/CRIU restore a process that holds a tun device, in the holder
# layout? Run on the CENTRALOFFICE (or from the core: ./testbed-ctl.sh tun-probe).
# Touches nothing of the testbed: two throw-away containers from the UPF image (a holder
# and a probe sharing its netns, like upf_co_net / upf_co), checkpoint + restore of the
# probe, then both are removed. The probe is a perl one-liner that opens /dev/net/tun and
# creates its device with TUNSETIFF, as the UPF does.
#   A  the probe creates tunprobe0 itself (the UPF's case)
#   B  the holder creates a persistent tunprobe0 first, the probe attaches to it
# For each: checkpoint rc, restore rc, CRIU's error lines, the tun device after.
# (The probe sleeps in a loop: a single long sleep returns when the restore interrupts it,
# and the probe would end right after a successful restore.)
# CRIU's full log needs "log-file /var/log/criu-runc.log" in /etc/criu/runc.conf.
# Results: DFS/results/data/tun_probe_<time>/
set -u
HERE=$(cd "$(dirname "$0")" && pwd); DFS=$(cd "$HERE/../.." && pwd)
IMG=${IMG:-upf_1:comnetsemu}
OUT="$DFS/results/data/tun_probe_$(date +%Y%m%d_%H%M%S)"; mkdir -p "$OUT"
CRLOG=/var/log/criu-runc.log
say() { echo "[tun-probe] $*"; }
PERL='open(my $f, "+<", "/dev/net/tun") or die "open: $!"; my $ifr = pack("a16 s", "tunprobe0", 0x1001) . ("\0" x 22); ioctl($f, 0x400454ca, $ifr) or die "TUNSETIFF: $!"; $| = 1; print "tun up\n"; sleep 1 while 1;'
clean() { docker rm -f tunprobe tunprobe_net >/dev/null 2>&1; }

sudo -n true 2>/dev/null || { say "needs passwordless sudo"; exit 1; }
docker image inspect "$IMG" >/dev/null 2>&1 || { say "no image $IMG here"; exit 1; }
docker run --rm --entrypoint sh "$IMG" -c 'command -v perl' >/dev/null 2>&1 || { say "no perl in $IMG: the probe needs it"; exit 1; }
grep -q '^log-file' /etc/criu/runc.conf 2>/dev/null || say "note: no log-file in /etc/criu/runc.conf, only Docker's one-line error will be kept"

for v in A B; do
  clean
  if [ $v = A ]; then
    docker run -d --name tunprobe_net --entrypoint sleep "$IMG" infinity >/dev/null
  else
    docker run -d --name tunprobe_net --cap-add NET_ADMIN --device /dev/net/tun --entrypoint sh "$IMG" \
      -c 'ip tuntap add dev tunprobe0 mode tun && ip link set tunprobe0 up && ip addr add 10.99.0.1/24 dev tunprobe0 && sleep infinity' >/dev/null
    sleep 1
  fi
  docker run -d --name tunprobe --network container:tunprobe_net --cap-add NET_ADMIN --device /dev/net/tun \
    --entrypoint perl "$IMG" -e "$PERL" >/dev/null
  sleep 2
  pid=$(docker inspect -f '{{.State.Pid}}' tunprobe)
  { echo "== $v before"; docker logs tunprobe 2>&1; sudo -n nsenter -t "$pid" -n ip -d link show type tun 2>&1; sudo -n nsenter -t "$pid" -n ip -br addr 2>&1; } > "$OUT/$v.txt"
  off=$(sudo -n stat -c %s "$CRLOG" 2>/dev/null || echo 0)
  docker checkpoint create tunprobe cp$v > "$OUT/$v.checkpoint.txt" 2>&1; rc_d=$?
  pid_net=$(docker inspect -f '{{.State.Pid}}' tunprobe_net)
  echo "== $v after the checkpoint (holder's netns)" >> "$OUT/$v.txt"; sudo -n nsenter -t "$pid_net" -n ip -d link show type tun >> "$OUT/$v.txt" 2>&1
  rc_r=skipped
  if [ $rc_d = 0 ]; then
    for t in 1 2 3; do
      docker start --checkpoint cp$v tunprobe > "$OUT/$v.restore.txt" 2>&1; rc_r=$?
      [ $rc_r = 0 ] && break; grep -q "already exists" "$OUT/$v.restore.txt" || break; sleep 0.3
    done
  fi
  sleep 1
  st=$(docker inspect -f '{{.State.Status}}' tunprobe 2>/dev/null)
  echo "== $v after the restore: $st" >> "$OUT/$v.txt"; sudo -n nsenter -t "$pid_net" -n ip -d link show type tun >> "$OUT/$v.txt" 2>&1
  sudo -n tail -c +$((off + 1)) "$CRLOG" > "$OUT/$v.criu.log" 2>/dev/null
  errs=$(grep -hE "Error|No tun|Can't|tun" "$OUT/$v.criu.log" "$OUT/$v.restore.txt" "$OUT/$v.checkpoint.txt" 2>/dev/null | grep -vE "^\(.*\) +tun: " | head -6)
  echo "$v  checkpoint rc $rc_d  restore rc $rc_r  state ${st:-gone}" | tee -a "$OUT/summary.txt"
  [ -n "$errs" ] && echo "$errs" | sed 's/^/     /' | tee -a "$OUT/summary.txt"
done
clean
say "files in $OUT"
