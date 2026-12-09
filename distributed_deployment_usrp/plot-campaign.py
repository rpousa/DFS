#!/usr/bin/env python3
"""plot-campaign.py <campaign_dir> [<campaign_dir> ...]   -- run on the CENTRALOFFICE
Compares the modes of one or more testbed-ctl.sh campaigns (E1 relocation =
"handover", same-host checkpoint/restore, cross-host migration and back).
Writes <first campaign>/plots/:
  gap_by_mode.png    longest ping gap per run and slice, with the no-event radio baseline
  timeline.png       one run per mode: RTT of every reply around the event (t = 0)
  steps.png          where the time goes: hold, checkpoint, copy, redirect, restore, resume
                     against the relocation procedure
  power.png          package power of each host around the event, mean of the runs per mode
  energy.png         extra energy over baseline in the interruption window, per host and mode
  summary.md         the same numbers as a table (mean ± sd, n)
Needs matplotlib (sudo apt install python3-matplotlib). Runs analyze-run.py again
on runs whose run.json predates the event times it needs."""
import csv, json, os, re, statistics as st, subprocess, sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

HERE = os.path.dirname(os.path.abspath(__file__))
MODES = ["reloc", "cr", "mig", "back"]
LABEL = {"reloc": "E1 relocation", "cr": "C/R same host", "mig": "migration CO→edge", "back": "migration edge→CO"}
COLOR = {"reloc": "#2a9d8f", "cr": "#e9c46a", "mig": "#e76f51", "back": "#9c6644"}
SLICES = [("embb", "exp/ping.txt", "eMBB"), ("urllc", "ping_urllc.txt", "URLLC"), ("miot", "ping_miot.txt", "mIoT")]
STEPS = ["hold_s", "dump_s", "copy_s", "redirect_s", "restore_s", "resume_s"]
STEP_LABEL = {"hold_s": "hold E1/E2", "dump_s": "checkpoint", "copy_s": "copy", "redirect_s": "redirect",
              "restore_s": "restore", "resume_s": "resume E1/E2"}
HOSTS = ["core", "co", "edge"]


def pings(path):
    out = []
    if os.path.exists(path):
        for line in open(path, errors="replace"):
            m = re.match(r"\[(\d+\.\d+)\].*time=([\d.]+) ms", line)
            if m: out.append((float(m.group(1)), float(m.group(2))))
    return out


def sampler(path):
    if not os.path.exists(path): return [], 0
    m = re.search(r"max_range_uj=(\d+)", open(path).readline())
    maxr = int(m.group(1)) if m else 0
    rows = []
    for r in csv.DictReader(l for l in open(path) if not l.startswith("#")):
        try: rows.append((float(r["t"]), float(r["pkg_uj"]) + (float(r["dram_uj"]) if r.get("dram_uj") else 0.0)))
        except (ValueError, TypeError): pass
    return rows, maxr


def power(rows, maxr):
    """(t, W) between consecutive samples, counter wraps handled"""
    out = []
    for (t0, e0), (t1, e1) in zip(rows, rows[1:]):
        d = e1 - e0
        if d < 0 and maxr: d += maxr
        if t1 > t0 and d >= 0: out.append(((t0 + t1) / 2, d / 1e6 / (t1 - t0)))
    return out


def load_runs(camps):
    runs, skipped = [], []
    for camp in camps:
        for name in sorted(os.listdir(camp)):
            d = os.path.join(camp, name)
            if not os.path.exists(os.path.join(d, "meta.json")) or name.endswith("_failed"): continue
            rj = os.path.join(d, "run.json")
            if not os.path.exists(rj) or "event_co" not in json.load(open(rj)):
                subprocess.run([sys.executable, os.path.join(HERE, "analyze-run.py"), d], capture_output=True)
            if not os.path.exists(rj): skipped.append(name); continue
            r = json.load(open(rj))
            r["dir"], r["camp"] = d, os.path.basename(camp.rstrip("/"))
            if r.get("mode") not in MODES or r.get("event_co") is None or not r["pings"].get("embb", {}).get("gap_s"):
                skipped.append(name); continue
            # radio baseline: longest eMBB gap well before the event
            ev = r["event_co"]
            ts = [t for t, _ in pings(os.path.join(d, "exp/ping.txt")) if t < ev - 0.5]
            r["baseline_gap_s"] = max((b - a for a, b in zip(ts, ts[1:])), default=None)
            runs.append(r)
    return runs, skipped


def ms(v):
    v = [x for x in v if x is not None]
    if not v: return None, None, 0
    return st.mean(v), (st.stdev(v) if len(v) > 1 else 0.0), len(v)


def fig_gaps(runs, out):
    fig, ax = plt.subplots(figsize=(8, 4.5))
    modes = [m for m in MODES if any(r["mode"] == m for r in runs)]
    for i, m in enumerate(modes):
        rs = [r for r in runs if r["mode"] == m]
        for j, (s, _, lab) in enumerate(SLICES):
            ys = [r["pings"][s].get("gap_s") for r in rs if r["pings"].get(s, {}).get("gap_s")]
            xs = [i + (j - 1) * 0.18 + (k - len(ys) / 2) * 0.015 for k in range(len(ys))]
            ax.scatter(xs, ys, s=28, color=COLOR[m], alpha=[1, .7, .45][j], marker="os^"[j],
                       label=lab if i == 0 else None, edgecolor="black", linewidth=.4, zorder=3)
        base = [r["baseline_gap_s"] for r in rs if r["baseline_gap_s"]]
        if base:
            ax.hlines(max(base), i - .35, i + .35, color="grey", linestyle="--", linewidth=1,
                      label="longest gap before the event (radio baseline)" if i == 0 else None)
    ax.set_xticks(range(len(modes)), [f"{LABEL[m]}\n(n={sum(r['mode'] == m for r in runs)})" for m in modes])
    ax.set_yscale("log"); ax.set_ylabel("longest gap between ping replies (s)")
    ticks = [0.05, 0.1, 0.2, 0.5, 1, 2, 5]
    ax.set_yticks(ticks, [f"{t:g}" for t in ticks]); ax.minorticks_off()
    ax.set_title("Interruption per mode (100 pings/s per slice)")
    ax.grid(axis="y", which="both", alpha=.3); ax.legend(fontsize=8, loc="upper left")
    fig.tight_layout(); fig.savefig(os.path.join(out, "gap_by_mode.png"), dpi=150); plt.close(fig)


def fig_timeline(runs, out):
    modes = [m for m in MODES if any(r["mode"] == m for r in runs)]
    fig, axs = plt.subplots(len(modes), 1, figsize=(9, 2.3 * len(modes)), sharex=True, squeeze=False)
    for ax, m in zip(axs[:, 0], modes):
        rs = sorted([r for r in runs if r["mode"] == m], key=lambda r: r["pings"]["embb"]["gap_s"])
        r = rs[len(rs) // 2]                                       # the median run of the mode
        ev = r["event_co"]
        for j, (s, f, lab) in enumerate(SLICES):
            p = [(t - ev, rtt) for t, rtt in pings(os.path.join(r["dir"], f)) if -3 <= t - ev <= 6]
            if p: ax.scatter(*zip(*p), s=4, alpha=[.9, .6, .6][j], marker="os^"[j], label=lab,
                             color=["#264653", "#2a9d8f", "#e9c46a"][j])
        w0, w1 = r.get("window_co") or [None, None]
        if w0 is not None and m != "reloc": ax.axvspan(w0 - ev, w1 - ev, color=COLOR[m], alpha=.25, label="frozen")
        ax.axvline(0, color="black", linewidth=.8)
        ax.set_ylabel("RTT (ms)")
        ax.set_title(f"{LABEL[m]}  ({r['run']}: gap {r['pings']['embb']['gap_s']} s)", fontsize=9, loc="left")
        ax.legend(fontsize=7, loc="upper right", markerscale=3)
    axs[-1, 0].set_xlabel("time from the event (s): checkpoint start, or relocation procedure start")
    fig.tight_layout(); fig.savefig(os.path.join(out, "timeline.png"), dpi=150); plt.close(fig)


def fig_steps(runs, out):
    modes = [m for m in MODES if any(r["mode"] == m for r in runs)]
    fig, ax = plt.subplots(figsize=(9, 1 + .8 * len(modes)))
    cmap = plt.get_cmap("tab10")
    for i, m in enumerate(modes):
        rs = [r for r in runs if r["mode"] == m]
        if m == "reloc":
            v, sd, n = ms([r.get("procedure_ms") for r in rs])
            if v is not None:
                ax.barh(i, v / 1000, color=COLOR[m], edgecolor="black")
                ax.text(v / 1000 + .03, i, f"procedure {v:.1f} ± {sd:.1f} ms (CU-CP)", va="center", fontsize=8)
            continue
        left = 0
        for k, s in enumerate(STEPS):
            v, _, n = ms([(r.get("steps") or {}).get(s) for r in rs])
            if not v: continue
            ax.barh(i, v, left=left, color=cmap(k), edgecolor="black", label=STEP_LABEL[s] if s not in ax.get_legend_handles_labels()[1] else None)
            if v > .12: ax.text(left + v / 2, i, f"{v:.2f}", ha="center", va="center", fontsize=7)
            left += v
        f, _, _ = ms([r.get("frozen_s") for r in rs])
        if f: ax.text(left + .03, i, f"frozen {f:.2f} s", va="center", fontsize=8)
    handles, labels = ax.get_legend_handles_labels()
    uniq = dict(zip(labels, handles))
    ax.legend(uniq.values(), uniq.keys(), fontsize=7, ncol=6, loc="upper center", bbox_to_anchor=(0.5, -0.22))
    ax.set_yticks(range(len(modes)), [LABEL[m] for m in modes]); ax.invert_yaxis()
    ax.set_xlabel("seconds (mean of the runs); the traffic is frozen from checkpoint start to restore end")
    ax.set_title("Where the time goes")
    ax.grid(axis="x", alpha=.3)
    fig.tight_layout(); fig.savefig(os.path.join(out, "steps.png"), dpi=150); plt.close(fig)


def fig_power(runs, out):
    modes = [m for m in MODES if any(r["mode"] == m for r in runs)]
    grid = [x / 10 for x in range(-40, 81)]
    fig, axs = plt.subplots(1, 3, figsize=(13, 3.6), sharex=True)
    for ax, h in zip(axs, HOSTS):
        for m in modes:
            curves = []
            for r in [r for r in runs if r["mode"] == m]:
                off = r.get("off") or {}
                ev = r["event_co"] - off.get("co", 0) + off.get(h, 0)
                p = power(*sampler(os.path.join(r["dir"], "samplers", f"{h}.csv")))
                if len(p) < 10: continue
                pts = [(t - ev, w) for t, w in p]
                curves.append([next((w for t, w in pts if t >= g), None) for g in grid])
            if not curves: continue
            mean = [st.mean([c[i] for c in curves if c[i] is not None]) if any(c[i] is not None for c in curves) else None
                    for i in range(len(grid))]
            ax.plot(grid, mean, color=COLOR[m], label=f"{LABEL[m]} (n={len(curves)})", linewidth=1.2)
        ax.axvline(0, color="black", linewidth=.8)
        ax.set_title(f"{h}: package + DRAM power", fontsize=9); ax.set_xlabel("time from the event (s)")
        ax.grid(alpha=.3)
    axs[0].set_ylabel("W (10 Hz RAPL)"); axs[-1].legend(fontsize=7)
    fig.tight_layout(); fig.savefig(os.path.join(out, "power.png"), dpi=150); plt.close(fig)


def fig_energy(runs, out):
    modes = [m for m in MODES if any(r["mode"] == m for r in runs)]
    fig, ax = plt.subplots(figsize=(8, 4))
    w = .8 / max(len(modes), 1)
    for i, m in enumerate(modes):
        rs = [r for r in runs if r["mode"] == m]
        vals = [ms([(r["hosts"].get(h) or {}).get("e_event_extra_j") for r in rs]) for h in HOSTS]
        xs = [k + (i - (len(modes) - 1) / 2) * w for k in range(len(HOSTS))]
        ax.bar(xs, [v or 0 for v, _, _ in vals], w, yerr=[sd or 0 for _, sd, _ in vals], capsize=3,
               color=COLOR[m], edgecolor="black", label=LABEL[m])
    ax.axhline(0, color="black", linewidth=.8)
    ax.set_xticks(range(len(HOSTS)), ["core", "centraloffice", "edge"])
    ax.set_ylabel("J over baseline in the interruption window")
    ax.set_title("Extra energy of the event (mean ± sd; |values| < ~0.5 J are noise)")
    ax.grid(axis="y", alpha=.3); ax.legend(fontsize=8)
    fig.tight_layout(); fig.savefig(os.path.join(out, "energy.png"), dpi=150); plt.close(fig)


def summary(runs, skipped, out):
    modes = [m for m in MODES if any(r["mode"] == m for r in runs)]
    rows = [("eMBB gap (s)", lambda r: r["pings"]["embb"].get("gap_s")),
            ("URLLC gap (s)", lambda r: r["pings"]["urllc"].get("gap_s")),
            ("mIoT gap (s)", lambda r: r["pings"]["miot"].get("gap_s")),
            ("radio baseline gap (s)", lambda r: r.get("baseline_gap_s")),
            ("eMBB pings lost", lambda r: r["pings"]["embb"].get("lost")),
            ("frozen (s)", lambda r: r.get("frozen_s")),
            ("relocation procedure (ms)", lambda r: r.get("procedure_ms")),
            ("checkpoint (MB)", lambda r: r.get("checkpoint_mb"))]
    rows += [(f"{STEP_LABEL[s]} (s)", (lambda s: lambda r: (r.get("steps") or {}).get(s))(s)) for s in STEPS]
    rows += [(f"{h} extra energy (J)", (lambda h: lambda r: (r["hosts"].get(h) or {}).get("e_event_extra_j"))(h)) for h in HOSTS]
    rows += [(f"{h} baseline power (W)", (lambda h: lambda r: (r["hosts"].get(h) or {}).get("p_base_w"))(h)) for h in HOSTS]
    rows += [(f"E1 SCTP packets", lambda r: (r.get("signalling") or {}).get("E1"))]
    lines = ["| | " + " | ".join(f"{LABEL[m]} (n={sum(r['mode'] == m for r in runs)})" for m in modes) + " |",
             "|---|" + "---|" * len(modes)]
    for lab, f in rows:
        cells = []
        for m in modes:
            v, sd, n = ms([f(r) for r in runs if r["mode"] == m])
            cells.append("–" if v is None else (f"{v:.3g} ± {sd:.2g}" if n > 1 else f"{v:.3g}"))
        if any(c != "–" for c in cells): lines.append(f"| {lab} | " + " | ".join(cells) + " |")
    if skipped: lines += ["", f"Not included (failed or incomplete): {', '.join(skipped)}"]
    open(os.path.join(out, "summary.md"), "w").write("\n".join(lines) + "\n")
    print("\n".join(lines))


def main():
    camps = [c for c in sys.argv[1:] if os.path.isdir(c)]
    if not camps: sys.exit(__doc__)
    runs, skipped = load_runs(camps)
    if not runs: sys.exit("no complete runs found")
    out = os.path.join(camps[0], "plots"); os.makedirs(out, exist_ok=True)
    for f in (fig_gaps, fig_timeline, fig_steps, fig_power, fig_energy): f(runs, out)
    summary(runs, skipped, out)
    print(f"\nplots in {out}/")


if __name__ == "__main__":
    main()
