#!/usr/bin/env python3
# Dev helper: send one request to the worker and print its events.
#   scripts/worker-call.py <method> '<json params>'
import json, subprocess, sys, time
from pathlib import Path
root = Path(__file__).resolve().parent.parent
py = root / "worker/.venv/bin/python"
p = subprocess.Popen([str(py), "-E", "-s", str(root / "worker/main.py")], stdin=subprocess.PIPE,
                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
p.stdin.write(json.dumps({"id": 1, "method": sys.argv[1], "params": json.loads(sys.argv[2])}) + "\n")
p.stdin.flush()
t0, last = time.time(), -1
for line in p.stdout:
    m = json.loads(line)
    if m.get("event") == "log":
        print(f"[{time.time() - t0:6.0f}s] {m['line']}", flush=True)
    elif m.get("event") == "progress":
        pct = int(m["fraction"] * 100)
        if pct // 10 != last // 10:
            print(f"[{time.time() - t0:6.0f}s] {pct}% {m.get('stage', '')}", flush=True)
        last = pct
    else:
        print(json.dumps(m)[:4000], flush=True)
        break
p.stdin.close()
p.wait()
