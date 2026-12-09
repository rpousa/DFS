#!/bin/bash
# Prepare (or just check) the host side of the two SFP+ links to the USRP.
#
#   sudo ./setup-usrp-host.sh co|edge          # configure, then check
#   ./setup-usrp-host.sh co|edge --check       # only check (used by the deploy scripts)
#
# Configures: MTU 9000 and a host address on each SFP link, large NIC rings,
# the socket buffers UHD asks for, the performance CPU governor. None of it
# survives a reboot -- rerun after one (or put it in netplan / sysctl.d).
set -u
cd "$(dirname "$0")"
[ -f ./testbed.env ] || { if [ -f ./testbed.env.example ]; then cp ./testbed.env.example ./testbed.env && echo "testbed.env was missing: created it from testbed.env.example" >&2; else echo "WARNING: no testbed.env (nor testbed.env.example): compose defaults, wrong radio settings" >&2; fi; }
[ -f ./testbed.env ] && { set -a; . ./testbed.env; set +a; }

role="${1:-}"; mode="${2:-}"
case "$role" in
  co)   P=CO ;;
  edge) P=EDGE ;;
  *) echo "usage: $0 co|edge [--check]"; exit 1 ;;
esac
v() { eval "echo \${${P}_$1:-}"; }
IF0=$(v SFP0_IF); IF1=$(v SFP1_IF)
HIP0=$(v HOST_SFP0_IP); HIP1=$(v HOST_SFP1_IP)
SDR=$(v SDR_ARGS)
USRP0=$(echo "$SDR" | grep -oP '(^|,)addr=\K[0-9.]+')
USRP1=$(echo "$SDR" | grep -oP 'second_addr=\K[0-9.]+')

ok=0
check() {
  for pair in "$IF0:$USRP0" "$IF1:$USRP1"; do
    ifc=${pair%%:*}; dst=${pair#*:}
    if ! ip link show "$ifc" >/dev/null 2>&1; then
      echo "  ✗ $ifc does not exist (set ${P}_SFP*_IF in .env)"; ok=1; continue
    fi
    mtu=$(cat /sys/class/net/$ifc/mtu); speed=$(cat /sys/class/net/$ifc/speed 2>/dev/null || echo ?)
    state=$(cat /sys/class/net/$ifc/operstate)
    printf "  %-10s %-5s %6s Mb/s  MTU %-5s" "$ifc" "$state" "$speed" "$mtu"
    [ "$mtu" -ge 9000 ] || { printf "  ✗ MTU < 9000"; ok=1; }
    if [ -n "$dst" ] && ping -c1 -W1 -I "$ifc" "$dst" >/dev/null 2>&1; then
      printf "  ✓ USRP %s answers\n" "$dst"
    else
      printf "  ✗ USRP %s does not answer\n" "$dst"; ok=1
    fi
  done
  [ "$(sysctl -n kernel.sched_rt_runtime_us)" != "-1" ] \
    && echo "  ✓ RT throttling on (sched_rt_runtime_us=$(sysctl -n kernel.sched_rt_runtime_us)): the host stays responsive" \
    || echo "  ⚠ RT throttling OFF (-1): a stuck OAI thread can freeze this host -- sudo $0 $role"
  systemctl is-active --quiet usrp-cpu-latency \
    && echo "  ✓ deep CPU idle states held off (usrp-cpu-latency)" \
    || echo "  ⚠ deep CPU idle states allowed: sudo $0 $role   (expect TX underruns)"
  rmem=$(sysctl -n net.core.rmem_max); wmem=$(sysctl -n net.core.wmem_max)
  [ "$rmem" -ge 33554432 ] && [ "$wmem" -ge 33554432 ] \
    && echo "  ✓ socket buffers rmem_max $rmem wmem_max $wmem" \
    || { echo "  ✗ socket buffers too small (rmem_max $rmem wmem_max $wmem): sudo $0 $role"; ok=1; }
  return $ok
}

if [ "$mode" != "--check" ]; then
  [ "$(id -u)" -eq 0 ] || { echo "configure needs root: sudo $0 $role"; exit 1; }
  for pair in "$IF0:$HIP0" "$IF1:$HIP1"; do
    ifc=${pair%%:*}; hip=${pair#*:}
    ip link set "$ifc" up mtu 9000
    ip -4 addr show dev "$ifc" | grep -q " $hip/" || ip addr add "$hip/24" dev "$ifc"
    ethtool -G "$ifc" rx 4096 tx 4096 2>/dev/null || true
  done
  # UHD wants >= 32 MB socket buffers; keep larger values already set.
  # Written to /etc/sysctl.d so they survive a reboot.
  for k in rmem_max wmem_max rmem_default wmem_default; do
    cur=$(sysctl -n net.core.$k); [ "$cur" -ge 33554432 ] || sysctl -q -w net.core.$k=33554432
  done
  # Keep the kernel's RT throttling at its default (950000 of 1000000 us).
  # With it disabled (-1) a spinning SCHED_FIFO OAI thread starved the edge
  # host completely (16 Nov 2026: shell, ssh and docker hung; reboot needed).
  # At 40 MHz the UHD buffers outlast the 50 ms throttle gap.
  sysctl -q -w kernel.sched_rt_runtime_us=950000
  printf 'net.core.rmem_max=%s\nnet.core.wmem_max=%s\nnet.core.rmem_default=%s\nnet.core.wmem_default=%s\nkernel.sched_rt_runtime_us=950000\n' \
    "$(sysctl -n net.core.rmem_max)" "$(sysctl -n net.core.wmem_max)" \
    "$(sysctl -n net.core.rmem_default)" "$(sysctl -n net.core.wmem_default)" > /etc/sysctl.d/90-usrp.conf
  for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do echo performance > "$g" 2>/dev/null; done
  # Keep the CPUs out of deep idle states: waking from them delays the UHD
  # send/recv threads (TX underruns, RX overflows on the 1.9 GHz Xeon D).
  # A transient unit holds /dev/cpu_dma_latency=0 until reboot or
  # "systemctl stop usrp-cpu-latency".
  if ! systemctl is-active --quiet usrp-cpu-latency; then
    systemctl reset-failed usrp-cpu-latency 2>/dev/null
    systemd-run --quiet --unit=usrp-cpu-latency --description="USRP: hold cpu_dma_latency=0" \
      bash -c 'exec 3>/dev/cpu_dma_latency; printf "\x00\x00\x00\x00" >&3; exec sleep infinity'
  fi
  echo "configured $IF0 ($HIP0) and $IF1 ($HIP1), MTU 9000"
fi

echo "USRP links ($role):"
check; rc=$?
if [ $rc -eq 0 ] && [ "$mode" != "--check" ]; then
  img=$([ "$role" = co ] && echo ue:comnetsemu || echo du:comnetsemu)
  echo "UHD view from $img (host network):"
  docker run --rm --net host "$img" sh -c "uhd_find_devices --args addr=$USRP0 2>/dev/null || ls /usr/local/bin | grep -i uhd" | sed 's/^/  /'
fi
exit $rc
