#!/usr/bin/env python3
"""fleet-status - read-only health report for every monitored machine.

Reads the node_exporter metrics pages listed in ~/.config/fleet/targets.conf
(lines: "<name> <url>") and prints a short report, problems first.
It only performs HTTP GETs; it changes nothing.

  fleet-status            problems + one summary line per machine
  fleet-status --full     also versions, containers, guests and VPN devices
  fleet-status --json     machine-readable output
"""
import json, os, re, sys, time, urllib.request

CONF = os.path.expanduser("~/.config/fleet/targets.conf")
KNOWN = os.path.expanduser("~/.config/fleet/known-devices.conf")
LINE = re.compile(r'^([a-zA-Z_:][a-zA-Z0-9_:]*)(\{(.*)\})?\s+(\S+)')
LABEL = re.compile(r'(\w+)="((?:[^"\\]|\\.)*)"')
SEV = {"CRITICAL": 0, "WARN": 1, "INFO": 2}


def load_targets():
    out = []
    try:
        for ln in open(CONF):
            ln = ln.split("#", 1)[0].strip()
            if ln:
                name, url = ln.split()[:2]
                out.append((name, url))
    except FileNotFoundError:
        sys.exit(f"no targets file: {CONF}")
    return out


def fetch(url):
    with urllib.request.urlopen(url, timeout=10) as r:
        text = r.read().decode("utf-8", "replace")
    rows = []
    for ln in text.splitlines():
        if ln.startswith("#") or not ln.strip():
            continue
        mt = LINE.match(ln)
        if not mt:
            continue
        labels = dict(LABEL.findall(mt.group(3) or ""))
        try:
            val = float(mt.group(4))
        except ValueError:
            continue
        rows.append((mt.group(1), labels, val))
    return rows


def one(rows, name, **want):
    for n, l, v in rows:
        if n == name and all(l.get(k) == w for k, w in want.items()):
            return v
    return None


def every(rows, name):
    return [(l, v) for n, l, v in rows if n == name]


def check(name, rows, known):
    p, info = [], {}
    add = lambda s, msg: p.append((s, f"{name}: {msg}"))
    now = time.time()

    last = one(rows, "node_status_last_run_timestamp_seconds")
    if last is None:
        add("WARN", "status collector not publishing (only basic metrics)")
    elif now - last > 1800:
        add("WARN", f"status data is {int((now - last) / 60)} min old (collector stuck?)")

    # resources
    size = one(rows, "node_filesystem_size_bytes", mountpoint="/")
    free = one(rows, "node_filesystem_avail_bytes", mountpoint="/")
    if size and free is not None:
        used = 100 * (1 - free / size)
        info["disk"] = f"{used:.0f}%"
        if used > 90:
            add("CRITICAL", f"disk / {used:.0f}% full")
        elif used > 80:
            add("WARN", f"disk / {used:.0f}% full")
    mt = one(rows, "node_memory_MemTotal_bytes")
    ma = one(rows, "node_memory_MemAvailable_bytes")
    if mt and ma is not None:
        info["ram"] = f"{100 * (1 - ma / mt):.0f}%"
        if ma / mt < 0.10:
            add("WARN", f"RAM {100 * (1 - ma / mt):.0f}% used")
    cores = len({l.get("cpu") for l, _ in every(rows, "node_cpu_seconds_total")}) or 1
    load = one(rows, "node_load15")
    if load is not None:
        info["load15"] = f"{load:.2f}/{cores}cpu"
        if load > cores * 1.5:
            add("WARN", f"sustained high load {load:.2f} on {cores} CPUs")
    boot = one(rows, "node_status_boot_timestamp_seconds") or one(rows, "node_boot_time_seconds")
    if boot:
        up_h = (now - boot) / 3600
        info["uptime"] = f"{up_h / 24:.1f}d" if up_h >= 24 else f"{up_h:.1f}h"
        if up_h < 1:
            add("WARN", f"rebooted {int(up_h * 60)} min ago")

    # updates
    ua = one(rows, "node_status_updates_pending", type="all")
    us = one(rows, "node_status_updates_pending", type="security")
    if ua is not None:
        info["updates"] = f"{int(ua)} ({int(us or 0)} security)" if ua >= 0 else "unknown"
        if (us or 0) > 0:
            add("WARN", f"{int(us)} security update(s) pending")
        elif ua > 0:
            add("INFO", f"{int(ua)} update(s) pending")
    if one(rows, "node_status_reboot_required") == 1:
        add("INFO", "reboot required to finish updates")
    if one(rows, "node_status_auto_update_ok") == 0:
        add("WARN", "last automatic update run FAILED")
    if one(rows, "node_status_auto_update_timer_enabled") == 0:
        add("INFO", "automatic updates not enabled")

    # services
    fu = one(rows, "node_status_failed_units")
    if fu:
        units = ", ".join(l.get("unit", "?") for l, _ in every(rows, "node_status_failed_unit"))
        add("WARN", f"{int(fu)} failed systemd unit(s): {units}")
    for l, v in every(rows, "node_status_service_up"):
        if v == 0:
            add("CRITICAL", f"service DOWN: {l.get('unit')}")

    # containers and guests
    ctrs = []
    for l, v in every(rows, "node_status_container_running"):
        ctrs.append(f"{l.get('name')}={l.get('state')}")
        if v == 0:
            add("WARN", f"container not running: {l.get('name')} ({l.get('state')})")
        if l.get("health") == "unhealthy":
            add("WARN", f"container unhealthy: {l.get('name')}")
    for l, v in every(rows, "node_status_container_restarts"):
        if v >= 3:
            add("WARN", f"container {l.get('name')} restarted {int(v)} times (crash loop?)")
    guests = [f"{l.get('type')} {l.get('id')} {l.get('name')}={l.get('state')}" for l, v in every(rows, "node_status_guest_running")]
    for l, v in every(rows, "node_status_guest_running"):
        if v == 0:
            add("INFO", f"{l.get('type')} {l.get('id')} {l.get('name')} is {l.get('state')}")

    # security signals
    fl = one(rows, "node_status_ssh_failed_logins_1h")
    if fl is not None:
        info["ssh_fail_1h"] = int(fl)
        # SSH is reachable only over the VPN / LAN now, so failures are unusual
        if fl >= 5:
            add("WARN", f"{int(fl)} failed SSH logins in the last hour (SSH is not public: check who)")
        elif fl > 0:
            add("INFO", f"{int(fl)} failed SSH login(s) in the last hour")
    for l, v in every(rows, "node_status_tls_cert_days_left"):
        if v < 0:
            add("WARN", f"TLS check failed for {l.get('host')}")
        elif v < 7:
            add("CRITICAL", f"TLS certificate for {l.get('host')} expires in {int(v)} days")
        elif v < 21:
            add("WARN", f"TLS certificate for {l.get('host')} expires in {int(v)} days")

    # VPN devices (control server only)
    devs = []
    for l, v in every(rows, "node_status_headscale_node"):
        devs.append(f"{l.get('name')} {l.get('ip')} {'online' if v else 'OFFLINE'}")
        if known and l.get("name") not in known:
            add("CRITICAL", f"UNKNOWN VPN device: {l.get('name')} {l.get('ip')}")
        elif v == 0:
            add("WARN", f"VPN device offline: {l.get('name')} {l.get('ip')}")

    if one(rows, "node_status_nextcloud_maintenance") == 1:
        add("WARN", "Nextcloud is in maintenance mode")
    if one(rows, "node_status_nextcloud_needs_db_upgrade") == 1:
        add("WARN", "Nextcloud needs a database upgrade")

    # backups (homelab-backup writes these after every nightly run)
    for l, v in every(rows, "homelab_backup_last_run_ok"):
        if v == 0:
            add("WARN", f"last backup to {l.get('target')} FAILED")
    for l, v in every(rows, "homelab_backup_last_success_timestamp_seconds"):
        age_h = (now - v) / 3600
        if age_h > 72:
            add("CRITICAL", f"no successful backup to {l.get('target')} for {int(age_h)} h")
        elif age_h > 26:
            add("WARN", f"backup to {l.get('target')} is {int(age_h)} h old")
    if one(rows, "homelab_backup_dump_ok") == 0:
        add("WARN", "backup database dump step failed")

    vers = {l.get("component"): l.get("version") for l, _ in every(rows, "node_status_version")}
    return p, info, vers, ctrs, guests, devs


def main():
    full = "--full" in sys.argv
    as_json = "--json" in sys.argv
    known = set()
    if os.path.exists(KNOWN):
        known = {x.split("#", 1)[0].strip() for x in open(KNOWN)} - {""}
    problems, report = [], {}
    for name, url in load_targets():
        try:
            rows = fetch(url)
        except Exception as e:
            problems.append(("CRITICAL", f"{name}: monitoring endpoint unreachable ({type(e).__name__})"))
            report[name] = {"reachable": False}
            continue
        p, info, vers, ctrs, guests, devs = check(name, rows, known)
        problems += p
        report[name] = {"reachable": True, "summary": info, "versions": vers,
                        "containers": ctrs, "guests": guests, "vpn_devices": devs}
    problems.sort(key=lambda x: SEV[x[0]])
    if as_json:
        print(json.dumps({"problems": [{"severity": s, "message": m} for s, m in problems],
                          "machines": report}, indent=1))
        return
    stamp = time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime())
    worst = problems[0][0] if problems else "OK"
    print(f"Fleet status {stamp}: {worst}")
    for s, m in problems:
        print(f"[{s}] {m}")
    if not problems:
        print("No problems found.")
    for name, r in report.items():
        if not r["reachable"]:
            print(f"- {name}: UNREACHABLE")
            continue
        s = r["summary"]
        print(f"- {name}: " + ", ".join(f"{k} {v}" for k, v in s.items()))
        if full:
            if r["versions"]:
                print("    versions: " + ", ".join(f"{k} {v}" for k, v in sorted(r["versions"].items())))
            if r["containers"]:
                print("    containers: " + ", ".join(r["containers"]))
            if r["guests"]:
                print("    guests: " + ", ".join(r["guests"]))
            if r["vpn_devices"]:
                print("    vpn: " + "; ".join(r["vpn_devices"]))


if __name__ == "__main__":
    main()
