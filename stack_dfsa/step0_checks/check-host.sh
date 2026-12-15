#!/bin/bash
# check-host.sh - step 0 of offload_dfsa: what this host offers for the offloading app,
# the stack moves and the measurements. Read-only: it changes nothing.
#   bash check-host.sh            (as the testbed user; uses sudo -n where root is needed)
# run-checks.sh runs it on core, centraloffice and edge and keeps the reports.
# The last section, "summary", is key=value lines for the next steps.
set -u
S=()                                   # summary lines
sum() { S+=("$1=$2"); }
sec() { printf '\n== %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
SUDO="sudo -n"; $SUDO true 2>/dev/null || SUDO=""

sec "host"
echo "$(hostname)  kernel $(uname -r)"
cmd=$(cat /proc/cmdline)
iso=$(cat /sys/devices/system/cpu/isolated 2>/dev/null); nohz=$(cat /sys/devices/system/cpu/nohz_full 2>/dev/null)
echo "isolated: ${iso:-none}   nohz_full: ${nohz:-none}"
echo "cmdline: $cmd"
sum host "$(hostname)"; sum isolated "${iso:-none}"

sec "CPUs (cpu: sibling, max MHz, governor)"
ncpu=$(nproc --all); sum cpus "$ncpu"
model=$(awk -F: '/model name/ {print $2; exit}' /proc/cpuinfo | sed 's/^ *//'); echo "$model, $ncpu logical CPUs"
declare -A SIB
for c in /sys/devices/system/cpu/cpu[0-9]*; do SIB[${c##*cpu}]=$(cat "$c/topology/thread_siblings_list" 2>/dev/null); done
for c in /sys/devices/system/cpu/cpu[0-9]*; do
  n=${c##*cpu}; sib=${SIB[$n]}
  mx=$(( $(cat "$c/cpufreq/cpuinfo_max_freq" 2>/dev/null || echo 0) / 1000 ))
  gov=$(cat "$c/cpufreq/scaling_governor" 2>/dev/null || echo -)
  printf 'cpu%-3s siblings %-7s max %5s MHz  %s\n' "$n" "$sib" "$mx" "$gov"
done | sort -V
drv=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null || echo none)
fmin=$(( $(cat /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_min_freq 2>/dev/null || echo 0) / 1000 ))
fmax=$(( $(cat /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq 2>/dev/null || echo 0) / 1000 ))
echo "frequency driver $drv, range $fmin-$fmax MHz (a per-CPU cap emulates a slower UE core)"
sum freq_driver "$drv"; sum freq_range_mhz "$fmin-$fmax"

sec "containers and their CPUs"
used=""                                 # CPUs in some container's cpuset
if have docker && docker info >/dev/null 2>&1; then
  while read -r name; do
    [ -n "$name" ] || continue
    cs=$(docker inspect -f '{{.HostConfig.CpusetCpus}}' "$name" 2>/dev/null)
    nc=$(docker inspect -f '{{.HostConfig.NanoCpus}}' "$name" 2>/dev/null)
    id=$(docker inspect -f '{{.Id}}' "$name" 2>/dev/null)
    # every thread of every process in the container, by the CPU it last ran on
    on=$(for t in $(cat "/sys/fs/cgroup/system.slice/docker-$id.scope/cgroup.threads" 2>/dev/null); do
           sed 's/.*) //' "/proc/$t/stat" 2>/dev/null | awk '{print $37}'; done | sort -n | uniq -c | awk '{printf "%s:%s ", $2, $1}')
    printf '%-16s cpuset %-10s cpus %-5s threads on cpu:count  %s\n' "$name" "${cs:-any}" \
      "$(awk -v n="${nc:-0}" 'BEGIN {print (n > 0) ? n / 1e9 : "-"}')" "$on"
    [ -n "$cs" ] && used="$used,$cs"
  done < <(docker ps --format '{{.Names}}' | sort)
else
  echo "no docker"
fi
# expand "2-13,21" into a list
expand() { local out="" p; IFS=, read -ra P <<< "$1"; for p in "${P[@]}"; do [ -z "$p" ] && continue
  if [[ $p == *-* ]]; then out="$out $(seq "${p%-*}" "${p#*-}" | tr '\n' ' ')"; else out="$out $p"; fi; done; echo $out; }
U=" $(expand "${used#,}") "
free=""; freephys=""
for n in $(seq 0 $((ncpu - 1))); do
  [[ $U == *" $n "* ]] && continue
  free="$free $n"
  ok=1; for s in $(expand "${SIB[$n]:-$n}"); do [ "$s" != "$n" ] && [[ $U == *" $s "* ]] && ok=0; done
  [ $ok = 1 ] && freephys="$freephys $n"
done
echo "CPUs in no container cpuset:${free:- none}"
echo "  of these, whose hyperthread sibling is not pinned to a container either:${freephys:- none}"
echo "  (containers without a cpuset run on the CPUs that are not isolated)"
sum cpus_unpinned "$(echo $free | tr ' ' ',')"; sum cpus_free_physical "$(echo $freephys | tr ' ' ',')"

sec "load and memory"
uptime
free -m | head -2
sum mem_avail_mb "$(free -m | awk '/Mem:/ {print $7}')"

sec "energy (RAPL)"
r=0
for d in /sys/class/powercap/intel-rapl:[0-9]*; do
  [ -e "$d/name" ] || continue
  if $SUDO cat "$d/energy_uj" >/dev/null 2>&1; then echo "$(cat "$d/name") readable ($d)"; r=$((r + 1)); else echo "$(cat "$d/name") NOT readable"; fi
done
[ $r = 0 ] && echo "no RAPL domains readable"
sum rapl_domains "$r"

sec "CPU cycles per container (perf)"
if have perf; then
  echo "perf $(perf --version 2>/dev/null | awk '{print $3}'), perf_event_paranoid $(cat /proc/sys/kernel/perf_event_paranoid)"
  c=$($SUDO perf stat -x, -e cycles -a sleep 0.2 2>&1 | awk -F, '/cycles/ {print $1; exit}')
  echo "system-wide cycles in 0.2 s: ${c:-failed}"
  sum perf_system "$([[ ${c:-x} =~ ^[0-9]+$ ]] && echo ok || echo fail)"
  cg=""; first=$(docker ps --format '{{.ID}}' 2>/dev/null | head -1)
  if [ -n "$first" ]; then
    id=$(docker inspect -f '{{.Id}}' "$first"); cg="system.slice/docker-$id.scope"
    c=$($SUDO perf stat -x, -e cycles -a -G "$cg" sleep 0.5 2>&1 | awk -F, '/cycles/ {print $1; exit}')
    echo "cycles of container $(docker inspect -f '{{.Name}}' "$first") in 0.5 s (perf -G cgroup): ${c:-failed}"
    sum perf_cgroup "$([[ ${c:-x} =~ ^[0-9]+$ || ${c:-x} == "<not counted>" ]] && echo ok || echo fail)"
  fi
else
  echo "perf not installed (sudo apt install linux-tools-$(uname -r) linux-tools-generic)"
  sum perf_system missing; sum perf_cgroup missing
fi

sec "network: links to the other hosts and netem"
for ip in 192.168.1.210 192.168.1.219 192.168.1.221; do
  dev=$(ip -o route get "$ip" 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}')
  rtt=$(ping -c 3 -i 0.2 -W 1 "$ip" 2>/dev/null | awk -F/ '/rtt|round-trip/ {print $5}')
  echo "to $ip: dev ${dev:-?}  rtt ${rtt:--} ms"
done
lan=$(ip -o route get 192.168.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}')
echo "LAN interface: ${lan:-?}   qdisc: $(tc qdisc show dev "${lan:-lo}" 2>/dev/null | head -1)"
if modinfo sch_netem >/dev/null 2>&1 || lsmod 2>/dev/null | grep -q sch_netem; then echo "netem available"; sum netem ok
else echo "netem module not found (linux-modules-extra-$(uname -r))"; sum netem missing; fi
sum lan_dev "${lan:-?}"

sec "CRIU / Docker checkpoint"
have criu && echo "criu $($SUDO criu --version 2>/dev/null | awk '/Version/ {print $2}')" || echo "criu not installed"
exp=$(docker version -f '{{.Server.Experimental}}' 2>/dev/null); echo "docker $(docker version -f '{{.Server.Version}}' 2>/dev/null), experimental $exp"
sum criu "$(have criu && echo ok || echo missing)"; sum docker_experimental "${exp:-?}"

sec "tools in the containers (for the uplink test and the app)"
for ct in ue_0 ext_dn_co ext_dn_e upf_co upf_e; do
  docker inspect "$ct" >/dev/null 2>&1 || continue
  t=""; for b in iperf3 python3 ping; do docker exec "$ct" sh -c "command -v $b" >/dev/null 2>&1 && t="$t $b"; done
  echo "$ct:${t:- none}"
done

sec "summary"
printf '%s\n' "${S[@]}"
