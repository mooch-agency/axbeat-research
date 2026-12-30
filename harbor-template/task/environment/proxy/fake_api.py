"""A pretend Claude API, so checks cost nothing. FAKE is "ok", "slow 25" (seconds before each reply) or "tokens 8158" (the count it reports)."""
import http.server, json, os, time
KIND, _, N = os.environ.get("FAKE", "ok").partition(" ")
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        q = json.loads(self.rfile.read(int(self.headers["content-length"])))
        if KIND == "slow": time.sleep(float(N))
        ev = [{"type": "message_start", "message": {"id": "msg_1", "type": "message", "role": "assistant", "model": q["model"], "content": [], "stop_reason": None, "stop_sequence": None,
                                                    "usage": {"input_tokens": int(N) if KIND == "tokens" else 1, "output_tokens": 1}}},
              {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}, {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "done"}},
              {"type": "content_block_stop", "index": 0}, {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 1}}, {"type": "message_stop"}]
        b = "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in ev).encode()
        self.send_response(200); self.send_header("content-type", "text/event-stream"); self.send_header("content-length", str(len(b))); self.end_headers()
        try: self.wfile.write(b)
        except OSError: pass
if __name__ == "__main__": http.server.ThreadingHTTPServer(("127.0.0.1", 8898), H).serve_forever()
