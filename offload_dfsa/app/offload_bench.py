#!/usr/bin/env python3
"""offload-bench: one compute task, run locally (on the UE) or offloaded to a server
(edge or centraloffice), with the time of every step measured.

    offload_bench.py serve     [--port 5555] [--model /models/yolox_s.onnx]
    offload_bench.py client    --server HOST:PORT | local  [--dev IFACE] --kind sha|matmul|yolo
                               [--work W] [--payload BYTES] [--n N] [--interval S] [--warmup K]
                               [--timeout S] [--give-up S] [--out FILE.csv] [--tag TEXT]
    offload_bench.py calibrate [--kind sha|matmul|yolo] [--seconds S]
    offload_bench.py ping      --server HOST:PORT [--dev IFACE] [--n N]

Task kinds (all single-threaded, so a CPU quota or a slower core scales them directly):
    sha     SHA-256 over the payload, then over WORK MiB of a fixed buffer (hashlib, C).
            WORK is the knob for "work per task"; ~2.5 ms per MiB on a 1.9 GHz Xeon D core.
    matmul  WORK x WORK float32 matrix product (numpy, 1 BLAS thread), payload just carried.
    yolo    object detection on the payload, a JPEG frame: decode, letterbox, YOLOX (ONNX
            Runtime, 1 thread), decode + NMS. WORK is ignored; the model sets the cost.

Wire format (TCP, one persistent connection, requests in turn): a JSON header line
{"id", "kind", "work", "len"}, then LEN payload bytes; the reply is one JSON line with the
server's own times (monotonic, seconds): received, start, end, sent, its CPU time for the
task and a short result. The client measures everything else on its own clock, so no clock
synchronisation is needed:
    t_total   submit -> reply received
    t_server  received -> sent at the server (t_queue + t_compute + reply)
    t_net     t_total - t_server: uplink of the payload, downlink of the reply, radio and
              core network both ways
Tasks are idempotent: on a timeout or a broken connection the client reconnects and sends
the same task again (counted in "retries"; it gives up after --give-up seconds), so a frozen
or moving server costs time, not tasks.
"""
import argparse
import csv
import hashlib
import io
import json
import os
import socket
import socketserver
import statistics
import sys
import threading
import time

for _v in ("OMP_NUM_THREADS", "OPENBLAS_NUM_THREADS", "MKL_NUM_THREADS"):
    os.environ.setdefault(_v, "1")
if not os.access(os.environ.get("HOME", "/"), os.W_OK):    # docker exec -u UID: no home; ONNX Runtime
    os.environ["HOME"] = "/tmp"                             # wants one for its telemetry ID

MIB = 1 << 20
_BUF = None                       # 1 MiB fixed buffer for sha
_MATS = {}                        # matmul operands per size
_YOLO = {}                        # loaded detectors, by model path
DEFAULT_MODEL = os.environ.get("OFFLOAD_MODEL", "/models/yolox_s.onnx")
DEFAULT_IMAGE = os.environ.get("OFFLOAD_IMAGE", "/models/dog.jpg")
SO_BINDTODEVICE = 25


# ----------------------------------------------------------------------------- compute
def _buf():
    global _BUF
    if _BUF is None:
        _BUF = bytes(range(256)) * (MIB // 256)
    return _BUF


def task_sha(payload, work):
    h = hashlib.sha256(payload)
    whole = int(work)
    buf = _buf()
    for _ in range(whole):
        h.update(buf)
    rest = int((work - whole) * MIB)
    if rest > 0:
        h.update(buf[:rest])
    return h.hexdigest()[:16]


def task_matmul(payload, work):
    import numpy as np
    n = max(1, int(work))
    if n not in _MATS:
        rng = np.random.default_rng(n)
        _MATS[n] = (rng.random((n, n), dtype=np.float32), rng.random((n, n), dtype=np.float32))
    a, b = _MATS[n]
    c = a @ b
    return "%.6g" % float(c[0, 0])


class Yolo:
    """YOLOX (Megvii, Apache-2.0) exported to ONNX: input BGR 0-255, letterboxed with 114."""
    COCO = ("person bicycle car motorcycle airplane bus train truck boat traffic_light fire_hydrant "
            "stop_sign parking_meter bench bird cat dog horse sheep cow elephant bear zebra giraffe "
            "backpack umbrella handbag tie suitcase frisbee skis snowboard sports_ball kite "
            "baseball_bat baseball_glove skateboard surfboard tennis_racket bottle wine_glass cup "
            "fork knife spoon bowl banana apple sandwich orange broccoli carrot hot_dog pizza donut "
            "cake chair couch potted_plant bed dining_table toilet tv laptop mouse remote keyboard "
            "cell_phone microwave oven toaster sink refrigerator book clock vase scissors teddy_bear "
            "hair_drier toothbrush").split()

    def __init__(self, path):
        import numpy as np
        import onnxruntime as ort
        ort.set_default_logger_severity(3)        # errors only (no telemetry-ID warnings as non-root)
        so = ort.SessionOptions()
        so.intra_op_num_threads = 1
        so.inter_op_num_threads = 1
        so.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL
        self.sess = ort.InferenceSession(path, so, providers=["CPUExecutionProvider"])
        inp = self.sess.get_inputs()[0]
        self.name = inp.name
        self.h, self.w = int(inp.shape[2]), int(inp.shape[3])
        self.model = os.path.basename(path)
        grids, strides = [], []
        for s in (8, 16, 32):
            hs, ws = self.h // s, self.w // s
            xv, yv = np.meshgrid(np.arange(ws), np.arange(hs))
            g = np.stack((xv, yv), 2).reshape(1, -1, 2)
            grids.append(g)
            strides.append(np.full((*g.shape[:2], 1), s))
        self.grids = np.concatenate(grids, 1).astype(np.float32)
        self.strides = np.concatenate(strides, 1).astype(np.float32)

    def __call__(self, jpeg, conf=0.3, iou=0.45):
        import numpy as np
        from PIL import Image
        img = Image.open(io.BytesIO(jpeg)).convert("RGB")
        r = min(self.h / img.height, self.w / img.width)
        nw, nh = int(img.width * r), int(img.height * r)
        canvas = np.full((self.h, self.w, 3), 114, dtype=np.uint8)
        canvas[:nh, :nw] = np.asarray(img.resize((nw, nh), Image.BILINEAR))
        x = canvas[:, :, ::-1].transpose(2, 0, 1)[None].astype(np.float32)   # RGB -> BGR, CHW
        out = self.sess.run(None, {self.name: np.ascontiguousarray(x)})[0]
        out[..., :2] = (out[..., :2] + self.grids) * self.strides
        out[..., 2:4] = np.exp(out[..., 2:4]) * self.strides
        p = out[0]
        scores = p[:, 4:5] * p[:, 5:]
        cls = scores.argmax(1)
        sc = scores[np.arange(len(cls)), cls]
        keep = sc > conf
        if not keep.any():
            return "0"
        b, sc, cls = p[keep, :4], sc[keep], cls[keep]
        xyxy = np.stack((b[:, 0] - b[:, 2] / 2, b[:, 1] - b[:, 3] / 2,
                         b[:, 0] + b[:, 2] / 2, b[:, 1] + b[:, 3] / 2), 1) / r
        found = []
        for c in np.unique(cls):
            idx = np.where(cls == c)[0]
            for i in _nms(xyxy[idx], sc[idx], iou):
                found.append((float(sc[idx][i]), self.COCO[int(c)]))
        found.sort(reverse=True)
        return "%d:%s" % (len(found), ",".join(n for _, n in found[:5]))


def _nms(boxes, scores, thr):
    import numpy as np
    order = scores.argsort()[::-1]
    area = (boxes[:, 2] - boxes[:, 0]) * (boxes[:, 3] - boxes[:, 1])
    keep = []
    while order.size:
        i = order[0]
        keep.append(i)
        xx1 = np.maximum(boxes[i, 0], boxes[order[1:], 0])
        yy1 = np.maximum(boxes[i, 1], boxes[order[1:], 1])
        xx2 = np.minimum(boxes[i, 2], boxes[order[1:], 2])
        yy2 = np.minimum(boxes[i, 3], boxes[order[1:], 3])
        inter = np.maximum(0, xx2 - xx1) * np.maximum(0, yy2 - yy1)
        ovr = inter / (area[i] + area[order[1:]] - inter + 1e-9)
        order = order[1:][ovr <= thr]
    return keep


def model_path(model):
    """a model name (yolox_s, yolox_s.onnx) is looked up next to the default model"""
    if not model:
        return DEFAULT_MODEL
    if os.sep in model:
        return model
    name = model if model.endswith(".onnx") else model + ".onnx"
    return os.path.join(os.path.dirname(DEFAULT_MODEL), name)


def yolo(model=None):
    path = model_path(model)
    if path not in _YOLO:
        _YOLO[path] = Yolo(path)
    return _YOLO[path]


def compute(kind, payload, work, model=None):
    """run one task in this thread; returns (result, cpu_seconds)"""
    c0 = time.thread_time()
    if kind == "sha":
        res = task_sha(payload, work)
    elif kind == "matmul":
        res = task_matmul(payload, work)
    elif kind == "yolo":
        res = yolo(model)(payload)
    else:
        raise ValueError("unknown kind %r" % kind)
    return res, time.thread_time() - c0


# ----------------------------------------------------------------------------- wire
def recv_line(sock, maxlen=8192):
    data = bytearray()
    while True:
        ch = sock.recv(1)
        if not ch:
            raise ConnectionError("closed")
        if ch == b"\n":
            return bytes(data)
        data += ch
        if len(data) > maxlen:
            raise ValueError("header too long")


def recv_exact(sock, n):
    buf = bytearray(n)
    view = memoryview(buf)
    got = 0
    while got < n:
        k = sock.recv_into(view[got:], n - got)
        if k == 0:
            raise ConnectionError("closed")
        got += k
    return bytes(buf)


# ----------------------------------------------------------------------------- server
class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, addr, model):
        super().__init__(addr, Handler)
        self.lock = threading.Lock()      # one task computes at a time (the app has one core)
        self.model = model
        self.done = 0
        self.busy = 0.0


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        s = self.request
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        srv = self.server
        while True:
            try:
                hdr = json.loads(recv_line(s))
            except (ConnectionError, OSError, ValueError):
                return
            op = hdr.get("op", "task")
            if op == "ping":
                s.sendall(b'{"pong":1}\n')
                continue
            if op == "info":
                info = {"host": socket.gethostname(), "pid": os.getpid(), "model": srv.model,
                        "cpus": sorted(os.sched_getaffinity(0)), "done": srv.done, "busy_s": round(srv.busy, 3)}
                s.sendall((json.dumps(info) + "\n").encode())
                continue
            try:
                payload = recv_exact(s, int(hdr.get("len", 0)))
            except (ConnectionError, OSError):
                return
            t_recv = time.monotonic()
            with srv.lock:
                t_start = time.monotonic()
                try:
                    res, cpu = compute(hdr["kind"], payload, float(hdr.get("work", 0)), hdr.get("model"))
                    err = ""
                except Exception as e:  # report, keep serving
                    res, cpu, err = "", 0.0, repr(e)[:200]
                t_end = time.monotonic()
                srv.done += 1
                srv.busy += t_end - t_start
            rep = {"id": hdr.get("id"), "recv": t_recv, "start": t_start, "end": t_end,
                   "cpu": cpu, "res": res, "err": err}
            rep["sent"] = time.monotonic()
            try:
                s.sendall((json.dumps(rep) + "\n").encode())
            except OSError:
                return


def cmd_serve(a):
    os.environ["OFFLOAD_MODEL"] = a.model
    global DEFAULT_MODEL
    DEFAULT_MODEL = a.model
    mdir = os.path.dirname(a.model)                # load every model before the first task, not inside it
    for f in sorted(os.listdir(mdir)) if os.path.isdir(mdir) else []:
        if f.endswith(".onnx"):
            y = yolo(os.path.join(mdir, f))
            print("model %s, input %dx%d" % (y.model, y.w, y.h), flush=True)
    srv = Server(("0.0.0.0", a.port), a.model)
    print("offload-bench server on :%d, cpus %s, pid %d" % (a.port, sorted(os.sched_getaffinity(0)), os.getpid()),
          flush=True)
    srv.serve_forever()


# ----------------------------------------------------------------------------- client
def connect(server, dev, timeout):
    host, port = server.rsplit(":", 1)
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    if dev:
        s.setsockopt(socket.SOL_SOCKET, SO_BINDTODEVICE, dev.encode())
    s.settimeout(timeout)
    s.connect((host, int(port)))
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    return s


def make_payload(a):
    if a.kind == "yolo":
        from PIL import Image
        img = Image.open(a.image).convert("RGB")
        if a.resize:
            w, h = (int(v) for v in a.resize.lower().split("x"))
            img = img.resize((w, h), Image.BILINEAR)
        out = io.BytesIO()
        img.save(out, "JPEG", quality=a.quality)
        return out.getvalue()
    return (bytes(range(256)) * (a.payload // 256 + 1))[:a.payload]


COLS = ["tag", "placement", "server", "dev", "kind", "model", "work", "payload_b", "i", "warmup", "t_submit",
        "t_total", "t_server", "t_queue", "t_compute", "t_net", "cpu_srv", "cpu_client", "retries", "ok",
        "result", "error"]


def cmd_client(a):
    local = a.server == "local"
    payload = make_payload(a)
    if local and a.kind == "yolo":
        yolo(a.model)                               # load once, outside the measured tasks
    placement = a.placement or ("ue" if local else a.server)
    rows, sock = [], None
    out = open(a.out, "w", newline="") if a.out else None
    w = csv.DictWriter(out, fieldnames=COLS) if out else None
    if w:
        w.writeheader()
    t_next = time.monotonic()
    total = a.warmup + a.n
    for i in range(total):
        if a.interval > 0:
            now = time.monotonic()
            if now < t_next:
                time.sleep(t_next - now)
            t_next = max(t_next + a.interval, time.monotonic() - a.interval)
        row = {"tag": a.tag, "placement": placement, "server": a.server, "dev": a.dev or "", "kind": a.kind,
               "model": os.path.basename(model_path(a.model)) if a.kind == "yolo" else "", "work": a.work, "payload_b": len(payload), "i": i - a.warmup, "warmup": int(i < a.warmup),
               "t_submit": "%.6f" % time.time(), "retries": 0, "ok": 0, "error": ""}
        c0 = time.process_time()
        t0 = time.monotonic()
        if local:
            ts = time.monotonic()
            try:
                res, cpu = compute(a.kind, payload, a.work, a.model)
                row.update(ok=1, result=res, cpu_srv="%.6f" % cpu)
            except Exception as e:
                row.update(error=repr(e)[:200])
            te = time.monotonic()
            row.update(t_total="%.6f" % (te - t0), t_server="%.6f" % (te - ts), t_queue="0",
                       t_compute="%.6f" % (te - ts), t_net="0")
        else:
            req = {"id": i, "kind": a.kind, "work": a.work, "len": len(payload)}
            if a.kind == "yolo":
                req["model"] = a.model
            hdr = (json.dumps(req) + "\n").encode()
            while True:
                try:
                    if sock is None:
                        sock = connect(a.server, a.dev, a.timeout)
                    sock.sendall(hdr)
                    sock.sendall(payload)
                    rep = json.loads(recv_line(sock))
                    t1 = time.monotonic()
                    srv_t = rep["sent"] - rep["recv"]
                    row.update(ok=0 if rep.get("err") else 1, result=rep.get("res", ""), error=rep.get("err", ""),
                               t_total="%.6f" % (t1 - t0), t_server="%.6f" % srv_t,
                               t_queue="%.6f" % (rep["start"] - rep["recv"]),
                               t_compute="%.6f" % (rep["end"] - rep["start"]),
                               t_net="%.6f" % (t1 - t0 - srv_t), cpu_srv="%.6f" % rep["cpu"])
                    break
                except (OSError, ConnectionError, ValueError, KeyError) as e:
                    row["error"] = repr(e)[:200]
                    row["retries"] += 1
                    try:
                        sock and sock.close()
                    except OSError:
                        pass
                    sock = None
                    if time.monotonic() - t0 > a.give_up:
                        break
                    time.sleep(a.retry_wait)
            if not row["ok"] and "t_total" not in row:
                row["t_total"] = "%.6f" % (time.monotonic() - t0)
        row["cpu_client"] = "%.6f" % (time.process_time() - c0)
        if w:
            w.writerow(row)
            out.flush()
        rows.append(row)
    if sock:
        sock.close()
    if out:
        out.close()
    summary(rows, a)


def _q(v, p):
    v = sorted(v)
    return v[min(len(v) - 1, int(round(p * (len(v) - 1))))] if v else float("nan")


def summary(rows, a):
    m = [r for r in rows if not r["warmup"]]
    ok = [r for r in m if r["ok"]]
    f = lambda k: [float(r[k]) for r in ok if r.get(k) not in (None, "")]
    tot, net, comp = f("t_total"), f("t_net"), f("t_compute")
    what = ("model " + os.path.basename(model_path(a.model))) if a.kind == "yolo" else ("work %g" % a.work)
    line = ("%s %s %s %s payload %d B: %d/%d ok, retries %d | total ms median %.1f p95 %.1f | "
            "net median %.1f | compute median %.1f" % (
                a.tag or "-", rows[0]["placement"] if rows else "-", a.kind, what, int(rows[0]["payload_b"]) if rows else 0,
                len(ok), len(m), sum(int(r["retries"]) for r in m),
                1e3 * statistics.median(tot) if tot else float("nan"), 1e3 * _q(tot, .95),
                1e3 * statistics.median(net) if net else float("nan"),
                1e3 * statistics.median(comp) if comp else float("nan")))
    print(line, flush=True)


def cmd_calibrate(a):
    payload = make_payload(a)
    if a.kind == "yolo":
        yolo(a.model)
    work = a.work or (16.0 if a.kind == "sha" else 512)
    compute(a.kind, payload, work, a.model)        # warm
    n, t0 = 0, time.monotonic()
    cpu = 0.0
    while time.monotonic() - t0 < a.seconds:
        _, c = compute(a.kind, payload, work, a.model)
        cpu += c
        n += 1
    el = time.monotonic() - t0
    per = el / n
    print(json.dumps({"kind": a.kind, "work": work, "model": os.path.basename(model_path(a.model)) if a.kind == "yolo" else "", "payload_b": len(payload), "tasks": n,
                      "ms_per_task": round(1e3 * per, 3), "cpu_ms_per_task": round(1e3 * cpu / n, 3),
                      "ms_per_unit": round(1e3 * per / work, 4) if a.kind == "sha" else None,
                      "cpus": sorted(os.sched_getaffinity(0)), "host": socket.gethostname()}), flush=True)


def cmd_ping(a):
    s = connect(a.server, a.dev, a.timeout)
    rtts = []
    for _ in range(a.n):
        t0 = time.monotonic()
        s.sendall(b'{"op":"ping"}\n')
        recv_line(s)
        rtts.append(time.monotonic() - t0)
        time.sleep(0.05)
    s.sendall(b'{"op":"info"}\n')
    info = json.loads(recv_line(s))
    s.close()
    print("app RTT ms: median %.1f min %.1f max %.1f (n=%d)  server %s" % (
        1e3 * statistics.median(rtts), 1e3 * min(rtts), 1e3 * max(rtts), len(rtts), json.dumps(info)), flush=True)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("serve")
    s.add_argument("--port", type=int, default=5555)
    s.add_argument("--model", default=DEFAULT_MODEL)
    for name in ("client", "calibrate"):
        c = sub.add_parser(name)
        c.add_argument("--kind", choices=("sha", "matmul", "yolo"), default="sha")
        c.add_argument("--work", type=float, default=0.0, help="sha: MiB hashed; matmul: matrix size")
        c.add_argument("--payload", type=int, default=1000, help="bytes sent with each task (sha, matmul)")
        c.add_argument("--image", default=DEFAULT_IMAGE, help="yolo: the frame")
        c.add_argument("--resize", default="", help="yolo: WxH of the frame sent")
        c.add_argument("--quality", type=int, default=85, help="yolo: JPEG quality")
        c.add_argument("--model", default="", help="yolo: model name (yolox_nano, yolox_tiny, yolox_s) or path")
        if name == "client":
            c.add_argument("--server", required=True, help="HOST:PORT, or local")
            c.add_argument("--dev", default="", help="send through this interface (the UE's slice tunnel)")
            c.add_argument("--placement", default="", help="label: ue, edge, co")
            c.add_argument("--n", type=int, default=50)
            c.add_argument("--warmup", type=int, default=3)
            c.add_argument("--interval", type=float, default=0.0, help="start a task every S seconds (0: back to back)")
            c.add_argument("--timeout", type=float, default=10.0)
            c.add_argument("--give-up", type=float, default=30.0, help="seconds of retrying before a task counts as failed")
            c.add_argument("--retry-wait", type=float, default=0.2)
            c.add_argument("--out", default="")
            c.add_argument("--tag", default="")
        else:
            c.add_argument("--seconds", type=float, default=3.0)
    g = sub.add_parser("ping")
    g.add_argument("--server", required=True)
    g.add_argument("--dev", default="")
    g.add_argument("--n", type=int, default=20)
    g.add_argument("--timeout", type=float, default=5.0)
    a = p.parse_args()
    {"serve": cmd_serve, "client": cmd_client, "calibrate": cmd_calibrate, "ping": cmd_ping}[a.cmd](a)


if __name__ == "__main__":
    main()
