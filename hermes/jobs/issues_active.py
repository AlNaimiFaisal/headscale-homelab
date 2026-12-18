#!/usr/bin/env python3
"""Monitor script: the active CRITICAL/WARN problems from the last health check,
numbers masked so the output only changes when the set of problems changes."""
import json, os
try:
    for k in sorted(json.load(open(os.path.expanduser("~/.local/state/fleet/health.json")))):
        print(k)
except Exception:
    pass
