#!/bin/bash
# testbed.sh - run testbed-ctl.sh on the core from this PC (MobaXterm "Shell" tab, or any
# bash with ssh). Same commands as testbed-ctl.sh; after a campaign or a run the saved
# results are copied here with ../results/fetch-results.sh.
#
#   bash testbed.sh status | diag | stop | down
#   bash testbed.sh deploy [--pull] [--fresh] [--no-reboot]      (or "up")
#   bash testbed.sh run cr | reloc | mig | back | smig | sback   (smig/sback: stack_dfsa, the whole stack)
#   bash testbed.sh campaign -n 3 [-s "reloc cr mig back"] [--load 50M] [--settle 20]
#   bash testbed.sh checks [--uplink] | upf-dump | upf-restore | tun-probe    offload_dfsa steps 0, 0b
#   bash testbed.sh criu-tun [--install|--status|--uninstall]    CRIU with the tun fix (criu_tun/)
#   bash testbed.sh app-build | app | offload-smoke [N] | netem MS|off|status    offload_dfsa step 1
#   bash testbed.sh --detach offload [--preset oat|quick] [--n N] [--reps R]    Study A
#   bash testbed.sh --detach campaign -n 10
#        starts it on the core in the background: closing MobaXterm or losing the VPN does
#        not stop it. Its log is followed here (Ctrl-C only stops following); the results
#        are copied when it ends, or later with: bash ../results/fetch-results.sh --wait
#        (fetch-results.sh takes the hosts from offload_dfsa when that folder exists)
#   --no-fetch   do not copy results afterwards
#
# Uses testbed-hosts.env / testbed-hosts.local.env (PC_CORE_HOST) like ../results/fetch-results.sh;
# key login: bash ../results/fetch-results.sh --setup
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
say() { echo "[testbed.sh] $*"; }
die() { echo "[testbed.sh] $*" >&2; exit 1; }
readenv() {
  [ -f "$1" ] || return 0
  local k v
  while IFS='=' read -r k v; do
    case $k in ''|\#*) continue ;; esac
    [[ $k =~ ^[A-Z_]+$ ]] || continue
    v=${v%%#*}; v=${v%"${v##*[![:space:]]}"}
    printf -v "$k" '%s' "$v"
  done < <(tr -d '\r' < "$1")
}
[ -f "$HERE/testbed-hosts.env" ] || die "no testbed-hosts.env next to this script"
readenv "$HERE/testbed-hosts.env"; readenv "$HERE/testbed-hosts.local.env"
CORE="$CORE_USER@${PC_CORE_HOST:-$CORE_IP}"
OPT=(-o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30)

DETACH=0; FETCH=1
while [ $# -gt 0 ]; do
  case $1 in
    --detach) DETACH=1; shift ;;
    --no-fetch) FETCH=0; shift ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) break ;;
  esac
done
[ $# -gt 0 ] || { sed -n '2,22p' "$0"; exit 1; }
ARGS=""                                # quoted for the core's shell, so -s "cr mig" stays one argument
for a in "$@"; do
  case $a in ''|*[!A-Za-z0-9_./:=,+@%-]*) a="'${a//\'/\'\\\'\'}'" ;; esac
  ARGS="$ARGS $a"
done
case $1 in campaign|run|checks|upf-dump|upf-restore|tun-probe|offload-smoke|offload) RESULTS=1 ;; *) RESULTS=0 ;; esac

say "on the core: ./testbed-ctl.sh$ARGS"
if [ $DETACH = 1 ]; then
  ts=$(date +%Y%m%d_%H%M%S); log="logs/testbed/ctl_$ts.log"
  pid=$(ssh "${OPT[@]}" -o BatchMode=yes "$CORE" \
    "cd $TB_DFS && mkdir -p logs/testbed && { nohup setsid -w ./testbed-ctl.sh$ARGS > $log 2>&1 < /dev/null & echo \$!; }" | tr -d '\r') \
    || die "could not start it on the core ($CORE): bash ../results/fetch-results.sh --setup"
  [ -n "$pid" ] || die "no pid back from the core"
  say "running on the core in the background (pid $pid), log: $TB_DFS/$log"
  say "following the log; Ctrl-C stops following only"
  trap 'echo' INT                       # Ctrl-C ends the tail below, not this script
  ssh "${OPT[@]}" "$CORE" "cd $TB_DFS && tail -n +1 -f --pid=$pid $log"
  trap - INT
  if ssh "${OPT[@]}" -o BatchMode=yes "$CORE" "kill -0 $pid 2>/dev/null"; then
    say "still running on the core. Copy the results when it is done: bash ../results/fetch-results.sh --wait"
    say "follow the log again: ssh $CORE tail -f $TB_DFS/$log"
    exit 0
  fi
else
  ssh -t "${OPT[@]}" "$CORE" "cd $TB_DFS && ./testbed-ctl.sh$ARGS"
  rc=$?
  [ $rc = 0 ] || say "testbed-ctl.sh ended with exit $rc"
fi

if [ $RESULTS = 1 ] && [ $FETCH = 1 ]; then
  bash "$HERE/../results/fetch-results.sh" --hosts "$HERE"
fi
