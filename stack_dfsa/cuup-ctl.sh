#!/bin/bash
# cuup-ctl.sh <container> hold|resume|status
# Migration hold of an OAI CU-UP (OAI_EWOC executables/nr-cuup.c, e1ap.c and the
# FlexRIC agent e2_agent.c), for checkpoint/restore with CRIU, which cannot dump
# SCTP sockets:
#   hold    SIGUSR1: the CU-UP closes E1 (bearers keep running) and the E2 agent
#           closes its association to the RIC (its subscriptions are dropped).
#           Waits until no SCTP association is left in the container (2 s max).
#   resume  SIGUSR2: both reconnect. The E1 Setup keeps the UE contexts and the
#           CU-CP rebinds the UEs; the E2 agent sends a new E2 SETUP and the
#           xApps subscribe again. Waits for EXPECT associations (default 1).
#   status  SCTP associations open in the container.
# (nr-cuup does not start the telnet server, so this uses signals.)
set -u
CT=${1:?usage: $0 <container> hold|resume|status}; ACT=${2:?hold|resume|status}
assocs() { docker exec "$CT" sh -c 'cat /proc/net/sctp/assocs 2>/dev/null' | awk 'NR>1' | wc -l; }
sig() {  # signal nr-cuup inside the container (no pkill/pidof needed)
  docker exec "$CT" sh -c 'n=0; for p in /proc/[0-9]*; do
      [ "$(cat $p/comm 2>/dev/null)" = nr-cuup ] && kill -'"$1"' "${p#/proc/}" && n=$((n+1)); done; [ $n -gt 0 ]' \
    || { echo "no nr-cuup process in $CT"; exit 1; }
}
case $ACT in
  hold)
    sig USR1
    for i in $(seq 20); do [ "$(assocs)" -eq 0 ] && { echo "held (no SCTP association left)"; exit 0; }; sleep 0.1; done
    echo "hold: $(assocs) SCTP association(s) still open after 2 s"; exit 1 ;;
  resume)
    sig USR2
    for i in $(seq 30); do [ "$(assocs)" -ge "${EXPECT:-1}" ] && { echo "resumed ($(assocs) association(s) up)"; exit 0; }; sleep 0.1; done
    echo "resume: $(assocs) of ${EXPECT:-1} SCTP association(s) after 3 s (E1 retries every 1 s, E2 SETUP every 3 s)"; exit 1 ;;
  status)
    echo "SCTP associations: $(assocs)"; docker exec "$CT" cat /proc/net/sctp/assocs 2>/dev/null ;;
  *) echo "unknown action $ACT"; exit 1 ;;
esac
