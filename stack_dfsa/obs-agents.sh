#!/bin/bash
# obs-agents.sh - start this host's observability agents (node_exporter, cadvisor) on the
# housekeeping CPUs (OBS_CPUS in testbed.env, default 0-1). Called by the deploy scripts.
# An agent that already exists is kept, whichever folder created it (they are never
# removed or recreated): only its cpuset is set and it is started. A missing one is
# created from docker-compose-observability.yml.
cd "$(dirname "$0")"
[ -f ./testbed.env ] && { set -a; . ./testbed.env; set +a; }
CPUS=${OBS_CPUS:-0-1}; rc=0
for c in node_exporter cadvisor; do
  if docker inspect "$c" >/dev/null 2>&1; then
    docker update --cpuset-cpus "$CPUS" "$c" >/dev/null || { echo "[obs] $c: cpuset $CPUS not applied"; rc=1; }
    docker start "$c" >/dev/null || { echo "[obs] $c: could not be started"; rc=1; }
    echo "[obs] $c: existing container kept, cpuset $CPUS"
  else
    docker compose -f docker-compose-observability.yml up -d "$c" || rc=1
  fi
done
exit $rc
