#!/usr/bin/env python3
"""Probe a model for a compact JSON decision with self-reported confidence. Never prints the key."""
import json, os, sys, time, urllib.request

def key():
    for line in open(os.path.join(os.path.dirname(__file__), "..", ".env")):
        if line.startswith("OPENROUTER_API_KEY="):
            return line.split("=", 1)[1].strip()

PROMPT = """Decide for a Uniswap v4 LP manager. Reply with JSON only: {"choice":"<letter>","confidence":<0-100>}
State: in range. My score +2.1%. Best ghost +3.4% for 5 days. Last move 14h ago.
Options: A=hold B=shift to best ghost C=shrink by half D=move to other pool E=exit"""

for model in sys.argv[1:]:
    body = {"model": model, "messages": [{"role": "user", "content": PROMPT}], "max_tokens": 60,
            "temperature": 0, "reasoning": {"enabled": False}}
    req = urllib.request.Request("https://openrouter.ai/api/v1/chat/completions", json.dumps(body).encode(),
                                 {"Authorization": f"Bearer {key()}", "Content-Type": "application/json"})
    t = time.time()
    try:
        r = json.load(urllib.request.urlopen(req, timeout=60))
        print(model, int((time.time() - t) * 1000), "ms", repr(r["choices"][0]["message"].get("content")), flush=True)
    except Exception as e:
        print(model, "ERROR", getattr(e, "code", ""), flush=True)
