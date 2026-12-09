#!/bin/bash
# fetch-results.sh - copy finished testbed campaigns from the centraloffice to this PC.
# For the MobaXterm local terminal ("Shell" tab); also works in any bash with ssh/scp
# (Linux, WSL, Git Bash). Run it from this folder:  bash fetch-results.sh [options]
#
# A campaign counts as saved only when testbed-ctl.sh has written results/<campaign>/DONE
# on the centraloffice (after the summary and the plots). Interrupted campaigns have no
# DONE and are never copied unless named with --name ... --force.
#
#   bash fetch-results.sh                          copy every saved campaign not yet here
#   bash fetch-results.sh --run "campaign -n 3"    run that testbed-ctl.sh command on the core, then copy
#   bash fetch-results.sh --wait [--poll 60]       wait until a new campaign is saved, then copy it
#   bash fetch-results.sh --list                   what is on the centraloffice, and what is here
#   bash fetch-results.sh --name campaign_X --force   copy one campaign even without DONE
#   bash fetch-results.sh --setup                  once: key login from this PC to the core
#   --dest DIR        where the campaigns go (default: testbed-results/ next to this script, not in git)
#   --core-host ADDR  how THIS PC reaches the core (default PC_CORE_HOST from
#                     testbed-hosts.local.env, else CORE_IP from testbed-hosts.env)
#
# The copy is staged on the core (/tmp/tbfetch): the core already has key login to the
# centraloffice (ssh-setup.sh), so this PC only needs ssh to the core.
# testbed-hosts.env keeps the LAN addresses (the core uses them); put this PC's way to the
# core (e.g. the Tailscale address) in testbed-hosts.local.env: PC_CORE_HOST=100.64.0.81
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
[ -f "$HERE/testbed-hosts.env" ] || die "no testbed-hosts.env next to this script"
readenv "$HERE/testbed-hosts.env"; readenv "$HERE/testbed-hosts.local.env"

RUN=""; WAIT=0; LIST=0; SETUP=0; NAME=""; FORCE=0; POLL=60
DEST="$HERE/testbed-results"; CORE_HOST=${PC_CORE_HOST:-$CORE_IP}
while [ $# -gt 0 ]; do
  case $1 in
    --run) RUN=${2:?}; shift ;;
    --wait) WAIT=1 ;;
    --poll) POLL=${2:?}; shift ;;
    --list) LIST=1 ;;
    --setup) SETUP=1 ;;
    --name) NAME=${2:?}; shift ;;
    --force) FORCE=1 ;;
    --dest) DEST=${2:?}; shift ;;
    --core-host) CORE_HOST=${2:?}; shift ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) die "unknown option $1 (--help)" ;;
  esac
  shift
done
CORE="$CORE_USER@$CORE_HOST"; CO="$CO_USER@$CO_IP"
OPT=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)

oncore() {                     # run a command on the core, non-interactive
  ssh "${OPT[@]}" "$CORE" "$1" || die "ssh to the core ($CORE) failed: bash fetch-results.sh --setup"
}
remote_campaigns() {           # $1 = 1: only saved (DONE) ones
  local t=""; [ "$1" = 1 ] && t='test -f $d/DONE &&'
  local out
  out=$(oncore "ssh -o BatchMode=yes -o ConnectTimeout=8 $CO 'cd $TB_DFS/results 2>/dev/null || exit 0; for d in campaign_*; do test -d \$d && $t echo \$d; done; true'") || return 1
  printf '%s\n' "$out" | tr -d '\r' | grep '^campaign_' || true
}
is_here() { [ -f "$DEST/$1/DONE" ]; }

fetch() {
  local n=$1
  mkdir -p "$DEST/.partial"; rm -rf "$DEST/.partial/$n"
  say "copying $n ..."
  oncore "rm -rf /tmp/tbfetch/$n; mkdir -p /tmp/tbfetch && scp -q -r -o BatchMode=yes $CO:$TB_DFS/results/$n /tmp/tbfetch/"
  scp -q -r "${OPT[@]}" "$CORE:/tmp/tbfetch/$n" "$DEST/.partial/"; local rc=$?
  oncore "rm -rf /tmp/tbfetch/$n"
  [ $rc = 0 ] || die "scp of $n from the core failed (exit $rc); nothing was moved into $DEST"
  rm -rf "${DEST:?}/$n"; mv "$DEST/.partial/$n" "$DEST/$n"     # only a complete copy gets its name
  say "saved $DEST/$n"
  [ -f "$DEST/$n/plots/summary.md" ] && cat "$DEST/$n/plots/summary.md"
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
    printf '%-28s %-13s %s\n' "$n" "$st" "$here"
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
[ "$GOT" = 0 ] && say "nothing new to copy (everything saved is already in $DEST)" || say "$GOT campaign(s) copied to $DEST"
