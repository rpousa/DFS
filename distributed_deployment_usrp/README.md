# distributed_deployment_usrp

The USRP testbed: three machines on one switch, with two N310 USRPs for the radio.

| Machine | LAN | Runs |
|---|---|---|
| core `cgcc` | 192.168.1.210 | 5G core, CU-CP, UPF_core, FlexRIC (xApps, reloc-ctl), Grafana, Prometheus |
| centraloffice | 192.168.1.219 | CU-UP `cuup_co`, UPF `upf_co`, `ext_dn_co`, **UE `ue_0`** (N310) |
| edge | 192.168.1.221 | CU-UP `cuup_e`, UPF `upf_e`, `ext_dn_e`, **DU `du_e1`** (N310) |

The UE has three PDU sessions:

| Slice | UPF | Data network |
|---|---|---|
| eMBB | `upf_co` | `ext_dn_co` 192.168.72.135 |
| URLLC | `upf_e` | `ext_dn_e` 192.168.82.135 |
| mIoT | `upf_core` | `ext_dn_core` 192.168.72.31 |

First-time setup of each machine (SFP links, USRP addresses, radio notes): [`README_USRP.md`](README_USRP.md).

## Deploy

By hand, in this order:

```text
core:          ./deploy-core.sh
centraloffice: ./deploy-centraloffice.sh
edge:          ./deploy-edge.sh          # reboots the edge N310, DU goes on air, prepares the migration target
centraloffice: ./deploy-ue.sh            # reboots the centraloffice N310, UE attaches with 3 PDU sessions
```

Or all at once from the core: `./testbed-ctl.sh up`. From your PC: `bash testbed.sh up`.

- **Grafana:** `http://192.168.1.210:3000`.
- **reloc-ctl (relocation control):** `http://192.168.1.210:8095`.

## Automation

| Script | Where | What |
|---|---|---|
| `ssh-setup.sh [--sudo]` | core, once | key login core → centraloffice/edge and centraloffice → edge; `--sudo`: passwordless sudo on all three |
| `testbed-ctl.sh` | core | `up`/`deploy [--pull] [--fresh] [--no-reboot]`, `down`, `status`, `diag`, `stop`, `run MODE`, `campaign [-n N] [-s "reloc cr mig back"] [--load RATE]` |
| `testbed.sh` | your PC | runs any `testbed-ctl.sh` command on the core (`--detach` for long campaigns), then copies the results with `../results/fetch-results.sh` |
| `testbed-hosts.env` | all | users, addresses and repo path of the three machines |
| `testbed-hosts.local.env` | your PC, not in git | `PC_CORE_HOST=` how your PC reaches the core (e.g. its Tailscale address) |

A campaign measures every run on all three hosts and stores it on the centraloffice in `../results/data/campaign_<date>/`. Each run has pings on the three slices, energy/CPU/network samples, signalling counts and the step times. The campaign ends with a summary, plots and a `DONE` marker; `fetch-results.sh` copies only campaigns that have `DONE`. If the UE has no traffic, it is recreated once before a run is skipped.

## CU-UP relocation and container migration

| Script | Where | What |
|---|---|---|
| `cuup-ctl.sh <ct> hold\|resume\|status` | centraloffice/edge | closes / reopens the CU-UP's E1 and E2 links, keeping its UE contexts (needed before a checkpoint) |
| `cr-test.sh` | centraloffice | checkpoint/restore of `cuup_co` on the same host under a 100/s ping; `MODE=reloc` does an E1 relocation through reloc-ctl instead |
| `cr-migrate.sh [to-edge\|back]` | centraloffice | moves the running `cuup_co` to the edge (and back) with CRIU: hold, checkpoint, copy, redirect, restore, resume |
| `cuup-mig-net.sh`, `cuup-mig-edge.sh` | centraloffice, edge | the network side of the move (movable address 192.168.64.140, redirects) and the target on the edge; run by the deploy scripts |
| `reloc_agent.sh`, `reloc_log_agent.py` | all | feed the relocation events to reloc-ctl and the Grafana dashboard |
| `flexric_volumes/` | core (FlexRIC) | xApps (`xapp_slice_check.py`), `reloc_ctl.py` |

## Measurement and load

- `metrics-sampler.sh`: RAPL energy, CPU, LAN bytes and the CU-UP's cgroup, 10 Hz; started by `testbed-ctl.sh` on each host.
- `slice_stress.sh`, `slice_stress_multi_containers.sh`: iperf3 load per slice.

Everything they produce goes to `../results/data/`.

## Host, radio and routing helpers

| Script | What |
|---|---|
| `setup-usrp-host.sh co\|edge [--check]` | SFP links, socket buffers, CPU governor, RT throttling, deep idle states held off |
| `usrp-reboot.sh co\|edge`, `usrp-wait-free.sh` | reboot an N310 after a crash; wait until it is free |
| `pin-rt.sh` | pin the UE's / DU's busy real-time threads to their own cores |
| `testbed.env` (from `testbed.env.example`) | radio profile (PRB, antennas), USRP addresses, gains, CPU sets; per machine, not in git |
| `dc.sh` | `docker compose` with `testbed.env` loaded |
| `fix-sctp-routing.sh`, `fix-udp-routing.sh`, `f1u-routes.sh`, `topology.yaml`, `discover-udp-endpoints.sh` | cross-host SCTP and UDP routing (DNAT) |
| `stop.sh` | stop a machine's stack and clean its nftables rules |
