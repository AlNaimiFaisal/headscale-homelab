#!/usr/bin/env python3
"""Context for the Sunday self-review: what changed in Hermes's skills, memory and
rules this week (from the root-owned audit snapshots it cannot edit), its scheduled
jobs, and the week's events."""
import os, subprocess, time
os.environ["TZ"] = "UTC"  # times in messages and the events log
time.tzset()
A = "/var/lib/hermes-audit"
print("=== audit: files changed in the last 7 days ===")
print(subprocess.run(["git", "-c", f"safe.directory={A}", "-C", A, "log", "--since=8 days ago", "--stat", "--format=%n-- %ad %s", "--date=short"],
                     capture_output=True, text=True).stdout[-6000:] or "no changes")
print("=== audit: diff of skills, memories and rules over the week (truncated) ===")
base = subprocess.run(["git", "-c", f"safe.directory={A}", "-C", A, "rev-list", "-1", "--before=8 days ago", "HEAD"], capture_output=True, text=True).stdout.strip()
diff = subprocess.run(["git", "-c", f"safe.directory={A}", "-C", A, "diff", base or "--root", "HEAD", "--", "skills", "memories", "SOUL.md"] if base else
                      ["git", "-c", f"safe.directory={A}", "-C", A, "show", "--format=", "HEAD", "--", "skills", "memories", "SOUL.md"],
                      capture_output=True, text=True).stdout
print(diff[:12000] or "no diff")
print("=== scheduled jobs ===")
print(subprocess.run(["hermes", "cron", "list"], capture_output=True, text=True, timeout=60).stdout[-3000:])
print("=== events this week ===")
since = time.strftime("%Y-%m-%d", time.localtime(time.time() - 7 * 86400))
try:
    print("".join(l for l in open(os.path.expanduser("~/.local/state/fleet/events.log")) if l[:10] >= since)[-4000:] or "none")
except FileNotFoundError:
    print("none")
