#!/bin/bash
# build-criu.sh [--install | --uninstall | --status]   run on the centraloffice and the edge
#   (or from the core: ./testbed-ctl.sh criu-tun [--install])
#
# CRIU 4.3 with criu-v4.3-tun-external-netns.patch: restores a process holding a tun
# device in an external network namespace (Docker's case; the UPF's tun0 in the holder
# layout). Stock CRIU fails there with "No tun device for file tun0".
#
#   (none)       install the build dependencies (apt), fetch CRIU v4.3, apply the patch,
#                build it in ~/criu-tun-build, run tun-selftest.sh with stock and patched
#   --install    the same, then install the patched criu as /usr/local/sbin/criu, which
#                comes before /usr/sbin in PATH, so runc (Docker) uses it. An existing
#                /usr/local/sbin/criu is kept as criu.orig.<date>. The packaged criu stays.
#   --uninstall  remove /usr/local/sbin/criu (and put a kept criu.orig.* back)
#   --status     which criu runc will use, and its version
# The build runs on CPUs 0-1 at low priority (the softmodems are on the isolated cores).
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
VER=v4.3; SRC=${CRIU_SRC:-$HOME/criu-tun-build}; DEST=/usr/local/sbin/criu
PATCH=$HERE/criu-v4.3-tun-external-netns.patch
say() { echo "[criu-tun] $*"; }
status() {
  local cpid path
  cpid=$(pgrep -x containerd | head -1)
  path=$(sudo -n cat /proc/$cpid/environ 2>/dev/null | tr '\0' '\n' | sed -n 's/^PATH=//p')
  say "containerd PATH: ${path:-?}"
  say "criu runc will use: $(PATH=${path:-$PATH} command -v criu)  ($(PATH=${path:-$PATH} criu --version 2>/dev/null | tr '\n' ' '))"
  [ -x $DEST ] && { strings $DEST | grep -q "is in an external net namespace, attaching" && say "$DEST is the patched criu" || say "$DEST is NOT the patched criu"; }
}
case "${1:-}" in
  --status) status; exit 0 ;;
  --uninstall)
    sudo -n rm -f $DEST || exit 1
    old=$(ls -t /usr/local/sbin/criu.orig.* 2>/dev/null | head -1)
    [ -n "$old" ] && sudo -n mv "$old" $DEST && say "put $old back"
    status; exit 0 ;;
  ""|--install) ;;
  *) sed -n 2,17p "$0"; exit 1 ;;
esac
sudo -n true 2>/dev/null || { say "needs passwordless sudo"; exit 1; }
[ -f "$PATCH" ] || { say "no $PATCH"; exit 1; }

say "build dependencies (apt)"
sudo -n apt-get install -y -qq build-essential pkg-config git protobuf-c-compiler libprotobuf-c-dev \
  libprotobuf-dev protobuf-compiler python3-protobuf libnl-3-dev libnet1-dev libcap-dev libnftables-dev \
  uuid-dev libbsd-dev libaio-dev iproute2 iputils-ping >/tmp/criu-tun-apt.log 2>&1 \
  || { say "apt failed, see /tmp/criu-tun-apt.log"; tail -5 /tmp/criu-tun-apt.log; exit 1; }

if [ ! -d "$SRC/.git" ]; then
  say "fetching CRIU $VER into $SRC"
  git clone -q --depth 1 --branch $VER https://github.com/checkpoint-restore/criu.git "$SRC" || exit 1
fi
git -C "$SRC" checkout -q -- . && git -C "$SRC" apply "$PATCH" || { say "the patch does not apply to $SRC"; exit 1; }
say "building (CPUs 0-1, nice 19)"
( cd "$SRC" && taskset -c 0,1 nice -n 19 make -j2 criu ) > /tmp/criu-tun-build.log 2>&1 \
  || { say "build failed, see /tmp/criu-tun-build.log"; tail -15 /tmp/criu-tun-build.log; exit 1; }
say "built $SRC/criu/criu ($("$SRC/criu/criu" --version | head -1))"

stock=$(command -v criu)
if [ -n "$stock" ]; then
  say "self-test, stock $stock (expected: FAIL, No tun device for file tun0)"
  sudo -n bash "$HERE/tun-selftest.sh" "$stock" | sed 's/^/    /'
fi
say "self-test, patched (expected: A PASS, B PASS)"
sudo -n bash "$HERE/tun-selftest.sh" "$SRC/criu/criu" | sed 's/^/    /'; rc=${PIPESTATUS[0]}
[ $rc = 0 ] || { say "the patched criu failed its self-test: not installed"; exit 1; }

if [ "${1:-}" = --install ]; then
  if [ -e $DEST ] && ! cmp -s $DEST "$SRC/criu/criu"; then
    sudo -n cp -p $DEST $DEST.orig.$(date +%Y%m%d_%H%M%S) && say "kept the old $DEST"
  fi
  sudo -n install -m 755 "$SRC/criu/criu" $DEST || exit 1
  sudo -n $DEST check >/tmp/criu-tun-check.log 2>&1 && say "criu check: ok" || { say "criu check:"; tail -3 /tmp/criu-tun-check.log; }
  status
else
  say "not installed (run with --install)"
fi
