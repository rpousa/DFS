#!/usr/bin/env python3
"""offload_results.py - analysis of offload_dfsa Study A (static placement).

    python3 offload_results.py                      # every full study in results/data, pooled,
                                                    # into results/data/studyA_combined
    python3 offload_results.py results/data/offload_studyA_<date> [more study folders] [--out DIR] [--no-plots]

With no study folder (or a data folder holding offload_studyA_* folders), every finished
study there (DONE written) of preset oat is taken; --with-quick adds the quick checks.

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
    summary.md     the configurations as a table
    figures        t_total against work, payload, UE CPU quota and distance; YOLOX per
                   model; where the time goes (network, queue, compute) at the default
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
    queue        tasks waited at the server (median queue > 5 ms): another client used it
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

DEFAULT = {"kind": "sha", "work": 24.0, "payload": 100000, "ue_cpus": 0.63, "netem_ms": 5.0}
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
    r = {
        "run": d.name, "rep": meta.get("rep"), "placement": pl, "kind": meta.get("kind"),
        "work": fnum(meta.get("work")), "payload": fnum(meta.get("payload")), "model": meta.get("model"),
        "ue_cpus": fnum(meta.get("ue_cpus")), "netem_ms": fnum(meta.get("netem_ms")),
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


CFG_KEYS = ("placement", "kind", "work", "payload", "model", "ue_cpus", "netem_ms")
RUN_COLS = ["run", "valid", "excluded_because", "rep", "placement", "kind", "work", "payload", "model", "ue_cpus", "netem_ms", "serving_cuup",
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
        if r["t_queue_med_ms"] > 5:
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


def write_md(path, study, cfgs, dropped=()):
    head = ["placement", "kind", "work MiB", "payload B", "model", "UE cpus", "netem ms", "tasks", "fail",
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
            c["model"] if c["model"] not in ("-", None) else "", fmt(c["ue_cpus"], 2), fmt(c["netem_ms"], 0),
            str(c["tasks"]), str(c["failed"]), fmt(c["t_total_med_ms"]), fmt(c["t_total_p95_ms"]), fmt(c["t_net_med_ms"]),
            fmt(c["t_compute_med_ms"]), fmt(c["t_queue_med_ms"]), fmt(c["ue_cpu_ms_per_task"]),
            fmt(c["srv_cpu_ms_per_task"]), fmt(c["co_extra_j_per_task"], 2), fmt(c["edge_extra_j_per_task"], 2),
            c["serving_cuup"]]) + " |")
    few = [cfg_name(c) + " (%d)" % c["runs"] for c in cfgs if c["runs"] < 3]
    lines += ["", "Valid runs per configuration: %d to %d. Fewer than 3: %s." % (
        min(c["runs"] for c in cfgs), max(c["runs"] for c in cfgs),
        "none" if not few else ", ".join(few) if len(few) <= 10 else "%d of %d configurations" % (len(few), len(cfgs)))]
    if dropped:
        lines += ["", "## Runs left out (%d)" % len(dropped), "", "| run | reason |", "|---|---|"]
        lines += ["| %s | %s |" % (r["_id"], r["excluded_because"]) for r in dropped]
    path.write_text("\n".join(lines) + "\n")


def cfg_name(c):
    if c["kind"] == "yolo":
        return "%s %s" % (c["placement"], c["model"])
    return "%s sha %g MiB %d B UE %.2f %g ms" % (c["placement"], c["work"], c["payload"], c["ue_cpus"], c["netem_ms"])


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
            pts = sorted((c[var], c) for c in cfgs if c["placement"] == p and c["kind"] == "sha" and is_default(c, var))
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
    sweep("netem_ms", "centraloffice distance (ms one way)", "04_time_vs_distance", only=("co",), flat=("edge", "ue"))

    ycfg = [c for c in cfgs if c["kind"] == "yolo" and math.isclose(c["ue_cpus"], DEFAULT["ue_cpus"])]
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
                elif meta.get("preset") != "oat" and not a.with_quick:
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
    write_csv(out / "runs.csv", runs, RUN_COLS)
    write_csv(out / "configs.csv", cfgs, list(cfgs[0].keys()))
    write_md(out / "summary.md", " + ".join(p.name for p in studies), cfgs, [r for r in runs if not r["valid"]])
    figs = [] if a.no_plots else figures(cfgs, out)
    print((out / "summary.md").read_text())
    print("%d runs (%d left out), %d configurations, %d figures, in %s"
          % (len(runs), len(runs) - len(good), len(cfgs), len(figs), out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
