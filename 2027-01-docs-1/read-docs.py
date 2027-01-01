"""Free: fetch an L2's docs as text, where its robots.txt allows, so a person can look for answers. No agent.
Uses llms-full.txt; without one, fetches the pages named in llms.txt and the sitemap. Usage: read-docs.py <out> <site>"""
import re, sys, time, urllib.parse, urllib.request, urllib.error, urllib.robotparser, html
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
UA, CAP = "axbeat-docs-check/1", 500
site = sys.argv[2].replace("~", "/").rstrip("/"); host = site.split("/")[0]; base = "https://" + site
out = Path(sys.argv[1]) / site.replace("/", "_"); out.mkdir(parents=True)
def get(u, t=60):
    try:
        with urllib.request.urlopen(urllib.request.Request(u, headers={"User-Agent": UA, "Accept": "text/markdown, text/html;q=0.8, */*;q=0.5"}), timeout=t) as r:
            return r.status, r.headers.get("content-type", ""), r.read(20_000_000).decode("utf8", "replace")
    except urllib.error.HTTPError as e: return e.code, "", ""
    except Exception as e: return 0, type(e).__name__, ""
s, ct, rob = get(f"https://{host}/robots.txt"); (out / "robots.txt").write_text(rob)
rp = urllib.robotparser.RobotFileParser(); rp.parse(rob.splitlines() if "html" not in ct else [])
ok = lambda u: rp.can_fetch(UA, u)
print(site, "robots", s, "allowed" if ok(base + "/") else "NOT ALLOWED")
if s == 0 or s >= 500 or not ok(base + "/"): raise SystemExit
def text(ct, b):
    if "html" not in ct: return b
    b = re.sub(r"(?is)<(script|style|nav|svg)\b.*?</\1>", " ", b)
    b = re.sub(r'(?is)<a\b[^>]*href="(https?://[^"]+)"[^>]*>', r" [\1] ", b)
    return re.sub(r"\n\s*\n+", "\n", re.sub(r"[ \t]+", " ", html.unescape(re.sub(r"(?s)<[^>]+>", " ", re.sub(r"(?i)</?(p|div|li|tr|h\d|br|pre)\b[^>]*>", "\n", b)))))
idx = ""
for f in ("llms.txt", "llms-full.txt"):
    s, ct, b = get(f"{base}/{f}", 180) if ok(f"{base}/{f}") else (0, "robots", "")
    good = s == 200 and "html" not in ct and "<html" not in b[:500].lower(); print(site, f, s, len(b), "ok" if good else "no")
    if good:
        (out / f).write_text(b)
        if f == "llms.txt": idx = b
if (out / "llms-full.txt").exists() and (out / "llms-full.txt").stat().st_size > 50_000: raise SystemExit
urls = [urllib.parse.urljoin(base + "/", u) for u in re.findall(r"\]\(([^)\s]+)\)", idx)]
todo, seen = [f"{base}/sitemap.xml", f"https://{host}/sitemap-index.xml"] + re.findall(r"(?im)^sitemap:\s*(\S+)", rob), set()
while todo and len(seen) < 20:
    m = todo.pop(0)
    if m in seen: continue
    seen.add(m); s, ct, b = get(m); locs = [html.unescape(x.strip()) for x in re.findall(r"<loc>([^<]+)</loc>", b)]
    todo += [x for x in locs if ".xml" in x]; urls += [x for x in locs if ".xml" not in x]
def key(u): return re.sub(r"(\.mdx?|/|/index)$", "", u.split("#")[0].split("?")[0])
pages = {}
for u in urls:
    if urllib.parse.urlparse(u).netloc == host and key(u).startswith(base) and ok(u): pages.setdefault(key(u), u)
if len(pages) < 15:      # no usable list: follow the links from the front page
    q = [base + "/"]; done = set()
    while q and len(done) < 150:
        u = q.pop(0)
        if key(u) in done or not ok(u): continue
        done.add(key(u)); s, ct, b = get(u); pages.setdefault(key(u), u); time.sleep(.2)
        for h in re.findall(r'href="([^"#?]+)', b):
            v = urllib.parse.urljoin(u, h)
            if urllib.parse.urlparse(v).netloc == host and v.startswith(base) and not re.search(r"\.(css|js|png|svg|ico|jpg|woff2?|json|xml|pdf)$", v): q.append(v)
print(site, "pages listed", len(pages)); todo = list(pages.values())[:CAP]
def one(u):
    time.sleep(.3); s, ct, b = get(u); return u, s, text(ct, b) if s == 200 else ""
with ThreadPoolExecutor(4) as ex: got = list(ex.map(one, todo))
(out / "pages.txt").write_text("".join(f"\n\n=== Source: {u}\n{b}" for u, s, b in got if b))
print(site, "pages read", sum(1 for g in got if g[2]), "failed", [(u, s) for u, s, b in got if not b][:5])
