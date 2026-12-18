#!/usr/bin/env python3
"""Monitor script: servers offline for 30+ minutes (stable output, no timestamps).
When this list changes, Hermes wakes up and investigates."""
import json, os, time
try:
    st = json.load(open(os.path.expanduser("~/.local/state/fleet/devices.json")))
except Exception:
    raise SystemExit(0)
now = time.time()
for n, s in sorted(st.get("dev", {}).items()):
    if s.get("status") == "down" and now - s.get("since", now) >= 1800:
        print(f"OFFLINE 30+ min: {n}")
