#!/bin/bash
# node-status.sh - READ-ONLY status collector for node_exporter's textfile collector.
# Runs as root from node-status.timer, writes Prometheus metrics to
#   /var/lib/node_exporter/textfile/node_status.prom
# It only reads system state; it never installs, restarts or edits anything.
# Optional settings in /etc/node-status.conf:
#   SERVICES="headscale caddy tailscaled"   systemd units to report as up/down
#   TLS_HOSTS="example.org other.example"   HTTPS names to report certificate days left
#   HEADSCALE=1                             report Headscale nodes (control server only)
#   NEXTCLOUD_CONTAINER=nextcloud-app       report Nextcloud version/status from this container
set -u
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SERVICES="" TLS_HOSTS="" HEADSCALE=0 NEXTCLOUD_CONTAINER=""
[ -r /etc/node-status.conf ] && . /etc/node-status.conf

OUT_DIR=/var/lib/node_exporter/textfile
OUT="$OUT_DIR/node_status.prom"
TMP="$(mktemp "$OUT_DIR/.node_status.XXXXXX")" || exit 1
trap 'rm -f "$TMP"' EXIT

# escape a label value
esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\n'; }
m() { echo "$*" >> "$TMP"; }

m "# HELP node_status_last_run_timestamp_seconds When the status collector last ran."
m "# TYPE node_status_last_run_timestamp_seconds gauge"
m "node_status_last_run_timestamp_seconds $(date +%s)"

# ---------- OS and versions ----------
. /etc/os-release 2>/dev/null
m "# HELP node_status_version Installed version of a component (value always 1)."
m "# TYPE node_status_version gauge"
ver() { [ -n "$2" ] && m "node_status_version{component=\"$1\",version=\"$(esc "$2")\"} 1"; }
ver os "${PRETTY_NAME:-unknown}"
ver kernel "$(uname -r)"
command -v tailscale >/dev/null && ver tailscale "$(tailscale version 2>/dev/null | head -1)"
command -v headscale >/dev/null && ver headscale "$(headscale version 2>/dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+[^ ]*' | head -1)"
command -v caddy     >/dev/null && ver caddy "$(caddy version 2>/dev/null | awk '{print $1}')"
command -v podman    >/dev/null && ver podman "$(podman version --format '{{.Client.Version}}' 2>/dev/null)"
command -v docker    >/dev/null && ver docker "$(docker version --format '{{.Server.Version}}' 2>/dev/null)"
command -v pveversion >/dev/null && ver proxmox-ve "$(pveversion 2>/dev/null | cut -d/ -f2)"

# ---------- pending updates ----------
upd_all=-1 upd_sec=-1 pkglist=""
if command -v dnf >/dev/null; then
  # refresh metadata at most hourly (dnf honours metadata_expire); never installs
  timeout 300 dnf -q makecache --timer >/dev/null 2>&1
  cu=$(timeout 300 dnf -q -C check-update 2>/dev/null | grep -E '^[A-Za-z0-9_.+-]+\.[a-z0-9_]+ ')
  ui=$(timeout 300 dnf -q -C updateinfo list --security --available 2>/dev/null | grep -E '^[A-Z]')
  upd_all=$(printf '%s\n' "$cu" | grep -c .)
  upd_sec=$(printf '%s\n' "$ui" | grep -c .)
  # one line per package: name version advisory severity (advisory "-" = not a security fix)
  pkglist=$(awk 'NR==FNR { split($2, s, "/"); adv[$3]=$1; sev[$3]=s[1]; next }
    { n=$1; a=n; sub(/\.[^.]+$/, "", n); sub(/^.*\./, "", a); k=n "-" $2 "." a
      print n, $2, (k in adv ? adv[k] : "-"), (k in sev ? sev[k] : "-") }' \
    <(printf '%s\n' "$ui" | grep .) <(printf '%s\n' "$cu" | grep .))
elif command -v apt-get >/dev/null; then
  # uses the existing package lists (Debian/Proxmox refresh them with apt-daily.timer)
  sim=$(timeout 300 apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null | grep '^Inst ')
  upd_all=$(printf '%s\n' "$sim" | grep -c '^Inst ')
  upd_sec=$(printf '%s\n' "$sim" | grep -ci 'security')
  pkglist=$(printf '%s\n' "$sim" | grep '^Inst ' | awk '{ v=$0; sub(/^[^(]*\(/, "", v); split(v, f, " ")
    print $2, f[1], (index($0, "security") ? "security" : "-"), "-" }')
fi
m "# HELP node_status_updates_pending Packages with an update available (-1 = unknown)."
m "# TYPE node_status_updates_pending gauge"
m "node_status_updates_pending{type=\"all\"} $upd_all"
m "node_status_updates_pending{type=\"security\"} $upd_sec"
m "# HELP node_status_update_available One line per pending package (first 150): new version, advisory and severity when it is a security fix."
m "# TYPE node_status_update_available gauge"
printf '%s\n' "$pkglist" | grep . | head -150 | tr -d '"\\' | while read -r p v adv sev; do
  m "node_status_update_available{package=\"$p\",version=\"$v\",advisory=\"$adv\",severity=\"$sev\"} 1"
done

reboot=0
if command -v needs-restarting >/dev/null; then
  needs-restarting -r >/dev/null 2>&1 || reboot=1
elif [ -f /var/run/reboot-required ]; then
  reboot=1
fi
m "# HELP node_status_reboot_required 1 if installed updates need a reboot."
m "# TYPE node_status_reboot_required gauge"
m "node_status_reboot_required $reboot"

# ---------- automatic updates ----------
if systemctl list-unit-files dnf-automatic.service >/dev/null 2>&1 && systemctl cat dnf-automatic.service >/dev/null 2>&1; then
  res=$(systemctl show dnf-automatic.service -p Result --value 2>/dev/null)
  ts=$(systemctl show dnf-automatic.service -p ExecMainExitTimestamp --value 2>/dev/null)
  m "# HELP node_status_auto_update_ok 1 if the last automatic update run succeeded."
  m "# TYPE node_status_auto_update_ok gauge"
  [ "$res" = "success" ] && m "node_status_auto_update_ok 1" || m "node_status_auto_update_ok 0"
  [ -n "$ts" ] && m "node_status_auto_update_last_run_timestamp_seconds $(date -d "$ts" +%s 2>/dev/null || echo 0)"
  m "node_status_auto_update_timer_enabled $(systemctl is-enabled dnf-automatic.timer >/dev/null 2>&1 && echo 1 || echo 0)"
elif [ -f /etc/apt/apt.conf.d/20auto-upgrades ]; then
  m "node_status_auto_update_timer_enabled $(grep -q 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades && echo 1 || echo 0)"
else
  m "node_status_auto_update_timer_enabled 0"
fi

# ---------- systemd ----------
m "# HELP node_status_failed_units systemd units in failed state."
m "# TYPE node_status_failed_units gauge"
failed=$(systemctl list-units --state=failed --no-legend --plain 2>/dev/null | awk '{print $1}')
m "node_status_failed_units $(printf '%s' "$failed" | grep -c .)"
for u in $failed; do m "node_status_failed_unit{unit=\"$(esc "$u")\"} 1"; done
if [ -n "$SERVICES" ]; then
  m "# HELP node_status_service_up 1 if the listed systemd unit is active."
  m "# TYPE node_status_service_up gauge"
  for s in $SERVICES; do
    systemctl is-active --quiet "$s" && v=1 || v=0
    m "node_status_service_up{unit=\"$(esc "$s")\"} $v"
  done
fi
m "node_status_boot_timestamp_seconds $(date -d "$(uptime -s)" +%s 2>/dev/null || echo 0)"

# ---------- SSH failed logins ----------
# OpenSSH 9.8+ logs per-connection messages as "sshd-session"; older versions as "sshd"
fails=$(journalctl --since "-1h" --no-pager -q -t sshd -t sshd-session 2>/dev/null | grep -cE 'Failed password|Invalid user|authentication failure|Connection closed by authenticating user')
m "# HELP node_status_ssh_failed_logins_1h Failed or invalid SSH login attempts in the last hour."
m "# TYPE node_status_ssh_failed_logins_1h gauge"
m "node_status_ssh_failed_logins_1h $fails"

# ---------- containers (root podman / docker) ----------
ctr() {  # $1 = podman|docker
  "$1" ps -a --format '{{.Names}}|{{.Image}}|{{.State}}' 2>/dev/null | while IFS='|' read -r n img st; do
    [ -z "$n" ] && continue
    run=0; [ "$st" = "running" ] && run=1
    rc=$("$1" inspect -f '{{.RestartCount}}' "$n" 2>/dev/null || echo 0)
    hc=$("$1" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$n" 2>/dev/null)
    echo "node_status_container_running{runtime=\"$1\",name=\"$(esc "$n")\",image=\"$(esc "$img")\",state=\"$(esc "$st")\",health=\"$(esc "${hc:-none}")\"} $run"
    echo "node_status_container_restarts{runtime=\"$1\",name=\"$(esc "$n")\"} ${rc:-0}"
  done
}
m "# HELP node_status_container_running 1 if the container is running."
m "# TYPE node_status_container_running gauge"
command -v podman >/dev/null && ctr podman >> "$TMP"
command -v docker >/dev/null && ctr docker >> "$TMP"
# Proxmox guests (LXC containers and VMs) on a Proxmox host
if command -v pct >/dev/null; then
  pct list 2>/dev/null | awk 'NR>1{print $1"|"$2"|"$NF}' | while IFS='|' read -r id st name; do
    run=0; [ "$st" = "running" ] && run=1
    echo "node_status_guest_running{type=\"lxc\",id=\"$id\",name=\"$(esc "$name")\",state=\"$st\"} $run"
  done >> "$TMP"
fi
if command -v qm >/dev/null; then
  qm list 2>/dev/null | awk 'NR>1{print $1"|"$2"|"$3}' | while IFS='|' read -r id name st; do
    run=0; [ "$st" = "running" ] && run=1
    echo "node_status_guest_running{type=\"vm\",id=\"$id\",name=\"$(esc "$name")\",state=\"$st\"} $run"
  done >> "$TMP"
fi

# ---------- TLS certificates ----------
if [ -n "$TLS_HOSTS" ]; then
  m "# HELP node_status_tls_cert_days_left Days until the HTTPS certificate expires (-1 = check failed)."
  m "# TYPE node_status_tls_cert_days_left gauge"
  for h in $TLS_HOSTS; do
    end=$(echo | timeout 15 openssl s_client -connect "127.0.0.1:443" -servername "$h" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
    if [ -n "$end" ]; then d=$(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 )); else d=-1; fi
    m "node_status_tls_cert_days_left{host=\"$(esc "$h")\"} $d"
  done
fi

# ---------- Headscale (control server) ----------
if [ "$HEADSCALE" = "1" ] && command -v headscale >/dev/null; then
  m "# HELP node_status_headscale_node 1 if the VPN device is online, 0 if offline."
  m "# TYPE node_status_headscale_node gauge"
  timeout 30 headscale nodes list -o json 2>/dev/null | python3 -c '
import json, sys
try:
    nodes = json.load(sys.stdin) or []
except Exception:
    sys.exit(0)
def e(s):
    return str(s).replace(chr(92), chr(92) * 2).replace(chr(34), chr(92) + chr(34))
for n in nodes:
    ip = (n.get("ip_addresses") or ["?"])[0]
    name = n.get("given_name") or n.get("name", "?")
    up = 1 if n.get("online") else 0
    print("node_status_headscale_node{id=\"%s\",name=\"%s\",ip=\"%s\"} %d" % (n.get("id"), e(name), e(ip), up))
print("node_status_headscale_nodes_total %d" % len(nodes))
' >> "$TMP"
fi

# ---------- Nextcloud ----------
if [ -n "$NEXTCLOUD_CONTAINER" ] && command -v podman >/dev/null; then
  st=$(timeout 60 podman exec -u www-data "$NEXTCLOUD_CONTAINER" php occ status --output=json 2>/dev/null)
  if [ -n "$st" ]; then
    echo "$st" | python3 -c '
import json,sys
d=json.load(sys.stdin)
print("node_status_version{component=\"nextcloud\",version=\"%s\"} 1" % d.get("versionstring",""))
print("node_status_nextcloud_maintenance %d" % (1 if d.get("maintenance") else 0))
print("node_status_nextcloud_needs_db_upgrade %d" % (1 if d.get("needsDbUpgrade") else 0))
' >> "$TMP"
  fi
fi

m "node_status_collector_success 1"
chmod 0644 "$TMP"
mv -f "$TMP" "$OUT"
trap - EXIT
