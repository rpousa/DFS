# offload_dfsa

Compute offloading and service-stack placement on the USRP testbed, ending in the DFSA xApp. The plan, with the reasoning behind each step, is in `../docs/offload-app-and-dfsa-xapp-plan.md`.

We work one step at a time; each step has an exit test before the next one starts. Results go to `../results/data/` like every other result, and the analysis lives in `../results/`.

| Step | Folder | What | Status |
|---|---|---|---|
| 0 | `step0_checks/` | what the hosts offer: CPU map and free cores, frequency control, RAPL, perf per container, netem, CRIU, uplink per slice | **done** 10 Dec (results below) |
| 0b | `step0b_upf_criu/` | CRIU of `upf_co`: (1) dump while it keeps running; (2) dump + restore in a holder layout, PFCP still up, traffic still forwarded | (1) **done** 10 Dec: dump OK with `file-locks` (0.44 s, 4 MB, UPF unharmed). (2) next |
| 1 | `app/` | `offload-bench` server and client, three placements (UE, edge, centraloffice), Study A | |
| 2 | `stack/` | stack network; handover (idle instances) vs migration (CRIU of CU-UP + UPF + app), Study B | |
| 3 | `xapp/` | DFSA xApp: shadow mode, replay, closed loop; Study C | |

## Step 0: host checks

On the core, from `DFS`:

```bash
git pull
bash offload_dfsa/step0_checks/run-checks.sh            # core, centraloffice, edge
bash offload_dfsa/step0_checks/run-checks.sh --uplink   # + UE uplink per slice (UE attached)
```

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

**Still to decide:** which cores the apps get. Proposed: centraloffice `ue_app` on 14 and `app_co` on 15; on the edge, two DU cores on which the DU's threads do not run, read from the container section of `edge.txt`.

## Step 0b(1): can CRIU dump the UPF?

On the **centraloffice**, from `DFS`, with the UE attached:

```bash
git pull
bash offload_dfsa/step0b_upf_criu/upf-dump-test.sh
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

The edge still needs the same line, since it receives migrations.

Progress is tracked step by step in the guide page "Offloading and DFSA xApp: step guide" (claude.ai artifact).
