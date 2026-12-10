#!/usr/bin/env python3
"""cuup_results.py - results of the CU-UP experiments: E1 relocation ("handover") vs
container migration (CRIU checkpoint/restore on the same host, and across hosts).

One tool for the whole chain, usable on the testbed hosts and on a PC:

  analyze RUN [--csv FILE]     one run folder -> RUN/run.json (+ one row in FILE)
                               (testbed-ctl.sh calls this after every run)
  summary PATH... [--out DIR]  table per mode: mean, sd, median [95% CI], n
  plot PATH... [--out DIR]     every comparison figure + the tables

PATH can be anything that contains runs, searched recursively:
  - campaign runs made by testbed-ctl.sh: <campaign>/<NN>_<mode>/ with meta.json
    (pings on 3 slices, samplers with energy/CPU/network on 3 hosts, signalling, load)
  - stand-alone runs made by cr-test.sh / cr-migrate.sh: data/cr_*/, data/mig_*/
    with times.env (eMBB ping, steps, checkpoint size, relocation procedure; no energy)
Folders ending in _failed, and runs without times.env (made before 7 Dec 2026), are
skipped and listed.

Modes: reloc = E1 relocation of the UE between CU-UPs (the "handover"),
cr = checkpoint/restore of cuup_co on the same host, mig = migration of cuup_co
centraloffice -> edge, back = edge -> centraloffice. --merge-directions plots
mig and back as one "cross-host migration" mode.

Requirements: Python >= 3.8; matplotlib only for "plot" (pip install matplotlib,
or sudo apt install python3-matplotlib).

Examples (from DFS/results; the data are in DFS/results/data on the centraloffice and on the PC):
  python3 cuup_results.py analyze data/campaign_20261208_154345/03_cr
  python3 cuup_results.py plot data/campaign_20261208_154345
  python3 cuup_results.py plot data --out comparison --formats png pdf
  python3 cuup_results.py summary data --merge-directions
"""
from __future__ import annotations

import argparse
import csv
import json
import logging
import random
import re
import statistics as st
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Sequence, Tuple

log = logging.getLogger("cuup_results")

# --------------------------------------------------------------------------- vocabulary
MODES = ("reloc", "cr", "mig", "back", "xmig")
MODE_LABEL = {
    "reloc": "E1 relocation (handover)",
    "cr": "C/R same host",
    "mig": "migration CO→edge",
    "back": "migration edge→CO",
    "xmig": "cross-host migration",
}
MODE_COLOR = {"reloc": "#2a9d8f", "cr": "#e9c46a", "mig": "#e76f51", "back": "#9c6644", "xmig": "#e76f51"}
SLICES = (("embb", "eMBB", "exp/ping.txt"), ("urllc", "URLLC", "ping_urllc.txt"), ("miot", "mIoT", "ping_miot.txt"))
SLICE_MARK = {"embb": "o", "urllc": "s", "miot": "^"}
STEPS = (("hold_s", "hold E1/E2"), ("dump_s", "checkpoint"), ("copy_s", "copy"),
         ("redirect_s", "redirect"), ("restore_s", "restore"), ("resume_s", "resume E1/E2"))
HOSTS = (("core", "core"), ("co", "centraloffice"), ("edge", "edge"))
SIG = ("E1", "F1", "NG", "E2")
PRE_EVENT_GUARD_S = 0.5           # baseline = pings/power before event - guard

# columns of campaign.csv / runs.csv (stable: testbed-ctl.sh and older campaigns use them)
CSV_COLS = (["run", "campaign", "mode", "frozen_s", "procedure_ms", "fwd_sdus", "held_sdus", "checkpoint_mb"]
            + [s for s, _ in STEPS]
            + [f"{s}_{k}" for s, _, _ in SLICES for k in ("gap_s", "lost", "sent", "rtt_p50", "rtt_p99")]
            + ["baseline_gap_s"]
            + [f"{h}_{k}" for h, _ in HOSTS for k in ("p_base_w", "e_event_j", "e_event_extra_j", "e_dram_event_j",
                                                      "e_full_j", "cpu_util_event", "cuup_cpu_s_full",
                                                      "net_tx_mb_full", "net_rx_mb_full")]
            + [f"sig_{k}" for k in SIG]
            + ["load_mbps_mean", "load_mbps_min", "load_zero_intervals", "load_lost_pct"])


# --------------------------------------------------------------------------- raw files
def read_kv(path: Path) -> Dict[str, object]:
    """times.env: 'mode=cr th=... t0=...' (numbers as float)"""
    out: Dict[str, object] = {}
    if path.exists():
        for tok in path.read_text(errors="replace").split():
            if "=" in tok:
                k, v = tok.split("=", 1)
                try:
                    out[k] = float(v)
                except ValueError:
                    out[k] = v
    return out


@dataclass
class Pings:
    ts: List[float] = field(default_factory=list)       # reply timestamps (ping -D, sender clock)
    rtt: List[float] = field(default_factory=list)      # ms
    sent: Optional[int] = None


def read_pings(path: Path) -> Optional[Pings]:
    if not path.exists():
        return None
    p = Pings()
    for line in path.read_text(errors="replace").splitlines():
        m = re.match(r"\[(\d+\.\d+)\].*time=([\d.]+) ms", line)
        if m:
            p.ts.append(float(m.group(1)))
            p.rtt.append(float(m.group(2)))
            continue
        m = re.match(r"(\d+) packets transmitted", line)
        if m:
            p.sent = int(m.group(1))
    return p


@dataclass
class Sampler:
    rows: List[Dict[str, Optional[float]]]
    max_range_uj: int


def read_sampler(path: Path) -> Optional[Sampler]:
    if not path.exists():
        return None
    lines = path.read_text(errors="replace").splitlines()
    m = re.search(r"max_range_uj=(\d+)", lines[0]) if lines else None
    rows = []
    for r in csv.DictReader(l for l in lines if not l.startswith("#")):
        row = {}
        for k, v in r.items():
            try:
                row[k] = float(v) if v not in ("", None) else None
            except ValueError:
                row[k] = None
        if row.get("t") is not None:
            rows.append(row)
    return Sampler(rows, int(m.group(1)) if m else 0) if rows else None


def read_iperf(path: Path) -> Optional[Dict[str, object]]:
    """iperf3 --json -i 0.2: absolute interval mid-times (sender clock) and Mbit/s"""
    if not path.exists():
        return None
    try:
        j = json.loads(path.read_text(errors="replace"))
        t_start = j["start"]["timestamp"]["timesecs"]
        iv = [(t_start + (x["sum"]["start"] + x["sum"]["end"]) / 2, x["sum"]["bits_per_second"] / 1e6)
              for x in j.get("intervals", [])]
        return {"series": iv, "lost_pct": j.get("end", {}).get("sum", {}).get("lost_percent")}
    except (ValueError, KeyError, TypeError) as e:
        log.warning("%s: unreadable iperf json (%s)", path, e)
        return None


# --------------------------------------------------------------------------- run model
@dataclass
class Run:
    path: Path
    name: str
    campaign: str
    mode: str                       # reloc | cr | mig | back
    kind: str                       # campaign | standalone
    off: Dict[str, float]           # host clock - core clock (s)
    times: Dict[str, object]        # times.env, centraloffice clock
    exp: Path                       # folder with times.env, ping.txt, summary.txt
    event: Optional[float] = None   # start of the interruption, centraloffice clock
    window: Tuple[Optional[float], Optional[float]] = (None, None)
    full: Tuple[Optional[float], Optional[float]] = (None, None)
    summary_text: str = ""
    reloc: Dict[str, object] = field(default_factory=dict)
    m: Dict[str, object] = field(default_factory=dict)   # computed metrics (flat)

    def to_host(self, t: Optional[float], host: str) -> Optional[float]:
        """centraloffice clock -> clock of host"""
        if t is None:
            return None
        return t - self.off.get("co", 0.0) + self.off.get(host, 0.0)

    def pings(self, slice_key: str) -> Optional[Pings]:
        rel = dict((s, f) for s, _, f in SLICES)[slice_key]
        if rel.startswith("exp/"):
            return read_pings(self.exp / rel[4:])
        return read_pings(self.path / rel)

    def sampler(self, host: str) -> Optional[Sampler]:
        return read_sampler(self.path / "samplers" / f"{host}.csv") if self.kind == "campaign" else None


def normalise_mode(meta_mode: Optional[str], times_mode: Optional[str]) -> Optional[str]:
    for v in (meta_mode, times_mode):
        if not v:
            continue
        v = str(v)
        if v in ("reloc", "cr", "mig", "back"):
            return v
        if v.startswith("mig-to"):
            return "mig"
        if v.startswith("mig-back"):
            return "back"
    return None


def load_run(path: Path) -> Optional[Run]:
    """a campaign run (meta.json) or a stand-alone cr-test/cr-migrate folder (times.env)"""
    path = Path(path)
    if path.name.endswith("_failed"):
        return None
    meta_f = path / "meta.json"
    if meta_f.exists():
        meta = json.loads(meta_f.read_text())
        exp, kind, off, campaign = path / "exp", "campaign", dict(meta.get("off") or {}), path.parent.name
        meta_mode = meta.get("mode")
    elif (path / "times.env").exists() and not (path.parent / "meta.json").exists():
        exp, kind, off, campaign, meta_mode = path, "standalone", {}, f"standalone:{path.parent.name}", None
    else:
        return None
    times = read_kv(exp / "times.env")
    if not times:
        return None
    mode = normalise_mode(meta_mode, times.get("mode"))
    if mode is None:
        return None
    run = Run(path=path, name=path.name, campaign=campaign, mode=mode, kind=kind, off=off, times=times, exp=exp)
    run.summary_text = (exp / "summary.txt").read_text(errors="replace") if (exp / "summary.txt").exists() else ""
    _event_window(run)
    return run


def _event_window(run: Run) -> None:
    """interruption window: checkpoint start -> restore done (cr/mig/back);
    relocation: the CU-CP procedure, +-0.5 s (reloc-ctl 'complete' is on the core clock)"""
    T = run.times
    if run.mode in ("cr", "mig", "back"):
        w0, w1 = T.get("t0"), T.get("t_rest")
        run.window = (w0, w1)
        run.event = w0
        run.full = (T.get("th", w0), T.get("t5", w1))
        return
    try:
        st_ = json.loads((run.exp / "reloc_status.json").read_text())
        r = max(st_.get("runs") or [], key=lambda r: r["id"])
        run.reloc = {k: r.get(k) for k in ("procedure_ms", "fwd_sdus", "held_sdus", "forwarding", "state")}
        if r.get("complete"):
            pm = (r.get("procedure_ms") or 0) / 1000.0
            c = r["complete"] + run.off.get("co", 0.0)        # core -> centraloffice clock
            run.event = c - pm
            run.window = (c - pm - 0.5, c + 0.5)
            run.full = run.window
    except (OSError, ValueError, KeyError):
        pass
    # fall back to the summary text (fwd/held SDUs, procedure)
    for k in ("procedure_ms", "fwd_sdus", "held_sdus"):
        if run.reloc.get(k) is None:
            m = re.search(rf"{k}\s+([\d.]+)", run.summary_text)
            if m:
                run.reloc[k] = float(m.group(1))


def discover(paths: Sequence[Path]) -> Tuple[List[Run], List[str]]:
    runs, skipped, seen = [], [], set()
    for root in paths:
        root = Path(root)
        if not root.exists():
            log.warning("%s does not exist", root)
            continue
        cands = [root] + sorted(p for p in root.rglob("*") if p.is_dir())
        for d in cands:
            key = d.resolve()
            if key in seen or d.name == "exp" or d.name == "plots" or d.name == "samplers":
                continue
            looks_like_run = (d / "meta.json").exists() or (d / "times.env").exists() or \
                re.match(r"(\d+_(reloc|cr|mig|back)|cr_|mig_)", d.name)
            if not looks_like_run:
                continue
            seen.add(key)
            run = load_run(d)
            if run is None:
                skipped.append(str(d))
                continue
            runs.append(run)
    return runs, skipped


# --------------------------------------------------------------------------- metrics
def _quantile(v: Sequence[float], q: float) -> float:
    s = sorted(v)
    return s[min(len(s) - 1, int(q * len(s)))]


def ping_metrics(p: Optional[Pings], before: Optional[float] = None) -> Dict[str, Optional[float]]:
    if p is None or not p.ts:
        return {"gap_s": None, "lost": None, "sent": p.sent if p else None, "rtt_p50": None, "rtt_p99": None}
    gaps = [b - a for a, b in zip(p.ts, p.ts[1:])]
    return {"gap_s": round(max(gaps), 3) if gaps else 0.0,
            "lost": (p.sent or len(p.ts)) - len(p.ts), "sent": p.sent,
            "rtt_p50": round(_quantile(p.rtt, .5), 2), "rtt_p99": round(_quantile(p.rtt, .99), 2)}


def baseline_gap(p: Optional[Pings], event: Optional[float]) -> Optional[float]:
    if p is None or event is None:
        return None
    ts = [t for t in p.ts if t < event - PRE_EVENT_GUARD_S]
    gaps = [b - a for a, b in zip(ts, ts[1:])]
    return round(max(gaps), 3) if gaps else None


def _energy(s: Sampler, a: float, b: float, key: str = "pkg_uj") -> Tuple[float, float]:
    """J and duration between host-clock times a..b, counter wraps handled"""
    sel = [r for r in s.rows if r.get(key) is not None and a <= r["t"] <= b]
    e = 0.0
    for x, y in zip(sel, sel[1:]):
        d = y[key] - x[key]
        if d < 0 and s.max_range_uj:
            d += s.max_range_uj
        e += max(d, 0.0)
    return e / 1e6, (sel[-1]["t"] - sel[0]["t"]) if len(sel) > 1 else 0.0


def _delta(s: Sampler, key: str, a: float, b: float) -> Optional[float]:
    sel = [r for r in s.rows if r.get(key) is not None and a <= r["t"] <= b]
    return (sel[-1][key] - sel[0][key]) if len(sel) > 1 else None


def host_metrics(run: Run, host: str) -> Dict[str, Optional[float]]:
    s = run.sampler(host)
    w0, w1 = run.window
    if s is None or w0 is None or w1 is None:
        return {}
    a, b = run.to_host(w0, host), run.to_host(w1, host)
    b = max(b, a + 0.15)                                   # at least ~2 samples
    eb, db = _energy(s, s.rows[0]["t"], a - 0.3)           # baseline before the event
    pbase = eb / db if db > 0 else None
    ew, dw = _energy(s, a, b)
    has_dram = any(r.get("dram_uj") is not None for r in s.rows[:5])
    fa, fb = run.to_host(run.full[0], host), run.to_host(run.full[1], host)
    fa, fb = (fa if fa is not None else a), (fb if fb is not None else b)
    busy, tot = _delta(s, "cpu_busy", a, b), _delta(s, "cpu_total", a, b)
    ct = _delta(s, "ct_cpu_us", fa, fb)
    tx, rx = _delta(s, "net_tx", fa, fb), _delta(s, "net_rx", fa, fb)
    return {
        "p_base_w": round(pbase, 2) if pbase else None,
        "e_event_j": round(ew, 3),
        "e_event_extra_j": round(ew - (pbase or 0) * dw, 3),
        "e_dram_event_j": round(_energy(s, a, b, "dram_uj")[0], 3) if has_dram else None,
        "e_full_j": round(_energy(s, fa, fb)[0], 3),
        "cpu_util_event": round(busy / tot, 3) if busy and tot else None,
        "cuup_cpu_s_full": round(ct / 1e6, 3) if ct is not None else None,
        "net_tx_mb_full": round(tx / 1e6, 3) if tx is not None else None,
        "net_rx_mb_full": round(rx / 1e6, 3) if rx is not None else None,
    }


def checkpoint_mb(text: str) -> Optional[float]:
    m = re.search(r"checkpoint\s+rc \d+\s+[\d.]+ s\s+([\d.]+) MB", text)       # cr-migrate
    if m:
        return float(m.group(1))
    m = re.search(r"checkpoint size ([\d.,]+)([KMG])", text)                    # cr-test (du -sh)
    if m:
        v = float(m.group(1).replace(",", "."))
        return round(v * {"K": 1 / 1024, "M": 1, "G": 1024}[m.group(2)], 2)
    return None


def compute(run: Run) -> Dict[str, object]:
    T, out = run.times, {"run": run.name, "campaign": run.campaign, "mode": run.mode}
    g = lambda a, b: round(T[b] - T[a], 3) if isinstance(T.get(a), float) and isinstance(T.get(b), float) else None
    steps: Dict[str, Optional[float]] = {}
    if run.mode == "cr":
        steps = {"hold_s": g("th", "t0"), "dump_s": g("t0", "t1"), "restore_s": g("t1", "t_rest")}
    elif run.mode in ("mig", "back"):
        steps = {"hold_s": g("th", "t0"), "dump_s": g("t0", "t1"), "copy_s": g("t1", "t2"),
                 "redirect_s": g("t2", "t3"), "restore_s": g("t3", "t_rest"), "resume_s": g("t_rest", "t5")}
    out.update(steps)
    w0, w1 = run.window
    out["frozen_s"] = round(w1 - w0, 3) if run.mode != "reloc" and w0 is not None and w1 is not None else None
    for k in ("procedure_ms", "fwd_sdus", "held_sdus"):
        out[k] = run.reloc.get(k)
    out["checkpoint_mb"] = checkpoint_mb(run.summary_text) if run.mode != "reloc" else None
    for s, _, _ in SLICES:
        for k, v in ping_metrics(run.pings(s)).items():
            out[f"{s}_{k}"] = v
    out["baseline_gap_s"] = baseline_gap(run.pings("embb"), run.event)
    for h, _ in HOSTS:
        for k, v in host_metrics(run, h).items():
            out[f"{h}_{k}"] = v
    sig_f = run.path / "core" / "signalling.txt"
    if sig_f.exists():
        for line in sig_f.read_text().splitlines():
            p = line.split()
            if len(p) == 2 and p[1].isdigit():
                out[f"sig_{p[0]}"] = int(p[1])
    ip = read_iperf(run.path / "iperf.json")
    if ip and ip["series"]:
        v = [b for _, b in ip["series"]]
        out.update({"load_mbps_mean": round(st.mean(v), 2), "load_mbps_min": round(min(v), 2),
                    "load_zero_intervals": sum(1 for x in v if x < 0.01), "load_lost_pct": ip["lost_pct"]})
    run.m = out
    return out


# --------------------------------------------------------------------------- statistics
def describe(values: Iterable[Optional[float]], seed: int = 1) -> Dict[str, Optional[float]]:
    v = [float(x) for x in values if x is not None]
    if not v:
        return {"n": 0}
    d = {"n": len(v), "mean": st.mean(v), "sd": st.stdev(v) if len(v) > 1 else 0.0, "median": st.median(v),
         "min": min(v), "max": max(v)}
    if len(v) >= 3:                                         # bootstrap 95% CI of the median
        rng = random.Random(seed)
        meds = sorted(st.median(rng.choices(v, k=len(v))) for _ in range(2000))
        d["ci_lo"], d["ci_hi"] = meds[49], meds[1949]
    return d


def fmt(d: Dict[str, Optional[float]], digits: int = 3) -> str:
    if not d.get("n"):
        return "–"
    f = lambda x: f"{x:.{digits}g}"
    s = f"{f(d['mean'])} ± {f(d['sd'])}" if d["n"] > 1 else f(d["mean"])
    return s + f" ({d['n']})"


SUMMARY_ROWS = ([("eMBB longest gap (s)", "embb_gap_s"), ("URLLC longest gap (s)", "urllc_gap_s"),
                 ("mIoT longest gap (s)", "miot_gap_s"), ("radio baseline gap, before the event (s)", "baseline_gap_s"),
                 ("eMBB pings lost", "embb_lost"), ("eMBB RTT p99 (ms)", "embb_rtt_p99"),
                 ("frozen: checkpoint start to restore end (s)", "frozen_s"),
                 ("relocation procedure, CU-CP (ms)", "procedure_ms"), ("held SDUs", "held_sdus"),
                 ("forwarded SDUs", "fwd_sdus"), ("checkpoint size (MB)", "checkpoint_mb")]
                + [(f"{lab} (s)", k) for k, lab in STEPS]
                + [(f"{lab}: extra energy in the window (J)", f"{h}_e_event_extra_j") for h, lab in HOSTS]
                + [(f"{lab}: baseline power (W)", f"{h}_p_base_w") for h, lab in HOSTS]
                + [(f"{lab}: CPU busy in the window", f"{h}_cpu_util_event") for h, lab in HOSTS]
                + [(f"{lab}: LAN tx+rx during the move (MB)", f"{h}_net_mb") for h, lab in HOSTS]
                + [(f"{k} SCTP packets (core)", f"sig_{k}") for k in SIG]
                + [("load: mean Mbit/s", "load_mbps_mean"), ("load: min Mbit/s", "load_mbps_min"),
                   ("load: lost %", "load_lost_pct")])


def _val(r: Dict[str, object], key: str) -> Optional[float]:
    if key.endswith("_net_mb"):
        h = key[: -len("_net_mb")]
        a, b = r.get(f"{h}_net_tx_mb_full"), r.get(f"{h}_net_rx_mb_full")
        return None if a is None and b is None else (a or 0) + (b or 0)
    v = r.get(key)
    return float(v) if isinstance(v, (int, float)) else None


def modes_present(rows: List[Dict[str, object]]) -> List[str]:
    return [m for m in MODES if any(r["mode"] == m for r in rows)]


def summary_table(rows: List[Dict[str, object]]) -> str:
    ms = modes_present(rows)
    out = ["| | " + " | ".join(MODE_LABEL[m] for m in ms) + " |", "|---|" + "---|" * len(ms)]
    for lab, key in SUMMARY_ROWS:
        cells = [fmt(describe(_val(r, key) for r in rows if r["mode"] == m)) for m in ms]
        if any(c != "–" for c in cells):
            out.append(f"| {lab} | " + " | ".join(cells) + " |")
    return "\n".join(out)


def summary_csv(rows: List[Dict[str, object]], path: Path) -> None:
    with path.open("w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(["metric", "key", "mode", "n", "mean", "sd", "median", "ci95_lo", "ci95_hi", "min", "max"])
        for lab, key in SUMMARY_ROWS:
            for m in modes_present(rows):
                d = describe(_val(r, key) for r in rows if r["mode"] == m)
                if d.get("n"):
                    w.writerow([lab, key, m, d["n"]] + [None if d.get(k) is None else round(d[k], 6)
                                                        for k in ("mean", "sd", "median", "ci_lo", "ci_hi", "min", "max")])


def write_rows(rows: List[Dict[str, object]], path: Path, append: bool = False) -> None:
    """append keeps the rows already in the file; a file with older columns is rewritten
    with the current ones (values of matching columns are kept)"""
    old: List[Dict[str, object]] = []
    if append and path.exists():
        with path.open(newline="", encoding="utf-8") as f:
            rd = csv.DictReader(f)
            if rd.fieldnames and list(rd.fieldnames) == list(CSV_COLS):
                with path.open("a", newline="", encoding="utf-8") as g:
                    csv.DictWriter(g, fieldnames=CSV_COLS, extrasaction="ignore").writerows(rows)
                return
            old = list(rd)
            log.info("%s: older columns, rewritten with the current ones", path)
    with path.open("w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=CSV_COLS, extrasaction="ignore")
        w.writeheader()
        w.writerows(old + list(rows))


# --------------------------------------------------------------------------- figures
class Figures:
    """one method per figure; each returns the files written (empty if no data)"""

    def __init__(self, runs: List[Run], out: Path, formats: Sequence[str], dpi: int):
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        self.plt = plt
        self.runs, self.out, self.formats, self.dpi = runs, out, formats, dpi
        self.modes = modes_present([r.m for r in runs])
        plt.rcParams.update({"figure.autolayout": False, "axes.grid": True, "grid.alpha": .3,
                             "axes.spines.top": False, "axes.spines.right": False, "font.size": 9})

    def _save(self, fig, name: str) -> List[Path]:
        import warnings
        with warnings.catch_warnings():     # a figure with few runs can be too narrow for its labels:
            warnings.simplefilter("ignore")  # bbox_inches="tight" below keeps them on the page anyway
            fig.tight_layout()
        files = []
        for ext in self.formats:
            p = self.out / f"{name}.{ext}"
            fig.savefig(p, dpi=self.dpi, bbox_inches="tight")
            files.append(p)
        self.plt.close(fig)
        return files

    def _by_mode(self, m: str) -> List[Run]:
        return [r for r in self.runs if r.mode == m]

    @staticmethod
    def _log(axis) -> None:
        """log scale with plain numbers (0.1, 1, 2) instead of 10^x"""
        from matplotlib.ticker import FuncFormatter, LogLocator, NullFormatter
        axis.set_major_locator(LogLocator(base=10, subs=(1.0, 2.0, 5.0)))
        axis.set_major_formatter(FuncFormatter(lambda v, _: f"{v:g}"))
        axis.set_minor_formatter(NullFormatter())

    def _xticks(self, ax) -> None:
        ax.set_xticks(range(len(self.modes)))
        ax.set_xticklabels([f"{MODE_LABEL[m]}\n(n={len(self._by_mode(m))})" for m in self.modes], fontsize=8)

    @staticmethod
    def _jitter(i: int, n: int, k: int, width: float = .16) -> List[float]:
        return [i + k * width + (j - (n - 1) / 2) * .012 for j in range(n)]

    def interruption(self) -> List[Path]:
        """longest gap and lost pings per mode and slice; dashed: radio baseline before the event"""
        fig, (a1, a2) = self.plt.subplots(1, 2, figsize=(12, 4.5))
        for i, m in enumerate(self.modes):
            rs = self._by_mode(m)
            for j, (s, lab, _) in enumerate(SLICES):
                for ax, key in ((a1, f"{s}_gap_s"), (a2, f"{s}_lost")):
                    v = [r.m.get(key) for r in rs if r.m.get(key) is not None]
                    if not v:
                        continue
                    ax.scatter(self._jitter(i, len(v), j - 1), v, s=26, marker=SLICE_MARK[s], color=MODE_COLOR[m],
                               edgecolor="black", linewidth=.4, alpha=[1, .75, .55][j], zorder=3,
                               label=lab if i == 0 else None)
            base = [r.m["baseline_gap_s"] for r in rs if r.m.get("baseline_gap_s")]
            if base:
                a1.hlines(st.median(base), i - .4, i + .4, color="grey", linestyle="--", linewidth=1,
                          label="median longest gap before the event (radio baseline)" if i == 0 else None)
        a1.set_yscale("log")
        self._log(a1.yaxis)
        a1.set_ylabel("longest gap between ping replies (s)")
        a1.set_title("Interruption (100 pings/s per slice)")
        a2.set_ylabel("pings lost (≈ 10 ms of traffic each)")
        a2.set_title("Loss")
        for ax in (a1, a2):
            self._xticks(ax)
            ax.grid(axis="x", visible=False)
        a1.legend(fontsize=7, loc="upper left")
        return self._save(fig, "01_interruption")

    def gap_ecdf(self) -> List[Path]:
        """distribution of the eMBB gap over the runs of each mode"""
        fig, ax = self.plt.subplots(figsize=(7, 4))
        drawn = False
        for m in self.modes:
            v = sorted(r.m["embb_gap_s"] for r in self._by_mode(m) if r.m.get("embb_gap_s") is not None)
            if v:
                ax.step([v[0]] + v, [0.0] + [(k + 1) / len(v) for k in range(len(v))], where="post", color=MODE_COLOR[m],
                        label=f"{MODE_LABEL[m]} (n={len(v)})", linewidth=1.6)
                drawn = True
        if not drawn:
            self.plt.close(fig)
            return []
        ax.set_xscale("log")
        self._log(ax.xaxis)
        ax.set_xlabel("eMBB longest gap (s)")
        ax.set_ylabel("fraction of runs ≤ x")
        ax.set_title("Interruption distribution (ECDF)")
        ax.legend(fontsize=8)
        return self._save(fig, "02_gap_ecdf")

    def gap_vs_duration(self) -> List[Path]:
        """is the interruption the mechanism's own duration? gap vs frozen time / procedure"""
        fig, ax = self.plt.subplots(figsize=(6, 5))
        pts = []
        for m in self.modes:
            for r in self._by_mode(m):
                x = (r.m.get("procedure_ms") or 0) / 1000 if m == "reloc" else r.m.get("frozen_s")
                y = r.m.get("embb_gap_s")
                if x is not None and y is not None and x > 0:
                    pts.append((x, y))
                    ax.scatter(x, y, color=MODE_COLOR[m], edgecolor="black", linewidth=.4, s=30,
                               label=MODE_LABEL[m] if MODE_LABEL[m] not in ax.get_legend_handles_labels()[1] else None)
        if not pts:
            self.plt.close(fig)
            return []
        lo, hi = min(min(p) for p in pts) / 2, max(max(p) for p in pts) * 2
        ax.plot([lo, hi], [lo, hi], color="grey", linestyle=":", label="gap = duration")
        ax.set_xscale("log")
        ax.set_yscale("log")
        self._log(ax.xaxis)
        self._log(ax.yaxis)
        ax.set_xlabel("duration (s): frozen time, or relocation procedure")
        ax.set_ylabel("eMBB longest gap (s)")
        ax.set_title("Interruption vs the mechanism's duration")
        ax.legend(fontsize=7)
        return self._save(fig, "03_gap_vs_duration")

    def timeline(self) -> List[Path]:
        """median run of each mode: every ping reply around the event (t = 0)"""
        ms = [m for m in self.modes if any(r.event is not None and r.m.get("embb_gap_s") is not None
                                           for r in self._by_mode(m))]
        if not ms:
            return []
        fig, axs = self.plt.subplots(len(ms), 1, figsize=(10, 2.3 * len(ms)), sharex=True, squeeze=False)
        for ax, m in zip(axs[:, 0], ms):
            rs = sorted((r for r in self._by_mode(m) if r.event is not None and r.m.get("embb_gap_s") is not None),
                        key=lambda r: r.m["embb_gap_s"])
            r = rs[len(rs) // 2]
            for j, (s, lab, _) in enumerate(SLICES):
                p = r.pings(s)
                if p is None:
                    continue
                pts = [(t - r.event, x) for t, x in zip(p.ts, p.rtt) if -3 <= t - r.event <= 6]
                if pts:
                    ax.scatter(*zip(*pts), s=4, marker=SLICE_MARK[s], label=lab, alpha=.8,
                               color=["#264653", "#2a9d8f", "#e9c46a"][j])
            w0, w1 = r.window
            if m != "reloc" and w0 is not None and w1 is not None:
                ax.axvspan(w0 - r.event, w1 - r.event, color=MODE_COLOR[m], alpha=.25, label="frozen")
            ax.axvline(0, color="black", linewidth=.8)
            ax.set_ylabel("RTT (ms)")
            ax.set_title(f"{MODE_LABEL[m]} — {r.campaign}/{r.name}, gap {r.m['embb_gap_s']} s (median run)",
                         fontsize=8, loc="left")
            ax.legend(fontsize=7, loc="upper right", markerscale=3)
        axs[-1, 0].set_xlabel("time from the event (s): checkpoint start, or relocation procedure start")
        return self._save(fig, "04_timeline")

    def steps(self) -> List[Path]:
        """where the time goes: steps of C/R and migration against the relocation procedure"""
        fig, ax = self.plt.subplots(figsize=(10, 1.2 + .8 * len(self.modes)))
        cmap = self.plt.get_cmap("tab10")
        drawn = False
        for i, m in enumerate(self.modes):
            ms_ = [r.m for r in self._by_mode(m)]
            if m == "reloc":
                d = describe(x.get("procedure_ms") for x in ms_)
                if d.get("n"):
                    ax.barh(i, d["mean"] / 1000, color=MODE_COLOR[m], edgecolor="black")
                    ax.text(d["mean"] / 1000 + .03, i, f"procedure {d['mean']:.1f} ± {d['sd']:.1f} ms", va="center",
                            fontsize=8)
                    drawn = True
                continue
            left = 0.0
            for k, (key, lab) in enumerate(STEPS):
                d = describe(x.get(key) for x in ms_)
                if not d.get("n"):
                    continue
                ax.barh(i, d["mean"], left=left, color=cmap(k), edgecolor="black", xerr=d["sd"] or None,
                        error_kw={"elinewidth": .7, "capsize": 2},
                        label=lab if lab not in ax.get_legend_handles_labels()[1] else None)
                if d["mean"] > .12:
                    ax.text(left + d["mean"] / 2, i, f"{d['mean']:.2f}", ha="center", va="center", fontsize=7)
                left += d["mean"]
                drawn = True
            f = describe(x.get("frozen_s") for x in ms_)
            if f.get("n"):
                ax.text(left + .05, i, f"frozen {f['mean']:.2f} s", va="center", fontsize=8)
        if not drawn:
            self.plt.close(fig)
            return []
        ax.set_yticks(range(len(self.modes)))
        ax.set_yticklabels([MODE_LABEL[m] for m in self.modes])
        ax.invert_yaxis()
        ax.set_xlabel("seconds (mean ± sd); traffic is frozen from checkpoint start to restore end")
        ax.set_title("Where the time goes")
        hl = dict(zip(*reversed(ax.get_legend_handles_labels())))           # label -> handle
        order = [lab for _, lab in STEPS if lab in hl]
        ax.legend([hl[l] for l in order], order, fontsize=7, ncol=6, loc="upper center", bbox_to_anchor=(.5, -.28))
        ax.grid(axis="y", visible=False)
        return self._save(fig, "05_steps")

    def power(self) -> List[Path]:
        """package (+DRAM) power of each host around the event, mean of the runs per mode"""
        grid = [x / 10 for x in range(-40, 101)]
        fig, axs = self.plt.subplots(1, 3, figsize=(13, 3.6), sharex=True)
        drawn = False
        for ax, (h, hl) in zip(axs, HOSTS):
            for m in self.modes:
                curves = []
                for r in self._by_mode(m):
                    s, ev = r.sampler(h), r.to_host(r.event, h)
                    if s is None or ev is None:
                        continue
                    pts = []
                    for x, y in zip(s.rows, s.rows[1:]):
                        e0 = (x.get("pkg_uj") or 0) + (x.get("dram_uj") or 0)
                        e1 = (y.get("pkg_uj") or 0) + (y.get("dram_uj") or 0)
                        d = e1 - e0
                        if d < 0 and s.max_range_uj:
                            d += s.max_range_uj
                        if y["t"] > x["t"] and d >= 0:
                            pts.append(((x["t"] + y["t"]) / 2 - ev, d / 1e6 / (y["t"] - x["t"])))
                    if len(pts) > 10:
                        curves.append([next((w for t, w in pts if t >= g), None) for g in grid])
                if not curves:
                    continue
                mean = [st.mean([c[i] for c in curves if c[i] is not None])
                        if any(c[i] is not None for c in curves) else None for i in range(len(grid))]
                ax.plot(grid, mean, color=MODE_COLOR[m], linewidth=1.2, label=f"{MODE_LABEL[m]} (n={len(curves)})")
                drawn = True
            ax.axvline(0, color="black", linewidth=.8)
            ax.set_title(f"{hl}: package + DRAM power")
            ax.set_xlabel("time from the event (s)")
        if not drawn:
            self.plt.close(fig)
            return []
        axs[0].set_ylabel("W (RAPL, 10 Hz)")
        axs[-1].legend(fontsize=7)
        return self._save(fig, "06_power")

    def _grouped_bars(self, keys: Sequence[Tuple[str, str]], title: str, ylabel: str, name: str,
                      note: str = "") -> List[Path]:
        fig, ax = self.plt.subplots(figsize=(max(6, 1.6 * len(keys) + 2), 4))
        w = .8 / max(len(self.modes), 1)
        drawn = False
        for i, m in enumerate(self.modes):
            ds = [describe(_val(r.m, k) for r in self._by_mode(m)) for k, _ in keys]
            if not any(d.get("n") for d in ds):
                continue
            xs = [k + (i - (len(self.modes) - 1) / 2) * w for k in range(len(keys))]
            ax.bar(xs, [d.get("mean") or 0 for d in ds], w, yerr=[d.get("sd") or 0 for d in ds], capsize=3,
                   color=MODE_COLOR[m], edgecolor="black", label=MODE_LABEL[m])
            drawn = True
        if not drawn:
            self.plt.close(fig)
            return []
        ax.axhline(0, color="black", linewidth=.8)
        ax.set_xticks(range(len(keys)))
        ax.set_xticklabels([lab for _, lab in keys])
        ax.set_ylabel(ylabel)
        ax.set_title(title + (f"\n{note}" if note else ""), fontsize=9)
        ax.legend(fontsize=7)
        ax.grid(axis="x", visible=False)
        return self._save(fig, name)

    def energy(self) -> List[Path]:
        return self._grouped_bars([(f"{h}_e_event_extra_j", hl) for h, hl in HOSTS],
                                  "Extra energy of the event over the host's baseline (mean ± sd)",
                                  "J in the interruption window", "07_energy",
                                  "values within ±0.5 J are at the noise level of 10 Hz RAPL")

    def cpu(self) -> List[Path]:
        return self._grouped_bars([(f"{h}_cpu_util_event", hl) for h, hl in HOSTS],
                                  "Host CPU busy during the interruption window", "fraction of all CPUs", "08_cpu")

    def network(self) -> List[Path]:
        return self._grouped_bars([(f"{h}_net_mb", hl) for h, hl in HOSTS],
                                  "LAN traffic during the whole procedure (hold to resume)", "MB (tx + rx)",
                                  "09_network", "includes the checkpoint copy for the cross-host migration")

    def signalling(self) -> List[Path]:
        return self._grouped_bars([(f"sig_{k}", k) for k in SIG],
                                  "Control-plane packets captured on the core during the run",
                                  "SCTP packets", "10_signalling",
                                  "E1/F1/NG in the CU-CP namespace, E2 in FlexRIC; whole capture, not only the event")

    def latency(self) -> List[Path]:
        return self._grouped_bars([(f"{s}_rtt_p99", lab) for s, lab, _ in SLICES],
                                  "RTT 99th percentile over the run, per slice", "ms", "11_rtt_p99")

    def load(self) -> List[Path]:
        """throughput of the optional iperf3 UDP downlink around the event"""
        fig, ax = self.plt.subplots(figsize=(9, 3.8))
        drawn = False
        for m in self.modes:
            for k, r in enumerate(self._by_mode(m)):
                ip = read_iperf(r.path / "iperf.json")
                if not ip or r.event is None:
                    continue
                pts = [(t - r.event, v) for t, v in ip["series"] if -5 <= t - r.event <= 10]
                if pts:
                    ax.plot(*zip(*pts), color=MODE_COLOR[m], alpha=.6, linewidth=1,
                            label=MODE_LABEL[m] if k == 0 else None)
                    drawn = True
        if not drawn:
            self.plt.close(fig)
            return []
        ax.axvline(0, color="black", linewidth=.8)
        ax.set_xlabel("time from the event (s)")
        ax.set_ylabel("eMBB downlink (Mbit/s)")
        ax.set_title("Throughput under load (iperf3 UDP, one line per run)")
        ax.legend(fontsize=7)
        return self._save(fig, "12_load")

    def overview(self) -> List[Path]:
        """one page for slides: interruption, duration, extra energy, signalling"""
        fig, axs = self.plt.subplots(2, 2, figsize=(11, 7))
        panels = [
            (axs[0, 0], "eMBB longest gap (s)", lambda r: r.get("embb_gap_s"), True),
            (axs[0, 1], "duration (s): frozen, or procedure", lambda r: r.get("frozen_s") if r["mode"] != "reloc"
                else (r.get("procedure_ms") or 0) / 1000 or None, True),
            (axs[1, 0], "extra energy, all hosts (J)", lambda r: sum(r.get(f"{h}_e_event_extra_j") or 0
                for h, _ in HOSTS) if any(r.get(f"{h}_e_event_extra_j") is not None for h, _ in HOSTS) else None, False),
            (axs[1, 1], "E1 SCTP packets per run", lambda r: r.get("sig_E1"), False),
        ]
        for ax, title, f, logy in panels:
            for i, m in enumerate(self.modes):
                d = describe(f(r.m) for r in self._by_mode(m))
                if not d.get("n"):
                    continue
                ax.bar(i, d["mean"], .6, yerr=d["sd"], capsize=3, color=MODE_COLOR[m], edgecolor="black")
                ax.text(i, d["mean"], f"{d['mean']:.3g}", ha="center", va="bottom", fontsize=7)
            if logy and ax.patches:
                ax.set_yscale("log")
                self._log(ax.yaxis)
            ax.set_title(title, fontsize=9)
            self._xticks(ax)
            ax.grid(axis="x", visible=False)
        fig.suptitle("E1 relocation (handover) vs container migration — mean ± sd", fontsize=11)
        return self._save(fig, "00_overview")

    def all(self) -> List[Path]:
        files: List[Path] = []
        for f in (self.overview, self.interruption, self.gap_ecdf, self.gap_vs_duration, self.timeline, self.steps,
                  self.power, self.energy, self.cpu, self.network, self.signalling, self.latency, self.load):
            try:
                files += f()
            except Exception:                      # one broken figure must not lose the others
                log.exception("figure %s failed", f.__name__)
        return files


# --------------------------------------------------------------------------- commands
def _load_all(paths: Sequence[str], merge: bool, modes: Optional[Sequence[str]]) -> Tuple[List[Run], List[str]]:
    runs, skipped = discover([Path(p) for p in paths])
    for r in runs:
        compute(r)
        if merge and r.mode in ("mig", "back"):
            r.mode = r.m["mode"] = "xmig"
    if modes:
        keep = set(modes) | ({"xmig"} if merge and {"mig", "back"} & set(modes) else set())
        runs = [r for r in runs if r.mode in keep]
    runs.sort(key=lambda r: (r.campaign, r.name))
    return runs, skipped


def cmd_analyze(a: argparse.Namespace) -> int:
    run = load_run(Path(a.run))
    if run is None:
        log.error("%s: not a run folder (needs meta.json or times.env with a known mode)", a.run)
        return 1
    m = compute(run)
    out = dict(m, event_co=run.event, window_co=list(run.window), off=run.off, kind=run.kind)
    (run.path / "run.json").write_text(json.dumps(out, indent=1), encoding="utf-8")
    if a.csv:
        write_rows([m], Path(a.csv), append=True)
    hosts = "  ".join(f"{h} {m[f'{h}_e_event_extra_j']:+} J" for h, _ in HOSTS
                      if m.get(f"{h}_e_event_extra_j") is not None)
    print(f"{run.name}: {run.mode}  gap eMBB {m.get('embb_gap_s')} s lost {m.get('embb_lost')}  "
          f"URLLC {m.get('urllc_gap_s')} s  mIoT {m.get('miot_gap_s')} s  frozen {m.get('frozen_s')}  {hosts}")
    return 0


def cmd_summary(a: argparse.Namespace) -> int:
    runs, skipped = _load_all(a.paths, a.merge_directions, a.modes)
    if not runs:
        log.error("no complete runs under %s", ", ".join(a.paths))
        return 1
    rows = [r.m for r in runs]
    table = summary_table(rows)
    print(table)
    if skipped:
        print(f"\nskipped ({len(skipped)}): " + ", ".join(Path(s).name for s in skipped))
    if a.out:
        out = Path(a.out)
        out.mkdir(parents=True, exist_ok=True)
        _write_tables(runs, skipped, out, table)
    return 0


def _write_tables(runs: List[Run], skipped: List[str], out: Path, table: str) -> None:
    rows = [r.m for r in runs]
    srcs = sorted({r.campaign for r in runs})
    head = (f"# CU-UP relocation vs container migration\n\n{len(runs)} runs from: {', '.join(srcs)}\n\n"
            "Cells: mean ± sd (number of runs). Medians, bootstrap 95% CIs of the median, min and max\n"
            "are in summary.csv; every run's numbers in runs.csv.\n\n")
    tail = ("\n\nSkipped (failed, incomplete, or made before times.env existed):\n"
            + "\n".join(f"- {s}" for s in skipped) + "\n") if skipped else "\n"
    (out / "summary.md").write_text(head + table + tail, encoding="utf-8")
    summary_csv(rows, out / "summary.csv")
    write_rows(rows, out / "runs.csv")


def cmd_plot(a: argparse.Namespace) -> int:
    runs, skipped = _load_all(a.paths, a.merge_directions, a.modes)
    if not runs:
        log.error("no complete runs under %s", ", ".join(a.paths))
        return 1
    out = Path(a.out) if a.out else Path(a.paths[0]) / "plots"
    out.mkdir(parents=True, exist_ok=True)
    try:
        figs = Figures(runs, out, a.formats, a.dpi)
    except ImportError:
        log.error("matplotlib is missing: pip install matplotlib (or sudo apt install python3-matplotlib)")
        return 1
    files = figs.all()
    table = summary_table([r.m for r in runs])
    _write_tables(runs, skipped, out, table)
    print(table)
    print(f"\n{len(runs)} runs, {len(files)} figure files, tables summary.md / summary.csv / runs.csv in {out}")
    if skipped:
        print(f"skipped ({len(skipped)}): " + ", ".join(Path(s).name for s in skipped))
    return 0


def main(argv: Optional[Sequence[str]] = None) -> int:
    if hasattr(sys.stdout, "reconfigure"):              # Windows consoles: never die on "±" or "→"
        sys.stdout.reconfigure(errors="replace")
    ap = argparse.ArgumentParser(prog="cuup_results.py", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-v", "--verbose", action="store_true")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("analyze", help="one run folder -> run.json (+ a row in --csv)")
    p.add_argument("run")
    p.add_argument("--csv", help="append the run's row to this CSV (header if new)")
    p.set_defaults(func=cmd_analyze)
    for name, func, hlp in (("summary", cmd_summary, "table per mode"), ("plot", cmd_plot, "all figures + tables")):
        p = sub.add_parser(name, help=hlp)
        p.add_argument("paths", nargs="+", help="campaign folders, results folders, or single runs")
        p.add_argument("--out", help="output folder (plot: default <first path>/plots)")
        p.add_argument("--modes", nargs="+", choices=("reloc", "cr", "mig", "back"), help="only these modes")
        p.add_argument("--merge-directions", action="store_true", help="mig + back as one cross-host mode")
        if name == "plot":
            p.add_argument("--formats", nargs="+", default=["png"], help="png pdf svg ... (default png)")
            p.add_argument("--dpi", type=int, default=150)
        p.set_defaults(func=func)
    a = ap.parse_args(argv)
    logging.basicConfig(level=logging.DEBUG if a.verbose else logging.INFO, format="%(levelname)s %(message)s")
    return a.func(a)


if __name__ == "__main__":
    sys.exit(main())
