"""The agent's only way out: a local stand-in for the Claude API.
It adds the real key (the agent never has it), allows this run's model only, and keeps count of the money.
It refuses any request that could take the run past the hard cap, however the request was made.
It saves the first full request, so we can read what the model was told.
usage: proxy.py <log.jsonl> <model> <hard cap in $> <first request file>     key on stdin"""
import http.client, http.server, json, os, sys, threading, time
LOG, MODEL, CAP = open(sys.argv[1], "a", buffering=1), sys.argv[2], float(sys.argv[3])
FIRST = sys.argv[4]
KEY = sys.stdin.readline().strip(); HOST = "api.anthropic.com"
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
        global spent, held
        path = self.path.split("?")[0]
        if path not in ("/v1/messages", "/v1/messages/count_tokens"): return self.nope()
        raw = self.rfile.read(int(self.headers.get("content-length") or 0))
        try: q = json.loads(raw); m = q["model"]
        except Exception: return self.refuse(400, "bad request")
        if not (m == MODEL or m.startswith("claude-haiku-5-5")) or q.get("fallbacks") or q.get("speed"): return self.refuse(403, "model not allowed", model=str(m)[:80])
        if path == "/v1/messages" and q.get("tools") and m == MODEL and not os.path.exists(FIRST): open(FIRST, "wb").write(raw)
        if any(str(t.get("type", "")).startswith(("web_search", "web_fetch")) for t in q.get("tools") or []): return self.refuse(403, "no web search")
        worst = 0.0
        if path == "/v1/messages":
            i, o, _ = price(m); worst = (len(raw) / 3 * i * 0.25 + int(q.get("max_tokens") or 0) * o) / 1e6 + 0.02   # most of the prompt is read from cache
            with lock:
                if spent + held + worst > CAP: over = True
                else: over = False; held += worst
            if over: return self.refuse(400, "this run's cost limit is reached", spent=round(spent, 4), cost_limit=True)
        t0 = time.time(); u = {}; status = None; ended = False
        try:
            h = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "x-api-key", "authorization", "accept-encoding", "content-length", "connection", "proxy-connection")}
            h["x-api-key"] = KEY; h["accept-encoding"] = "identity"
            c = http.client.HTTPSConnection(HOST, 443, timeout=900); c.request("POST", self.path, raw, h); r = c.getresponse(); status = r.status
            self.send_response(status)
            for k, v in r.getheaders():
                if k.lower() not in ("transfer-encoding", "content-length", "connection"): self.send_header(k, v)
            self.send_header("connection", "close"); self.end_headers(); self.close_connection = True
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
                self.wfile.write(d); self.wfile.flush()
            if not stream:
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
class S(http.server.ThreadingHTTPServer): daemon_threads = True
S(("127.0.0.1", 8899), H).serve_forever()
