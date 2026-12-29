"""The agent's only way out: a local stand-in for the Claude API.
It adds the real key (the agent never has it), allows this run's model only, and keeps count of the money.
It refuses any request that could take the run past the hard cap, however the request was made.
From the main test's proxy.py. Changed for Harbor: it runs as a sidecar, one per run, so the key and caps come from mounted files and
settings; the run's model is the first one asked for; and a second cap covers every run that shares /spend."""
import glob, http.client, http.server, json, os, threading, time, uuid
CAP, TOTAL, MODEL = 4.9, float(os.environ.get("GG_TOTAL_CAP") or 0), None
MODELS = ("claude-opus-5-5", "claude-opus-5-6", "claude-sonnet-5-5", "claude-sonnet-5-6")
KEY = open("/run/key").read().strip(); MOCK = os.environ.get("GG_MOCK"); HOST = "api.anthropic.com"
def last(f):
    v = [json.loads(l).get("spent", 0) for l in open(f) if l.strip()]; return max(v or [0])
BEFORE = sum(map(last, glob.glob("/spend/*.jsonl")))   # what earlier runs spent; runs on one machine go one at a time
LOG = open(f"/spend/{int(time.time())}-{uuid.uuid4().hex[:6]}.jsonl", "a", buffering=1)
PRICE = {"opus": (4, 20, 0.2), "sonnet": (2, 10, 0.1), "haiku": (0.5, 2.5, 0.05)}   # $ per 1M: in, out, cache read (haiku at its long-prompt price)
lock = threading.Lock(); spent = 0.0; held = 0.0
def price(m): return next((v for k, v in PRICE.items() if k in m), PRICE["opus"])
def cost(m, u):
    i, o, r = price(m); c = u.get("cache_creation") or {}
    w5, w1 = c.get("ephemeral_5m_input_tokens"), c.get("ephemeral_1h_input_tokens")
    if w5 is None and w1 is None: w5, w1 = u.get("cache_creation_input_tokens") or 0, 0
    return ((u.get("input_tokens") or 0) * i + (w5 or 0) * i * 1.25 + (w1 or 0) * i * 2 + (u.get("cache_read_input_tokens") or 0) * r + (u.get("output_tokens") or 0) * o) / 1e6
def log(**k): LOG.write(json.dumps({"t": round(time.time(), 2), **k}) + "\n")
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def refuse(self, code, why, **k):
        log(refused=why, path=self.path[:200], **k)
        b = json.dumps({"type": "error", "error": {"type": "permission_error", "message": why}}).encode()
        self.send_response(code); self.send_header("content-type", "application/json"); self.send_header("content-length", str(len(b))); self.send_header("connection", "close"); self.end_headers(); self.wfile.write(b); self.close_connection = True
    def nope(self): self.refuse(403, "not allowed", verb=self.command)
    do_GET = do_HEAD = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = do_CONNECT = nope
    def do_POST(self):
        global spent, held, MODEL
        path = self.path.split("?")[0]
        if path not in ("/v1/messages", "/v1/messages/count_tokens"): return self.nope()
        raw = self.rfile.read(int(self.headers.get("content-length") or 0))
        try: q = json.loads(raw); m = q["model"]
        except Exception: return self.refuse(400, "bad request")
        with lock:
            if MODEL is None and m in MODELS: MODEL = m
        if not (m == MODEL or m.startswith("claude-haiku-5-5")) or q.get("fallbacks") or q.get("speed"): return self.refuse(403, "model not allowed", model=str(m)[:80])
        worst = 0.0
        if path == "/v1/messages":
            i, o, _ = price(m); worst = (len(raw) / 3 * i * 0.25 + int(q.get("max_tokens") or 0) * o) / 1e6 + 0.02   # most of the prompt is read from cache
            with lock:
                if spent + held + worst > CAP or BEFORE + spent + held + worst > TOTAL: over = True
                else: over = False; held += worst
            if over: return self.refuse(400, "this run's cost limit is reached", spent=round(spent, 4), cost_limit=True)
        t0 = time.time(); u = {}; status = None; ended = False
        if MOCK is not None and MOCK != "": return self.mock(q, worst)
        try:
            up = os.environ.get("GG_UPSTREAM")   # a pretend API, for free rehearsals
            h = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "x-api-key", "authorization", "accept-encoding", "content-length", "connection", "proxy-connection")}
            h["x-api-key"] = KEY; h["accept-encoding"] = "identity"
            c = http.client.HTTPConnection(up, timeout=900) if up else http.client.HTTPSConnection(HOST, 443, timeout=900); c.request("POST", self.path, raw, h)
            # Harbor's network guard drops a plain HTTP reply that takes over 15 s to start, so a slow one is started early with a ping
            early = threading.Timer(10, self.early, ()) if q.get("stream") else None; self.started = False; self.gate = threading.Lock()
            if early: early.start()
            r = c.getresponse(); status = r.status
            if early: early.cancel()
            with self.gate: begun, self.started = self.started, True
            if not begun:
                self.send_response(status)
                for k, v in r.getheaders():
                    if k.lower() not in ("transfer-encoding", "content-length", "connection"): self.send_header(k, v)
                self.send_header("connection", "close"); self.end_headers()
            self.close_connection = True
            stream = "event-stream" in (r.getheader("content-type") or ""); body = b""
            while True:
                d = r.readline() if stream else r.read1(65536)
                if not d: break
                if stream:
                    if d.startswith(b"data:"):
                        try: e = json.loads(d[5:])
                        except ValueError: e = {}
                        if e.get("type") == "message_start": u.update(e["message"].get("usage") or {})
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
                got = 0.0 if path != "/v1/messages" or (status and status >= 400) else cost(m, u) if ended and u else worst
                spent += got; s = spent
            log(path=path, model=m, status=status, seconds=round(time.time() - t0, 1), started=round(t0, 2), usd=round(got, 5), spent=round(s, 5), complete=ended, usage=u)
    def early(self):
        with self.gate:
            if self.started: return
            self.started = True; log(early_start=True)
            self.send_response(200); self.send_header("content-type", "text/event-stream"); self.send_header("connection", "close"); self.end_headers()
            self.wfile.write(b'event: ping\ndata: {"type": "ping"}\n\n'); self.wfile.flush()
    def mock(self, q, worst):
        """A pretend model for free rehearsals: runs the shell command in GG_MOCK once, then stops."""
        global held
        with lock: held -= worst
        log(mock=True, path=self.path, model=q["model"], tools=[t.get("name") for t in q.get("tools") or []], effort=q.get("output_config"), max_tokens=q.get("max_tokens"), thinking=q.get("thinking"))
        if MOCK.startswith("HTTP "):   # pretend the API is failing
            kind, why = {"401": ("authentication_error", "invalid x-api-key"), "429": ("rate_limit_error", "This request would exceed your account's rate limit. Please try again later."), "529": ("overloaded_error", "Overloaded")}.get(MOCK[5:], ("api_error", "Internal server error"))   # the real API's words, since Harbor reads them to label a failure
            b = json.dumps({"type": "error", "error": {"type": kind, "message": why}}).encode()
            self.send_response(int(MOCK[5:])); self.send_header("content-type", "application/json"); self.send_header("content-length", str(len(b))); self.send_header("connection", "close"); self.end_headers(); self.wfile.write(b); self.close_connection = True; return
        if MOCK.startswith("SLOW "): time.sleep(float(MOCK[5:]))   # pretend the model thinks for a while
        done = any(isinstance(x["content"], list) and any(c.get("type") == "tool_result" for c in x["content"]) for x in q["messages"])
        block, delta = ({"type": "text", "text": ""}, {"type": "text_delta", "text": "done"}) if done or not q.get("tools") else ({"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {}}, {"type": "input_json_delta", "partial_json": json.dumps({"command": MOCK, "timeout": 600000})})
        ev = [{"type": "message_start", "message": {"id": "msg_1", "type": "message", "role": "assistant", "model": q["model"], "content": [], "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}},
              {"type": "content_block_start", "index": 0, "content_block": block}, {"type": "content_block_delta", "index": 0, "delta": delta}, {"type": "content_block_stop", "index": 0},
              {"type": "message_delta", "delta": {"stop_reason": "end_turn" if block["type"] == "text" else "tool_use", "stop_sequence": None}, "usage": {"output_tokens": 1}}, {"type": "message_stop"}]
        b = "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in ev).encode()
        self.send_response(200); self.send_header("content-type", "text/event-stream"); self.send_header("content-length", str(len(b))); self.send_header("connection", "close"); self.end_headers(); self.wfile.write(b); self.close_connection = True
class S(http.server.ThreadingHTTPServer): daemon_threads = True
S(("0.0.0.0", 8899), H).serve_forever()
