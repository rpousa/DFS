#!/bin/bash
# cuup-ctl.sh <container> <telnet command...>
# Send one command to the OAI telnet server inside a CU-UP/gNB container
# (--telnetsrv, port 9090) and print the answer, e.g.
#   ./cuup-ctl.sh cuup_co ci e1_hold      close E1, keep the bearers (before a CRIU dump)
#   ./cuup-ctl.sh cuup_co ci e1_resume    reconnect E1, keep the bearers (after the restore)
#   ./cuup-ctl.sh cuup_co help
# The TCP connection is closed again before this returns: CRIU can dump the
# listening telnet socket, but not an established one.
set -u
CT=${1:?usage: $0 <container> <command...>}; shift
CMD="$*"
docker exec "$CT" bash -c '
  exec 3<>/dev/tcp/127.0.0.1/${PORT:-9090} || exit 1
  printf "%s\n" "$1" >&3
  timeout ${WAIT:-2} cat <&3
  exec 3>&- 3<&-
' _ "$CMD" | tr -d '\r'
