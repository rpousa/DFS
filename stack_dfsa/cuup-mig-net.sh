#!/bin/bash
# cuup-mig-net.sh prep|redirect <target-lan-ip>|clear|show
# Network side of the cross-host CU-UP migration (cr-migrate.sh).
#
# cuup_co lives on its own subnet, cuup_net 192.168.64.128/26 (br-cuup), on the
# centraloffice AND the edge, always as 192.168.64.140, in a holder container
# (cuup_co_net) that owns the address. Every peer reaches it through the hosts:
# the UDPFIX DNAT of topology.yaml sends 192.168.64.140:{2153,2152} to the
# centraloffice LAN ports {2153,2154}. When the CU-UP process has moved to the
# edge, the centraloffice forwards those to the edge holder's ports {2173,2174}
# ("redirect"), so nothing changes on the core or the edge at migration time.
#
#   prep co|edge      (each host, after the holder and the peers are up)
#                     DOCKER-USER accepts for cuup_net; remove Docker 28+'s
#                     raw-table drops ("ip daddr <container> iifname != <its
#                     bridge> drop") for .140 and for the local peers it talks
#                     to across bridges: UPF_co on the CO, UPF_e and DU_e1 on
#                     the edge. Docker adds them again when a container restarts.
#   redirect <ip>     (centraloffice) send cuup_co traffic to <ip>:2173/2174
#   redirect-stack <ip>  (centraloffice, stack_dfsa) the same plus upf_co's N3 and N4:
#                     this host's 2152 and 8805 (and .141's) to <ip>:2175/8815
#   clear             (centraloffice) back to the local cuup_co
#   show              list the rules
set -u
CIP=192.168.64.140; NET=192.168.64.128/26
CO_IP=${CO_IP:-192.168.1.219}
F1U=2153; N3=2152; CO_F1U_HP=2153; CO_N3_HP=2154; MIG_F1U_HP=2173; MIG_N3_HP=2174
UIP=192.168.64.141; U_N3=2152; U_N4=8805; MIG_UN3_HP=2175; MIG_UN4_HP=8815   # upf_co (stack_dfsa)
say() { echo "[cuup-mig-net] $*"; }

docker_user() {   # idempotent DOCKER-USER rule
  sudo iptables -N DOCKER-USER 2>/dev/null || true
  sudo iptables -C DOCKER-USER "$@" 2>/dev/null || sudo iptables -I DOCKER-USER 1 "$@"
}
del_comment() {   # delete every rule with comment CUUPMIG in table/chain
  local t=$1 c=$2 h
  while h=$(sudo nft -a list chain $t $c 2>/dev/null | grep 'comment "CUUPMIG' | grep -oP 'handle \K\d+' | head -1) && [ -n "$h" ]; do
    sudo nft delete rule $t $c handle "$h" || break
  done
}
flush_ct() {      # existing UDP flows keep their old NAT binding: drop them
  command -v conntrack >/dev/null || { say "WARNING: conntrack not installed (sudo apt install conntrack): old flows keep their path"; return; }
  for p in $CO_F1U_HP $CO_N3_HP $U_N3 $U_N4; do sudo conntrack -D -p udp --orig-dst "$CO_IP" --orig-port-dst $p >/dev/null 2>&1; done
  for ip in $CIP $UIP; do
    sudo conntrack -D -p udp --orig-dst "$ip" >/dev/null 2>&1
    sudo conntrack -D -p udp --reply-src "$ip" >/dev/null 2>&1
  done
  return 0
}

case "${1:-}" in
  prep)
    docker_user -s "$NET" -j ACCEPT
    docker_user -d "$NET" -j ACCEPT
    docker_user -p udp --dport $MIG_F1U_HP:$MIG_N3_HP -j ACCEPT
    case "${2:-}" in
      co)   peers="192.168.64.141 192.168.64.142 192.168.72.135" ;;   # UPF_co, app_co (stack net), ext_dn_co (from the UPF across bridges)
      edge) peers="192.168.81.154 192.168.81.151 192.168.81.140 192.168.64.141 192.168.64.142" ;;    # UPF_e, DU_e1, CU-UP_e, upf_co / app_co holders (stack_dfsa)
      *)    echo "usage: $0 prep co|edge"; exit 1 ;;
    esac
    # Docker's drop may live in "ip raw" (iptables-nft backend) or in its own
    # nftables table (e.g. "ip docker-bridges", nftables backend): search the
    # whole ruleset for "... ip daddr <ip> ... drop" and delete it where it is
    for ip in $CIP $peers; do
      sudo nft -a list ruleset 2>/dev/null | awk -v ip="$ip" '
        /^table /          { fam=$2; tab=$3 }
        /^[[:space:]]*chain / { ch=$2 }
        $0 ~ ("ip daddr " ip "([^0-9/]|$)") && / drop/ {
          for (i=1;i<=NF;i++) if ($i=="handle") print fam, tab, ch, $(i+1) }' |
      while read -r fam tab ch h; do
        sudo nft delete rule "$fam" "$tab" "$ch" handle "$h" && say "removed drop for $ip in $fam $tab $ch (handle $h)"
      done
      # ... and in iptables-legacy (the edge's Docker uses it: no "ip raw"/"ip
      # filter" in nft there, the drop sits in the legacy raw table)
      for ipt in iptables iptables-legacy iptables-nft; do
        command -v $ipt >/dev/null || continue
        sudo $ipt -t raw -S PREROUTING 2>/dev/null | grep -E -- "-d $ip/32 " | grep -- "-j DROP" |
        while read -r rule; do
          sudo $ipt -t raw ${rule/-A /-D } && say "removed drop for $ip ($ipt raw: ${rule#-A PREROUTING })"
        done
      done
    done
    sudo sysctl -qw net.ipv4.ip_forward=1
    say "prep done: cuup_net forwarding allowed; $CIP $peers reachable across bridges" ;;
  redirect)
    T=${2:?usage: $0 redirect <target-lan-ip>}
    del_comment "ip nat" PREROUTING; del_comment "ip nat" POSTROUTING
    sudo nft list table ip nat >/dev/null 2>&1 || { say "no ip nat table"; exit 1; }
    for r in "ip daddr $CO_IP udp dport $CO_F1U_HP counter dnat to $T:$MIG_F1U_HP" \
             "ip daddr $CO_IP udp dport $CO_N3_HP counter dnat to $T:$MIG_N3_HP" \
             "ip daddr $CIP udp dport $F1U counter dnat to $T:$MIG_F1U_HP" \
             "ip daddr $CIP udp dport $N3 counter dnat to $T:$MIG_N3_HP"; do
      sudo nft insert rule ip nat PREROUTING $r comment '"CUUPMIG"' || exit 1
    done
    sudo nft insert rule ip nat POSTROUTING ip daddr "$T" udp dport "{ $MIG_F1U_HP, $MIG_N3_HP }" counter masquerade comment '"CUUPMIG"' || exit 1
    flush_ct
    say "cuup_co traffic now goes to $T:$MIG_F1U_HP/$MIG_N3_HP" ;;
  redirect-stack)
    T=${2:?usage: $0 redirect-stack <target-lan-ip>}
    bash "$0" redirect "$T" || exit 1
    for r in "ip daddr $CO_IP udp dport $U_N3 counter dnat to $T:$MIG_UN3_HP" \
             "ip daddr $CO_IP udp dport $U_N4 counter dnat to $T:$MIG_UN4_HP" \
             "ip daddr $UIP udp dport $U_N3 counter dnat to $T:$MIG_UN3_HP" \
             "ip daddr $UIP udp dport $U_N4 counter dnat to $T:$MIG_UN4_HP"; do
      sudo nft insert rule ip nat PREROUTING $r comment '"CUUPMIG"' || exit 1
    done
    sudo nft insert rule ip nat POSTROUTING ip daddr "$T" udp dport "{ $MIG_UN3_HP, $MIG_UN4_HP }" counter masquerade comment '"CUUPMIG"' || exit 1
    flush_ct
    say "upf_co traffic now goes to $T:$MIG_UN3_HP/$MIG_UN4_HP" ;;
  clear)
    del_comment "ip nat" PREROUTING; del_comment "ip nat" POSTROUTING
    flush_ct
    say "redirect removed: cuup_co traffic stays on this host" ;;
  show)
    sudo nft list chain ip nat PREROUTING 2>/dev/null | grep -E "CUUPMIG|UDPFIX_cuup_co" ;
    echo "drops for $CIP anywhere in the ruleset:"; sudo nft list ruleset 2>/dev/null | grep -E "ip daddr $CIP([^0-9/]|$)" | grep drop
    for ipt in iptables iptables-legacy iptables-nft; do command -v $ipt >/dev/null && sudo $ipt -t raw -S PREROUTING 2>/dev/null | grep -- "-d $CIP/32" | sed "s/^/  $ipt raw: /"; done ;
    sudo nft list chain ip nat POSTROUTING 2>/dev/null | grep CUUPMIG ;
    sudo iptables -S DOCKER-USER 2>/dev/null | grep -E "192.168.64|$MIG_F1U_HP" ;;
  *) sed -n 2,20p "$0"; exit 1 ;;
esac
