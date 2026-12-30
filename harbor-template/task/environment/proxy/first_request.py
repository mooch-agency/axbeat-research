"""What the model is told, boiled down so two first requests can be compared. Used by the proxy on every run, and by check.py."""
import hashlib, json, re

VOLATILE = [(r"cc_version=([\d.]+)\.\w+", r"cc_version=\1"), (r"Today's date is [\d-]+", "Today's date is DATE"), (r"OS Version: [^\n]+", "OS Version: X"),
            (r"memory at `[^`]+`", "memory at `PATH`")]   # the machine, the day and where notes are kept may differ; nothing else may

def blocks(q):
    """Every piece of text sent, by name: the system prompt, the messages and the tools."""
    s = q.get("system") or []; s = [{"text": s}] if isinstance(s, str) else s
    out = {f"system {i}": b.get("text", "") for i, b in enumerate(s)}
    for i, m in enumerate(q.get("messages") or []):
        c = m["content"]; c = [{"text": c}] if isinstance(c, str) else c
        out |= {f"message {i}.{j}": b.get("text") or json.dumps(b, sort_keys=True) for j, b in enumerate(c)}
    out |= {f"tool {t.get('name')}": json.dumps(t, sort_keys=True) for t in q.get("tools") or []}
    for k in out:
        for a, b in VOLATILE: out[k] = re.sub(a, b, out[k])
    return out

def summary(q):
    """Safe to publish: settings, lengths and fingerprints, not the text."""
    skip = ("messages", "system", "tools", "metadata", "stream")
    return {"settings": {k: v for k, v in sorted(q.items()) if k not in skip},
            "text": {k: [len(v), hashlib.sha256(v.encode()).hexdigest()[:16]] for k, v in blocks(q).items()}}

def identity(q):
    """The model must be told its own name, and no other."""
    text = "\n".join(blocks(q).values()); model = q.get("model", ""); bad = []
    told = re.findall(r"The exact model ID is ([\w.-]*\w)", text)
    if told != [model]: bad.append(f"it should be told once that it is {model}, but is told {told or 'nothing'}")
    for name in re.findall(r"(?:iteration of Claude is|[Yy]ou are|I am) (Claude (?:Fable|Mythos|Opus|Sonnet|Haiku)[ \d.]*)", text):
        if name.split()[1].lower() not in model: bad.append(f"it is told it is {name.strip(' .')}, but it is {model}")
    return bad

def differences(q, good):
    """Every way this request differs from the known good one. Empty means the same."""
    new = summary(q); bad = identity(q)
    for part in ("settings", "text"):
        for k in sorted({*new[part], *good[part]}):
            a, b = good[part].get(k), new[part].get(k)
            if a != b: bad.append(f"{k}: known good {a}, now {b}")
    return bad

def tokens(u): return sum(u.get(k) or 0 for k in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
TOLERANCE = 20   # tokens. Agent 1's 80 runs never varied within a model, and Harbor's differed from them by 1. The Fable paragraph added 198.
