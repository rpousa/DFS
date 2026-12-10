#!/bin/bash
# fetch-results.sh - copy finished testbed campaigns from the centraloffice to this PC,
# into DFS/results/data (the same layout as on the centraloffice).
# For the MobaXterm local terminal ("Shell" tab); also works in any bash with ssh/scp
# (Linux, WSL, Git Bash):  bash DFS/results/fetch-results.sh [options]
#
# A campaign counts as saved only when testbed-ctl.sh has written results/data/<campaign>/DONE
# on the centraloffice (after the summary and the plots). Interrupted campaigns have no
# DONE and are never copied unless named with --name ... --force. The offload_dfsa step
# results (offload_checks_*, upf_dump_*, upf_restore_*) are copied the same way ("campaign" below means
# any of these folders).
#
#   bash fetch-results.sh                          copy every saved campaign not yet here
#   bash fetch-results.sh --run "campaign -n 3"    run that testbed-ctl.sh command on the core, then copy
#   bash fetch-results.sh --wait [--poll 60]       wait until a new campaign is saved, then copy it
#   bash fetch-results.sh --list                   what is on the centraloffice, and what is here
#   bash fetch-results.sh --name campaign_X --force   copy one campaign even without DONE
#   bash fetch-results.sh --setup                  once: key login from this PC to the core
#   --dest DIR        where the campaigns go (default: data/ next to this script, not in git)
#   --hosts DIR       folder with testbed-hosts.env (default ../offload_dfsa, else
#                     ../distributed_deployment_usrp)
#   --core-host ADDR  how THIS PC reaches the core (default PC_CORE_HOST from
#                     testbed-hosts.local.env, else CORE_IP from testbed-hosts.env)
#
# The copy is staged on the core (/tmp/tbfetch): the core already has key login to the
# centraloffice (ssh-setup.sh), so this PC only needs ssh to the core.
# Hosts: testbed-hosts.env of the deployment (LAN addresses, used by the core) and, for
# this PC only, testbed-hosts.local.env next to it: PC_CORE_HOST=100.64.0.81 (e.g. Tailscale).
# On the centraloffice the campaigns are in DFS/results/data (TB_RESULTS overrides).
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
say() { echo "[fetch] $*"; }
die() { echo "[fetch] $*" >&2; exit 1; }

# ---- hosts: KEY=VALUE lines (CRs stripped, comments ignored), local file overrides ----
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
HOSTS_DIR="$HERE/../offload_dfsa"; [ -f "$HOSTS_DIR/testbed-hosts.env" ] || HOSTS_DIR="$HERE/../distributed_deployment_usrp"
for ((i = 1; i < $#; i++)); do [ "${!i}" = --hosts ] && { j=$((i + 1)); HOSTS_DIR=${!j}; }; done
[ -f "$HOSTS_DIR/testbed-hosts.env" ] || die "no testbed-hosts.env in $HOSTS_DIR (--hosts DIR)"
readenv "$HOSTS_DIR/testbed-hosts.env"; readenv "$HOSTS_DIR/testbed-hosts.local.env"
case $TB_DFS in */*) TB_RESULTS=${TB_RESULTS:-${TB_DFS%/*}/results/data} ;; *) TB_RESULTS=${TB_RESULTS:-results/data} ;; esac

RUN=""; WAIT=0; LIST=0; SETUP=0; NAME=""; FORCE=0; POLL=60
DEST="$HERE/data"; CORE_HOST=${PC_CORE_HOST:-$CORE_IP}
while [ $# -gt 0 ]; do
  case $1 in
    --hosts) shift ;;
    --run) RUN=${2:?}; shift ;;
    --wait) WAIT=1 ;;
    --poll) POLL=${2:?}; shift ;;
    --list) LIST=1 ;;
    --setup) SETUP=1 ;;
    --name) NAME=${2:?}; shift ;;
    --force) FORCE=1 ;;
    --dest) DEST=${2:?}; shift ;;
    --core-host) CORE_HOST=${2:?}; shift ;;
    -h|--help) sed -n '2,31p' "$0"; exit 0 ;;
    *) die "unknown option $1 (--help)" ;;
  esac
  shift
done
CORE="$CORE_USER@$CORE_HOST"; CO="$CO_USER@$CO_IP"
OPT=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)

oncore() {                     # run a command on the core, non-interactive
  ssh "${OPT[@]}" "$CORE" "$1" || die "ssh to the core ($CORE) failed: bash $0 --setup"
}
KINDS='campaign_* offload_checks_* upf_dump_* upf_restore_* tun_probe_*'   # result folders that are copied
remote_campaigns() {           # $1 = 1: only saved (DONE) ones
  local t=""; [ "$1" = 1 ] && t='test -f $d/DONE &&'
  local out
  out=$(oncore "ssh -o BatchMode=yes -o ConnectTimeout=8 $CO 'cd $TB_RESULTS 2>/dev/null || exit 0; for d in $KINDS; do test -d \$d && $t echo \$d; done; true'") || return 1
  printf '%s\n' "$out" | tr -d '\r' | grep -E '^(campaign|offload_checks|upf_dump|upf_restore|tun_probe)_' || true
}
is_here() { [ -f "$DEST/$1/DONE" ]; }

fetch() {
  local n=$1
  mkdir -p "$DEST/.partial"; rm -rf "$DEST/.partial/$n"
  say "copying $n ..."
  oncore "rm -rf /tmp/tbfetch/$n; mkdir -p /tmp/tbfetch && scp -q -r -o BatchMode=yes $CO:$TB_RESULTS/$n /tmp/tbfetch/"
  scp -q -r "${OPT[@]}" "$CORE:/tmp/tbfetch/$n" "$DEST/.partial/"; local rc=$?
  oncore "rm -rf /tmp/tbfetch/$n"
  [ $rc = 0 ] || die "scp of $n from the core failed (exit $rc); nothing was moved into $DEST"
  rm -rf "${DEST:?}/$n"; mv "$DEST/.partial/$n" "$DEST/$n"     # only a complete copy gets its name
  say "saved $DEST/$n"
  [ -f "$DEST/$n/plots/summary.md" ] && cat "$DEST/$n/plots/summary.md"
  [ -f "$DEST/$n/summary.txt" ] && cat "$DEST/$n/summary.txt"          # upf_dump_*, upf_restore_*, tun_probe_*
  return 0
}
fetch_new() {                  # sets GOT = number of campaigns copied
  local n got=0 list
  list=$(remote_campaigns 1) || exit 1
  for n in $list; do is_here "$n" || { fetch "$n"; got=$((got+1)); }; done
  GOT=$got
}

# ---- --setup: key login from this PC to the core ----
if [ $SETUP = 1 ]; then
  command -v ssh >/dev/null || die "no ssh in this shell"
  say "core $CORE"
  out=$(ssh "${OPT[@]}" "$CORE" true 2>&1); rc=$?
  if [ $rc = 0 ]; then
    say "key login to the core already works"
  else
    case $out in
      *"Permission denied"*) ;;                        # reachable: add the key below
      *) die "cannot reach the core at $CORE_HOST: $out  (wrong address? set PC_CORE_HOST in testbed-hosts.local.env or use --core-host)" ;;
    esac
    [ -f ~/.ssh/id_ed25519.pub ] || { mkdir -p ~/.ssh && ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/id_ed25519 || die "ssh-keygen failed"; say "created ~/.ssh/id_ed25519"; }
    pub=$(tr -d '\r\n' < ~/.ssh/id_ed25519.pub)
    say "adding this PC's key on the core: type the core password ($CORE_USER)"
    ssh -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new "$CORE" \
      "mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys && (grep -qxF '$pub' ~/.ssh/authorized_keys || echo '$pub' >> ~/.ssh/authorized_keys) && chmod 600 ~/.ssh/authorized_keys" \
      || die "could not add the key on the core"
  fi
  ssh "${OPT[@]}" "$CORE" "ssh -o BatchMode=yes -o ConnectTimeout=8 $CO true" \
    && say "key login to the core, and from the core to the centraloffice: ok" \
    || die "this PC -> core works, but the core cannot reach the centraloffice by key: ./ssh-setup.sh on the core"
  say "if this stops working after restarting MobaXterm, its home folder (~/.ssh) is not persistent: Settings > General > Persistent home directory"
  exit 0
fi

mkdir -p "$DEST"

if [ $LIST = 1 ]; then
  all=$(remote_campaigns 0) || exit 1; done_=$(remote_campaigns 1) || exit 1
  for n in $all; do
    st="not finished"; grep -qx "$n" <<< "$done_" && st="saved"
    here="-"; is_here "$n" && here="on this PC"
    printf '%-32s %-13s %s\n' "$n" "$st" "$here"
  done
  exit 0
fi

if [ -n "$NAME" ]; then
  if [ $FORCE = 0 ]; then
    remote_campaigns 1 | grep -qx "$NAME" || die "$NAME has no DONE on the centraloffice (not finished or interrupted); add --force to copy it anyway"
  fi
  fetch "$NAME"; exit 0
fi

if [ -n "$RUN" ]; then
  say "on the core: ./testbed-ctl.sh $RUN"
  ssh -t -o ConnectTimeout=8 "$CORE" "cd $TB_DFS && ./testbed-ctl.sh $RUN"
  say "testbed-ctl.sh ended (exit $?)"
fi

GOT=0; fetch_new
while [ $WAIT = 1 ] && [ "$GOT" = 0 ]; do
  say "no new saved campaign yet; next look in $POLL s (Ctrl-C to stop)"
  sleep "$POLL"; fetch_new
done
[ "$GOT" = 0 ] && say "nothing new to copy (everything saved is already in $DEST)" || say "$GOT result folder(s) copied to $DEST"
