#!/usr/bin/env python3
"""Probe OpenRouter free models as a System 1 decider: latency, answer shape, logprob confidence.
Reads OPENROUTER_API_KEY from .env. Never prints the key."""
import json, math, os, sys, time, urllib.request

def key():
    for line in open(os.path.join(os.path.dirname(__file__), "..", ".env")):
        if line.startswith("OPENROUTER_API_KEY="):
            return line.split("=", 1)[1].strip()
    sys.exit("no key")

PROMPT = """You are a fast decision function for a Uniswap v4 LP manager. Answer with ONE letter only.
State: ETH/USDC. Spot tick 202400, TWAP 202395. Range 202000-202800, in range. Score +2.1% (7d).
Best ghost 202200-202600 score +3.4% (5d). Volume up 40% in 1h. Last move 14h ago. Moves today 0.
Options: A=hold B=shift to best ghost C=shrink by half D=move to other pool E=exit to USDC
Answer:"""

def call(model):
    body = {"model": model, "messages": [{"role": "user", "content": PROMPT}], "max_tokens": 400,
            "temperature": 0, "logprobs": True, "top_logprobs": 5}
    req = urllib.request.Request("https://openrouter.ai/api/v1/chat/completions", json.dumps(body).encode(),
                                 {"Authorization": f"Bearer {key()}", "Content-Type": "application/json"})
    t = time.time()
    try:
        r = json.load(urllib.request.urlopen(req, timeout=60))
    except Exception as e:
        return f"{model}: ERROR {getattr(e, 'code', '')} {str(e)[:120]}"
    ms = int((time.time() - t) * 1000)
    if "choices" not in r:
        return f"{model}: {ms}ms no choices {json.dumps(r)[:200]}"
    c = r["choices"][0]
    text = (c["message"].get("content") or "").strip()
    lp = (c.get("logprobs") or {}).get("content") or []
    conf = ""
    if lp:
        tops = {t["token"].strip(): math.exp(t["logprob"]) for t in lp[0].get("top_logprobs", [])}
        conf = " probs=" + ",".join(f"{k}:{v:.2f}" for k, v in tops.items() if k)
    return f"{model}: {ms}ms answer={text[:40]!r}{conf}"

for m in sys.argv[1:]:
    print(call(m), flush=True)
