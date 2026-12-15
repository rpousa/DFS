#!/bin/bash
# tun-selftest.sh [CRIU]   (as root) - can CRIU restore a process that holds a tun device
# in an EXTERNAL network namespace, as Docker/runc do it (the namespace is not dumped;
# restore joins it again)? No Docker involved: a perl process opens /dev/net/tun and
# creates tun0 with TUNSETIFF (as the UPF does) inside the namespace "criutuntest", is
# dumped with --external net[...] and restored with --inherit-fd into the same namespace.
#   A  the process created tun0 itself: it vanishes at the dump, restore must re-create it
#   B  tun0 is persistent (created before, with its address): restore must re-attach to it
# PASS = restore rc 0, the process runs, and reads the packets pinged into tun0 afterwards
# (in A after putting the address back, which CRIU cannot know). Stock CRIU 4.3 fails both
# with "No tun device for file tun0"; with criu-v4.3-tun-external-netns.patch both pass.
set -u
CRIU=${1:-criu}; NS=criutuntest; TAG=criu-tun-selftest; W=$(mktemp -d /tmp/criutun.XXXX)
[ "$(id -u)" = 0 ] || { echo "run as root (sudo)"; exit 1; }
for t in ip perl ping nsenter setsid; do command -v $t >/dev/null || { echo "needs $t"; exit 1; }; done
PERL='$0 = "'$TAG'"; open(my $f, "+<", "/dev/net/tun") or die "open: $!"; my $ifr = pack("a16 s", "tun0", 0x1001) . ("\0" x 22); ioctl($f, 0x400454ca, $ifr) or die "TUNSETIFF: $!"; my ($n, $rin) = (0, ""); vec($rin, fileno($f), 1) = 1; while (1) { if (select(my $r = $rin, undef, undef, 0.5)) { sysread($f, my $b, 2000) and $n++; } open(my $o, ">", "'$W'/count.tmp"); print $o "$n\n"; close $o; rename("'$W'/count.tmp", "'$W'/count"); }'
fails=0
for v in A B; do
  D=$W/$v; mkdir -p $D; echo 0 > $W/count
  ip netns del $NS 2>/dev/null; ip netns add $NS; ip -n $NS link set lo up
  if [ $v = B ]; then ip -n $NS tuntap add dev tun0 mode tun; ip -n $NS link set tun0 up; ip -n $NS addr add 10.99.0.1/24 dev tun0; fi
  setsid nsenter --net=/run/netns/$NS perl -e "$PERL" </dev/null >$D/out.txt 2>&1 & disown
  sleep 1; PID=$(pgrep -n -f "^$TAG")
  [ -n "$PID" ] || { echo "$v  the test process did not start: $(cat $D/out.txt)"; fails=$((fails+1)); continue; }
  [ $v = A ] && { ip -n $NS link set tun0 up; ip -n $NS addr add 10.99.0.1/24 dev tun0; }
  INODE=$(stat -L -c %i /proc/$PID/ns/net)
  $CRIU dump -t $PID -D $D -o dump.log -v4 --external "net[$INODE]:extnet" >/dev/null 2>&1; rc_d=$?
  exec 7</run/netns/$NS
  $CRIU restore -D $D -o restore.log -v4 --inherit-fd "fd[7]:extnet" -d >/dev/null 2>&1; rc_r=$?
  exec 7<&-
  P=$(pgrep -n -f "^$TAG")
  if [ -n "$P" ]; then
    [ $v = A ] && { ip -n $NS link set tun0 up; ip -n $NS addr replace 10.99.0.1/24 dev tun0; }
    ip netns exec $NS ping -c 3 -i 0.2 -W 1 10.99.0.2 >/dev/null 2>&1; sleep 1
  fi
  n=$(cat $W/count)
  res=FAIL; [ $rc_d = 0 ] && [ $rc_r = 0 ] && [ -n "$P" ] && [ "${n:-0}" -ge 3 ] && res=PASS
  [ $res = PASS ] || fails=$((fails+1))
  echo "$v  $res  dump rc $rc_d  restore rc $rc_r  process ${P:-gone}  packets read after the restore ${n:-0}"
  grep -hE "Error|external net namespace" $D/restore.log 2>/dev/null | grep -v RLIMIT | head -3 | sed 's/^/     /'
  pkill -f "^$TAG"; sleep 0.3
done
ip netns del $NS 2>/dev/null
echo "logs in $W"
exit $fails
