#!/usr/bin/env bash
# Headscale + Caddy (automatic HTTPS) on an Oracle Linux 9/10 instance (OCI, A1 Flex or E2 Micro).
# Usage on the server (login user is opc):  bash setup.sh <domain> [headscale-user]
#   <domain>: a DNS name pointing at the instance's public IP. Free option:
#             <ip-with-dashes>.sslip.io, e.g. 1-2-3-4.sslip.io
# Headscale version: latest GitHub release by default; pin with HEADSCALE_VERSION=0.29.8
set -euo pipefail

DOMAIN=${1:?usage: setup.sh <domain> [user]}
HS_USER=${2:-me}

case "$(uname -m)" in
  aarch64) ARCH=arm64 ;;
  x86_64)  ARCH=amd64 ;;
  *) echo "unsupported arch $(uname -m)"; exit 1 ;;
esac

if [ -z "${HEADSCALE_VERSION:-}" ]; then
  HEADSCALE_VERSION=$(curl -fsSL https://api.github.com/repos/juanfont/headscale/releases/latest \
    | sed -n 's/.*"tag_name": *"v\{0,1\}\([^"]*\)".*/\1/p' | head -1)
  HEADSCALE_VERSION=${HEADSCALE_VERSION:-0.29.8}
fi
VERSION=$HEADSCALE_VERSION

echo "==> Grow root filesystem to the full boot volume (OCI images do not auto-grow)"
[ -x /usr/libexec/oci-growfs ] && sudo /usr/libexec/oci-growfs -y || true

echo "==> Base packages"
sudo dnf -y install curl tar dnf-plugins-core policycoreutils-python-utils

echo "==> Firewall: allow HTTP/HTTPS"
sudo systemctl enable --now firewalld
sudo firewall-cmd --permanent --add-service=http --add-service=https
sudo firewall-cmd --reload

echo "==> Installing headscale ${VERSION} (${ARCH})"
curl -fsSLo /tmp/headscale \
  "https://github.com/juanfont/headscale/releases/download/v${VERSION}/headscale_${VERSION}_linux_${ARCH}"
sudo install -m 0755 -o root -g root /tmp/headscale /usr/local/bin/headscale
sudo restorecon -v /usr/local/bin/headscale   # SELinux: bin_t, so systemd may execute it
sudo ln -sf /usr/local/bin/headscale /usr/bin/headscale   # sudo secure_path lacks /usr/local/bin on EL
rm -f /tmp/headscale
/usr/local/bin/headscale version

id headscale &>/dev/null || sudo useradd --system --home-dir /var/lib/headscale --shell /usr/sbin/nologin headscale
sudo install -d -m 0755 /etc/headscale
sudo install -d -m 0750 -o headscale -g headscale /var/lib/headscale

CFG=/etc/headscale/config.yaml
if [ ! -f "$CFG" ]; then
  curl -fsSL "https://raw.githubusercontent.com/juanfont/headscale/v${VERSION}/config-example.yaml" \
    | sudo tee "$CFG.orig" >/dev/null
  sudo cp "$CFG.orig" "$CFG"
fi
sudo sed -i "s|^server_url:.*|server_url: https://${DOMAIN}|" "$CFG"
sudo sed -i "s|^listen_addr:.*|listen_addr: 127.0.0.1:8080|" "$CFG"
sudo sed -i "s|^metrics_listen_addr:.*|metrics_listen_addr: 127.0.0.1:9090|" "$CFG"
sudo chmod 0644 "$CFG"
sudo restorecon -Rv /etc/headscale /var/lib/headscale

sudo tee /etc/systemd/system/headscale.service >/dev/null <<'UNIT'
[Unit]
Description=headscale coordination server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=headscale
Group=headscale
ExecStart=/usr/local/bin/headscale serve
Restart=always
RestartSec=5
WorkingDirectory=/var/lib/headscale
StateDirectory=headscale
RuntimeDirectory=headscale
RuntimeDirectoryMode=0750
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/var/lib/headscale

[Install]
WantedBy=multi-user.target
UNIT
sudo systemctl daemon-reload
sudo systemctl enable --now headscale
sudo systemctl restart headscale
sleep 2
sudo systemctl --no-pager --lines=5 status headscale

echo "==> Installing Caddy (COPR @caddy/caddy)"
if ! sudo dnf -y copr enable @caddy/caddy; then
  # Oracle Linux isn't always mapped to an EPEL chroot by dnf copr; add the repo by hand.
  REL=$(rpm -E %rhel)
  curl -fsSL "https://copr.fedorainfracloud.org/coprs/g/caddy/caddy/repo/epel-${REL}/group_caddy-caddy-epel-${REL}.repo" \
    | sudo tee /etc/yum.repos.d/caddy-copr.repo >/dev/null
fi
sudo dnf -y install caddy
printf '%s {\n\treverse_proxy 127.0.0.1:8080\n}\n' "$DOMAIN" | sudo tee /etc/caddy/Caddyfile >/dev/null
sudo setsebool -P httpd_can_network_connect 1   # lets a confined caddy reach 127.0.0.1:8080
sudo systemctl enable --now caddy
sudo systemctl reload caddy || sudo systemctl restart caddy

echo "==> Creating headscale user '${HS_USER}'"
sudo headscale users create "$HS_USER" || true

echo
echo "Done. Check: curl -s https://${DOMAIN}/health"
echo "Join a device:  tailscale up --login-server https://${DOMAIN}"
echo "Approve it here: sudo headscale nodes register --user ${HS_USER} --key <key-from-device>"
