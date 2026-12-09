#!/usr/bin/env python3
"""analyze-run.py <run_dir> [campaign.csv]   -- run on the CENTRALOFFICE
One experiment run collected by testbed-ctl.sh campaign:
  <run>/meta.json            mode, clock offsets of the hosts vs the core
  <run>/exp/                 the cr-test.sh / cr-migrate.sh results (times.env, ping.txt, summary.txt, reloc_status.json)
  <run>/ping_urllc.txt, ping_miot.txt   the other two slices, 100 pings/s
  <run>/samplers/{core,co,edge}.csv     metrics-sampler.sh, each in its own clock
  <run>/core/signalling.txt  SCTP packets per interface (E1/F1/NG/E2) seen on the core
  <run>/iperf.json           optional UDP load (iperf3 -R)
Writes <run>/run.json and appends one row to campaign.csv (header if new).
Windows: "event" = the interruption window (cr/mig: checkpoint start -> restore
done, the CU-UP is frozen; reloc: the CU-CP procedure +-0.5 s). Energies are
the package (+DRAM) energy in the window, and the extra over the power the host
drew in the seconds before the run started its event (baseline)."""
import csv, json, os, re, sys

run = sys.argv[1]
camp_csv = sys.argv[2] if len(sys.argv) > 2 else None
P = lambda *a: os.path.join(run, *a)
meta = json.load(open(P("meta.json")))
off = meta.get("off", {})                       # host clock - core clock, seconds
mode = meta.get("mode", "?")

def kv(path):
    d = {}
    if os.path.exists(path):
        for tok in open(path).read().split():
            if "=" in tok:
                k, v = tok.split("=", 1)
                try: d[k] = float(v)
                except ValueError: d[k] = v
    return d

T = kv(P("exp", "times.env"))                   # centraloffice clock
def to_host(t, h):                              # centraloffice time -> host h clock
    return None if t is None else t - off.get("co", 0.0) + off.get(h, 0.0)

# ---- event window (centraloffice clock) ----
if str(T.get("mode", "")).startswith(("cr", "mig")):
    w0, w1 = T.get("t0"), T.get("t_rest")
    full = (T.get("th"), T.get("t5", T.get("t_rest")))
else:  # reloc: CU-CP "complete" from reloc-ctl (core clock)
    w0 = w1 = None
    try:
        st = json.load(open(P("exp", "reloc_status.json")))
        r = max(st.get("runs") or [], key=lambda r: r["id"])
        if r.get("complete"):
            c = r["complete"] + off.get("co", 0.0)     # core -> centraloffice clock
            pm = (r.get("procedure_ms") or 0) / 1000.0
            w0, w1 = c - pm - 0.5, c + 0.5
    except Exception:
        pass
    full = (w0, w1)

# ---- pings ----
def ping(path):
    ts, rtt, sent = [], [], None
    if not os.path.exists(path): return {}
    for line in open(path, errors="replace"):
        m = re.match(r"\[(\d+\.\d+)\].*time=([\d.]+) ms", line)
        if m: ts.append(float(m.group(1))); rtt.append(float(m.group(2)))
        m = re.match(r"(\d+) packets transmitted", line)
        if m: sent = int(m.group(1))
    if not ts: return {"sent": sent, "recv": 0}
    gaps = [b - a for a, b in zip(ts, ts[1:])]
    g = max(gaps) if gaps else 0.0
    s = sorted(rtt); q = lambda p: s[min(len(s) - 1, int(p * len(s)))]
    return {"sent": sent, "recv": len(ts), "lost": (sent or len(ts)) - len(ts), "gap_s": round(g, 3),
            "rtt_p50": q(.5), "rtt_p99": q(.99), "rtt_max": s[-1]}
pings = {"embb": ping(P("exp", "ping.txt")), "urllc": ping(P("ping_urllc.txt")), "miot": ping(P("ping_miot.txt"))}

# ---- samplers ----
def sampler(h):
    f = P("samplers", f"{h}.csv")
    if not os.path.exists(f): return None
    hdr = open(f).readline()
    m = re.search(r"max_range_uj=(\d+)", hdr); maxr = int(m.group(1)) if m else 0
    rows = [r for r in csv.DictReader(l for l in open(f) if not l.startswith("#"))]
    num = lambda v: float(v) if v not in ("", None) else None
    data = [{k: num(v) for k, v in r.items()} for r in rows]
    return data, maxr

def energy(rows, maxr, a, b, key="pkg_uj"):
    """J between host-clock times a..b (sum of increments, wraps handled)."""
    sel = [r for r in rows if r[key] is not None and a <= r["t"] <= b]
    e = 0.0
    for x, y in zip(sel, sel[1:]):
        d = y[key] - x[key]
        if d < 0 and maxr: d += maxr
        e += max(d, 0)
    return e / 1e6, (sel[-1]["t"] - sel[0]["t"]) if len(sel) > 1 else 0.0

def delta(rows, key, a, b):
    sel = [r for r in rows if r.get(key) is not None and a <= r["t"] <= b]
    return (sel[-1][key] - sel[0][key]) if len(sel) > 1 else None

hosts = {}
for h in ("core", "co", "edge"):
    s = sampler(h)
    if not s or w0 is None: continue
    rows, maxr = s
    a, b = to_host(w0, h), to_host(w1, h)
    if b - a < 0.15: b = a + 0.15               # at least ~2 samples
    t_first = rows[0]["t"]
    eb, db = energy(rows, maxr, t_first, a - 0.3)      # baseline before the event
    pbase = eb / db if db > 0 else None
    ew, dw = energy(rows, maxr, a, b)
    dram = energy(rows, maxr, a, b, "dram_uj")[0] if rows[0].get("dram_uj") is not None else None
    fa, fb = to_host(full[0], h), to_host(full[1], h)
    ef = energy(rows, maxr, fa, fb)[0] if fa and fb else None
    busy, tot = delta(rows, "cpu_busy", a, b), delta(rows, "cpu_total", a, b)
    ct = delta(rows, "ct_cpu_us", fa or a, fb or b)
    hosts[h] = {
        "p_base_w": round(pbase, 2) if pbase else None,
        "e_event_j": round(ew, 3), "e_event_extra_j": round(ew - (pbase or 0) * dw, 3),
        "e_dram_event_j": round(dram, 3) if dram is not None else None,
        "e_full_j": round(ef, 3) if ef is not None else None,
        "cpu_util_event": round(busy / tot, 3) if busy and tot else None,
        "cuup_cpu_s_full": round(ct / 1e6, 3) if ct is not None else None,
        "net_tx_mb_full": round((delta(rows, "net_tx", fa or a, fb or b) or 0) / 1e6, 3),
        "net_rx_mb_full": round((delta(rows, "net_rx", fa or a, fb or b) or 0) / 1e6, 3),
    }

# ---- signalling, checkpoint size, load ----
sig = {}
if os.path.exists(P("core", "signalling.txt")):
    for line in open(P("core", "signalling.txt")):
        p = line.split()
        if len(p) == 2 and p[1].isdigit(): sig[p[0]] = int(p[1])
summ = open(P("exp", "summary.txt")).read() if os.path.exists(P("exp", "summary.txt")) else ""
m = re.search(r"([\d.,]+)\s*MB", summ) or re.search(r"checkpoint size ([\d.,]+)M", summ)
ckpt_mb = float(m.group(1).replace(",", ".")) if m else None
proc = None
m = re.search(r"procedure_ms ([\d.]+)", summ)
if m: proc = float(m.group(1))
load = {}
if os.path.exists(P("iperf.json")):
    try:
        j = json.load(open(P("iperf.json")))
        iv = [x["sum"]["bits_per_second"] / 1e6 for x in j.get("intervals", [])]
        end = j.get("end", {}).get("sum", {})
        load = {"mbps_mean": round(sum(iv) / len(iv), 2) if iv else None, "mbps_min": round(min(iv), 2) if iv else None,
                "zero_intervals": sum(1 for x in iv if x < 0.01), "lost_pct": end.get("lost_percent")}
    except Exception as e:
        load = {"error": str(e)[:80]}

steps = {}
if T:
    g = lambda a, b: round(T[b] - T[a], 3) if a in T and b in T else None
    if mode in ("cr",):
        steps = {"hold_s": g("th", "t0"), "dump_s": g("t0", "t1"), "restore_s": g("t1", "t_rest")}
    elif mode.startswith("mig") or mode == "back":
        steps = {"hold_s": g("th", "t0"), "dump_s": g("t0", "t1"), "copy_s": g("t1", "t2"), "redirect_s": g("t2", "t3"),
                 "restore_s": g("t3", "t_rest"), "resume_s": g("t_rest", "t5")}
frozen = round(w1 - w0, 3) if w0 is not None and w1 is not None and mode != "reloc" else None

# event_co: when the interruption starts (centraloffice clock): checkpoint start, or the relocation procedure start
event = (w0 + 0.5) if (mode == "reloc" and w0 is not None) else w0
out = {"run": os.path.basename(run.rstrip("/")), "mode": mode, "event_co": event, "window_co": [w0, w1],
       "off": off, "frozen_s": frozen, "procedure_ms": proc,
       "checkpoint_mb": ckpt_mb, "steps": steps, "pings": pings, "hosts": hosts, "signalling": sig, "load": load}
json.dump(out, open(P("run.json"), "w"), indent=1)

if camp_csv:
    row = {"run": out["run"], "mode": mode, "frozen_s": frozen, "procedure_ms": proc, "checkpoint_mb": ckpt_mb}
    row.update(steps)
    for s, d in pings.items():
        for k in ("gap_s", "lost", "sent", "rtt_p99"): row[f"{s}_{k}"] = d.get(k)
    for h, d in hosts.items():
        for k in ("p_base_w", "e_event_j", "e_event_extra_j", "e_full_j", "cpu_util_event", "cuup_cpu_s_full", "net_tx_mb_full", "net_rx_mb_full"):
            row[f"{h}_{k}"] = d.get(k)
    for k in ("E1", "F1", "NG", "E2"): row[f"sig_{k}"] = sig.get(k)
    for k, v in load.items(): row[f"load_{k}"] = v
    cols = ["run", "mode", "frozen_s", "procedure_ms", "checkpoint_mb", "hold_s", "dump_s", "copy_s", "redirect_s", "restore_s", "resume_s"]
    cols += [f"{s}_{k}" for s in ("embb", "urllc", "miot") for k in ("gap_s", "lost", "sent", "rtt_p99")]
    cols += [f"{h}_{k}" for h in ("core", "co", "edge") for k in ("p_base_w", "e_event_j", "e_event_extra_j", "e_full_j", "cpu_util_event", "cuup_cpu_s_full", "net_tx_mb_full", "net_rx_mb_full")]
    cols += [f"sig_{k}" for k in ("E1", "F1", "NG", "E2")] + ["load_mbps_mean", "load_mbps_min", "load_zero_intervals", "load_lost_pct"]
    new = not os.path.exists(camp_csv)
    with open(camp_csv, "a", newline="") as f:
        w = csv.DictWriter(f, fieldnames=cols, extrasaction="ignore")
        if new: w.writeheader()
        w.writerow(row)

e = pings["embb"]
print(f"{out['run']}: {mode}  gap eMBB {e.get('gap_s')} s lost {e.get('lost')}  "
      f"URLLC {pings['urllc'].get('gap_s')} s  mIoT {pings['miot'].get('gap_s')} s  frozen {frozen}  "
      + "  ".join(f"{h} +{d['e_event_extra_j']} J" for h, d in hosts.items()))
