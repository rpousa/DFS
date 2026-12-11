# Plan: compute-offloading app, stack relocation (handover vs container migration), DFSA xApp

Written 9 Dec 2026. Nothing is built yet. This plan builds on `claude/cuup-container-migration-plan.md` (CRIU of the CU-UP, campaigns, `DFS/results`), `claude/inter-cuup-handover-code-map.md` (what OAI can and cannot do with UPFs), `claude/single-ue-multi-slice.md` (UE sessions) and `claude/cuup-reloc-xapp-trigger.md` (relocation xApp).

## 1. Questions the study answers

1. **Where should a compute-heavy, latency-sensitive task run?** Compare the UE (a resource-limited container that stands in for the device), the edge (the DU machine) and the centraloffice (data centre). Measure end-to-end task time, CPU cycles and energy as functions of the work per task, the payload size, the UE's CPU budget and the distance to the data centre.
2. **How should the service stack be moved?** The stack is CU-UP + UPF + app. Two ways:
   - **(H) handover:** idle, pre-provisioned instances at both sites, plus an E1 relocation and a switch of the app traffic;
   - **(M) migration:** CRIU of the running stack, on demand.

   Compare interruption, move time, data moved, energy per move and the **standby cost** of keeping idle instances. That gives a break-even in moves per hour.
3. **Can the DFSA algorithm (the flowchart) run as an xApp that makes these moves on its own?** Compare it with H and with M as the actuator, and against the static baselines "always edge" and "always centraloffice".

## 2. Facts that shape the design

- **Path of the UE's traffic.** UE (`ue_0`, centraloffice host, N310) → radio → DU (`du_e1`, edge host) → F1-U → CU-UP → N3 → UPF → N6 → data network.
  - eMBB is anchored at `upf_co` (`ext_dn_co`), URLLC at `upf_e` (`ext_dn_e`), mIoT at `upf_core`.
  - A CU-UP change moves all three sessions together.
- **The UPF cannot change inside a PDU session.** The OAI SMF selects the UPF only at session establishment. The practical way to pick a UPF is to choose the session (code map §3). So in H, "local UPF" means sending the app traffic on the session that is anchored at the edge.
- **Measured so far.**
  - E1 relocation: about 16 ms of CU-CP procedure, with no gap above the radio baseline.
  - CRIU of the CU-UP alone: ~1.2 s frozen on the same host, 2.4–2.5 s across hosts (centraloffice → edge), 7–11 MB per checkpoint.
- **The hosts are close together.** The links between them add well under 1 ms, against a radio RTT of 10–50 ms. **Without emulated distance, edge and centraloffice will look the same.** The centraloffice path needs a configurable delay (`tc netem` on the centraloffice ↔ edge paths for F1-U, N3 and N4), e.g. 0, 2, 5 and 10 ms one way.
- **CPUs.**
  - Hosts: Xeon D-2177NT, 14 cores / 28 threads; CPU N and N+14 are hyperthread siblings.
  - Only CPUs 0–3 are load-balanced (`isolcpus 4-27`). A multi-threaded app on isolated CPUs piles onto one core unless each thread is pinned.
  - Centraloffice: `ue_0` uses 2–13, so 16–27 are siblings of the UE's cores. The CU-UP, UPF and data network containers currently float on 0–3.
  - Edge: the DU uses 3–20, the CU-UP 21, the data network 22–24, the UPF 25–27. The edge has almost no free physical core. That scarcity is exactly the "conflicting request for computational resources" in the flowchart.
- **The UE runs on the centraloffice host.** Two consequences:
  - The "UE app" and the "centraloffice app" share one machine, so host energy (RAPL) cannot tell them apart. Per-container CPU time and cycles must be the primary measure.
  - The UE app must stay off the UE softmodem's cores and their siblings.
- **The UPF is the OAI CN5G UPF with simpleswitch** (`enable_bpf_datapath: off`): a user-space datapath, with N4 as PFCP over UDP. It is CRIU-friendly in principle, but this is unverified (Phase 0).
- **Relocation trigger delay.** The current trigger xApp waits about 40 s for a DU KPM report before acting. That is fine for campaigns, but a closed-loop xApp needs a direct CONTROL path.

## 3. The app: `offload-bench`

One image with a server and a client. The client runs on the UE side and the server at the edge or centraloffice. In local mode the client calls the same code in-process.

- **Request.** `{task_id, work, payload}`.
  - `work`: synthetic CPU work in a deterministic unit (SHA-256 rounds or an N×N matrix multiply with fixed threads).
  - `payload`: input bytes (1 KB – 1 MB).
- **Response.** Result digest plus the server's own times: received, compute start/end, sent; and the CPU time of the task (`getrusage` / `CLOCK_THREAD_CPUTIME_ID`).
- **Second, real workload (recommended).** Object detection on camera frames: a small YOLO model with ONNX Runtime on CPU, the client streaming frames at a set fps. The model (tens of MB) is also real app **state** for the migration study (warm vs cold start).
- **Transport.** TCP with one request per connection, or UDP with retries. Tasks are idempotent, and the client retries after a timeout, so a frozen or moving server costs time but loses no task.
- **Client measurements (one clock, no sync needed).**
  - `t_total` = response − submit;
  - `t_net` = `t_total` − server time;
  - failures and retries;
  - per-task CSV lines.
- **Placements.**
  - `ue_app`: `network_mode: service:ue_0` (the UE's tunnels), its own cgroup, `--cpus` 0.5–1, on CPU 14 (decided 10 Dec, `UE_APP_CPU`).
  - **UE emulation.** The device is mimicked by the core's `scaling_max_freq` (e.g. 1.2 GHz instead of 1.9) on top of the CPU quota.
  - `app_e`: on the edge, on `ext_dn_e`'s network (reached through the URLLC session, 13.1.1.2 → 192.168.82.x). The edge has no free physical core. Step 0 showed the DU's threads only on 3–15, so `app_e` gets CPU 16 (its sibling 2 is a housekeeping CPU), and the DU's cpuset shrinks to 3–15 (decided 10 Dec, `EDGE_APP_CPU`). One core: this is the first contention point.
  - `app_co`: on the centraloffice, on `ext_dn_co`'s network (reached through the eMBB session, 12.1.1.2 → 192.168.72.x). It runs on CPU 15 (decided 10 Dec, `CO_APP_CPU`), the sibling of 1, away from the UE.
- **Where it lives.** `DFS/offload_dfsa/app/` (server, client, Dockerfile, README, compose fragment).

## 4. Measurement method

- **Time.**
  - Per task: `t_total`, `t_net`, `t_compute`, `t_queue`.
  - Per run: median, p95, p99, and the number of tasks that fail or exceed the SLA.
- **CPU cycles.**
  - `perf stat -e cycles,instructions --cgroup <container>` from the host, for the client and server containers. This needs sudo, which the campaigns already have.
  - The cgroup `cpu.stat` gives `usage_usec` and `nr_throttled`. Throttling is how the UE quota shows up.
- **Energy.**
  - **Servers:** RAPL package + DRAM per host at 10 Hz (`metrics-sampler.sh`). Report the energy of a batch of K tasks above the host's idle baseline. Tasks are 10 ms – 1 s, so single tasks are below the 100 ms sampling. Cross-check by calibrating each host once (W against utilisation) and converting cycles to joules.
  - **UE:** a container on a Xeon is not a phone, so report three numbers:
    - measured cycles and CPU time;
    - Xeon joules attributed by CPU share;
    - a **modelled device energy**: cycles × energy per cycle of a mobile CPU for local execution; for offloading, uplink/downlink bits × radio energy per bit plus wait power × wait time.

    The parameters come from a published UE power model, chosen once (3GPP TR 38.840 is one candidate) and stated with sensitivity bounds.
- **Hygiene.**
  - Fixed pinning and the `performance` governor.
  - A warm-up per configuration, randomised configuration order, at least 5 repetitions × 200 tasks, and a cool-down between runs.
  - A record of the DU's U/L markers and UE drops per run as covariates.
  - The same `DFS/results` layout and analysis as the campaigns.

## 5. Study A: static placement (no mobility)

| Factor | Levels |
|---|---|
| placement | UE, edge, centraloffice |
| work per task | ~10 ms, ~100 ms, ~1 s of one Xeon core |
| payload | 1 KB, 100 KB, 1 MB (check the 40 MHz uplink capacity first) |
| UE CPU budget | 0.5 core @1.2 GHz, 1 core @1.2 GHz, 1 core @1.9 GHz |
| centraloffice distance (one way) | 0, 2, 5, 10 ms |
| server contention | idle; background load on the same cores (the edge's scarcity) |

Vary one factor at a time around a default (100 ms, 100 KB, 1 core @1.2 GHz, 5 ms, idle), plus the full placement × work × distance grid.

**Output:**
- time, cycles and energy per placement;
- the crossover work and payload at which offloading starts to pay off;
- how far the data centre can be before the edge wins.

## 6. Study B: moving the stack (handover vs migration)

The stack is {CU-UP, UPF, app}. The colocated target is DU + CU-UP + UPF + app on the edge, which gives the shortest path. The default is the centraloffice, which has the most free compute.

**H: pre-provisioned + handover**
- **Standing instances.** Both sites run the full stack: `cuup_co`/`upf_co`/`app_co` and `cuup_e`/`upf_e`/`app_e`.
- **Move to the edge:**
  1. E1 relocation of the UE to `cuup_e` (reloc-ctl, ~16 ms).
  2. The client switches its server to `app_e` over the URLLC session, which is anchored at `upf_e`. This is the flowchart's "deploy local UPF, split planes".
  3. App state is either stateless, or warm standby with replicated state. Measure both.
- **Cost.** The idle instances draw power and hold memory all the time.

**M: on-demand migration**
- **Standing instances.** Only the centraloffice runs the stack. The edge runs only network holders (the `cuup_co_net` pattern).
- **Networking.** Generalise `cuup_net` into a **stack network** defined identically on both hosts: CU-UP .140 (existing), UPF .141, app .142. N3 and N6 then stay inside it. The only links steered from outside are F1-U (existing DNAT and redirect) and N4 (the SMF on the core → .141, redirected like F1-U).
- **Move.** `stack-migrate.sh` generalises `cr-migrate.sh`:
  1. hold E1/E2;
  2. checkpoint the three containers in parallel;
  3. one copy;
  4. redirect F1-U and N4;
  5. restore all three;
  6. resume.

  The UE and the core see the same UPF and addresses.
- **Cost.** No standby, but each move freezes the stack for the copy and restore. That time grows with the app's memory: vary the app state (e.g. 10 / 100 / 500 MB model). Pre-copy (`--pre-dump`) comes later.

**Measured for both**
- app interruption: longest gap between tasks, slowest task, retries;
- move time and its steps;
- bytes over the LAN;
- energy of the move on all hosts;
- **standby:** edge and centraloffice power and memory with and without the idle stack, 10 min each, RAPL difference.

**Result**
- **Break-even:** H pays P_idle × time, M pays E_move × moves (plus the interruption). Plot the moves per hour at which they are equal, and the interruption each one buys.
- **Latency gain once moved:** colocated against tromboned paths (e.g. CU-UP at the centraloffice with the app at the edge), as a function of the emulated distance.

## 7. Study C: the DFSA xApp

The flowchart, node by node, against this testbed:

| Flowchart node | Signal here (source) | Action here |
|---|---|---|
| BR(t+1) over link limit? | per-UE/slice throughput from DU KPM (`DRB.UEThpDl/Ul`), predicted (EWMA/Holt) vs a configured midhaul capacity (`tc` rate on edge ↔ centraloffice) | — |
| Any in-RAN resources deployed? / Can FS be decreased? | OAI has a fixed F1 split, so this is not available at runtime | **FS decrease**: logged only (shadow) |
| Optical link can be adjusted? | not present | logged only |
| Free RU? → activate RU | single RU | logged only |
| Conflicting request for computational resources? | app telemetry (queue length, p95 vs SLA, `nr_throttled`) + host CPU headroom (node_exporter / cAdvisor in Prometheus, already deployed) | — |
| For edge processing? / Requesting resources dedicated to this slice? | the app's request (a small REST "resource request" API on the xApp) + the slice of its session | — |
| Can computing be further centralized? | stack location + centraloffice headroom | **Centralization**: stack edge → centraloffice |
| Free RAN processing resources? | edge CPU headroom outside the DU's cores | — |
| Latency requirements infringed? | app p95 vs SLA, `DRB.PdcpSduDelayDl` | **Latency addressing**: local UPF + split planes (stack → edge) |
| (no infringement) | | **Distribution**: stack centraloffice → edge |
| Is it a uRLLC slice? → Hold and return | S-NSSAI | **Hold and return**: limit the concurrent slices' share (FlexRIC slice control if the RC slice SM is available; otherwise logged) |

**Architecture**
- **Placement and access.** A Python xApp in `flexric` (like `xapp_slice_check.py`, via `xapp_sdk`). It reads KPM, Prometheus and the app's telemetry.
- **Decision engine.** It walks the flowchart once per period (1 s). Every cycle writes a decision trace (JSON lines: inputs, the path taken, the action), so decisions can be explained and replayed.
- **One interface, two actuators:**
  - `HandoverActuator`: reloc-ctl / RC CONTROL + the app's endpoint switch;
  - `MigrationActuator`: `stack-migrate.sh` through an agent on the centraloffice/edge.

  The same algorithm drives both, so the comparison is fair.
- **Safety.** One action in flight, a minimum dwell time, hysteresis on every threshold, a cool-down, and rollback on failure.
- **Modes.**
  - `shadow`: decides and logs, never acts. Run it first, during Study A/B traffic.
  - `replay`: runs on recorded traces.
  - `closed-loop`.

**Evaluation scenarios**
1. **Compute surge at the edge:** background load on the edge's free cores leads to a conflict and centralization.
2. **Latency SLA violation:** raise the centraloffice distance, which leads to distribution or latency addressing.
3. **Midhaul limit:** a `tc` rate limit with eMBB load sends the flowchart down its link-limit branch.
4. **Mixed:** URLLC and eMBB together, which leads to hold and return.

For each scenario: SLA-violation time, the number of actions, interruption and energy. Compare H, M and the static baselines.

## 8. Code layout

Everything for this work lives in **`DFS/offload_dfsa/`**, one folder per step (its README tracks the status). Since 10 Dec 2026 that folder is also the testbed deployment: a copy of `distributed_deployment_usrp` with the CPU sets decided in step 0 (`README_DEPLOY.md`), so the steps change its scripts and compose files directly. `distributed_deployment_usrp` stays as it was. Results and their analysis stay in `DFS/results/`.

| Where | What |
|---|---|
| `DFS/offload_dfsa/` (top level) | the deployment: compose files, deploy scripts, `testbed-ctl.sh` (core) and `testbed.sh` (PC) with the step commands (`checks`, `upf-dump`, later `offload`, `stack-ho`, `stack-mig`) |
| `DFS/offload_dfsa/step0_checks/` | `check-host.sh`, `run-checks.sh` (read-only host inventory, uplink per slice) |
| `DFS/offload_dfsa/step0b_upf_criu/` | `upf-dump-test.sh` (CRIU dump of `upf_co`); restore in a holder layout next |
| `DFS/offload_dfsa/app/` | `offload-bench` server, client (Python; compute in C extensions: hashlib / numpy / onnxruntime, with threads pinned), Dockerfile, compose fragment for `ue_app`, `app_e`, `app_co`; `offload-test.sh` (Study A driver, like `cr-test.sh`); `netem.sh` (distance on/off) |
| `DFS/offload_dfsa/stack/` | stack holders, `stack-migrate.sh`, `stack-handover.sh` |
| `DFS/offload_dfsa/xapp/` | `xapp_dfsa.py`, actuator agent |
| `DFS/distributed_deployment_usrp/` | unchanged: the deployment as it was before this work |
| `DFS/results/` | analysis grows from `cuup_results.py` into a small package (shared loaders and plot style; one module each for relocation/migration, offload, xApp traces); data in `DFS/results/data/offload_*`, `stack_*`, `dfsa_*` |

## 9. Phases, each with an exit test

| Phase | Work | Done when |
|---|---|---|
| 0. Checks (1–2 days) | `lscpu -e` CPU map on both hosts; CRIU of `upf_co` on one host (dump/restore, PFCP heartbeat survives, simpleswitch keeps forwarding); 40 MHz uplink throughput; `perf stat --cgroup` works; `netem` on the inter-host paths; choose the UE power-model parameters | each item yes/no with a number |
| 1. App + Study A | `offload-bench`, the three placements, the driver, analysis and figures | table and figures for the grid; offloading crossover found |
| 2. Study B | stack network, `stack-migrate.sh`, `stack-handover.sh`, standby measurement | interruption and energy per move for H and M; break-even plot |
| 3. xApp | shadow mode on Study A/B traffic → replay → closed loop; scenarios 1–4 | decision traces match the flowchart; closed-loop results H vs M vs static |
| 4. Write-up | figures from `DFS/results` | — |

Phase 0 decides whether M can move the UPF. If the UPF does not survive CRIU, M moves only CU-UP + app, and the UPF part uses the session switch as in H. That is recorded as a finding.

## 10. Risks

- **Radio drops.** The 40 MHz DU logs U/L bursts and drops the UE. Campaigns recreate the UE once per run; record drops as a covariate. DU thread pinning remains the real fix.
- **Hyperthread siblings and isolcpus.** A wrong cpuset silently shares a physical core with the softmodem's RT threads, or piles threads onto one core. Check with `ps -L -o psr` every run.
- **UE and centraloffice share a host.** Rely on per-cgroup cycles and CPU time, not on host RAPL, to separate them.
- **CRIU of the UPF.** Raw/packet sockets and tun are supported by CRIU, but PFCP heartbeats during a 2–3 s freeze are untested.
- **Trigger latency.** The 20–40 s KPM-driven firing must be bypassed in closed loop: the xApp sends the CONTROL directly.
- **OAI limits.** No functional-split change, no in-session UPF change, possibly no slice RC. These are flowchart branches that can only be logged.

## 11. Decisions needed before Phase 1

**Decided 10 Dec 2026: the proposals below, all of them.** The UE's 1.2 GHz is emulated with a CPU quota (0.63 of a core), because CPU 14 shares its physical core with CPU 0, which runs at full clock; a frequency cap on 14 alone would not hold. Step 1 status: `offload_dfsa/README.md`.

1. **Workload:** the synthetic task only, or synthetic plus real object detection (recommended: both; the synthetic one for sweeps, the real one for credibility and app state).
2. **UE device emulation:** CPU budget and frequency cap; whether to report modelled phone energy (recommended) next to the measured Xeon numbers.
3. **Distances** to emulate for the centraloffice (proposed: 0, 2, 5, 10 ms one way).
4. **App state in H:** stateless, or warm standby with replication (proposed: measure both).
