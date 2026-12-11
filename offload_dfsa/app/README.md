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
