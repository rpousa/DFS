#!/bin/bash
# cuup-ctl.sh <container> hold|resume|status
# E1 migration hold of an OAI CU-UP (OAI_EWOC executables/nr-cuup.c, e1ap.c),
# for checkpoint/restore with CRIU, which cannot dump SCTP sockets:
#   hold    SIGUSR1: the CU-UP closes E1 and stops reconnecting; bearers keep running.
#           Waits until no SCTP association is left in the container (2 s max).
#   resume  SIGUSR2: the CU-UP reconnects E1; the E1 Setup keeps the UE contexts
#           and the CU-CP rebinds the UEs to the returning CU-UP ID.
#   status  SCTP associations open in the container.
# (nr-cuup does not start the telnet server, so this uses signals.)
# Exit 0 on success. An E2 association to FlexRIC is SCTP too and has no hold:
# run the CU-UP without E2 for C/R tests (testbed.env CUUP_CO_E2_OPTS=).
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
    for i in $(seq 20); do [ "$(assocs)" -eq 0 ] && { echo "E1 held (no SCTP association left)"; exit 0; }; sleep 0.1; done
    echo "E1 hold: $(assocs) SCTP association(s) still open after 2 s"; exit 1 ;;
  resume)
    sig USR2
    for i in $(seq 30); do [ "$(assocs)" -gt 0 ] && { echo "E1 resumed (association up)"; exit 0; }; sleep 0.1; done
    echo "E1 resume: no SCTP association after 3 s (the CU-UP keeps retrying every 1 s)"; exit 1 ;;
  status)
    echo "SCTP associations: $(assocs)"; docker exec "$CT" cat /proc/net/sctp/assocs 2>/dev/null ;;
  *) echo "unknown action $ACT"; exit 1 ;;
esac
