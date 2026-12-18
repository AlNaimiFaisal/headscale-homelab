#!/usr/bin/env python3
"""VPN device watch, every 5 minutes, no AI.

For each server in watch-devices.conf: Headscale must report it online AND it must
answer `tailscale ping`. Alerts after 2 failed checks in a row, and again when it
recovers. Also alerts once for any VPN device not listed in known-devices.conf.
Prints only when something changes; empty output = no Telegram message.
"""
import json, os, re, subprocess, time, urllib.request
os.environ["TZ"] = "UTC"  # times in messages and the events log
time.tzset()

HOME = os.path.expanduser("~")
CFG, ST = f"{HOME}/.config/fleet", f"{HOME}/.local/state/fleet"
STATE, EVENTS = f"{ST}/devices.json", f"{ST}/events.log"
FAILS_BEFORE_ALERT = 2
os.makedirs(ST, exist_ok=True)


def names(path):
    try:
        return [l.split("#")[0].split()[0] for l in open(path) if l.split("#")[0].strip()]
    except FileNotFoundError:
        return []


def log(msg):
    with open(EVENTS, "a") as f:
        f.write(f"{time.strftime('%Y-%m-%d %H:%M')} {msg}\n")


def dur(sec):
    m = int(sec // 60)
    return f"{m} min" if m < 120 else f"{m // 60} h {m % 60} min"


def ping(ip):
    try:
        r = subprocess.run(["tailscale", "ping", "-c", "1", "--timeout", "5s", "--until-direct=false", ip],
                           capture_output=True, timeout=20)
        return r.returncode == 0
    except Exception:
        return False


watched, known = names(f"{CFG}/watch-devices.conf"), set(names(f"{CFG}/known-devices.conf"))
try:
    st = json.load(open(STATE))
except Exception:
    st = {"dev": {}, "unknown": []}
now, out = time.time(), []

# what the local Tailscale client sees (fresh every run)
peers = {}
try:
    d = json.loads(subprocess.run(["tailscale", "status", "--json"], capture_output=True, text=True, timeout=20).stdout)
    for p in (d.get("Peer") or {}).values():
        n = (p.get("DNSName") or "").split(".")[0] or p.get("HostName", "?")
        peers[n] = {"online": bool(p.get("Online")), "ip": (p.get("TailscaleIPs") or ["?"])[0]}
except Exception:
    raise SystemExit(0)  # tailscaled itself down: the hourly health check reports that

for n in watched:
    p = peers.get(n)
    up = bool(p and p["online"] and ping(p["ip"]))
    s = st["dev"].setdefault(n, {"status": "up", "fails": 0, "since": now})
    if up:
        if s["status"] == "down":
            out.append(f"🟢 {n} is back online (was down {dur(now - s['since'])})")
            log(f"UP {n} after {dur(now - s['since'])}")
        s.update(status="up", fails=0)
    else:
        s["fails"] += 1
        if s["fails"] == 1:
            s["first_fail"] = now
        if s["status"] == "up" and s["fails"] >= FAILS_BEFORE_ALERT:
            s.update(status="down", since=s["first_fail"])
            why = "not connected to Headscale" if not (p and p["online"]) else "connected but not answering ping"
            out.append(f"🔴 {n} is OFFLINE since {time.strftime('%H:%M', time.localtime(s['since']))} ({why})")
            log(f"DOWN {n} ({why})")

# every device Headscale knows (root collector, refreshed every 10 min) plus our peers
seen = {n: (v["ip"], "?") for n, v in peers.items()}
try:
    txt = urllib.request.urlopen("http://127.0.0.1:9100/metrics", timeout=10).read().decode()
    for m in re.finditer(r'^node_status_headscale_node\{([^}]*)\}', txt, re.M):
        lab = dict(re.findall(r'(\w+)="([^"]*)"', m.group(1)))
        seen[lab.get("name", "?")] = (lab.get("ip", "?"), lab.get("id", "?"))
except Exception:
    pass
unknown = sorted(n for n in seen if n not in known)
for n in unknown:
    if n not in st["unknown"]:
        ip, nid = seen[n]
        out.append(f"🚨 UNKNOWN device on the VPN: {n} {ip} (node id {nid}). If it is not yours, remove it: "
                   f"sudo headscale nodes delete --identifier {nid}")
        log(f"UNKNOWN {n} {ip}")
st["unknown"] = unknown

tmp = STATE + ".tmp"
json.dump(st, open(tmp, "w"))
os.replace(tmp, STATE)
if out:
    print("\n".join(out))
