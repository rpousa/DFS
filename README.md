# DFS
Dynamic Functional Split OAI experimentation

Please clone OAI_EWOC repo for congruency of testing (it should have the corresponding Flexric_EWOC submodule)

## What is in this repository

| Folder | What |
|---|---|
| [`distributed_deployment_usrp/`](distributed_deployment_usrp/README.md) | **The USRP testbed as it was until 10 Dec 2026** (kept unchanged; `offload_dfsa/` now deploys it). 5G core, CU-CP and FlexRIC on the core; CU-UP, UPF and the UE on the centraloffice; CU-UP, UPF and the DU on the edge; two N310 USRPs for the radio. It also holds the deploy scripts, the automation and the CU-UP relocation and container-migration experiments. |
| [`offload_dfsa/`](offload_dfsa/README.md) | **Current work, step by step, and the current testbed deployment:** compute offloading (UE vs edge vs centraloffice), moving the service stack (handover vs container migration), and the DFSA xApp. It holds a copy of `distributed_deployment_usrp` with the CPU sets for the offloading apps ([`README_DEPLOY.md`](offload_dfsa/README_DEPLOY.md)). |
| [`results/`](results/README.md) | All results (`results/data/`, not in git) and the code that analyses, plots and fetches them. |
| [`docs/`](docs/README.md) | Plans and design notes. |
| `distributed_deployment/` | The earlier three-machine deployment with the simulated radio (vrtsim) instead of USRPs. |
| [`docker_compose/`](docker_compose/README.md) | Single-host emulation of the whole network. |
| `dockerfiles/` | Dockerfiles of the images (`*:comnetsemu`) and their volumes. |
| [`USRPs/`](USRPs/README.md) | Resources for USRP connectivity (SFP interface setup, device-specific files). |
| `ONOS_REST_Tests/` | ONOS REST tests and the xApp helper scripts used with them. |
| `adapt_docker_images.sh`, `make_usrp_dir.py` | Helpers: adapting the Docker images; `make_usrp_dir.py` created `distributed_deployment_usrp` from `distributed_deployment`. |

## How we work

- **Edit on your PC, test on the machines.** Change files on the PC and commit and push from there. Then run `git pull` on the core, centraloffice and edge. Never commit from the test machines.
- **Files that differ per machine are not in git:**
  - `offload_dfsa/testbed.env` (radio, USRP and CPU settings; the deploy scripts create it from `testbed.env.example` if it is missing; `distributed_deployment_usrp/` has its own);
  - `offload_dfsa/testbed-hosts.local.env` (how your PC reaches the core);
  - `results/data/`.

## Quick start (USRP testbed)

From your PC (MobaXterm "Shell" tab, or any bash), in `offload_dfsa/`:

```bash
bash ../results/fetch-results.sh --setup        # once: this PC's key on the core
bash testbed.sh up --fresh                       # deploy core -> centraloffice -> edge -> UE
bash testbed.sh status
bash testbed.sh campaign -n 3                    # relocation vs checkpoint/restore vs migration, measured
bash testbed.sh checks                           # offload_dfsa step 0: CPU map and the other host checks
python ../results/cuup_results.py plot ../results/data      # figures and tables
```

The details are in [`offload_dfsa/README_DEPLOY.md`](offload_dfsa/README_DEPLOY.md) and [`results/README.md`](results/README.md). Switching from `distributed_deployment_usrp/`: [`offload_dfsa/README.md`](offload_dfsa/README.md#switching-the-testbed-to-this-folder).
