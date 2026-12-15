# offload_dfsa: the testbed deployment

The USRP testbed as deployed for offload_dfsa: three machines on one switch, with two N310 USRPs for the radio. This folder is a copy of `../distributed_deployment_usrp` (which stays as it was) with:

- **CPU sets** for the containers that had none, so the cores of the offloading apps stay free (decided in step 0, see [`README.md`](README.md)):

  | Container(s) | CPUs | `testbed.env` |
  |---|---|---|
  | `du_e1` (edge) | 3-15, 13 CPUs | `EDGE_DU_CPUSET`, `EDGE_DU_CPUS` |
  | `cuup_co`, `upf_co`, `ext_dn_co` (centraloffice) | 0-3 | `CO_HOST_CPUS` |
  | `cuup_co` migrated to the edge | 0-2 | `EDGE_HOST_CPUS` |
  | `cadvisor`, `node_exporter` (every host) | 0-1 | `OBS_CPUS` |
  | apps (later steps): `ue_app`, `app_co`, `app_e` | 14, 15, 16 | `UE_APP_CPU`, `CO_APP_CPU`, `EDGE_APP_CPU` |

- **`upf_co` behind a holder** (since 10 Dec): `upf_co_net` owns the UPF's network namespace (addresses 192.168.61.144 / 72.144, interfaces, published ports) and `upf_co` joins it (`network_mode: service:upf_co_net`), like `cuup_co_net` for `cuup_co`. Docker can then restore a checkpointed `upf_co`. Packets take exactly the same path as before: same interfaces, bridges and NAT; only the container that owns the namespace changed.
- **`TB_DFS=Desktop/EWOC/DFS/offload_dfsa`** in `testbed-hosts.env`: `testbed-ctl.sh` and `testbed.sh` work in this folder on every host.
- **The offload_dfsa steps** as `testbed-ctl.sh` commands: `checks [--uplink]` (step 0) and `upf-dump` (step 0b(1)).
- **Stacks from the other folder:** docker compose names a stack after its folder, so containers started from `distributed_deployment_usrp` belong to another stack with the same container names. `testbed-ctl.sh down` (`compose-down.sh`) brings those down too; the deploy scripts stop with a message when they find one. `cadvisor` and `node_exporter` are never removed: `obs-agents.sh` keeps the existing ones and only sets their CPUs.

Only one of the two folders can run the testbed at a time.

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

`testbed.env` is per machine and not in git: the deploy scripts create it from `testbed.env.example` when it is missing. Settings changed by hand in `../distributed_deployment_usrp/testbed.env` (gains, addresses) are not carried over. Before the first deploy, on each machine: `diff ../distributed_deployment_usrp/testbed.env testbed.env.example`. If more than the CPU lines differ, `cp testbed.env.example testbed.env` and copy those settings in.

- **Grafana:** `http://192.168.1.210:3000`.
- **reloc-ctl (relocation control):** `http://192.168.1.210:8095`.

## Automation

| Script | Where | What |
|---|---|---|
| `ssh-setup.sh [--sudo]` | core, once | key login core → centraloffice/edge and centraloffice → edge; `--sudo`: passwordless sudo on all three |
| `testbed-ctl.sh` | core | `up`/`deploy [--pull] [--fresh] [--no-reboot]`, `down`, `status`, `diag`, `stop`, `run MODE`, `campaign [-n N] [-s "reloc cr mig back"] [--load RATE]`, `checks [--uplink]`, `upf-dump`, `upf-restore`, `tun-probe`, `criu-tun [--install]`, `app-build`, `app`, `offload-smoke [N]`, `netem MS\|off\|status` |
| `testbed.sh` | your PC | runs any `testbed-ctl.sh` command on the core (`--detach` for long campaigns), then copies the results with `../results/fetch-results.sh` |
| `testbed-hosts.env` | all | users, addresses and repo path of the three machines |
| `testbed-hosts.local.env` | your PC, not in git | `PC_CORE_HOST=` how your PC reaches the core (e.g. its Tailscale address) |

The step results (`offload_checks_<date>`, `upf_dump_<date>`) also end up on the centraloffice with a `DONE` marker, so `testbed.sh` copies them to your PC like the campaigns.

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
| `compose-down.sh FILE [--profile P]` | `docker compose down` for FILE, also for the stack when it was started from another folder; `--check` only tells |
| `criu_tun/` | CRIU 4.3 with a fix that lets it restore a tun device in an external network namespace (the UPF's `tun0` in the holder layout): patch, build/install script, self-test |
| `app/` | offload-bench, the offloading app: `ue_app`, `app_co`, `app_e` (compose profile `apps`, started by the deploy scripts); see `app/README.md` |
| `netem.sh on MS \| off \| status` | emulated distance between the centraloffice and the edge (both hosts: `testbed-ctl.sh netem`) |
| `obs-agents.sh` | start `cadvisor` and `node_exporter` on `OBS_CPUS`, keeping existing ones; run by the deploy scripts |
