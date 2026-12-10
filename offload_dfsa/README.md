# offload_dfsa

Compute offloading and service-stack placement on the USRP testbed, ending in the DFSA xApp. The plan, with the reasoning behind each step, is in `../docs/offload-app-and-dfsa-xapp-plan.md`.

We work one step at a time; each step has an exit test before the next one starts. Results go to `../results/data/` like every other result, and the analysis lives in `../results/`.

| Step | Folder | What | Status |
|---|---|---|---|
| 0 | `step0_checks/` | what the hosts offer: CPU map and free cores, frequency control, RAPL, perf per container, netem, CRIU, uplink per slice | ready to run |
| 0b | `step0b_upf_criu/` | CRIU of `upf_co`: (1) dump while it keeps running; (2) dump + restore in a holder layout, PFCP still up, traffic still forwarded | (1) ready to run, (2) after (1) |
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

**Exit test:** the dump works (with or without `tcp-established`) and the UPF keeps forwarding. Then step 0b(2), restore, which needs `upf_co` in the holder layout like `cuup_co_net`.
