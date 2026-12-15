# stack_dfsa: Study B (moving the stack)

A copy of `offload_dfsa`, taken on 15 Dec 2026 after Study A, for Study B of `docs/offload-app-and-dfsa-xapp-plan.md` (section 6). `offload_dfsa` stays as it was: it is the Study A layout, and its results are in `results/data/offload_studyA_*`.

| step | what | status |
|---|---|---|
| b1 | **stack network** on the centraloffice: `cuup_co` .140, `upf_co` .141 and `app_co` .142 on `cuup_net` (192.168.64.128/26), each in a holder container | **done** 15 Dec: deploy OK, SMF associated with the UPF at .141, UE→app_co at .142: RTT 9.9 ms, tasks as before; eMBB→ext_dn_co through the host route |
| b1e | the same holders on the edge: `upf_co_net` (.141, tun0 12.1.1.1/24 + routes of 13/14.1.1.0/24, ports 2175/8815) and `app_co_net` (.142); `upf_co`, `app_co` created, not started (`cuup-mig-edge.sh prep`, run by the edge deploy) | **done** 15 Dec: holders up, tun0 12.1.1.1/24 with the routes (link down until the UPF attaches), the three created |
| b2 | `stack-migrate.sh [to-edge\|back]` (`./testbed.sh run smig\|sback`): hold E1/E2, CRIU of the three in parallel, one copy, `cuup-mig-net.sh redirect-stack` (F1-U, N3 and N4 to the edge's 2173/2174/2175/8815), restore of the three in parallel, resume; 100 pings/s and a task every 50 ms from the UE to the app during the move. `stack-handover.sh` (E1 relocation + app switch) next | M: code 15 Dec, not yet run |
| b3 | standby cost of the idle stack (10 min, RAPL and memory) | |
| b4 | Study B runs | |

**b1, what changes against `offload_dfsa`:**
- **UPF:** `upf_co` has one interface, 192.168.64.141, carrying N3, N4 and N6 (`configs/upf_co/upf_co_config.yaml`). Before, it was 192.168.61.144 on core_net plus 192.168.72.144 on ext_net.
- **N3:** `cuup_co` (.140) and `upf_co` (.141) sit on the same bridge.
- **From outside:** `cuup_e` and the SMF reach .141 through this host's ports 2152 and 8805 (`topology.yaml`).
- **N6:** `app_co` runs in the netns of a new holder, `app_co_net` (192.168.64.142, route 12.1.1.0/24 via .141). The UE reaches it at **192.168.64.142:5555**; Study A's driver and `offload-smoke.sh` use that address here.
- **ext_dn_co:** it reaches the UE pool through the host (12.1.1.0/24 via 192.168.72.129). The host routes it on with `12.1.1.0/24 via 192.168.64.141 dev br-cuup`. `DOCKER-USER` accepts the pool across the bridges, and `cuup-mig-net.sh prep co` removes Docker's raw drops for .141, .142 and 192.168.72.135.

**Switching the testbed to this folder (once):**
1. From the VM, bring the old folder down. This also stops its relocation log agents.
   ```
   cd ../offload_dfsa && ./testbed.sh down
   ```
2. Pull on the hosts. Then, on each host, copy `testbed.env` from `../offload_dfsa` into `stack_dfsa`; it is not in git.
3. From the VM: `cd ../stack_dfsa && ./testbed.sh up --pull --fresh`.

Each folder has its own lock, so never run experiments from both folders at the same time.

# offload_dfsa

Compute offloading and service-stack placement on the USRP testbed, ending in the DFSA xApp. The plan, with the reasoning behind each step, is in `../docs/offload-app-and-dfsa-xapp-plan.md`.

We work one step at a time; each step has an exit test before the next one starts. Results go to `../results/data/` like every other result, and the analysis lives in `../results/`.

**This folder is also the testbed deployment** from now on: a copy of `../distributed_deployment_usrp` with the CPU sets decided in step 0, the step scripts as `testbed-ctl.sh` commands, and `TB_DFS` pointing here. What changed and how to deploy: [`README_DEPLOY.md`](README_DEPLOY.md). `../distributed_deployment_usrp` stays as it was; only one of the two runs the testbed at a time.

Every step runs from the core (`./testbed-ctl.sh <command>`) or from your PC (`bash testbed.sh <command>`, which also copies the results to `../results/data/` on the PC).

| Step | Folder | What | Status |
|---|---|---|---|
| D | this folder | deployment copy with the CPU sets; switch the testbed over to it ([below](#switching-the-testbed-to-this-folder)) | **done** 10 Dec: CPU map as planned (14, 15, 16 free); relocation in both directions 16.5 / 21.2 ms, 1 ping lost |
| 0 | `step0_checks/` | what the hosts offer: CPU map and free cores, frequency control, RAPL, perf per container, netem, CRIU, uplink per slice | **done** 10 Dec (results below) |
| 0b | `step0b_upf_criu/` | CRIU of `upf_co`: (1) dump while it keeps running; (2) dump + restore in a holder layout, PFCP still up, traffic still forwarded | (1) **done** 10 Dec: dump OK with `file-locks` (0.44 s, 4 MB, UPF unharmed). (2) **done** 10 Dec with the CRIU fix in `criu_tun/`: frozen 1.25 s, eMBB gap 1.20 s, PFCP association kept |
| 1 | `app/` | `offload-bench` server and client, three placements (UE, edge, centraloffice), Study A | **started** 10 Dec: app, placements, netem; smoke test **done** 11 Dec; Study A driver **done** 11 Dec; Study A **done** 15 Dec (70 configurations; results below) |
| 2 | `stack/` | stack network; handover (idle instances) vs migration (CRIU of CU-UP + UPF + app), Study B | |
| 3 | `xapp/` | DFSA xApp: shadow mode, replay, closed loop; Study C | |

## Step 0: host checks

From your PC (in this folder) or on the core:

```bash
bash testbed.sh checks [--uplink]          # PC: runs it on the core, then copies the reports here
./testbed-ctl.sh checks [--uplink]         # core
bash step0_checks/run-checks.sh --uplink   # core, the script itself
```

`--uplink` adds the UE uplink per slice (UE attached).

It is read-only: nothing is installed or changed on any host. For each host, `check-host.sh` reports:

- the CPU map: hyperthread siblings, isolated CPUs, each container's cpuset, and **where each container's threads actually run**;
- the CPUs that are free, and those whose sibling is free too;
- the frequency driver and range (to emulate a slower UE core);
- whether RAPL is readable, and whether `perf` can count cycles system-wide and per container;
- the RTT to the other hosts, the LAN interface, and whether netem is available;
- the CRIU and Docker experimental versions, and which tools (iperf3, python3) the containers have.

Reports go to `../results/data/offload_checks_<date>/<host>.txt`. The script prints each host's summary block at the end.

**Exit test:** one free core (with a free sibling) per placement, or a decision on which cores to take from whom; cycles per container counted; netem available; uplink per slice known.

### Results (10 Dec 2026, from the core)

| | core | centraloffice | edge |
|---|---|---|---|
| CPUs / isolated | 4 / none | 28 / 4-27 | 28 / 4-27 |
| CPUs free with a free sibling | none | **14, 15** (siblings 0, 1 carry the host) | **none**: an edge app takes cores from the DU (3-20) |
| frequency | acpi-cpufreq 400-2601 MHz | acpi-cpufreq 1000-1901 MHz | acpi-cpufreq 1000-1901 MHz |
| RAPL / perf per container / netem | yes / yes / yes | yes / yes / yes | yes / yes / yes |
| CRIU, Docker experimental | no (not a migration host) | yes | yes |

**UE uplink** (iperf3 TCP, 10 s): eMBB **17.4 Mbit/s**, URLLC **19.1 Mbit/s**. A 100 KB payload therefore takes about 45 ms to send, and 1 MB about 0.45 s.

**Cores (decided 10 Dec):**
- **Apps:** `ue_app` on CPU 14 and `app_co` on 15 (centraloffice), `app_e` on 16 (edge). The DU's threads ran only on 3-15; 16 is the only edge CPU whose sibling (2) is not a DU core. In `testbed.env`: `UE_APP_CPU`, `CO_APP_CPU`, `EDGE_APP_CPU`.
- **DU:** its cpuset shrinks to 3-15 (`EDGE_DU_CPUSET=3-15`, `EDGE_DU_CPUS=13.0`).
- **Containers without cores of their own:** compose keeps them on housekeeping CPUs: `CO_HOST_CPUS=0-3` (cuup_co, upf_co, ext_dn_co), `EDGE_HOST_CPUS=0-2` (the migrated cuup_co; 3 is the DU's L1 TX core), `OBS_CPUS=0-1` (cadvisor, node_exporter, which were running on the DU's core 3).
- **Caveat:** 14 and 15 share physical cores with 0 and 1, where the UPF and the host run. Per-container cycle counts stay correct, but task times on the UE side and the centraloffice see some interference.

## Step 0b(1): can CRIU dump the UPF?

With the UE attached, from your PC (in this folder) or on the core; it runs on the centraloffice:

```bash
bash testbed.sh upf-dump                   # PC
./testbed-ctl.sh upf-dump                  # core
bash step0b_upf_criu/upf-dump-test.sh      # on the centraloffice itself
```

- **What it does.** It checkpoints `upf_co` with `--leave-running`: the UPF is frozen for the dump and then runs on. Nothing is restored, and the checkpoint is deleted afterwards.
- **What it measures.** It pings eMBB (anchored at `upf_co`) at 100/s throughout, and reports:
  - the dump result, its time and the checkpoint size;
  - the ping gap;
  - whether the UPF still runs with the same PID and still forwards;
  - CRIU's own errors;
  - the UPF's sockets before the dump.
- **Effect and risk.** eMBB stops for the length of the dump. A process that does not expect interrupted system calls can crash under CRIU (the FlexRIC E2 agent did). If `upf_co` does not survive, the script prints how to recover; the safe way is `./testbed-ctl.sh deploy --fresh` from the core.
- **Established TCP connections** (e.g. the UPF's SBI connection to the NRF) stop a plain dump with "Connected TCP socket … --tcp-established". The script detects this and names the fix: the line `tcp-established` in `/etc/criu/runc.conf`.
- **Results.** `../results/data/upf_dump_<date>/summary.txt`, with the raw files next to it.

**Exit test:** the dump works (with or without `tcp-established` / `file-locks`) and the UPF keeps forwarding. Then step 0b(2), restore, which needs `upf_co` in the holder layout like `cuup_co_net`.

### Results

**10 Dec 2026, first run.**
- **The dump failed in 0.27 s.** CRIU's reason: `Error (criu/file-lock.c:112): Some file locks are hold by dumping tasks! You can try --file-locks to dump them.`
- **The UPF survived.** It kept its PID and kept forwarding (5/5 pings after the dump). The eMBB ping gap was 0.226 s with 8 of 799 pings lost.
- **No established TCP connections,** so `tcp-established` is not needed (so far).

**Second run, with `file-locks` in `/etc/criu/runc.conf`: passed.**
- The dump works in 0.44 s and makes a 4 MB checkpoint.
- The UPF keeps its PID and forwards 5/5 pings after the dump. The eMBB gap was 0.282 s, with 10 of 824 pings lost.
- The lock is a POSIX write lock on `/run/oai_upf00.pid`.

**What was needed.**
1. Enable dumping file locks on the centraloffice, and later on the edge, which receives migrations:
   ```bash
   grep -qx file-locks /etc/criu/runc.conf || echo file-locks | sudo tee -a /etc/criu/runc.conf
   ```
   This applies to every `docker checkpoint` on that host, the CU-UP's included. CRIU then saves the locks and takes them again on restore.
2. Rerun the test. The script now also lists the files the UPF holds locks on (`lslocks`).

The edge has the same line now, since it receives migrations.

## Step 0b(2): can CRIU restore the UPF?

`upf_co` now runs behind a holder, `upf_co_net`, which owns its network namespace (as `cuup_co_net` does for `cuup_co`): Docker cannot restore a container that owns its netns. The packets' path is unchanged; see `README_DEPLOY.md`. Needs one redeploy (`bash testbed.sh up --pull --fresh`), then, with the UE attached:

```bash
bash testbed.sh upf-restore                   # PC (or ./testbed-ctl.sh upf-restore on the core)
```

- **What it does.** A real checkpoint of `upf_co` (it stops), then `docker start --checkpoint` on the same host, under 100 pings/s on eMBB.
- **The tun device.** The netns stays with the holder, but the UPF's tun device belongs to the UPF process: it disappears when the process stops, and CRIU recreates it on restore, possibly without its address and routes. The script records links, addresses and routes before and after. If eMBB does not pass and tun settings are missing, it puts them back (`REPAIR=0` skips that) and says so in the verdict.
- **PFCP.** `testbed-ctl.sh` saves the SMF's log during the test (`smf_log.txt`) and prints its PFCP lines: did the association survive the freeze?
- **If it fails,** `upf_co` is recreated (the holder stays) and the UE restarted (`RECOVER=0` skips that).
- **Results.** `../results/data/upf_restore_<date>/summary.txt`: checkpoint and restore time, frozen time, size, ping gap and loss, tun settings missing after the restore, CRIU errors, the UPF's log.

**Exit test:** the restored UPF forwards eMBB and the SMF keeps the association. If it does not, migration moves only CU-UP + app (plan §9).

### Results

**10 Dec 2026, first run (15:09): restore failed.**
- Checkpoint OK: 0.35 s, 4 MB. Restore: `criu failed: type RESTORE errno 0` after 0.75 s; `upf_co` stayed exited and eMBB stopped.
- CRIU's own log was not kept (no `log-file` in `/etc/criu/runc.conf`). Likely cause: the tun device. CRIU restores a tun file by finding its tun link among the links of the network namespace it restored; Docker's namespace is external (the holder's), so CRIU restores no links and probably finds no `tun0`. To be confirmed with the log.
- **The SMF drops a silent UPF after ~25 s** (PFCP heartbeat every 10 s, 2 retries: 15:10:08 "remove the association with this UPF") and associates only at its own start (`start_upf_association` in `smf_app.cpp`). A new `upf_co` alone therefore brings no sessions back: the recovery needs a redeploy. Conversely, a restore within a few seconds stays well inside that window.

**tun-probe (15:48): both variants fail**, A (the probe creates its tun) and B (a persistent tun owned by the holder), with the same `criu failed: type RESTORE errno 0`. So the cause is the tun device and not the UPF, and a persistent tun does not avoid it.

**Cause, confirmed outside Docker.** `criu_tun/tun-selftest.sh` reproduces it with stock CRIU 4.3 and an external network namespace: `Error (criu/tun.c:391): tun: No tun device for file tun0`. CRIU restores a tun file only by finding the tun link it re-created from a namespace it dumped itself. Docker's namespace is external, so there is no such link, not even for a persistent device.

**Fix: [`criu_tun/`](criu_tun/README.md),** a patch to CRIU 4.3 (`tun.c`, `tun.proto`, about 90 lines).
- At dump it saves the device's flags, vnet header size and send buffer with the tun file.
- At restore, for an external namespace, it re-attaches by name with `TUNSETIFF`: to the persistent device if it is still there, otherwise to a new one.
- Self-test: stock CRIU fails A and B; the patched one passes both, 16 out of 16 runs. Images and namespaces that CRIU dumps itself behave as before.
- CRIU cannot know a re-created tun's addresses and routes, so `upf-restore-test.sh` now puts them back right after the restore (from its record made before the checkpoint) and reports how long that took.

**With the patched CRIU (16:35-16:47): the UPF restore works.**
- `criu-tun` on the centraloffice and the edge: stock fails A and B ("No tun device for file tun0"), patched passes both; installed as `/usr/local/sbin/criu`, which runc uses (containerd's PATH has `/usr/local/sbin` first).
- `tun-probe` through Docker: restore rc 0 for A and B. The probe then ended because its single long `sleep` returned on the restore (CRIU: "Restore finished successfully"); it sleeps in a loop now.
- **`upf-restore`, 16:45:**

  | | |
  |---|---|
  | checkpoint | 0.37 s, 4 MB |
  | restore | 0.89 s (one containerd "already exists" retry included) |
  | frozen, checkpoint start → restored | 1.25 s |
  | eMBB ping gap | **1.20 s**, 91 of 1802 lost; replies back 14 ms before the restore call returned |
  | eMBB after | 5/5; UPF processes `sh`, `oai_upf` back |
  | PFCP | the SMF's heartbeats to all three UPFs carried on, no timeout: **the association survived** |
  | tun0 | **nothing to repair**: the OAI UPF's tun0 is persistent (`persist on`), so it stayed in the holder's netns with 12.1.1.1/24 and the routes to 12/13/14.1.1.0/24, and CRIU re-attached the UPF to it (`tun0 is in an external net namespace, attaching with flags 0x1001`) |

**Exit test met.** The UPF can be checkpointed and restored on the same host with the patched CRIU, in about the time of the CU-UP alone (1.16 s, 11 MB). For moving it across hosts (step 2), the target has no tun0: CRIU then creates it again without addresses; the target's holder should create the persistent tun0 with the UPF's address and routes beforehand (the self-test's case B), so nothing is left to repair.

## Step 1: the app and its placements

Decided 10 Dec, with the plan's proposals:
- **Workload:** both kinds, synthetic (`sha`) for the sweeps and object detection (YOLOX) for credibility and app state.
- **UE emulation:** 1 core, plus a 0.5-core variant, and modelled phone energy reported next to the Xeon numbers.
- **Distances:** 0, 2, 5 and 10 ms one way.
- **App state in H:** both, stateless and warm standby.
- **UE power model:** one published model (3GPP TR 38.840 is a candidate), with sensitivity bounds.

The UE's 1.2 GHz is emulated with a CPU quota, not with the clock, because CPU 14 shares its core with CPU 0 (see [`app/README.md`](app/README.md)).

What is ready:
- **`app/offload_bench.py`:** one server/client for three task kinds (`sha`, `matmul`, `yolo` with YOLOX nano/tiny/s), timed per step, with retries.
- **Placements:** `ue_app` in `ue_0`'s namespace (CPU 14), `app_co` behind eMBB (CPU 15), `app_e` behind URLLC on the edge (CPU 16). They are started by the deploy scripts (compose profile `apps`).
- **`netem.sh`:** emulated distance between the centraloffice and the edge, on both hosts (`testbed.sh netem 5`, `netem off`).
- **`testbed.sh app-build`, `app`, `offload-smoke [N]`:** build the image, check the apps (and the app RTT through each slice), and run the first end-to-end check. The smoke results go to `offload_smoke_<date>/`, with the serving CU-UP and the netem state.

Tested in the workspace on containers in the same layout (shared namespaces, interfaces named like the UE's tunnels, bound with `--dev`): every placement and kind, retries across a server restart, recreating `ue_app` after `ue_0`, and the deploy/down/testbed-ctl plumbing in the simulation harness. `netem.sh` could only be tested for its logic: the workspace kernel has no `netem`, while the hosts do (step 0).

**Smoke test, 11 Dec 12:09** (`offload_smoke_20261211_120943`; UE served by `cuup_co`, no netem, UE at full speed). Medians of 20 tasks:

| | UE (local) | centraloffice (eMBB) | edge (URLLC, via cuup_co) |
|---|---|---|---|
| app RTT, no compute | | 9.9 ms | 10.0 ms |
| sha 40 MiB, 100 kB payload: total | 175 ms | 235 ms (net 73, compute 158) | 230 ms (net 75, compute 155) |
| YOLOX-tiny, 65.7 kB frame: total | 147 ms | 205 ms (net 58, compute 147) | 202 ms (net 61, compute 141) |

- **Calibration** (one core each, full speed): sha 4.07 (UE, CPU 14), 4.45 (centraloffice, CPU 15) and 3.98 ms/MiB (edge, CPU 16); YOLOX-tiny 145–151 ms. No SHA instructions on the Xeon D, so ~7x slower than in the workspace. CPU 15 is ~10% slower: its sibling CPU 1 carries the centraloffice's housekeeping (UPF, CU-UP), which matters when comparing compute times.
- **As expected at full UE speed, local wins**: the UE has the same core as the servers, and offloading only adds the network (~60–75 ms for 65–100 kB: ~10 ms RTT plus the uplink at ~18 Mbit/s). The crossover needs the UE quota (0.63, 0.5 core), more work per task or less payload: that is Study A.
- **Edge and centraloffice look the same**, as the plan predicted: the UE was on `cuup_co` (so the edge path also crosses to the centraloffice) and there was no netem. The driver relocates the UE per placement and sets the distance.
- All 120 tasks ok, no retries; occasional radio RTT spikes to 55–100 ms (the p95s).

**Study A driver (11 Dec): ready.** `bash testbed.sh --detach offload` (see [`app/README.md`](app/README.md#study-a-driver)):
- **Configurations:** 29, one factor at a time around the default (sha 24 MiB, 100 kB, UE 0.63, 5 ms): work, payload, UE quota, distance, YOLOX model.
- **Size:** 3 repetitions x 50 tasks, about 1 h.
- **Per run:** UE on the placement's CU-UP, netem and quota set, RAPL/CPU sampler, perf cycles and cgroup CPU per container.
- **Analysis:** `../results/offload_results.py`, which writes the summary table and figures.

Tested in the simulation harness end to end (relocation per block, netem, quota, measurements, analysis, fetch to the PC). The analysis was also tested on a synthetic 58-run study with RAPL wrap-around. Run `--preset quick --reps 1` first on the testbed (~5 min).

**Study A: done 15 Dec.** `python3 ../results/offload_results.py` pools the 9 full studies in `results/data/studyA_combined`:
- 316 runs, of which 77 are left out by the validity checks: the 100 ms UE quota period, netem off at 0 ms, 2 loops in one container, two studies at once (15 Dec, after the core's disk filled) and one dropped UE.
- 70 configurations, each with 2 to 7 valid runs.

Medians in ms (UE quota 0.63 with a 10 ms period, 5 ms one way, 100 kB unless stated):

| task | UE | edge | centraloffice |
|---|---|---|---|
| sha 2.4 / 6 / 12 MiB | 16 / 38 / 73 | 89 / 100 / 120 | 98 / 110 / 136 |
| sha 24 / 48 / 240 MiB | 148 / 293 / 1469 | 179 / 260 / 1071 | 184 / 289 / 1108 |
| sha 6 / 12 / 24 / 48 MiB, 1 kB | 38 / 73 / 149 / 293 | 40 / 65 / 120 / 205 | 56 / 82 / 127 / 225 |
| sha 24 MiB, 10 / 30 / 300 kB | 148 | 122 / 129 / 267 | 140 / 144 / 281 |
| YOLOX nano / tiny / s | 74 / 232 / 838 | 100 / 199 / 590 | 117 / 217 / 627 |

- **Crossovers** (`crossover.csv`):
  - by work: offloading pays above 6.8 MiB (edge) and 14.7 MiB (centraloffice) at 1 kB, and above 34 and 45 MiB at 100 kB;
  - by payload: at 24 MiB, it pays below 47 kB (edge) and 34 kB (centraloffice).
- **Distance:**
  - 2.0 ms per ms one way at 2.4 and 24 MiB, but 7.3 at 240 MiB. After ~1 s idle, Linux restarts TCP slow start, so a 100 kB request takes 3–4 round trips.
  - At 240 MiB the centraloffice beats local up to about 54 ms one way. It beats the edge only below 0.6–2 ms.
- **Server contention:** 1 and 2 competing containers on the server's core double and triple the compute. Total for sha 24 MiB: edge 179 / 263 / 364 ms, centraloffice 184 / 280 / 390 ms.
- **UE:**
  - CPU: an offloaded task costs the UE 8–12 Mcycles, against 29–2136 run locally.
  - Radio: energy in 3GPP TR 38.840 units is in `summary.md`. Totals in mJ need `--unit-mw` and `--nj-per-cycle` from a cited source.

## Switching the testbed to this folder

**Done 10 Dec.** Deploy OK; checks: on the centraloffice cuup_co, upf_co, ext_dn_co on 0-3, agents on 0-1, nothing on 14-27; on the edge du_e1 on 3-15, agents on 0-1, 2 and 16 free. Two fixes after the first run:
- the holder `cuup_co_net` had no cpuset (on the edge its thread sat on the DU's CPU 3): now on `EDGE_HOST_CPUS` / `CO_HOST_CPUS`;
- `run reloc` asked for the CU-UP the UE was already on (after a fresh deploy reloc-ctl does not know the serving CU-UP); `testbed-ctl.sh` now takes UE and CU-UP from the CU-CP log.

Retest after the fixes (13:51-13:53): 3585 → 3586 in 21.2 ms (longest gap 0.110 s, radio baseline 0.081 s, 1 lost) and 3586 → 3585 in 16.5 ms (0.156 s vs 0.12 s, 1 lost), as on 4 Dec.

Once, after you have committed and pushed this folder from the PC:

1. **Bring everything down from the old folder** (cadvisor and node_exporter stay), on the core:
   ```bash
   cd ~/Desktop/EWOC/DFS/distributed_deployment_usrp && ./testbed-ctl.sh down
   ```
   The new `./testbed-ctl.sh down` in this folder would also find the old stacks, but the old one stops the log agents and samplers of the old folder too.
2. **Pull on all three machines:** `cd ~/Desktop/EWOC/DFS && git pull`.
3. **`testbed.env` on each machine** (not in git): check the settings you changed by hand,
   `cd ~/Desktop/EWOC/DFS/offload_dfsa && diff ../distributed_deployment_usrp/testbed.env testbed.env.example`.
   If only the CPU lines differ, nothing to do: the deploy creates `testbed.env` from the example. Otherwise `cp testbed.env.example testbed.env` and copy your settings in, keeping `EDGE_DU_CPUSET=3-15` and `EDGE_DU_CPUS=13.0` on the edge.
4. **Deploy from this folder**, from your PC: `bash testbed.sh up --fresh` (or on the core: `./testbed-ctl.sh up --fresh`).
5. **Retest:** `bash testbed.sh status`, `bash testbed.sh checks` (the CPU map should now show the DU on 3-15, cuup_co/upf_co/ext_dn_co on 0-3 and the agents on 0-1), then one `bash testbed.sh run reloc` and `run cr`.

Progress is tracked step by step in the guide page "Offloading and DFSA xApp: step guide" (claude.ai artifact).
