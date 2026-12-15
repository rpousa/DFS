#!/bin/bash

# deploy-edge.sh - Deploy CU-UP_e + UPF_e + DU_e1 + DU_e2 + UE_1
# Deploy on PC: 192.168.1.221
#
# ARCHITECTURE (NEW 3-MACHINE):
#   Core (192.168.1.210):          5G Core + CU-CP + UPF_core
#   Centraloffice (192.168.1.219): CU-UP_co + UPF_co + DU_co + FlexRIC
#   Edge (192.168.1.221):          CU-UP_e + UPF_e + DU_e1 + DU_e2 + UE_1  ← THIS MACHINE
#
# Edge has TWO DUs:
#   DU_e1: F1-C → Core CU-CP, F1-U → CU-UP_co @ Centraloffice (CROSS-MACHINE)
#   DU_e2: F1-C → Core CU-CP, F1-U → CU-UP_e local
#
# All UEs (3) connect to DU_e1 per requirement

set -e
cd "$(dirname "$0")"
# USRP / testbed settings: exported so docker compose interpolates them
[ -f ./testbed.env ] || { if [ -f ./testbed.env.example ]; then cp ./testbed.env.example ./testbed.env && echo "testbed.env was missing: created it from testbed.env.example" >&2; else echo "WARNING: no testbed.env (nor testbed.env.example): compose defaults, wrong radio settings" >&2; fi; }
[ -f ./testbed.env ] && { set -a; . ./testbed.env; set +a; }
# ./deploy-edge.sh [--no-reboot]: by default the edge N310 is rebooted first (in the
# background, while CU-UP_e and UPF_e come up), because a radio that crashed
# leaves its RFNoC blocks stuck. --no-reboot (or USRP_REBOOT=0) skips it.
USRP_REBOOT=${USRP_REBOOT:-1}
for a in "$@"; do [ "$a" = "--no-reboot" ] && USRP_REBOOT=0; done

CORE_IP="192.168.1.210"
CO_IP="192.168.1.219"
EDGE_IP="192.168.1.221"
COMPOSE_FILE="docker-compose-edge.yml"

echo "================================================"
#echo "Edge: CU-UP + UPF + 2×DU + UEs"
echo "Edge: CU-UP + UPF + DU + UEs"
echo "================================================"
echo "Core machine:           $CORE_IP"
echo "Centraloffice machine:  $CO_IP"
echo "Edge (this):            $EDGE_IP"
echo ""
echo "Components on this machine:"
echo "  - CU-UP_e  (gNB_CU_UP_ID=0xe02, E1→Core)"
echo "  - UPF_e    (Slice SST=3/SD=1)"
echo "  - ext_dn_e"
echo "  - DU_e1    (CellID=22222222, PCI=1, F1-C→Core, F1-U→CU-UP_co@CO)"
#echo "  - DU_e2    (CellID=33333333, PCI=2, F1-C→Core, F1-U→CU-UP_e local)"
echo "  - UE_1     (3 UEs → DU_e1 via RFSim)"
echo ""

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
print_stage() { echo -e "${BLUE}[STAGE]${NC} $1"; }
print_info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
print_warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
print_error() { echo -e "${RED}[ERROR]${NC} $1"; }

wait_for_service() {
    local service=$1 max_wait=${2:-60} count=0
    print_info "Waiting for $service..."
    while [ $count -lt $max_wait ]; do
        if docker ps --format '{{.Names}}' | grep -q "^${service}$"; then
            [ "$(docker inspect --format='{{.State.Status}}' "$service" 2>/dev/null)" = "running" ] && \
                print_info "✓ $service is running" && return 0
        fi
        sleep 1; count=$((count + 1))
    done
    print_error "$service failed to start within ${max_wait}s"; return 1
}

# ==========================================
# UE connection check (3 UEs on DU_e1)
# ==========================================
# Checks if all 3 UEs are connected to DU_e1, 1 container 3 different connections
check_ue_connections() {
    local total_ues=3 connected=0 with_ip=0
    UE_IPS=(); UE_INTERFACES=()
    print_stage "Checking UE connections (all on DU_e1)..."
    echo ""
    for i in $(seq 1 $total_ues); do
        local iface="oaitun_ue$i"
        if docker exec ue_1 ip addr show 2>/dev/null | grep -q "$iface"; then
            ((connected++))
            local ip
            ip=$(docker exec ue_1 ip addr show "$iface" 2>/dev/null | grep -oP 'inet \K[\d.]+' || echo "")
            if [ -n "$ip" ]; then
                print_info "✓ UE$i — $iface — $ip"
                UE_IPS+=("$ip"); UE_INTERFACES+=("$iface"); ((with_ip++))
            else
                print_warn "⚠ UE$i — $iface — no IP yet"
            fi
        fi
    done
    echo ""
    print_info "Connected: $connected/$total_ues — with IP: $with_ip/$connected"
    export CONNECTED_UES=$connected UES_WITH_IP=$with_ip
    [ $connected -eq 3 ] && return 0 || return 1
}

# Single UE (ue_0) with one PDU session per slice: oaitun_ue1 (eMBB),
# oaitun_ue1p2 (URLLC), oaitun_ue1p3 (mIoT).
check_ue_sessions() {
    local connected=0 with_ip=0
    UE_IPS=(); UE_INTERFACES=()
    print_stage "Checking ue_0 PDU sessions (one per slice)..."
    echo ""
    for iface in oaitun_ue1 oaitun_ue1p2 oaitun_ue1p3; do
        if docker exec ue_0 ip addr show "$iface" >/dev/null 2>&1; then
            ((connected++))
            local ip
            ip=$(docker exec ue_0 ip -4 -o addr show "$iface" 2>/dev/null | awk '{print $4}' | cut -d/ -f1)
            if [ -n "$ip" ]; then
                print_info "✓ $iface — $ip"; UE_IPS+=("$ip"); UE_INTERFACES+=("$iface"); ((with_ip++))
            else
                print_warn "⚠ $iface — no IP yet"
            fi
        else
            print_warn "✗ $iface missing"
        fi
    done
    echo ""
    print_info "Sessions: $connected/3 — with IP: $with_ip/$connected"
    export CONNECTED_UES=$connected UES_WITH_IP=$with_ip
    [ $with_ip -eq 3 ] && return 0 || return 1
}

# Checks the UEs on DU_e1, one container each (vrtsim: ue_0..ue_$((N_UES-1)))
N_UES=3
check_ues_connection() {
    local total_ues=$N_UES connected=0 with_ip=0
    UE_IPS=(); UE_INTERFACES=()
    print_stage "Checking UE connections (all on DU_e1)..."
    echo ""
    for i in $(seq 0 $((N_UES - 1))); do
        local container="ue_$i"
        if docker exec "$container" ip addr show 2>/dev/null | grep -q oaitun_ue1; then
            ((connected++))
            local ip
            ip=$(docker exec "$container" ip addr show oaitun_ue1 2>/dev/null | grep -oP 'inet \K[\d.]+' || echo "")
            if [ -n "$ip" ]; then
                print_info "✓ UE$i  — $ip"
                UE_IPS+=("$ip"); UE_INTERFACES+=("oaitun_ue1"); ((with_ip++))
            else
                print_warn "⚠ UE$i — oaitun_ue1 — no IP yet"
            fi
        fi
    done
    echo ""
    print_info "Connected: $connected/$total_ues — with IP: $with_ip/$connected"
    export CONNECTED_UES=$connected UES_WITH_IP=$with_ip
    [ $connected -eq $N_UES ] && return 0 || return 1
}

# ==========================================
# Pre-flight checks
# ==========================================
print_stage "Running pre-flight checks..."

docker ps &> /dev/null || { print_error "Docker is not running"; exit 1; }

for f in "$COMPOSE_FILE" "fix-sctp-routing.sh"; do
    [ ! -f "$f" ] && print_error "Required file $f not found" && exit 1
done
[ ! -d "configs" ] && print_error "configs directory not found" && exit 1

#chmod +x fix-sctp-routing.sh
source ./fix-sctp-routing.sh
source ./f1u-routes.sh

# IP check
CURRENT_IP=""
for ip in $(hostname -I); do
    [ "$ip" == "$EDGE_IP" ] && CURRENT_IP="$ip" && break
done
if [ "$CURRENT_IP" != "$EDGE_IP" ]; then
    print_warn "Expected IP $EDGE_IP not found"
    read -p "Continue anyway? (y/N): " -n 1 -r || REPLY=""; echo
    [[ ! $REPLY =~ ^[Yy]$ ]] && exit 1
fi

# SCTP module
lsmod | grep -q "^sctp" || sudo modprobe sctp
print_info "✓ SCTP kernel module loaded"

# CRITICAL: Both other machines must be reachable
for target in "$CORE_IP:Core" "$CO_IP:Centraloffice"; do
    tgt_ip="${target%:*}"
    tgt_name="${target#*:}"
    if ! ping -c 3 -W 2 "$tgt_ip" &> /dev/null; then
        print_error "✗ Cannot reach $tgt_name ($tgt_ip)"
        exit 1
    fi
    print_info "✓ Can reach $tgt_name ($tgt_ip)"
done

# SCTP connectivity test
if command -v ncat &> /dev/null; then
    print_info "Testing cross-machine SCTP reachability..."
    for entry in "${CORE_IP}:38472:F1-C→Core CU-CP" \
                 "${CORE_IP}:38462:E1→Core CU-CP" \
                 "${CORE_IP}:36421:E2AP→Core FlexRIC"; do
        h="${entry%%:*}"
        rest="${entry#*:}"
        p="${rest%%:*}"
        label="${rest#*:}"
        # Skip UDP markers / NOT APPLICABLE entries
        [[ "$label" == *UDP* ]] && continue
        [[ "$label" == *"NOT APPLICABLE"* ]] && continue
        if timeout 3 ncat --sctp "$h" "$p" < /dev/null 2>/dev/null; then
            print_info "  ✓ ${h}:${p}/sctp ($label) — REACHABLE"
        else
            print_warn "  ✗ ${h}:${p}/sctp ($label) — NOT REACHABLE"
        fi
    done
else
    print_warn "ncat not installed — skipping pre-flight SCTP test"
fi

# Stacks started from another folder (e.g. distributed_deployment_usrp): "up" would fail on the names
bash ./compose-down.sh --check "$COMPOSE_FILE" || { print_error "bring the other stack down first (above)"; exit 1; }

# Existing containers
SVCS=$(docker compose -f "$COMPOSE_FILE" config --services 2>/dev/null | tr '\n' ' ')   # not the orphans (cadvisor, node_exporter)
if [ -n "$SVCS" ] && docker compose -f "$COMPOSE_FILE" ps -q $SVCS 2>/dev/null | grep -q .; then
    print_warn "Containers already running"
    read -p "Stop and restart? (y/N): " -n 1 -r || REPLY=""; echo
    [[ $REPLY =~ ^[Yy]$ ]] && docker compose -f "$COMPOSE_FILE" --profile apps down
fi

print_info "Pre-flight checks passed!"
echo ""

REBOOT_PID=""
if [ "$USRP_REBOOT" = "1" ]; then
    print_info "Rebooting the edge N310 in the background (log .usrp-reboot.log, skip with --no-reboot)"
    bash ./usrp-reboot.sh edge > .usrp-reboot.log 2>&1 &
    REBOOT_PID=$!
fi

# ==========================================
# Deployment Stages
# ==========================================

print_stage "Creating Docker networks..."
docker compose -f "$COMPOSE_FILE" up --no-start
echo ""

# Stage 1/7: CU-UP_e (initiates E1 outbound to Core)
print_stage "Stage 1/7: Starting CU-UP_e..."
docker compose -f "$COMPOSE_FILE" up -d cuup_e
# CU-UP relocation events for the Grafana "CU-UP relocation" dashboard
bash ./reloc_agent.sh start cuup_e
wait_for_service "cuup_e" 30
print_info "Waiting for CU-UP_e to set up E1 to Core CU-CP..."
sleep 15
docker exec cuup_e ss -Slnp 2>/dev/null | grep -iE "sctp|2153" || print_warn "CU-UP_e not yet listening"
echo ""

# # Stage 1.5/7: Cir (Cir generator)
# print_stage "Stage 1.5/7: Starting Cir_generator..."
# docker compose -f "$COMPOSE_FILE" up -d cir-generator
# #wait_for_service "cir-generator" 30
# print_info "Waiting for Cir_generator to start..."
# sleep 5
# echo ""


# Stage 2/7: UPF_e + ext_dn_e
print_stage "Stage 2/7: Starting UPF_e and ext_dn_e..."
docker compose -f "$COMPOSE_FILE" up -d upf_e ext_dn_e
# offload_dfsa server app_e (app/), in ext_dn_e's namespace: recreated with it. The image
# is built here the first time (a few minutes); a failure does not stop the deploy.
docker compose -f "$COMPOSE_FILE" up -d --no-deps --force-recreate app_e \
    || print_warn "app_e did not start (image offload-bench: ./testbed-ctl.sh app-build)"
wait_for_service "upf_e" 30
wait_for_service "ext_dn_e" 30
sleep 20
echo ""

# Stage 3/7: DU_e1 on the edge USRP (F1-U cross-machine to CO)
print_stage "Stage 3/7: Starting DU_e1 (USRP) ..."
bash ./setup-usrp-host.sh edge --check || print_warn "USRP links not ready -- see setup-usrp-host.sh edge"
EDGE_MGMT=$(echo "${EDGE_SDR_ARGS:-addr=192.168.30.2}" | grep -oP '(^|,)(mgmt_)?addr=\K[0-9.]+' | head -1)
if [ -n "$REBOOT_PID" ]; then
    print_info "Waiting for the N310 reboot to finish..."
    wait "$REBOOT_PID" || print_warn "N310 reboot did not finish cleanly:"
    sed 's/^/    /' .usrp-reboot.log
fi
bash ./usrp-wait-free.sh "$EDGE_MGMT" du:comnetsemu 90 || print_warn "USRP still claimed -- the DU will fail to start"
docker compose -f "$COMPOSE_FILE" up -d du_e1 
wait_for_service "du_e1" 30
# Busy DU threads on their own cores (isolcpus hosts, see pin-rt.sh / testbed.env).
# Empty hot-regex: ru_thread stays on ru_thread_core, L1 threads where OAI put them.
bash ./pin-rt.sh du_e1 nr-softmodem "${EDGE_DU_RT_CORES:-10}" "${EDGE_DU_RT_CORES:-10}" \
    "${EDGE_DU_OTHER_CORES:-14,15}" "^$" 90 "${EDGE_DU_PIN_MAP:-Tpool0_-1=10 uhd_ctrl=11 trx_usrp_write=12}" || true
#wait_for_service "du_e2" 30
# The DU first does F1 Setup with the CU-CP, then opens the N310 (UHD init
# takes 20-60 s), then starts transmitting ("rf device ready").
print_info "Waiting for F1 Setup and the USRP (up to 120 s)..."
for du in du_e1 ; do
    f1=0; rf=0
    for i in $(seq 1 24); do
        sleep 5
        logs=$(docker logs "$du" 2>&1)
        [ $f1 -eq 0 ] && echo "$logs" | grep -q "received F1 Setup Response" && { f1=1; print_info "  ✓ $du F1 Setup with CU-CP (${CORE_IP}:38472)"; }
        echo "$logs" | grep -q "rf device ready" && { rf=1; break; }
        echo "$logs" | grep -qiE "AssertFatal|Exiting OAI softmodem|No devices found|segmentation" && break
    done
    if [ $rf -eq 1 ]; then
        print_info "✓ $du on air (USRP $(echo "${EDGE_SDR_ARGS:-}" | grep -oP '(^|,)addr=\K[0-9.]+'))"
    else
        [ $f1 -eq 0 ] && print_warn "  ✗ $du: no F1 Setup Response -- check cucp logs and the SCTP fix on the core"
        print_warn "⚠ $du not on air yet. Last radio lines:"
        docker logs "$du" 2>&1 | grep -iE "UHD|HW|USRP|rf device|Assert|error" | tail -12 | sed 's/^/    /'
    fi
done
echo ""

# Stage 4/7: Dynamic SCTP Routing Fix
print_stage "Stage 4/7: Applying dynamic SCTP routing fix..."
echo ""
fix_sctp_routing "$COMPOSE_FILE" "$EDGE_IP"
echo ""

# Stage 4.5/7: Cross-host UDP DNAT (self-contained)
print_stage "Stage 4.5/7: Applying cross-host UDP DNAT..."
if [ -f topology.yaml ] && [ -f fix-udp-routing.sh ]; then
    source ./fix-udp-routing.sh
    fix_udp_routing topology.yaml edge
    verify_udp_routing topology.yaml edge
else
    print_warn "topology.yaml or fix-udp-routing.sh missing — skipping UDP fix"
fi
echo ""

# Stage 5/7: the UE now runs on the centraloffice, on its own USRP.
print_stage "Stage 5/7: UE -- run ./deploy-ue.sh on the centraloffice once the DU is on air"
echo ""

# Stage 6/7: Observability agents
if [ -f docker-compose-observability.yml ]; then
    print_stage "Stage 6/7: Starting observability agents..."
    bash ./obs-agents.sh || print_warn "  observability agents: see the [obs] lines above"   # existing ones kept (cpuset OBS_CPUS)
    sleep 3
    print_info "  ✓ node_exporter on ${EDGE_IP}:9100  (scraped by Core Prometheus)"
    print_info "  ✓ cadvisor      on ${EDGE_IP}:8081  (scraped by Core Prometheus)"
    echo ""
fi

# Stage 6.5/7: F1-U cross-machine routing setup (Edge → CO)
print_stage "Stage 6.5/7: F1-U and N3 cross-machine routes (edge)"
setup_f1u_routes_edge
echo ""
setup_n3_routes_edge
echo ""
verify_f1u_routes edge
echo ""

# Stage 6.7/7: target for a cuup_co migration from the centraloffice. Starts the
# holder cuup_co_net (192.168.64.140 on cuup_net), creates cuup_co (not started),
# removes Docker's direct-access drops for 64.140, UPF_e and DU_e1 (Docker adds
# them again whenever those containers start, so this runs after all of them)
# and re-applies the UDP DNAT incl. br-cuup. Skip with MIG_TARGET=0.
if [ "${MIG_TARGET:-1}" = 1 ] && [ -x ./cuup-mig-edge.sh ]; then
    print_stage "Stage 6.7/7: cuup_co migration target (cuup-mig-edge.sh prep)"
    bash ./cuup-mig-edge.sh prep || print_warn "cuup-mig-edge.sh prep failed: the DU's F1-U to cuup_co may be dropped on this host"
    echo ""
fi

# Stages 7-8 (UE sessions, slice stress) moved to deploy-ue.sh on the centraloffice.

# ==========================================
# Final Verification
# ==========================================
echo ""
print_stage "Final verification..."
echo ""
docker compose -f "$COMPOSE_FILE" ps
echo ""

verify_sctp_routing "$COMPOSE_FILE" "$EDGE_IP"

print_info "================================================"
print_info "Edge Deployment Complete!"
print_info "================================================"
echo ""
print_info "SCTP/UDP ports exposed on $EDGE_IP:"
print_info "  DU_e1 F1-C:     ${EDGE_IP}:500/sctp"
#print_info "  DU_e2 F1-C:     ${EDGE_IP}:501/sctp"
print_info "  CU-UP_e F1-U:   ${EDGE_IP}:2153/udp"
echo ""
print_info "Outbound connections this machine initiates:"
print_info "  CU-UP_e → Core CU-CP:  E1   → ${CORE_IP}:38462/sctp"
print_info "  DU_e1   → Core CU-CP:  F1-C → ${CORE_IP}:38472/sctp"
#print_info "  DU_e2   → Core CU-CP:  F1-C → ${CORE_IP}:38472/sctp"
print_info "  DU_e1   → CO CU-UP:    F1-U → ${CO_IP}:2153/udp  (CROSS-MACHINE GTP-U)"
print_info "  DU_e1/e2/CU-UP_e → FlexRIC: E2AP → ${CORE_IP}:36421/sctp"
print_info "  Metrics → Core Grafana: http://${CORE_IP}:3000"
echo ""
print_info "Next: on the centraloffice (${CO_IP}), ./deploy-ue.sh"
echo ""
print_info "Logs:  docker compose -f $COMPOSE_FILE logs -f"
print_info "Stop:  docker compose -f $COMPOSE_FILE down"
echo ""

read -p "Show live logs? (y/N): " -n 1 -r || REPLY=""; echo
if [[ $REPLY =~ ^[Yy]$ ]]; then docker compose -f "$COMPOSE_FILE" logs -f; fi
