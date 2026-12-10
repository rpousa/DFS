#!/bin/bash
# ssh-setup.sh [--sudo]   -- run ONCE on the CORE, interactively
# Key access for the automation (testbed-ctl.sh):
#   core -> centraloffice, core -> edge   (deploys, campaign, metric collection)
#   centraloffice -> edge                 (cr-migrate.sh copies checkpoints)
# Creates an ed25519 key where missing and installs it with ssh-copy-id (you
# type each password once). With --sudo it also installs
#   /etc/sudoers.d/testbed-auto:  <user> ALL=(ALL) NOPASSWD: ALL
# on the core, the centraloffice and the edge, because the deploy scripts, the
# metric sampler (RAPL energy counters are root-only), tcpdump and
# cr-migrate.sh call sudo while nobody is there to type a password.
# Lab machines only: remove the file to undo (sudo rm /etc/sudoers.d/testbed-auto).
set -u
cd "$(dirname "$0")"
. ./testbed-hosts.env
CO="$CO_USER@$CO_IP"; EDGE="$EDGE_USER@$EDGE_IP"
say() { echo "[ssh-setup] $*"; }
ok() { ssh -o BatchMode=yes -o ConnectTimeout=5 "$@" true 2>/dev/null; }

[ -f ~/.ssh/id_ed25519 ] || { ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519 -C "testbed-core" >/dev/null && say "created ~/.ssh/id_ed25519 on the core"; }
for h in "$CO" "$EDGE"; do
  if ok "$h"; then say "core -> $h: key login ok"
  else say "core -> $h: installing the key (type $h's password)"; ssh-copy-id -i ~/.ssh/id_ed25519.pub "$h" >/dev/null && ok "$h" && say "core -> $h: ok"; fi
done

# centraloffice -> edge (cr-migrate.sh)
if ssh -o BatchMode=yes "$CO" "ssh -o BatchMode=yes -o ConnectTimeout=5 $EDGE true" 2>/dev/null; then
  say "centraloffice -> edge: key login ok"
else
  say "centraloffice -> edge: installing the centraloffice key (type $EDGE's password)"
  ssh -t "$CO" "test -f ~/.ssh/id_ed25519 || ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519 -C testbed-co >/dev/null; ssh-copy-id -i ~/.ssh/id_ed25519.pub $EDGE >/dev/null"
fi

if [ "${1:-}" = --sudo ]; then
  inst='f=/etc/sudoers.d/testbed-auto; echo "$(id -un) ALL=(ALL) NOPASSWD: ALL" | sudo tee $f.tmp >/dev/null && sudo chmod 440 $f.tmp && sudo visudo -cf $f.tmp >/dev/null && sudo mv $f.tmp $f && echo installed'
  say "core: passwordless sudo (type the core password if asked)"; bash -c "$inst"
  for h in "$CO" "$EDGE"; do say "$h: passwordless sudo (type its password if asked)"; ssh -t "$h" "$inst"; done
fi

echo; say "check:"
printf "  %-28s %s\n" "core sudo -n" "$(sudo -n true 2>/dev/null && echo ok || echo NO)"
for h in "$CO" "$EDGE"; do
  printf "  %-28s %s\n" "core -> $h" "$(ok "$h" && echo ok || echo NO)"
  printf "  %-28s %s\n" "$h sudo -n" "$(ssh -o BatchMode=yes "$h" 'sudo -n true' 2>/dev/null && echo ok || echo NO)"
done
printf "  %-28s %s\n" "centraloffice -> edge" "$(ssh -o BatchMode=yes "$CO" "ssh -o BatchMode=yes $EDGE true" 2>/dev/null && echo ok || echo NO)"
