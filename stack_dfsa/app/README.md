# app: offload-bench (offload_dfsa step 1)

The same compute task, run on the UE or offloaded to the edge or the centraloffice, with every step timed. Plan: `../../docs/offload-app-and-dfsa-xapp-plan.md` §3–5.

| File | What |
|---|---|
| `offload_bench.py` | server (`serve`), client (`client`), `calibrate`, `ping`; one file, Python 3.13 |
| `Dockerfile` | image `offload-bench`: numpy, ONNX Runtime, Pillow, and the YOLOX models in `/models` |
| `offload-smoke.sh` | first end-to-end check of the three placements (run with `testbed.sh offload-smoke`) |

## Placements (compose profile `apps`)

| Container | Host, CPU | Network | Reached by the UE through |
|---|---|---|---|
| `ue_app` | centraloffice, CPU 14 (`UE_APP_CPU`), `UE_APP_CPUS` 1.0 | `ue_0`'s namespace (`oaitun_ue1*`) | (local) |
| `app_co` | centraloffice, CPU 15 (`CO_APP_CPU`) | `ext_dn_co`'s namespace | eMBB, `192.168.72.135:5555`, `--dev oaitun_ue1` |
| `app_e` | edge, CPU 16 (`EDGE_APP_CPU`) | `ext_dn_e`'s namespace | URLLC, `192.168.82.135:5555`, `--dev oaitun_ue1p2` |

- **How they start.** The deploy scripts start them by name: `app_co` with `ext_dn_co`, `app_e` with `ext_dn_e`, and `ue_app` after `ue_0`. Each one shares a namespace that is created again whenever its owner is, so each is recreated every time.
- **Why the profile.** A plain `up` leaves them out, so a failed image build cannot stop a deploy.
- **First deploy.** The image is built then, which takes a few minutes. You can build it ahead with `bash testbed.sh app-build`.
- **Code updates.** The code is mounted from the repo (`./app:/app`), so `git pull` and a recreate (or redeploy) are enough to update it.
- **Where the edge placement is really near.** Only when the UE is served by `cuup_e` (3586). With `cuup_co`, the URLLC traffic goes edge → centraloffice → edge. `offload-smoke` records which CU-UP serves the UE, and the Study A driver will relocate the UE to match the placement.

## The task

| kind | work | cost on the testbed |
|---|---|---|
| `sha` | `--work` MiB hashed (SHA-256, C), plus the payload | calibrate: `ms_per_unit` |
| `matmul` | `--work` N: N×N float32 product, 1 BLAS thread | |
| `yolo` | the payload is a JPEG frame: decode, letterbox, YOLOX (`--model yolox_nano`, `yolox_tiny` or `yolox_s`; 1 thread), decode + NMS | in the workspace: nano 20 ms, tiny 53 ms, s 190 ms |

- All of them run on a single thread, so the container's one CPU (its cpuset and quota) sets the speed.
- The models are YOLOX (Megvii, Apache-2.0), loaded when the server starts and therefore not timed. Their weights are real app state for the migration study: nano 3.7 MB, tiny 20 MB, s 36 MB.

## What is measured, per task (CSV)

Each row records:
- `t_total`: submit → reply, on the client's clock;
- the server's own `t_queue`, `t_compute`, `t_server` (received → sent) and `cpu_srv` (thread CPU time of the task);
- `t_net = t_total - t_server` (radio, core network and payload transfer, both ways);
- `cpu_client`, `retries`, `result`.

No clock synchronisation is needed. Tasks are idempotent: after a timeout or a broken connection, the client reconnects and sends the same task again, until `--give-up` seconds (30) have passed. A frozen or moving server therefore costs time, not tasks.

## The UE's speed

The plan's "1 core at 1.2 GHz" cannot be set as a frequency for CPU 14 alone. Its hyperthread sibling is CPU 0 (housekeeping, governor `performance`), and a physical core runs at the highest frequency either of its two threads asks for. Capping CPU 0 as well would slow the UPF and the CU-UP.

So the UE's speed is set by a CPU quota instead:
- `--cpus 0.63` ≈ 1.2/1.9 of the core;
- `docker update --cpus X ue_app` changes it at run time.

The two differ in one way: a quota makes the task run in bursts within each 100 ms period, whereas a slower clock would stretch it evenly. Over a task of ≥ 50 ms the averages are the same. The Study A driver sets the quota per configuration and reads `nr_throttled` from the cgroup.

## Study A driver

```bash
bash testbed.sh --detach offload                  # preset oat: 29 configurations x 3 repetitions, 50 tasks each (~1 h)
bash testbed.sh offload --preset quick --reps 1   # 6 configurations, 10 tasks each: a check of the whole chain (~5 min)
bash testbed.sh --detach offload --only co        # only the centraloffice configurations (to complete a study)
```

The driver is `study-a.sh`, sourced by `testbed-ctl.sh offload`. Options: `--n` tasks per run, `--reps`, `--seed`, `--only co,edge,ue`. Results go to `../results/data/offload_studyA_<date>/`. To analyse everything there is: `python3 ../results/offload_results.py`. It takes every finished `oat` study in `results/data` (quick checks only with `--with-quick`), pools them, and writes `results/data/studyA_combined`. Or give study folders: `python3 ../results/offload_results.py STUDY1 STUDY2 --out DIR`.

Only one experiment or deploy runs at a time: `testbed-ctl.sh` takes a lock (`logs/.testbed-ctl.lock`), and a second `offload`, `campaign`, `run` or `up` started meanwhile stops at once and says what is running.

**Further presets** (to run after `oat`; the analysis pools them):
- `grid`: centraloffice × work 2.4 / 24 / 240 MiB × distance 0 / 2 / 5 / 10 / 20 / 50 ms (18). The edge and the UE do not depend on the distance; their `oat` runs are the reference.
- `cross`: the offloading crossover (21). UE at work 6 / 12 / 48 MiB; edge and centraloffice at work 6 / 12 / 48 MiB with 1 kB and 100 kB, and payload 10 / 30 / 300 kB at 24 MiB.
- `cont`: server contention (8). Edge and centraloffice, sha default and YOLOX-tiny, with 1 and 2 busy-loop containers (`sa_hog_1`, `sa_hog_2`) on the server's CPU, one loop each. The kernel shares a CPU between cgroups by weight, not by process count: the first `cont` run on 14 Dec put both loops in one container, and 2 then cost the same as 1. The server's own cgroup counters stay its own. The energy columns are left empty for these runs, because RAPL counts the loops too.
- Presets can be combined: `--preset oat,cross --only ue`.
- `extra`: the three together (47 configurations, about 1.5 h with 3 repetitions).

Since 14 Dec, the UE's CPU budget is written to the cgroup's `cpu.max` with a 10 ms period. With docker's 100 ms period, a task needing less CPU than the period's budget (63 ms at 0.63) could run at full speed: 6 MiB took 24 ms, as on a full core. Older local runs are left out once 10 ms runs exist. Since 14 Dec, 0 ms is netem with no delay rather than netem off, because the qdisc alone adds 4–5 ms. Earlier 0 ms runs are left out once runs with the qdisc exist.

The analysis also writes `crossover.csv`:
- the work at which offloading starts to pay, per server and payload;
- the payload at which it stops paying;
- the centraloffice's time against distance, as a slope;
- the distance at which the centraloffice stops beating local or the edge.

`summary.md` gets a UE energy section in 3GPP TR 38.840 relative units: uplink (250 at 0 dBm, 700 at 23 dBm) for the payload, PDCCH monitoring (100) for the rest of an offloaded task, plus the UE's measured cycles. Totals in mJ only with `--unit-mw` and `--nj-per-cycle`, taken from a cited source.

**Configurations (preset `oat`).** One factor at a time around the default: sha, 24 MiB (~100 ms on a full core), 100 kB payload, UE quota 0.63, 5 ms distance.
- **work** 2.4 / 24 / 240 MiB and **payload** 1 kB / 100 kB / 1 MB, on every placement;
- **UE quota** 0.32 / 0.63 / 1.0, on the UE placement only;
- **distance** 0 / 2 / 5 / 10 ms, on the centraloffice placement only;
- **YOLOX** nano / tiny / s on a 640x480 frame, on every placement.

**Per run.**
- **The UE's CU-UP matches the placement:** `cuup_co` for co, `cuup_e` for edge. The relocation is first the CU-CP's telnet command `rrc cuup_reloc <ue> <cuup_id>` (to `192.168.71.140:9090` from the core; the same CU-CP function the trigger xApp's RC CONTROL calls, without the RIC). If the UE has not moved within 30 s, reloc-ctl's trigger xApp tries, which waits for a DU KPM report. If the KPM path is stuck, the rest of that placement's block is skipped, and the next block tries again. Runs are grouped by placement, in random order, with the configurations shuffled within each group.
- **Settings:** the netem distance on both hosts, and the UE quota (`docker update --cpus`).
- **Measured:** `measure.sh` records, on the centraloffice and the edge, RAPL and host CPU at 10 Hz, perf cycles per container, and the cgroup `cpu.stat` of `ue_app` and the server. Before each batch there are 3 s of idle baseline.
- **The batch:** 3 warm-up tasks, then N tasks.

**At the end.** netem is switched off and `ue_app` goes back to its quota. Then `../results/offload_results.py` writes `plots/`:
- `runs.csv` and `configs.csv`;
- `summary.md`;
- figures: time against work, payload, UE quota and distance; YOLOX per model; and where the time goes at the default.

**Runs left out of the table and figures** (`runs.csv` keeps them with `valid=0` and the reason; `summary.md` lists them):
- **failed / retried:** more than 10% of the tasks failed or needed a reconnection;
- **cu-up:** co or edge served by the other placement's CU-UP;
- **concurrent:** the batch overlaps a batch of another study; all `offload_studyA_*` folders alongside are checked;
- **queue:** median server queue above 5 ms, meaning another client was using the server;
- **outlier:** median more than x1.5 off the other repetitions (with 3 or more runs).

Retried tasks are left out of the task times. Energy per task stays empty for batches shorter than 2 s. Options: `--exclude '<study>/<run glob>'` to drop runs by hand, `--keep-all` to turn the checks off.

After that comes `DONE`, and `testbed.sh` copies the folder to the PC. A Ctrl-C cleans up: netem off, quota back, samplers stopped. With `--detach`, closing the terminal does not stop the study.
