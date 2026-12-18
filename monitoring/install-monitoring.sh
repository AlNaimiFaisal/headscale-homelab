#!/bin/bash
# install-monitoring.sh - read-only monitoring endpoint for one machine.
# Installs Prometheus node_exporter (official release, SHA-256 checked) as an unprivileged
# user, plus node-status.sh (root, read-only) on a 10-minute timer that publishes updates,
# containers, services, failed logins, certificates and versions as metrics.
#
# Usage (as root, from the folder holding node-status.sh):
#   bash install-monitoring.sh --listen 127.0.0.1:9100
#   bash install-monitoring.sh --listen 100.64.0.5:9100 --allow-from 100.64.0.3
#   bash install-monitoring.sh --listen 192.168.10.10:9100 --allow-from 192.168.10.0/24
# Options:
#   --listen ADDR:PORT    where the metrics page listens (use the VPN or LAN address, never 0.0.0.0);
#                         several addresses comma-separated, e.g. 127.0.0.1:9100,100.64.0.3:9100
#   --allow-from CIDR     open the port in firewalld only for this source (skipped without firewalld)
#   --services "a b"      systemd units to report as up/down
#   --tls-hosts "x y"     HTTPS names served on this host (certificate days left)
#   --headscale           report Headscale devices (control server only)
#   --nextcloud NAME      report Nextcloud status from this podman container
set -euo pipefail
VERSION=1.13.1
LISTEN="" ALLOW="" SERVICES="" TLS="" HS=0 NC=""
while [ $# -gt 0 ]; do
  case "$1" in
    --listen) LISTEN="$2"; shift 2;;
    --allow-from) ALLOW="$2"; shift 2;;
    --services) SERVICES="$2"; shift 2;;
    --tls-hosts) TLS="$2"; shift 2;;
    --headscale) HS=1; shift;;
    --nextcloud) NC="$2"; shift 2;;
    *) echo "unknown option $1"; exit 1;;
  esac
done
[ -n "$LISTEN" ] || { echo "need --listen ADDR:PORT"; exit 1; }
[ "$(id -u)" = 0 ] || { echo "run as root (sudo)"; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
[ -f "$HERE/node-status.sh" ] || { echo "node-status.sh not found next to this script"; exit 1; }

case "$(uname -m)" in aarch64|arm64) ARCH=arm64;; x86_64) ARCH=amd64;; *) echo "unsupported arch"; exit 1;; esac
NAME="node_exporter-${VERSION}.linux-${ARCH}"
BASE="https://github.com/prometheus/node_exporter/releases/download/v${VERSION}"
LISTEN_FLAGS=""; for a in ${LISTEN//,/ }; do LISTEN_FLAGS="$LISTEN_FLAGS --web.listen-address=$a"; done
FIRST="${LISTEN%%,*}"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
echo "== downloading node_exporter $VERSION ($ARCH)"
curl -fsSL -o "$W/$NAME.tar.gz" "$BASE/$NAME.tar.gz"
curl -fsSL -o "$W/sha256sums.txt" "$BASE/sha256sums.txt"
( cd "$W" && grep " $NAME.tar.gz\$" sha256sums.txt | sha256sum -c - )
tar -xzf "$W/$NAME.tar.gz" -C "$W"
install -m 0755 "$W/$NAME/node_exporter" /usr/local/bin/node_exporter
command -v restorecon >/dev/null && restorecon -v /usr/local/bin/node_exporter || true

echo "== user and folders"
id node_exporter >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin node_exporter 2>/dev/null \
  || useradd --system --no-create-home --shell /sbin/nologin node_exporter
install -d -m 0755 -o root -g root /var/lib/node_exporter /var/lib/node_exporter/textfile
install -m 0755 -o root -g root "$HERE/node-status.sh" /usr/local/libexec/node-status.sh 2>/dev/null || {
  install -d /usr/local/libexec; install -m 0755 "$HERE/node-status.sh" /usr/local/libexec/node-status.sh; }
command -v restorecon >/dev/null && restorecon -Rv /usr/local/libexec/node-status.sh /var/lib/node_exporter || true

cat > /etc/node-status.conf <<EOF
# read by /usr/local/libexec/node-status.sh
SERVICES="$SERVICES"
TLS_HOSTS="$TLS"
HEADSCALE=$HS
NEXTCLOUD_CONTAINER="$NC"
EOF

echo "== services"
AFTER="network-online.target"
systemctl list-unit-files tailscaled.service >/dev/null 2>&1 && AFTER="$AFTER tailscaled.service"
cat > /etc/systemd/system/node_exporter.service <<EOF
[Unit]
Description=Prometheus node_exporter (read-only metrics)
Wants=network-online.target
After=$AFTER

[Service]
User=node_exporter
Group=node_exporter
ExecStart=/usr/local/bin/node_exporter$LISTEN_FLAGS \\
  --collector.textfile.directory=/var/lib/node_exporter/textfile \\
  --no-collector.wifi --no-collector.infiniband --no-collector.nfs --no-collector.nfsd
Restart=always
RestartSec=10
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes
CapabilityBoundingSet=
AmbientCapabilities=

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/node-status.service <<'EOF'
[Unit]
Description=Read-only status collector for node_exporter

[Service]
Type=oneshot
ExecStart=/usr/local/libexec/node-status.sh
Nice=10
IOSchedulingClass=idle
TimeoutStartSec=900
EOF

cat > /etc/systemd/system/node-status.timer <<'EOF'
[Unit]
Description=Run the read-only status collector every 10 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=10min
RandomizedDelaySec=60

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now node_exporter.service node-status.timer
systemctl restart node_exporter.service   # pick up a changed unit on re-runs
systemctl start node-status.service || true

if [ -n "$ALLOW" ] && command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
  PORT="${FIRST##*:}"
  RULE="rule family=ipv4 source address=$ALLOW port port=$PORT protocol=tcp accept"
  firewall-cmd --permanent --add-rich-rule="$RULE" >/dev/null
  firewall-cmd --reload >/dev/null
  echo "== firewalld: port $PORT open only for $ALLOW"
fi

sleep 3
echo "== check"
systemctl is-active node_exporter.service
curl -fsS "http://$FIRST/metrics" | grep -cE '^node_status_' | sed 's/^/node_status metrics published: /'
