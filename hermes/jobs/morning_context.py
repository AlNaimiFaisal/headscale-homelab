#!/usr/bin/env python3
"""Context for the 07:00 brief: full fleet status plus the last 24 h of events."""
import os, subprocess, time
os.environ["TZ"] = "UTC"  # times in messages and the events log
time.tzset()
print("=== fleet-status --full ===")
print(subprocess.run([os.path.expanduser("~/.local/bin/fleet-status"), "--full"],
                     capture_output=True, text=True, timeout=120).stdout)
print("=== events in the last 24 hours (from the watch jobs) ===")
since = time.strftime("%Y-%m-%d %H:%M", time.localtime(time.time() - 86400))
try:
    ev = [l.rstrip() for l in open(os.path.expanduser("~/.local/state/fleet/events.log")) if l[:16] >= since]
except FileNotFoundError:
    ev = []
print("\n".join(ev[-60:]) or "none")
