#!/usr/bin/env python3
"""Monitor script, hourly: every pending package on every machine, plus apps that are
behind their latest official GitHub release. Output is stable (sorted, no timestamps),
so Hermes wakes up only when a NEW update appears (or one is installed)."""
import json, os, re, time, urllib.request

HOME = os.path.expanduser("~")
ST = f"{HOME}/.local/state/fleet"
CACHE = f"{ST}/updates-cache.json"
REPOS = {"headscale": "juanfont/headscale", "tailscale": "tailscale/tailscale",
         "nextcloud": "nextcloud/server", "caddy": "caddyserver/caddy",
         "node_exporter": "prometheus/node_exporter"}
os.makedirs(ST, exist_ok=True)
try:
    cache = json.load(open(CACHE))
except Exception:
    cache = {"machines": {}, "latest": {}, "checked": 0}


def get(url, timeout=10):
    req = urllib.request.Request(url, headers={"User-Agent": "homelab-update-watch"})
    return urllib.request.urlopen(req, timeout=timeout).read().decode()


def bare(v):
    return re.sub(r"^v", "", (v or "").strip())


# latest official releases, refreshed every 6 h (GitHub allows 60 anonymous calls/hour)
if time.time() - cache.get("checked", 0) > 6 * 3600:
    for app, repo in REPOS.items():
        try:
            cache["latest"][app] = bare(json.loads(get(f"https://api.github.com/repos/{repo}/releases/latest"))["tag_name"])
        except Exception:
            pass  # keep the last known value
    cache["checked"] = time.time()

lines = []
for raw in open(f"{HOME}/.config/fleet/targets.conf"):
    parts = raw.split("#")[0].split()
    if len(parts) < 2:
        continue
    name, url = parts[0], parts[1]
    try:
        txt = get(url)
    except Exception:
        lines += cache["machines"].get(name, [])  # unreachable: reuse last known list
        continue
    mine = []
    for m in re.finditer(r'^node_status_update_available\{([^}]*)\}', txt, re.M):
        l = dict(re.findall(r'(\w+)="([^"]*)"', m.group(1)))
        mine.append(f"{name} package {l.get('package')} {l.get('version')} advisory={l.get('advisory')} severity={l.get('severity')}")
    have = {}
    for m in re.finditer(r'^node_status_version\{([^}]*)\}', txt, re.M):
        l = dict(re.findall(r'(\w+)="([^"]*)"', m.group(1)))
        have[l.get("component")] = l.get("version")
    m = re.search(r'^node_exporter_build_info\{[^}]*version="([^"]+)"', txt, re.M)
    if m:
        have["node_exporter"] = m.group(1)
    for app in REPOS:
        if app in have and cache["latest"].get(app) and bare(have[app]) != cache["latest"][app]:
            mine.append(f"{name} app {app} installed {bare(have[app])} latest {cache['latest'][app]}")
    cache["machines"][name] = mine
    lines += mine

json.dump(cache, open(CACHE + ".tmp", "w"))
os.replace(CACHE + ".tmp", CACHE)
print("\n".join(sorted(set(lines))))
