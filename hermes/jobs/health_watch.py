#!/usr/bin/env python3
"""Hourly health check, no AI: runs fleet-status and reports only NEW or CLEARED
CRITICAL/WARN problems. VPN devices and updates are covered by their own jobs."""
import json, os, re, subprocess, time
os.environ["TZ"] = "UTC"  # times in messages and the events log
time.tzset()

ST = os.path.expanduser("~/.local/state/fleet")
STATE, EVENTS = f"{ST}/health.json", f"{ST}/events.log"
SKIP = ("VPN device", "update(s) pending")
os.makedirs(ST, exist_ok=True)
try:
    r = subprocess.run([os.path.expanduser("~/.local/bin/fleet-status"), "--json"],
                       capture_output=True, text=True, timeout=120)
    probs = json.loads(r.stdout)["problems"]
except Exception as e:
    print(f"⚠️ Health check could not run fleet-status ({type(e).__name__})")
    raise SystemExit(0)

now = {}
for p in probs:
    if p["severity"] in ("CRITICAL", "WARN") and not any(s in p["message"] for s in SKIP):
        key = p["severity"] + " " + re.sub(r"\d+(\.\d+)?", "#", p["message"])
        now[key] = f"{'🔴' if p['severity'] == 'CRITICAL' else '⚠️'} {p['message']}"
try:
    before = json.load(open(STATE))
except Exception:
    before = {}
new = [now[k] for k in sorted(now) if k not in before]
gone = [before[k] for k in sorted(before) if k not in now]
with open(EVENTS, "a") as f:
    for m in new:
        f.write(f"{time.strftime('%Y-%m-%d %H:%M')} NEW {m}\n")
    for m in gone:
        f.write(f"{time.strftime('%Y-%m-%d %H:%M')} CLEARED {m}\n")
json.dump(now, open(STATE + ".tmp", "w"))
os.replace(STATE + ".tmp", STATE)
lines = [f"NEW {m}" for m in new] + [f"✅ CLEARED {m[2:].strip()}" for m in gone]
if lines:
    print("🩺 Health check\n" + "\n".join(lines))
