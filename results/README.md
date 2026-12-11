# results

Everything about the testbed's results: the data, and the code that analyses, plots and fetches them. The experiments themselves stay where they belong and write here:
- `testbed-ctl.sh`, `cr-test.sh`, `cr-migrate.sh`, `slice_stress*.sh` in [`../distributed_deployment_usrp`](../distributed_deployment_usrp/README.md);
- the offloading steps in [`../offload_dfsa`](../offload_dfsa/README.md).

```
results/
  cuup_results.py     analysis, summary tables and comparison plots (any host or PC)
  offload_results.py  offload_dfsa Study A: per-run and per-configuration tables, figures
  fetch-results.sh    PC: copy saved campaigns from the centraloffice into data/
  data/               the results (not in git), same layout on the centraloffice and on the PC
    campaign_<date>/          testbed-ctl.sh campaign or run
      NN_<mode>/              one run: meta.json, exp/, ping_*.txt, samplers/, core/, run.json
      campaign.csv  campaign.json  DONE  plots/
    cr_*/  mig_*/  runs.csv   stand-alone cr-test.sh / cr-migrate.sh runs
    slice_stress/             slice_stress*.sh logs
    offload_checks_<date>/    offload_dfsa step 0: host inventories (core.txt, co.txt, edge.txt, uplink.txt)
    upf_dump_<date>/          offload_dfsa step 0b: CRIU dump test of the UPF
```

## cuup_results.py

It compares the two ways of moving a running CU-UP's traffic:

- **E1 relocation ("handover")**: the CU-CP moves the UE's bearers to another, already running CU-UP (`reloc`).
- **Container migration with CRIU**: checkpoint/restore of the CU-UP container on the same host (`cr`), or across hosts, centraloffice → edge (`mig`) and back (`back`).

```bash
python3 cuup_results.py plot data/campaign_20261208_154345          # figures + tables in <campaign>/plots
python3 cuup_results.py plot data --out comparison --formats png pdf --merge-directions   # everything
python3 cuup_results.py summary data                                 # table only
python3 cuup_results.py analyze data/campaign_X/03_cr --csv data/campaign_X/campaign.csv  # testbed-ctl.sh does this
```

Options of `plot` / `summary`: `--modes reloc cr mig back`, `--merge-directions`, `--out DIR`, `--formats png pdf svg`, `--dpi N`, `-v`. Folders are searched recursively.

Requirements: Python 3.8+; `matplotlib` for `plot` only (`pip install matplotlib`, `sudo apt install python3-matplotlib`, or Anaconda on Windows).

### Output of `plot`

| File | What it shows |
|---|---|
| `00_overview` | one page: eMBB gap, duration (frozen time or relocation procedure), extra energy, E1 packets |
| `01_interruption` | longest ping gap and lost pings per mode and slice (eMBB, URLLC, mIoT); dashed: the radio's own worst gap before the event |
| `02_gap_ecdf` | distribution of the eMBB gap over the runs |
| `03_gap_vs_duration` | gap against the mechanism's duration; on the diagonal = the interruption is the procedure itself |
| `04_timeline` | every ping reply around the event (median run of each mode), frozen window shaded |
| `05_steps` | hold, checkpoint, copy, redirect, restore, resume against the relocation procedure |
| `06_power` | package + DRAM power of core, centraloffice and edge around the event, mean per mode |
| `07_energy` | extra energy over each host's baseline in the interruption window |
| `08_cpu` | host CPU busy in the window |
| `09_network` | LAN bytes during the whole procedure (the checkpoint copy) |
| `10_signalling` | E1, F1, NG, E2 SCTP packets captured on the core |
| `11_rtt_p99` | RTT 99th percentile per slice |
| `12_load` | throughput of the optional iperf3 load around the event |
| `summary.md` | mean ± sd (n) per mode for every metric |
| `summary.csv` | n, mean, sd, median, bootstrap 95% CI of the median, min, max |
| `runs.csv` | every run's metrics (one row per run) |

Figures without data (energy for stand-alone runs, load without `--load`) are left out. Skipped and listed: folders ending in `_failed`, and runs without `times.env` (made before 7 Dec 2026).

Times: ping timestamps, `times.env` and the event are on the centraloffice clock. Samplers are on their own host's clock and are shifted by the offsets measured per run (`meta.json`). The relocation's "complete" comes from the core.

## fetch-results.sh (PC)

Copies the campaigns that `testbed-ctl.sh` has marked saved (`DONE`) from the centraloffice into `data/`, through the core, and the offload_dfsa step results (`offload_checks_*`, `upf_dump_*`) the same way. It works in the MobaXterm shell, Linux, WSL or Git Bash.

```bash
bash fetch-results.sh --setup            # once: this PC's key on the core
bash fetch-results.sh                    # copy what is new
bash fetch-results.sh --wait | --list | --name campaign_X --force
```

It reads `../offload_dfsa/testbed-hosts.env` (or `../distributed_deployment_usrp/` when there is no `offload_dfsa`) and, for this PC only, `testbed-hosts.local.env` there (`PC_CORE_HOST=`). `--hosts DIR` points elsewhere.
