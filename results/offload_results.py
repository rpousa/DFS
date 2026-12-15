#!/usr/bin/env python3
"""offload_results.py - analysis of offload_dfsa Study A (static placement).

    python3 offload_results.py                      # every full study in results/data, pooled,
                                                    # into results/data/studyA_combined
    python3 offload_results.py results/data/offload_studyA_<date> [more study folders] [--out DIR] [--no-plots]

With no study folder (or a data folder holding offload_studyA_* folders), every finished
study there (DONE written) is taken, except the preset-quick checks (--with-quick adds them).

Reads every run folder (NNN_<placement>_<kind>[_model]/) written by app/study-a.sh:
    meta.env       configuration, serving CU-UP, netem, clock offsets, batch start/end
    tasks.csv      one line per task (offload_bench.py): t_total, t_net, t_compute, t_queue...
    co/, edge/     measure.sh: sampler.csv (RAPL, host CPU), perf.txt (cycles per container
                   cgroup), cpustat_<container>_{before,after}.txt
Several study folders are pooled (e.g. a study and a later --only run that completes it).
Writes to OUT (default <first study>/plots):
    runs.csv       one line per run: task-time statistics, CPU time and cycles per task
                   (UE app and the serving app, from cgroup cpu.stat and perf), UE quota
                   throttling, extra host energy per task above the idle baseline
    configs.csv    one line per configuration, all repetitions pooled (task times) or
                   their median (per-run figures)
    summary.md     the configurations as a table, the crossovers and break-even distances,
                   the UE energy model, the runs left out
    crossover.csv  work at which offloading starts to pay (per server and payload), payload
                   at which it stops paying (default work), centraloffice time against
                   distance (slope) and the distance at which it stops beating local / the edge
    figures        01-03 t_total against work, payload, UE CPU quota; 04 against distance,
                   one panel per work level; 05 YOLOX per model; 06 where the time goes at the
                   default; 07 the work crossover per payload; 08 server contention
UE energy model: 3GPP TR 38.840 relative power units for the radio (uplink for the payload,
PDCCH monitoring for the rest of an offloaded task) and the UE's measured CPU cycles; totals
in mJ only with --unit-mw and --nj-per-cycle (no defaults: they need a cited source).
Task-time statistics leave out the warm-up tasks; per-task CPU, cycles and energy divide the
whole batch (warm-up included) by its number of tasks, since the counters cover the batch.

Runs whose numbers would not mean what the table says are left out of configs.csv, the
summary and the figures (runs.csv keeps them, with valid=0 and the reason; summary.md lists
them). A run is left out when:
    failed       more than 10% of its tasks failed, or none succeeded
    retried      more than 10% of its tasks needed a reconnection (their time includes it)
    cu-up        co or edge served by the other placement's CU-UP (3585 co, 3586 edge),
                 so the path is not the one the placement stands for
    concurrent   its batch overlaps a batch of another study (two studies on the testbed at
                 once share the UE, its CPU and the servers); every offload_studyA_* folder
                 next to the given ones is checked, not only those given
    queue        tasks waited at the server (median queue > 5 ms) with no contention set:
                 another client used it
    netem-off    0 ms without the netem qdisc, when runs with it exist
    ue-period    a local (UE) run with the 100 ms quota period, when 10 ms runs exist
    contention   N > 1 busy loops in one container (one competing cgroup, so really N = 1)
    outlier      its median task time is off by more than x1.5 from the median of the other
                 repetitions of its configuration (needs 3 or more runs)
Within a valid run, tasks that needed a retry are left out of the task-time statistics.
Energy per task is left empty when the batch is shorter than 2 s (10 Hz RAPL samples over a
shorter batch are mostly noise) or the 3 s baseline is missing.
--keep-all turns all of this off; --exclude PATTERN leaves out runs by name (glob on
<study>/<run>, repeatable), e.g. --exclude '*_165856/020_*'.
"""
import fnmatch
import argparse
import csv
import math
import statistics as st
import sys
from collections import defaultdict
from pathlib import Path

DEFAULT = {"kind": "sha", "work": 24.0, "payload": 100000, "ue_cpus": 0.63, "netem_ms": 5.0, "contention": 0.0}
PLACEMENTS = ("ue", "edge", "co")
LABEL = {"ue": "UE (local)", "edge": "edge (URLLC)", "co": "centraloffice (eMBB)"}
COLOR = {"ue": "#2a6f97", "edge": "#2a9d8f", "co": "#e76f51"}


# ----------------------------------------------------------------------------- reading
def read_env(path):
    d = {}
    try:
        for line in path.read_text().splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                d[k.strip()] = v.strip()
    except OSError:
        pass
    return d


def fnum(v, default=math.nan):
    try:
        return float(v)
    except (TypeError, ValueError):
        return default


def q(vals, p):
    vals = sorted(v for v in vals if not math.isnan(v))
    if not vals:
        return math.nan
    k = (len(vals) - 1) * p
    lo, hi = math.floor(k), math.ceil(k)
    return vals[lo] + (vals[hi] - vals[lo]) * (k - lo)


def cpustat(path):
    d = {}
    try:
        for line in path.read_text().splitlines():
            k, v = line.split()
            d[k] = float(v)
    except (OSError, ValueError):
        pass
    return d


def cpustat_delta(folder, ct):
    a, b = cpustat(folder / f"cpustat_{ct}_before.txt"), cpustat(folder / f"cpustat_{ct}_after.txt")
    if not a or not b:
        return {}
    return {k: b[k] - a.get(k, 0.0) for k in b}


def perf_counts(folder):
    """{container: {event: count}} from perf stat -x, --for-each-cgroup"""
    ids = {}
    for line in (folder / "containers.txt").read_text().splitlines() if (folder / "containers.txt").exists() else []:
        parts = line.split()
        if len(parts) == 2:
            ids[parts[1]] = parts[0]
    out = defaultdict(dict)
    p = folder / "perf.txt"
    if not p.exists():
        return out
    for line in p.read_text().splitlines():
        f = line.split(",")
        if len(f) < 4 or line.startswith("#"):
            continue
        val, event, cg = f[0], f[2], f[3]
        ct = next((name for cid, name in ids.items() if cid in cg), None)
        if ct and val.replace(".", "", 1).isdigit():
            out[ct][event.split(":")[0]] = float(val)
    return out


def sampler(path):
    """(times, package+dram energy in J) from metrics-sampler.sh, RAPL wrap-around undone"""
    if not path.exists():
        return [], []
    maxr = 0.0
    ts, es = [], []
    last, offset = None, 0.0
    with path.open() as f:
        for line in f:
            if line.startswith("#"):
                for tok in line.split():
                    if tok.startswith("max_range_uj="):
                        maxr = fnum(tok.split("=", 1)[1], 0.0)
                continue
            if line.startswith("t,"):
                continue
            c = line.strip().split(",")
            if len(c) < 3:
                continue
            t, pk, dr = fnum(c[0]), fnum(c[1]), fnum(c[2], 0.0)
            if math.isnan(t) or math.isnan(pk):
                continue
            e = pk + (0.0 if math.isnan(dr) else dr)
            if last is not None and e < last and maxr > 0:
                offset += maxr
            last = e
            ts.append(t)
            es.append((e + offset) / 1e6)
    return ts, es


def energy_at(ts, es, t):
    if not ts or t < ts[0] or t > ts[-1]:
        return math.nan
    for i in range(1, len(ts)):
        if ts[i] >= t:
            a = (t - ts[i - 1]) / max(ts[i] - ts[i - 1], 1e-9)
            return es[i - 1] + a * (es[i] - es[i - 1])
    return es[-1]


def extra_energy(folder, t0, t1):
    """(baseline W, batch W, extra J above the baseline over [t0, t1]) on this host's clock"""
    ts, es = sampler(folder / "sampler.csv")
    if len(ts) < 5 or math.isnan(t0) or math.isnan(t1):
        return math.nan, math.nan, math.nan
    b0 = ts[1]                                     # the first sample can be late
    b1 = t0 - 0.2
    if b1 - b0 < 1.0:
        return math.nan, math.nan, math.nan
    p_base = (energy_at(ts, es, b1) - energy_at(ts, es, b0)) / (b1 - b0)
    e_batch = energy_at(ts, es, t1) - energy_at(ts, es, t0)
    return p_base, e_batch / (t1 - t0), e_batch - p_base * (t1 - t0)


# ----------------------------------------------------------------------------- per run
def analyse_run(d):
    meta = read_env(d / "meta.env")
    tasks_path = d / "tasks.csv"
    if not meta or not tasks_path.exists():
        return None
    rows = list(csv.DictReader(tasks_path.open()))
    meas = [r for r in rows if r.get("warmup") == "0"]
    ok = [r for r in meas if r.get("ok") == "1"]
    clean = [r for r in ok if fnum(r.get("retries"), 0) == 0]        # a retry's time includes the reconnection
    col = lambda k: [fnum(r.get(k)) for r in clean]
    tot, net, comp, que = col("t_total"), col("t_net"), col("t_compute"), col("t_queue")
    n_all = max(len(rows), 1)
    pl = meta.get("placement", "")
    srv_ct = {"co": "app_co", "edge": "app_e"}.get(pl, "")
    srv_host = {"co": "co", "edge": "edge"}.get(pl, "")
    ue_cpu = cpustat_delta(d / "co", "ue_app")
    srv_cpu = cpustat_delta(d / srv_host, srv_ct) if srv_ct else {}
    perf_co, perf_edge = perf_counts(d / "co"), perf_counts(d / "edge")
    perf_srv = (perf_co if srv_host == "co" else perf_edge).get(srv_ct, {}) if srv_ct else {}
    t0, t1 = fnum(meta.get("t0")), fnum(meta.get("t1"))
    off_co, off_edge = fnum(meta.get("off_co"), 0.0), fnum(meta.get("off_edge"), 0.0)
    pb_co, pw_co, ex_co = extra_energy(d / "co", t0, t1)
    te0, te1 = t0 - off_co + off_edge, t1 - off_co + off_edge        # the edge's clock
    pb_e, pw_e, ex_e = extra_energy(d / "edge", te0, te1)
    if not (t1 - t0 >= MIN_BATCH_S):                                    # too short for 10 Hz RAPL
        ex_co = ex_e = math.nan
    if fnum(meta.get("contention"), 0.0) > 0:                          # RAPL would count the busy loops too
        ex_co = ex_e = math.nan
    r = {
        "run": d.name, "rep": meta.get("rep"), "placement": pl, "kind": meta.get("kind"),
        "work": fnum(meta.get("work")), "payload": fnum(meta.get("payload")), "model": meta.get("model"),
        "ue_cpus": fnum(meta.get("ue_cpus")), "netem_ms": fnum(meta.get("netem_ms")),
        "contention": fnum(meta.get("contention"), 0.0),
        # before 14 Dec 18:00: all busy loops in one container (one competing cgroup), and the
        # UE quota with docker's 100 ms period (short tasks could run unthrottled)
        "hog_containers": fnum(meta.get("hog_containers"), 1.0 if fnum(meta.get("contention"), 0.0) else 0.0),
        "ue_period_ms": fnum(meta.get("ue_cpu_period_us"), 100000.0) / 1000,
        # before 14 Dec the driver ran 0 ms as "netem off" (no qdisc), afterwards as netem with no delay
        "netem_qdisc": meta.get("netem_qdisc") or ("off" if fnum(meta.get("netem_ms")) == 0 else "on"),
        "serving_cuup": meta.get("serving_cuup"), "payload_b": fnum(ok[0]["payload_b"]) if ok else math.nan,
        "n": len(meas), "ok": len(ok), "retries": sum(int(fnum(r.get("retries"), 0)) for r in meas),
        "retried_tasks": sum(1 for r in meas if fnum(r.get("retries"), 0) > 0), "t0": t0, "t1": t1,
        "batch_s": t1 - t0, "valid": 1, "excluded_because": "",
        "t_total_med_ms": 1e3 * q(tot, .5), "t_total_p95_ms": 1e3 * q(tot, .95),
        "t_total_mean_ms": 1e3 * (st.mean(tot) if tot else math.nan),
        "t_net_med_ms": 1e3 * q(net, .5), "t_compute_med_ms": 1e3 * q(comp, .5), "t_queue_med_ms": 1e3 * q(que, .5),
        "ue_cpu_ms_per_task": ue_cpu.get("usage_usec", math.nan) / 1e3 / n_all,
        "ue_throttled_periods": ue_cpu.get("nr_throttled", math.nan),
        "ue_throttled_ms": ue_cpu.get("throttled_usec", math.nan) / 1e3,
        "srv_cpu_ms_per_task": srv_cpu.get("usage_usec", math.nan) / 1e3 / n_all if srv_ct else 0.0,
        "ue_mcycles_per_task": perf_co.get("ue_app", {}).get("cycles", math.nan) / 1e6 / n_all,
        "srv_mcycles_per_task": perf_srv.get("cycles", math.nan) / 1e6 / n_all if srv_ct else 0.0,
        "co_base_w": pb_co, "co_batch_w": pw_co, "co_extra_j_per_task": ex_co / n_all,
        "edge_base_w": pb_e, "edge_batch_w": pw_e, "edge_extra_j_per_task": ex_e / n_all,
        "_tot": tot, "_net": net, "_comp": comp, "_que": que,
    }
    return r


CFG_KEYS = ("placement", "kind", "work", "payload", "model", "ue_cpus", "netem_ms", "contention")
RUN_COLS = ["run", "valid", "excluded_because", "rep", "placement", "kind", "work", "payload", "model", "ue_cpus", "netem_ms",
            "contention", "netem_qdisc", "serving_cuup",
            "payload_b", "n", "ok", "retries", "t_total_med_ms", "t_total_p95_ms", "t_total_mean_ms", "t_net_med_ms",
            "t_compute_med_ms", "t_queue_med_ms", "ue_cpu_ms_per_task", "ue_throttled_periods", "ue_throttled_ms",
            "srv_cpu_ms_per_task", "ue_mcycles_per_task", "srv_mcycles_per_task", "co_base_w", "co_batch_w",
            "co_extra_j_per_task", "edge_base_w", "edge_batch_w", "edge_extra_j_per_task", "retried_tasks", "batch_s"]

MIN_BATCH_S = 2.0
SERVING = {"co": "3585", "edge": "3586"}


def batch_windows(study):
    """[(t0, t1, run)] of every run of a study folder, from meta.env only"""
    out = []
    for d in sorted(study.iterdir()) if study.is_dir() else ():
        if d.is_dir() and d.name[:3].isdigit():
            m = read_env(d / "meta.env")
            t0, t1 = fnum(m.get("t0")), fnum(m.get("t1"))
            if not (math.isnan(t0) or math.isnan(t1)):
                out.append((t0, t1, "%s/%s" % (study.name, d.name)))
    return out


def validate(runs, studies, excludes=()):
    """mark the runs whose numbers would not mean what the table says (see the docstring)"""
    def bad(r, why):
        r["valid"] = 0
        r["excluded_because"] = (r["excluded_because"] + "; " if r["excluded_because"] else "") + why

    others = {}
    for st_ in studies:                      # every study folder next to the given ones
        for sib in sorted(st_.parent.glob("offload_studyA_*")):
            if sib.resolve() != st_.resolve():
                others.setdefault(sib.name, batch_windows(sib))
    for r in runs:
        name = r["_id"]
        if any(fnmatch.fnmatch(name, pat) for pat in excludes):
            bad(r, "excluded by --exclude")
        if r["ok"] == 0 or r["ok"] < 0.9 * r["n"]:
            bad(r, "failed: %d of %d tasks" % (r["n"] - r["ok"], r["n"]))
        if r["retried_tasks"] > 0.1 * max(r["n"], 1):
            bad(r, "retried: %d of %d tasks reconnected" % (r["retried_tasks"], r["n"]))
        want = SERVING.get(r["placement"])
        if want and str(r["serving_cuup"]) not in (want, "", "None"):
            bad(r, "cu-up: served by %s, placement needs %s" % (r["serving_cuup"], want))
        if r["t_queue_med_ms"] > 5 and not r["contention"]:
            bad(r, "queue: median %.0f ms at the server (another client)" % r["t_queue_med_ms"])
        if not (math.isnan(r["t0"]) or math.isnan(r["t1"])):
            hits = [w[2] for sname, ws in others.items() if not name.startswith(sname + "/")
                    for w in ws if w[0] < r["t1"] and r["t0"] < w[1]]
            if hits:
                bad(r, "concurrent: overlaps %s" % ", ".join(hits[:2]))
    groups = defaultdict(list)
    for r in runs:
        if r["valid"]:
            groups[tuple(r[k] for k in CFG_KEYS)].append(r)
    for rs in groups.values():                   # 0 ms with and without the qdisc: keep "with"
        if any(r["netem_qdisc"] == "on" for r in rs):
            for r in rs:
                if r["netem_qdisc"] == "off" and r["placement"] != "ue":
                    bad(r, "netem-off: 0 ms without the netem qdisc (~4-5 ms less); runs with it exist")
        if any(r["placement"] == "ue" and r["ue_period_ms"] < 100 for r in rs):    # local runs: 10 ms quota period
            for r in rs:
                if r["placement"] == "ue" and r["ue_period_ms"] >= 100:
                    bad(r, "ue-period: UE quota with a 100 ms period; runs with 10 ms exist")
    for r in runs:
        if r["valid"] and r["contention"] > 1 and r["hog_containers"] < r["contention"]:
            bad(r, "contention: %d loops in one container compete as one cgroup (= contention 1)" % r["contention"])
    groups = defaultdict(list)
    for r in runs:
        if r["valid"]:
            groups[tuple(r[k] for k in CFG_KEYS)].append(r)
    for rs in groups.values():
        if len(rs) < 3:
            continue
        for r in rs:
            ref = q([o["t_total_med_ms"] for o in rs if o is not r], .5)
            v = r["t_total_med_ms"]
            if ref > 0 and v > 0 and max(v / ref, ref / v) > 1.5:
                bad(r, "outlier: median %.0f ms vs %.0f ms in the other repetitions" % (v, ref))
    return runs


def aggregate(runs):
    groups = defaultdict(list)
    for r in runs:
        groups[tuple(r[k] for k in CFG_KEYS)].append(r)
    out = []
    for key, rs in groups.items():
        c = dict(zip(CFG_KEYS, key))
        pool = lambda k: [v for r in rs for v in r[k]]
        tot, net, comp, que = pool("_tot"), pool("_net"), pool("_comp"), pool("_que")
        med = lambda k: q([r[k] for r in rs], .5)
        c.update({
            "runs": len(rs), "reps": ",".join(sorted({str(r["rep"]) for r in rs})), "tasks": len(tot), "failed": sum(r["n"] - r["ok"] for r in rs),
            "retries": sum(r["retries"] for r in rs), "payload_b": med("payload_b"),
            "t_total_med_ms": 1e3 * q(tot, .5), "t_total_p25_ms": 1e3 * q(tot, .25), "t_total_p75_ms": 1e3 * q(tot, .75),
            "t_total_p95_ms": 1e3 * q(tot, .95), "t_net_med_ms": 1e3 * q(net, .5),
            "t_compute_med_ms": 1e3 * q(comp, .5), "t_queue_med_ms": 1e3 * q(que, .5),
        })
        for k in ("ue_cpu_ms_per_task", "srv_cpu_ms_per_task", "ue_mcycles_per_task", "srv_mcycles_per_task",
                  "ue_throttled_ms", "co_extra_j_per_task", "edge_extra_j_per_task", "co_base_w", "edge_base_w"):
            c[k] = med(k)
        c["serving_cuup"] = ",".join(sorted({str(r["serving_cuup"]) for r in rs}))
        out.append(c)
    order = {p: i for i, p in enumerate(PLACEMENTS)}
    out.sort(key=lambda c: (c["kind"], c["model"] or "", order.get(c["placement"], 9), c["work"], c["payload"],
                            c["ue_cpus"], c["netem_ms"]))
    return out


def fmt(v, nd=1):
    if isinstance(v, float):
        return "" if math.isnan(v) else (("%." + str(nd) + "f") % v)
    return "" if v is None else str(v)


def write_csv(path, rows, cols):
    with path.open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(cols)
        for r in rows:
            w.writerow([fmt(r.get(c), 4) if isinstance(r.get(c), float) else r.get(c, "") for c in cols])


def write_md(path, study, cfgs, dropped=(), drv=(), energy_note=""):
    head = ["placement", "kind", "work MiB", "payload B", "model", "UE cpus", "netem ms", "contention", "tasks", "fail",
            "total ms (median)", "p95", "net", "compute", "queue", "UE CPU ms/task", "server CPU ms/task",
            "centraloffice extra J/task", "edge extra J/task", "CU-UP"]
    lines = ["# Study A: %s" % study, "",
             "Task times: all repetitions pooled (warm-up left out). Per-task CPU and energy: median over the "
             "repetitions. Extra energy: the host's RAPL package+DRAM energy during the batch above its idle "
             "baseline (3 s before), divided by the batch's tasks; the UE runs on the centraloffice host.", "",
             "| " + " | ".join(head) + " |", "|" + "---|" * len(head)]
    for c in cfgs:
        lines.append("| " + " | ".join([
            LABEL.get(c["placement"], c["placement"]), c["kind"], fmt(c["work"]), "%d" % c["payload"] if c["kind"] == "sha" else "",
            c["model"] if c["model"] not in ("-", None) else "", fmt(c["ue_cpus"], 2), fmt(c["netem_ms"], 0), fmt(c["contention"], 0),
            str(c["tasks"]), str(c["failed"]), fmt(c["t_total_med_ms"]), fmt(c["t_total_p95_ms"]), fmt(c["t_net_med_ms"]),
            fmt(c["t_compute_med_ms"]), fmt(c["t_queue_med_ms"]), fmt(c["ue_cpu_ms_per_task"]),
            fmt(c["srv_cpu_ms_per_task"]), fmt(c["co_extra_j_per_task"], 2), fmt(c["edge_extra_j_per_task"], 2),
            c["serving_cuup"]]) + " |")
    few = [cfg_name(c) + " (%d)" % c["runs"] for c in cfgs if c["runs"] < 3]
    lines += ["", "Valid runs per configuration: %d to %d. Fewer than 3: %s." % (
        min(c["runs"] for c in cfgs), max(c["runs"] for c in cfgs),
        "none" if not few else ", ".join(few) if len(few) <= 10 else "%d of %d configurations" % (len(few), len(cfgs)))]
    if drv:
        lines += ["", "## Crossovers and break-even distances", "",
                  "Interpolated between the measured levels (log scale for work and payload); medians of the task time.", "",
                  "| what | placement | payload B | value | unit | levels | note |", "|---|---|---|---|---|---|---|"]
        lines += ["| %s | %s | %s | %s | %s | %s | %s |" % (d["what"], d["placement"], fmt(d["payload_b"], 0),
                  "" if d["value"] is None else ("%d" % round(d["value"]) if d["unit"] == "bytes" else "%.3g" % d["value"]),
                  d["unit"], d["levels"], d["note"]) for d in drv]
    if energy_note:
        lines += ["", "## UE energy model (3GPP TR 38.840 units)", "", energy_note, "",
                  "| placement | kind | work MiB | payload B | model | UE Mcycles/task | UE CPU mJ | uplink s | radio units·s, no DRX (0 dBm) | radio units·s, C-DRX (0 dBm) | radio units·s, C-DRX (23 dBm) | break-even mW/unit, C-DRX (0 dBm) | break-even mW/unit, C-DRX (23 dBm) |"
                  + (" UE mJ, C-DRX (0 dBm) | UE mJ, C-DRX (23 dBm) |" if "ue_energy_mj" in cfgs[0] else ""),
                  "|---|---|---|---|---|---|---|---|---|---|---|---|---|" + ("---|---|" if "ue_energy_mj" in cfgs[0] else "")]
        for c in cfgs:
            if c["contention"] or not math.isclose(c["netem_ms"], DEFAULT["netem_ms"]) or not math.isclose(c["ue_cpus"], DEFAULT["ue_cpus"]):
                continue
            row = [LABEL.get(c["placement"], c["placement"]), c["kind"], fmt(c["work"]),
                   "%d" % c["payload"] if c["kind"] == "sha" else "", c["model"] if c["model"] not in ("-", None) else "",
                   fmt(c["ue_mcycles_per_task"]), fmt(c["ue_cpu_mj"]), fmt(c["ue_ul_s"], 3), fmt(c["ue_radio_units_s"]),
                   fmt(c["ue_radio_units_s_cdrx"]), fmt(c["ue_radio_units_s_cdrx_23dbm"]),
                   fmt(c["ue_breakeven_mw_per_unit_cdrx"], 2), fmt(c["ue_breakeven_mw_per_unit_cdrx_23dbm"], 2)]
            if "ue_energy_mj" in c:
                row += [fmt(c["ue_energy_mj"], 2), fmt(c["ue_energy_mj_23dbm"], 2)]
            lines.append("| " + " | ".join(row) + " |")
    if dropped:
        lines += ["", "## Runs left out (%d)" % len(dropped), "", "| run | reason |", "|---|---|"]
        lines += ["| %s | %s |" % (r["_id"], r["excluded_because"]) for r in dropped]
    path.write_text("\n".join(lines) + "\n")


def cfg_name(c):
    if c["kind"] == "yolo":
        return "%s %s" % (c["placement"], c["model"])
    return "%s sha %g MiB %d B UE %.2f %g ms%s" % (c["placement"], c["work"], c["payload"], c["ue_cpus"], c["netem_ms"],
                                                    " contention %d" % c["contention"] if c["contention"] else "")



# ----------------------------------------------------------------------------- derived results
# UE power model: 3GPP TR 38.840 V16.0.0 (2019-06), section 8.1.1, Table 18 (FR1) and Table 19,
# in relative power units (deep sleep = 1): PDCCH-only 100, uplink (PUSCH) 250 at 0 dBm and 700
# at 23 dBm, deep sleep 1 with 450 units x ms of transition energy (20 ms transition). The TR
# gives no watts: --unit-mw sets the mW of one unit, else the break-even is reported.
# C-DRX: the TR's reference for FTP-like traffic (section 8.2): cycle 160 ms, inactivity timer
# 100 ms, FR1 on-duration 8 ms.
TR_PDCCH, TR_UL_0DBM, TR_UL_23DBM = 100.0, 250.0, 700.0
TR_DEEP, TR_DEEP_TRANS_UMS = 1.0, 450.0
DRX_CYCLE_MS, DRX_INACT_MS, DRX_ON_MS = 160.0, 100.0, 8.0
# average power of a C-DRX cycle: on-duration in PDCCH monitoring, the rest in deep sleep
# (152 ms > its 20 ms transition), plus its transition energy once per cycle
TR_DRX_AVG = (DRX_ON_MS * TR_PDCCH + (DRX_CYCLE_MS - DRX_ON_MS) * TR_DEEP + TR_DEEP_TRANS_UMS) / DRX_CYCLE_MS


def radio_units_s(t_total_s, t_ul_s, ul_units, drx):
    """UE radio energy of one offloaded task, TR 38.840 units x s, above deep sleep.
    no DRX: uplink for the payload, PDCCH monitoring for the rest of the task.
    C-DRX (isolated task): uplink; PDCCH monitoring for up to the inactivity timer while
    waiting, then DRX cycles; after the result another inactivity timer of monitoring
    (the tail) before the UE sleeps again. Back-to-back tasks would share the tail."""
    wait = max(t_total_s - t_ul_s, 0.0)
    if not drx:
        return ul_units * t_ul_s + TR_PDCCH * wait
    ti = DRX_INACT_MS / 1e3
    return ul_units * t_ul_s + TR_PDCCH * min(wait, ti) + TR_DRX_AVG * max(wait - ti, 0.0) + TR_PDCCH * ti


def measured_nj_per_cycle(cfgs):
    """marginal energy per cycle measured on the hosts: the RAPL energy above the idle
    baseline per task against the perf cycles per task, fitted through 0 over the
    configurations without contention. ue: the UE container on the centraloffice (local
    runs); edge: app_e (edge runs); co: app_co + ue_app (centraloffice runs, same host)"""
    pts = {"ue": [], "edge": [], "co": []}
    for c in cfgs:
        if c["contention"]:
            continue
        if c["placement"] == "ue":
            pts["ue"].append((c["ue_mcycles_per_task"], c["co_extra_j_per_task"]))
        elif c["placement"] == "edge":
            pts["edge"].append((c["srv_mcycles_per_task"], c["edge_extra_j_per_task"]))
        elif c["placement"] == "co":
            pts["co"].append((c["srv_mcycles_per_task"] + c["ue_mcycles_per_task"], c["co_extra_j_per_task"]))
    out = {}
    for k, v in pts.items():
        v = [(x, y) for x, y in v if not (math.isnan(x) or math.isnan(y)) and x > 0]
        if len(v) >= 3:
            out[k] = 1000 * sum(x * y for x, y in v) / sum(x * x for x, y in v)    # J per Mcycle -> nJ per cycle
            out[k + "_n"] = len(v)
    return out


def ue_energy(cfgs, ul_mbps, unit_mw, nj_cycle):
    """per configuration: the UE's radio energy (TR 38.840 units x s) and, if both
    calibrations are given, the UE's total energy per task (mJ): CPU cycles + radio.
    Offloaded: uplink for payload / ul_mbps, PDCCH monitoring for the rest of the task.
    Local: the radio is not used (no extra radio energy)."""
    for c in cfgs:
        t = c["t_total_med_ms"] / 1e3
        if c["placement"] == "ue":
            t_ul = 0.0
            for k in ("", "_23dbm", "_cdrx", "_cdrx_23dbm"):
                c["ue_radio_units_s" + k] = 0.0
        else:
            bits = 8 * (c["payload_b"] if not math.isnan(c["payload_b"]) else 0)
            t_ul = min(bits / (ul_mbps * 1e6), t)
            c["ue_radio_units_s"] = radio_units_s(t, t_ul, TR_UL_0DBM, False)
            c["ue_radio_units_s_23dbm"] = radio_units_s(t, t_ul, TR_UL_23DBM, False)
            c["ue_radio_units_s_cdrx"] = radio_units_s(t, t_ul, TR_UL_0DBM, True)
            c["ue_radio_units_s_cdrx_23dbm"] = radio_units_s(t, t_ul, TR_UL_23DBM, True)
        c["ue_ul_s"] = t_ul
        c["ue_cpu_mj"] = c["ue_mcycles_per_task"] * nj_cycle if nj_cycle else math.nan     # Mcycles x nJ = mJ
        if unit_mw and nj_cycle:
            c["ue_energy_mj"] = c["ue_cpu_mj"] + c["ue_radio_units_s_cdrx"] * unit_mw
            c["ue_energy_mj_23dbm"] = c["ue_cpu_mj"] + c["ue_radio_units_s_cdrx_23dbm"] * unit_mw
    # without a watt value for the TR units: the largest mW per unit at which offloading
    # still saves the UE energy (the CPU energy it saves, over the radio units it spends)
    for c in cfgs:
        for k in ("", "_23dbm", "_cdrx", "_cdrx_23dbm"):
            c["ue_breakeven_mw_per_unit" + k] = math.nan
        if c["placement"] == "ue" or not nj_cycle:
            continue
        loc = _get(cfgs, placement="ue", kind=c["kind"], model=c["model"], contention=0.0, ue_cpus=c["ue_cpus"],
                   **({"work": c["work"], "payload": DEFAULT["payload"]} if c["kind"] == "sha" else {}))
        if not loc:
            continue
        saved = loc["ue_cpu_mj"] - c["ue_cpu_mj"]
        for k in ("", "_23dbm", "_cdrx", "_cdrx_23dbm"):
            u = c["ue_radio_units_s" + k]
            c["ue_breakeven_mw_per_unit" + k] = max(saved, 0.0) / u if u > 0 else math.nan


def _get(cfgs, **kw):
    for c in cfgs:
        if all((c[k] == v) if isinstance(v, str) else math.isclose(fnum(c[k]), v, rel_tol=1e-6) for k, v in kw.items()):
            return c
    return None


def _cross(xs, d, logx=True):
    """first x where d changes sign between neighbours (linear in log x), else None"""
    for (x0, d0), (x1, d1) in zip(zip(xs, d), list(zip(xs, d))[1:]):
        if d0 == 0:
            return x0
        if d0 * d1 < 0:
            f = d0 / (d0 - d1)
            if logx:
                return math.exp(math.log(x0) + f * (math.log(x1) - math.log(x0)))
            return x0 + f * (x1 - x0)
    return None


def derived(cfgs):
    """crossovers and break-even distances: rows for crossover.csv"""
    rows = []
    base = dict(ue_cpus=DEFAULT["ue_cpus"], contention=0.0, kind="sha")
    ue_w = {c["work"]: c["t_total_med_ms"] for c in cfgs if c["placement"] == "ue" and c["kind"] == "sha"
            and math.isclose(c["ue_cpus"], DEFAULT["ue_cpus"]) and math.isclose(c["payload"], DEFAULT["payload"])}
    # work at which offloading starts to pay, per server and payload (5 ms)
    for p in ("edge", "co"):
        for b in sorted({c["payload"] for c in cfgs if c["placement"] == p and c["kind"] == "sha"}):
            ws = sorted(w for w in ue_w if _get(cfgs, placement=p, work=w, payload=b, netem_ms=DEFAULT["netem_ms"], **base))
            if len(ws) < 2:
                continue
            d = [_get(cfgs, placement=p, work=w, payload=b, netem_ms=DEFAULT["netem_ms"], **base)["t_total_med_ms"] - ue_w[w] for w in ws]
            x = _cross(ws, d)
            rows.append({"what": "work crossover", "placement": p, "payload_b": b, "netem_ms": DEFAULT["netem_ms"],
                         "value": x, "unit": "MiB", "levels": " ".join("%g" % w for w in ws),
                         "note": ("offloading faster above it" if x else
                                  ("offloading faster at every level" if all(v < 0 for v in d) else "local faster at every level"))})
    # payload at which offloading stops paying, at the default work
    t_ue = ue_w.get(DEFAULT["work"])
    if t_ue:
        for p in ("edge", "co"):
            bs = sorted(c["payload"] for c in cfgs if c["placement"] == p and c["kind"] == "sha"
                        and is_default(c, "payload"))
            if len(bs) < 2:
                continue
            d = [_get(cfgs, placement=p, work=DEFAULT["work"], payload=b, netem_ms=DEFAULT["netem_ms"], **base)["t_total_med_ms"] - t_ue for b in bs]
            x = _cross(bs, d)
            rows.append({"what": "payload crossover", "placement": p, "payload_b": "", "netem_ms": DEFAULT["netem_ms"],
                         "value": x, "unit": "bytes", "levels": " ".join("%d" % b for b in bs),
                         "note": "offloading faster below it" if x else ("offloading faster at every level" if all(v < 0 for v in d)
                                                                         else "local faster at every level")})
    # how far the centraloffice can be: linear fit of its time against distance, per work
    for w in sorted({c["work"] for c in cfgs if c["placement"] == "co" and c["kind"] == "sha"}):
        pts = sorted((c["netem_ms"], c["t_total_med_ms"]) for c in cfgs if c["placement"] == "co" and c["kind"] == "sha"
                     and is_default(c, "netem_ms", "work") and math.isclose(c["work"], w))
        if len(pts) < 3:
            continue
        xs, ys = [x for x, _ in pts], [y for _, y in pts]
        mx, my = st.mean(xs), st.mean(ys)
        k = sum((x - mx) * (y - my) for x, y in pts) / sum((x - mx) ** 2 for x in xs)
        a0 = my - k * mx
        rows.append({"what": "distance slope", "placement": "co", "payload_b": DEFAULT["payload"], "netem_ms": "",
                     "value": k, "unit": "ms per ms one way", "levels": " ".join("%g" % x for x in xs),
                     "note": "work %g MiB; intercept %.1f ms" % (w, a0)})
        for ref in ("ue", "edge"):
            rc = (ue_w.get(w) and {"t_total_med_ms": ue_w[w]}) if ref == "ue" else \
                _get(cfgs, placement="edge", work=w, payload=DEFAULT["payload"], netem_ms=DEFAULT["netem_ms"], **base)
            if not rc or k <= 0:
                continue
            dstar = (rc["t_total_med_ms"] - a0) / k
            rows.append({"what": "co break-even vs " + ref, "placement": "co", "payload_b": DEFAULT["payload"], "netem_ms": "",
                         "value": dstar, "unit": "ms one way", "levels": " ".join("%g" % x for x in xs),
                         "note": "work %g MiB: the centraloffice is faster than %s below this distance%s" % (
                             w, "local" if ref == "ue" else "the edge", " (never: negative)" if dstar < 0 else "")})
    return rows


# ----------------------------------------------------------------------------- figures
def is_default(c, *free):
    for k, v in DEFAULT.items():
        if k in free:
            continue
        if k == "kind":
            if c["kind"] != v:
                return False
        elif not math.isclose(fnum(c[k]), v, rel_tol=1e-6):
            return False
    return True


def figures(cfgs, out):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    plt.rcParams.update({"axes.grid": True, "grid.alpha": .3, "axes.spines.top": False,
                         "axes.spines.right": False, "font.size": 9})
    files = []

    def save(fig, name):
        fig.savefig(out / f"{name}.png", dpi=150, bbox_inches="tight")
        plt.close(fig)
        files.append(name)

    def sweep(var, xlabel, name, logx=False, only=None, flat=(), logy=False):
        fig, ax = plt.subplots(figsize=(5.2, 3.4))
        drawn = False
        for p in PLACEMENTS:
            if only and p not in only:
                continue
            pts = sorted(((c[var], c) for c in cfgs if c["placement"] == p and c["kind"] == "sha" and is_default(c, var)),
                         key=lambda t: t[0])
            if len(pts) < 2:
                continue
            x = [v for v, _ in pts]
            y = [c["t_total_med_ms"] for _, c in pts]
            lo = [c["t_total_med_ms"] - c["t_total_p25_ms"] for _, c in pts]
            hi = [c["t_total_p75_ms"] - c["t_total_med_ms"] for _, c in pts]
            ax.errorbar(x, y, yerr=[lo, hi], marker="o", ms=4, capsize=2, color=COLOR[p], label=LABEL[p])
            drawn = True
        for p in flat:                              # placements that do not depend on var
            ref = [c for c in cfgs if c["placement"] == p and c["kind"] == "sha" and is_default(c)]
            if ref:
                v = ref[0]["t_total_med_ms"]
                ax.axhline(v, ls="--", lw=1, color=COLOR[p], label=LABEL[p] + " (default)")
                lo_, hi_ = ax.get_ylim()                 # axhline does not autoscale: keep it in view
                ax.set_ylim(min(lo_, v * 0.97), max(hi_, v * 1.03))
                drawn = True
        if not drawn:
            plt.close(fig)
            return
        if logx:
            ax.set_xscale("log")
        if logy:
            ax.set_yscale("log")
        ax.set_xlabel(xlabel)
        ax.set_ylabel("task time, median (ms)")
        ax.legend(fontsize=8)
        save(fig, name)

    sweep("work", "work per task (MiB hashed; 4 ms/MiB on a full core)", "01_time_vs_work", logx=True, logy=True)
    sweep("payload", "payload per task (bytes)", "02_time_vs_payload", logx=True, logy=True)
    sweep("ue_cpus", "UE CPU quota (cores; 0.63 = 1.2 of 1.9 GHz)", "03_time_vs_ue_cpu", only=("ue",), flat=("edge", "co"))
    works = sorted({c["work"] for c in cfgs if c["placement"] == "co" and c["kind"] == "sha"
                    and sum(1 for o in cfgs if o["placement"] == "co" and o["kind"] == "sha"
                            and is_default(o, "netem_ms", "work") and math.isclose(o["work"], c["work"])) >= 2})
    if works:
        fig, axs = plt.subplots(1, len(works), figsize=(4.0 * len(works), 3.3), squeeze=False)
        for ax, w in zip(axs[0], works):
            pts = sorted(((c["netem_ms"], c) for c in cfgs if c["placement"] == "co" and c["kind"] == "sha"
                          and is_default(c, "netem_ms", "work") and math.isclose(c["work"], w)), key=lambda t: t[0])
            ax.errorbar([x for x, _ in pts], [c["t_total_med_ms"] for _, c in pts],
                        yerr=[[c["t_total_med_ms"] - c["t_total_p25_ms"] for _, c in pts],
                              [c["t_total_p75_ms"] - c["t_total_med_ms"] for _, c in pts]],
                        marker="o", ms=4, capsize=2, color=COLOR["co"], label=LABEL["co"])
            for p in ("edge", "ue"):
                ref = next((c for c in cfgs if c["placement"] == p and c["kind"] == "sha" and is_default(c, "work")
                            and math.isclose(c["work"], w)), None)
                if ref:
                    v = ref["t_total_med_ms"]
                    ax.axhline(v, ls="--", lw=1, color=COLOR[p], label=LABEL[p])
                    lo_, hi_ = ax.get_ylim()
                    ax.set_ylim(min(lo_, v * 0.97), max(hi_, v * 1.03))
            ax.set_title("%g MiB" % w, fontsize=9)
            ax.set_xlabel("centraloffice distance (ms one way)")
        axs[0][0].set_ylabel("task time, median (ms)")
        axs[0][0].legend(fontsize=7)
        save(fig, "04_time_vs_distance")

    # 07: crossover in work, at each payload the servers were run with at more than 2 work levels
    pays = sorted({c["payload"] for c in cfgs if c["placement"] in ("edge", "co") and c["kind"] == "sha"
                   and sum(1 for o in cfgs if o["placement"] == c["placement"] and o["kind"] == "sha" and is_default(o, "work", "payload")
                           and math.isclose(o["payload"], c["payload"])) > 2})
    if pays:
        fig, axs = plt.subplots(1, len(pays), figsize=(4.2 * len(pays), 3.4), squeeze=False, sharey=True)
        for ax, b in zip(axs[0], pays):
            for p in PLACEMENTS:
                bb = DEFAULT["payload"] if p == "ue" else b          # local: the payload is not sent
                pts = sorted(((c["work"], c) for c in cfgs if c["placement"] == p and c["kind"] == "sha"
                              and is_default(c, "work", "payload") and math.isclose(c["payload"], bb)), key=lambda t: t[0])
                if len(pts) >= 2:
                    ax.plot([x for x, _ in pts], [c["t_total_med_ms"] for _, c in pts], marker="o", ms=4,
                            color=COLOR[p], label=LABEL[p])
            ax.set_xscale("log"); ax.set_yscale("log")
            ax.set_title("payload %s" % ("%g kB" % (b / 1e3) if b < 1e6 else "%g MB" % (b / 1e6)), fontsize=9)
            ax.set_xlabel("work per task (MiB)")
        axs[0][0].set_ylabel("task time, median (ms)")
        axs[0][0].legend(fontsize=7)
        save(fig, "07_crossover_work")

    # 08: server contention
    cc = [c for c in cfgs if c["placement"] in ("edge", "co") and (c["kind"] == "yolo" or is_default(c, "contention"))
          and math.isclose(c["ue_cpus"], DEFAULT["ue_cpus"]) and math.isclose(c["netem_ms"], DEFAULT["netem_ms"])]
    levels = sorted({c["contention"] for c in cc})
    if len(levels) > 1:
        groups = [(p, k, m) for p in ("edge", "co") for k, m in (("sha", "-"), ("yolo", "yolox_tiny"))]
        groups = [g for g in groups if any(c["placement"] == g[0] and c["kind"] == g[1] and (g[1] == "sha" or c["model"] == g[2]) for c in cc)]
        fig, ax = plt.subplots(figsize=(5.6, 3.4))
        w = 0.8 / len(levels)
        for i, lv in enumerate(levels):
            ys = []
            for p, k, m in groups:
                c = next((c for c in cc if c["placement"] == p and c["kind"] == k and (k == "sha" or c["model"] == m)
                          and c["contention"] == lv), None)
                ys.append(c["t_total_med_ms"] if c else math.nan)
            ax.bar([j + (i - (len(levels) - 1) / 2) * w for j in range(len(groups))], ys, w,
                   color=["#adb5bd", "#f4a261", "#e63946", "#6d597a"][i % 4], label="%d busy loop%s" % (lv, "" if lv == 1 else "s"))
        ax.set_xticks(range(len(groups)), ["%s\n%s" % (LABEL[p].split(" ")[0], "sha 24 MiB" if k == "sha" else "YOLOX-tiny") for p, k, _ in groups])
        ax.set_ylabel("task time, median (ms)")
        ax.legend(fontsize=8, title="server contention", title_fontsize=8)
        save(fig, "08_contention")

    ycfg = [c for c in cfgs if c["kind"] == "yolo" and math.isclose(c["ue_cpus"], DEFAULT["ue_cpus"]) and not c["contention"]]
    models = sorted({c["model"] for c in ycfg}, key=lambda m: ("nano", "tiny", "s").index(m.split("_")[-1]) if m.split("_")[-1] in ("nano", "tiny", "s") else 9)
    if ycfg:
        fig, ax = plt.subplots(figsize=(5.2, 3.4))
        w = 0.8 / len(PLACEMENTS)
        for i, p in enumerate(PLACEMENTS):
            ys = []
            for m in models:
                c = next((c for c in ycfg if c["placement"] == p and c["model"] == m), None)
                ys.append(c["t_total_med_ms"] if c else math.nan)   # missing: no bar, not a zero
            ax.bar([j + (i - 1) * w for j in range(len(models))], ys, w, color=COLOR[p], label=LABEL[p])
        ax.set_xticks(range(len(models)), [m.replace("yolox_", "YOLOX-") for m in models])
        ax.set_ylabel("frame time, median (ms)")
        ax.legend(fontsize=8)
        save(fig, "05_yolo_by_model")

    base = [c for c in cfgs if c["kind"] == "sha" and is_default(c)]
    if base:
        fig, ax = plt.subplots(figsize=(5.2, 3.0))
        order = [p for p in PLACEMENTS if any(c["placement"] == p for c in base)]
        for j, p in enumerate(order):
            c = next(c for c in base if c["placement"] == p)
            parts = [("network", c["t_net_med_ms"], "#adb5bd"), ("queue", c["t_queue_med_ms"], "#ffd166"),
                     ("compute", c["t_compute_med_ms"], COLOR[p])]
            left = 0.0
            for name, v, col in parts:
                v = 0.0 if math.isnan(v) else v
                ax.barh(j, v, left=left, color=col, edgecolor="white", label=name if j == 0 or name == "compute" else None)
                left += v
            ax.text(left + 3, j, "%.0f ms" % c["t_total_med_ms"], va="center", fontsize=8)
        ax.set_yticks(range(len(order)), [LABEL[p] for p in order])
        ax.set_xlabel("median task time split (ms); default: 24 MiB, 100 kB, UE 0.63, 5 ms")
        h, l = ax.get_legend_handles_labels()
        seen = {}
        for hh, ll in zip(h, l):
            seen.setdefault(ll, hh)
        ax.set_xlim(0, ax.get_xlim()[1] * 1.12)
        ax.legend(seen.values(), seen.keys(), fontsize=8, loc="upper left", bbox_to_anchor=(1.0, 1.0))
        save(fig, "06_time_split_default")
    return files


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("study", nargs="*", help="study folders, or a data folder (default: results/data)")
    ap.add_argument("--with-quick", action="store_true", help="with a data folder: also the preset-quick checks")
    ap.add_argument("--out", default="")
    ap.add_argument("--no-plots", action="store_true")
    ap.add_argument("--keep-all", action="store_true", help="no validity checks: every run counts")
    ap.add_argument("--ul-mbps", type=float, default=18.0, help="UE uplink rate for the energy model (step 0: 17-19)")
    ap.add_argument("--unit-mw", type=float, default=0.0, help="mW of one TR 38.840 power unit (no default: give its source)")
    ap.add_argument("--nj-per-cycle", type=float, default=0.0, help="UE CPU energy per cycle in nJ (default: measured on the centraloffice)")
    ap.add_argument("--exclude", action="append", default=[], metavar="PATTERN",
                    help="leave out runs whose <study>/<run> matches this glob (repeatable)")
    a = ap.parse_args()
    studies, data_dir = [], None
    for p in (a.study or [str(Path(__file__).resolve().parent / "data")]):
        p = Path(p)
        if p.is_dir() and not any(d.name[:3].isdigit() for d in p.iterdir()) and any(p.glob("offload_studyA_*")):
            data_dir = p
            for sd in sorted(p.glob("offload_studyA_*")):
                meta = {}
                try:
                    import json
                    meta = json.loads((sd / "study.json").read_text())
                except (OSError, ValueError):
                    pass
                if not (sd / "DONE").exists():
                    print("skipped %s: not finished (no DONE)" % sd.name)
                elif meta.get("preset", "quick") == "quick" and not a.with_quick:
                    print("skipped %s: preset %s (a check; --with-quick takes it)" % (sd.name, meta.get("preset", "?")))
                else:
                    studies.append(sd)
        else:
            studies.append(p)
    if not studies:
        print("no study folders found")
        return 1
    print("studies: %s" % ", ".join(sd.name for sd in studies))
    out = Path(a.out) if a.out else (data_dir / "studyA_combined" if data_dir else studies[0] / "plots")
    out.mkdir(parents=True, exist_ok=True)
    runs = []
    for study in studies:
        for d in sorted(study.iterdir()):
            if d.is_dir() and d.name[:3].isdigit():
                r = analyse_run(d)
                if r:
                    r["_id"] = "%s/%s" % (study.name, d.name)
                    r["run"] = r["_id"] if len(studies) > 1 else d.name
                    runs.append(r)
    if not runs:
        print("no finished runs in %s" % ", ".join(map(str, studies)))
        return 1
    if not a.keep_all:
        validate(runs, studies, a.exclude)
    good = [r for r in runs if r["valid"]]
    if not good:
        print("no valid runs (see %s)" % (out / "runs.csv"))
        write_csv(out / "runs.csv", runs, RUN_COLS)
        return 1
    cfgs = aggregate(good)
    nj = measured_nj_per_cycle(cfgs)
    nj_ue = a.nj_per_cycle or nj.get("ue", 0.0)
    ue_energy(cfgs, a.ul_mbps, a.unit_mw, nj_ue)
    drv = derived(cfgs)
    note = ("Energy per CPU cycle measured on the hosts (RAPL above the idle baseline against perf cycles, fit through 0): "
            + ", ".join("%s %.2f nJ/cycle (%d configurations)" % (k, nj[k], nj[k + "_n"]) for k in ("ue", "edge", "co") if k in nj)
            + ". UE CPU energy = UE cycles x %.2f nJ/cycle (%s): the UE's cycles priced at this Xeon core, an upper "
              "bound for a phone core. " % (nj_ue, "given" if a.nj_per_cycle else "measured")
            + "Radio, 3GPP TR 38.840 V16.0.0 relative units (Table 18, FR1; deep sleep = 1), above deep sleep: offloaded, "
              "uplink at %g Mbit/s for the payload (%g units at 0 dBm, %g at 23 dBm), then PDCCH monitoring (%g units). "
              "No DRX: monitoring for the whole wait. C-DRX (the TR's reference: cycle %g ms, inactivity %g ms, on %g ms): "
              "monitoring up to the inactivity timer, then DRX cycles (%.1f units on average, deep sleep with its "
              "transition energy, Table 19), plus an inactivity-timer tail after the result; an isolated task. "
              "Local: no radio. "
            % (a.ul_mbps, TR_UL_0DBM, TR_UL_23DBM, TR_PDCCH, DRX_CYCLE_MS, DRX_INACT_MS, DRX_ON_MS, TR_DRX_AVG)
            + ("Totals use %g mW per unit." % a.unit_mw if a.unit_mw else
               "The TR gives no watts, so the table gives the break-even: offloading saves UE energy as long as one "
               "unit costs less than that many mW (e.g. PDCCH monitoring = 100 units below 100x that)."))
    write_csv(out / "runs.csv", runs, RUN_COLS)
    write_csv(out / "configs.csv", cfgs, list(cfgs[0].keys()))
    if drv:
        write_csv(out / "crossover.csv", drv, ["what", "placement", "payload_b", "netem_ms", "value", "unit", "levels", "note"])
    write_md(out / "summary.md", " + ".join(p.name for p in studies), cfgs, [r for r in runs if not r["valid"]], drv, note)
    figs = [] if a.no_plots else figures(cfgs, out)
    print((out / "summary.md").read_text())
    print("%d runs (%d left out), %d configurations, %d figures, in %s"
          % (len(runs), len(runs) - len(good), len(cfgs), len(figs), out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
