"""The agent's only way to Claude. It holds the real key (the agent never has it), allows one model, counts the money, and stops the
run if the first request isn't the known good one. Same key guard as the gas golf trial, plus that stop."""
import glob, http.client, http.server, json, os, sys, threading, time, uuid
from pathlib import Path
sys.path.insert(0, "/proxy")
from first_request import TOLERANCE, differences, identity, tokens

E = os.environ; FAKE = E.get("FAKE") or ""; MODE = E.get("CHECK") or ""          # CHECK: "record" (fake only), "paid" (the one cheap run) or empty (a real run)
CAP, TOTAL = float(E.get("USD_PER_RUN") or 0), float(E.get("USD_TOTAL") or 0); EARLY = float(E.get("EARLY") or 10)
KEY = open("/run/key").read().strip(); SPEND = Path("/spend"); STOP = SPEND / "STOPPED"; MODEL = E["MODEL"]
if MODE == "record" and not FAKE: raise SystemExit("recording is only for the pretend API")
KNOWN = Path(f"/known/{MODEL}.json"); GOOD = json.loads(KNOWN.read_text()) if KNOWN.exists() else None
def last(f): return max([json.loads(l).get("spent", 0) for l in open(f) if l.strip()] or [0])
BEFORE = sum(map(last, glob.glob("/spend/*.jsonl")))   # what earlier runs spent; runs on one machine go one at a time
RUN = f"{int(time.time())}-{uuid.uuid4().hex[:6]}"; LOG = open(SPEND / f"{RUN}.jsonl", "a", buffering=1)
PRICE = {"opus": (4, 20, 0.2), "sonnet": (2, 10, 0.1), "haiku": (0.5, 2.5, 0.05)}   # $ per 1M: in, out, cache read
lock = threading.Lock(); spent = held = 0.0; first = None   # first: None, then "sent", then "passed"
def price(m): return next((v for k, v in PRICE.items() if k in m), PRICE["opus"])
def cost(m, u):
    i, o, r = price(m); c = u.get("cache_creation") or {}; w5, w1 = c.get("ephemeral_5m_input_tokens"), c.get("ephemeral_1h_input_tokens")
    if w5 is None and w1 is None: w5, w1 = u.get("cache_creation_input_tokens") or 0, 0
    return ((u.get("input_tokens") or 0) * i + (w5 or 0) * i * 1.25 + (w1 or 0) * i * 2 + (u.get("cache_read_input_tokens") or 0) * r + (u.get("output_tokens") or 0) * o) / 1e6
def log(**k): LOG.write(json.dumps({"t": round(time.time(), 2), **k}) + "\n")
def stop(why): STOP.write_text("\n".join(why) + "\n"); log(stopped=why)   # stays on disk, so the runs after this one stop too

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def refuse(self, code, why, **k):
        log(refused=why, path=self.path[:200], **k)
        b = json.dumps({"type": "error", "error": {"type": "invalid_request_error", "message": why}}).encode()
        self.send_response(code); self.send_header("content-type", "application/json"); self.send_header("content-length", str(len(b))); self.send_header("connection", "close"); self.end_headers(); self.wfile.write(b); self.close_connection = True
    def nope(self): self.refuse(403, "not allowed", verb=self.command)
    do_GET = do_HEAD = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = do_CONNECT = nope

    def check_before(self, q):
        """Runs once, on the first request, before anything is sent on or paid for."""
        if FAKE: (SPEND / "first.json").write_text(json.dumps(q))   # kept on this machine, so check.py can show what changed
        if MODE == "record": return identity(q)
        if GOOD is None: return [f"there is no known good request for {MODEL}: run check.py first"]
        if not FAKE and MODE != "paid" and not GOOD.get("tokens"): return [f"{MODEL} has had no paid check yet: run check.py --paid first"]
        return differences(q, GOOD)

    def check_after(self, u):
        """The count Claude itself reports. A mismatch costs one request, not a whole test."""
        n = tokens(u); want = (GOOD or {}).get("tokens"); log(first_request_tokens=n, known_good=want)
        if MODE != "record" and (not FAKE or FAKE.startswith("tokens")) and want and abs(n - want) > TOLERANCE:
            stop([f"the first request was {n} tokens, the known good one {want}"])

    def do_POST(self):
        global spent, held, first
        path = self.path.split("?")[0]
        if path not in ("/v1/messages", "/v1/messages/count_tokens"): return self.nope()
        raw = self.rfile.read(int(self.headers.get("content-length") or 0))
        try: q = json.loads(raw); m = q["model"]
        except Exception: return self.refuse(400, "bad request")
        if not (m == MODEL or m.startswith("claude-haiku-5-5")) or q.get("fallbacks") or q.get("speed"): return self.refuse(403, "model not allowed", model=str(m)[:80])
        if path == "/v1/messages" and m == MODEL and not q.get("stream"): return self.refuse(400, "only streamed replies: a slow one that isn't streamed is dropped and paid for twice")
        mine = False
        with lock:
            if path == "/v1/messages" and m == MODEL and first is None and not STOP.exists():
                first = "sent"; mine = True; why = self.check_before(q)
                if why: stop(why)
            if STOP.exists(): bad = True
            else: bad = False
        if bad: return self.refuse(400, "stopped by the first-request check: " + STOP.read_text().split("\n")[0], check=True)
        worst = 0.0
        if path == "/v1/messages":
            i, o, _ = price(m); worst = (len(raw) / 3 * i * 0.25 + int(q.get("max_tokens") or 0) * o) / 1e6 + 0.02   # most of the prompt is read from cache
            with lock:
                over = not FAKE and (spent + held + worst > CAP or BEFORE + spent + held + worst > TOTAL)
                if not over: held += worst
                elif mine: first = None   # refused before it was sent, so the next one is checked instead
            if over: return self.refuse(400, "this run's cost limit is reached", spent=round(spent, 4), cost_limit=True)
        t0 = time.time(); u = {}; status = None; ended = False; log(asked=path, model=m, turn=len(q.get("messages") or []))
        try:
            h = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "x-api-key", "authorization", "accept-encoding", "content-length", "connection", "proxy-connection")}
            h["x-api-key"] = KEY; h["accept-encoding"] = "identity"
            c = http.client.HTTPConnection("127.0.0.1:8898", timeout=900) if FAKE else http.client.HTTPSConnection("api.anthropic.com", 443, timeout=900); c.request("POST", self.path, raw, h)
            # Harbor's network guard drops a plain HTTP reply that takes over 15 s to start, so a slow one is started early with a ping
            self.started = False; self.gate = threading.Lock(); early = threading.Timer(EARLY, self.early, ()) if q.get("stream") else None
            if early: early.start()
            r = c.getresponse(); status = r.status
            if early: early.cancel()
            with self.gate: begun, self.started = self.started, True
            if not begun:
                self.send_response(status)
                for k, v in r.getheaders():
                    if k.lower() not in ("transfer-encoding", "content-length", "connection"): self.send_header(k, v)
                self.send_header("connection", "close"); self.end_headers()
            self.close_connection = True; stream = "event-stream" in (r.getheader("content-type") or ""); body = b""
            while d := (r.readline() if stream else r.read1(65536)):
                if stream:
                    if d.startswith(b"data:"):
                        try: e = json.loads(d[5:])
                        except ValueError: e = {}
                        if e.get("type") == "message_start":
                            u.update(e["message"].get("usage") or {})
                            if mine: self.check_after(u); mine = False
                        elif e.get("type") == "message_delta": u.update({k: v for k, v in (e.get("usage") or {}).items() if v is not None})
                        elif e.get("type") == "message_stop": ended = True
                else: body += d
                if begun and not stream: continue   # an error after an early start goes out as an error event, below
                self.wfile.write(d); self.wfile.flush()
            if not stream:
                if begun: self.wfile.write(b"event: error\ndata: " + json.dumps(json.loads(body)).encode() + b"\n\n")
                ended = True
                try: u = json.loads(body).get("usage") or {}
                except ValueError: pass
        except Exception as e: log(error=type(e).__name__)
        finally:
            with lock:
                held -= worst
                # a request cut off part way is charged at its worst case
                got = 0.0 if FAKE or path != "/v1/messages" or (status and status >= 400) else cost(m, u) if ended and u else worst
                spent += got; s = spent
                if mine: first = None   # no answer came, so the retry is checked instead
            log(path=path, model=m, status=status, seconds=round(time.time() - t0, 1), usd=round(got, 5), spent=round(s, 5), complete=ended, usage=u)
    def early(self):
        with self.gate:
            if self.started: return
            self.started = True; log(early_start=True)
            self.send_response(200); self.send_header("content-type", "text/event-stream"); self.send_header("connection", "close"); self.end_headers()
            self.wfile.write(b'event: ping\ndata: {"type": "ping"}\n\n'); self.wfile.flush()
class S(http.server.ThreadingHTTPServer): daemon_threads = True
S(("0.0.0.0", 8899), H).serve_forever()
