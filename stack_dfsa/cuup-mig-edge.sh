#!/bin/bash
# cuup-mig-edge.sh [prep|reset|status]   -- run on the EDGE
# Gets the edge ready to receive cuup_co from the centraloffice (cr-migrate.sh):
#   prep    start the holder cuup_co_net (192.168.64.140 on cuup_net, ports
#           2173/2174), create (not start) cuup_co, allow cuup_net across
#           bridges, re-apply the cross-host UDP DNAT so it covers br-cuup.
#           Needs the same cuup:comnetsemu image as the centraloffice
#           (docker save | ssh | docker load, see cr-migrate.sh --help).
#   reset   remove a migrated/stopped cuup_co here and create it again
#   status  holder, cuup_co, checkpoints received
set -u
cd "$(dirname "$0")"
[ -f ./testbed.env ] || { if [ -f ./testbed.env.example ]; then cp ./testbed.env.example ./testbed.env && echo "testbed.env was missing: created it from testbed.env.example" >&2; else echo "WARNING: no testbed.env (nor testbed.env.example): compose defaults, wrong radio settings" >&2; fi; }
[ -f ./testbed.env ] && { set -a; . ./testbed.env; set +a; }
DC="docker compose -f docker-compose-edge.yml --profile migrate"
say() { echo "[cuup-mig-edge] $*"; }
need() {   # warn only: the network part of prep is needed for normal traffic too
  command -v criu >/dev/null || say "WARNING: criu missing (no restore possible here): sudo add-apt-repository -y ppa:criu/ppa && sudo apt install -y criu"
  [ "$(docker info -f '{{.ExperimentalBuild}}')" = true ] || say "WARNING: Docker experimental off (no restore possible here): add \"experimental\": true to /etc/docker/daemon.json and restart docker"
  command -v conntrack >/dev/null || say "WARNING: conntrack missing: sudo apt install conntrack"
}
case "${1:-prep}" in
  prep)
    need
    mkdir -p logs/cuup_co "${MIG_DIR:-$HOME/crmig}"
    $DC up -d cuup_co_net || exit 1
    if [ "$(docker inspect -f '{{.State.Status}}' cuup_co 2>/dev/null)" = running ]; then
      say "cuup_co is running here already (migrated): leave it, or '$0 reset'"
    else
      $DC create cuup_co || exit 1
    fi
    bash ./cuup-mig-net.sh prep edge
    source ./fix-udp-routing.sh && fix_udp_routing topology.yaml edge >/dev/null && say "cross-host UDP DNAT re-applied (incl. br-cuup)"
    docker ps -a --format '{{.Names}}\t{{.Status}}' | grep -E "^cuup_co" ;;
  reset)
    docker rm -f cuup_co >/dev/null 2>&1
    $DC create cuup_co && say "cuup_co created again (not started)" ;;
  status)
    docker ps -a --format '{{.Names}}\t{{.Status}}' | grep -E "^cuup_co"
    docker image inspect -f 'image {{.Id}}' cuup:comnetsemu
    ls -1 "${MIG_DIR:-$HOME/crmig}" 2>/dev/null | tail -5 ;;
  *) sed -n 2,13p "$0"; exit 1 ;;
esac
