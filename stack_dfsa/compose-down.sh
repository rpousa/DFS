#!/bin/bash
# compose-down.sh FILE [compose options, e.g. --profile migrate]
#   docker compose down for FILE, also when its stack was started from another folder:
#   docker compose names a stack after the folder (offload_dfsa here, the old one
#   distributed_deployment_usrp), and a plain "down" only sees its own. The containers
#   are found by the container_name entries in FILE; their stacks are brought down too.
#   cadvisor and node_exporter are not in FILE and stay.
# compose-down.sh --check FILE
#   exit 1 (and say so) when containers of FILE run under another folder's stack: the
#   deploy scripts stop there, as "up" would fail on the container names.
cd "$(dirname "$0")"
CHECK=0; [ "${1:-}" = --check ] && { CHECK=1; shift; }
F=${1:?compose file}; shift
[ -f ./testbed.env ] && { set -a; . ./testbed.env; set +a; }
own=$(docker compose -f "$F" config 2>/dev/null | awk '$1 == "name:" {print $2; exit}')
[ -n "$own" ] || own=$(basename "$PWD" | tr 'A-Z' 'a-z')
others=$(tr -d '\r' < "$F" | awk '$1 == "container_name:" {gsub(/["'\'']/, "", $2); print $2}' |
  while read -r n; do docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$n" 2>/dev/null; done |
  sort -u | grep -vx -e "$own" -e '' )
if [ $CHECK = 1 ]; then
  [ -z "$others" ] && exit 0
  echo "[down] containers of $F belong to another folder's stack ($(echo $others)): bring it down first:"
  echo "[down]   ./compose-down.sh $F   (or ./testbed-ctl.sh down on the core)"
  exit 1
fi
for p in $others; do
  echo "[down] $F: stack started from another folder (project $p), bringing it down too"
  docker compose -p "$p" -f "$F" "$@" down
done
docker compose -f "$F" "$@" down
