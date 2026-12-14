#!/usr/bin/env bash
# Nextcloud (Podman Quadlet pod: Nextcloud apache + PostgreSQL + Redis) behind Caddy,
# reachable only from the tailnet. Run on the Oracle Linux server as opc:
#   bash nextcloud-setup.sh <public-name> <server-tailnet-ip>
#   e.g. bash nextcloud-setup.sh cloud.example.com 100.64.0.3
set -euo pipefail
NAME=${1:?usage: nextcloud-setup.sh <public-name> <server-tailnet-ip>}
TSIP=${2:?usage: nextcloud-setup.sh <public-name> <server-tailnet-ip>}
NC_IMAGE=docker.io/library/nextcloud:35-apache
DB_IMAGE=docker.io/library/postgres:17-alpine
REDIS_IMAGE=docker.io/library/redis:8-alpine

echo "==> Podman"
sudo dnf -y install podman container-selinux >/dev/null
podman --version

echo "==> Folders and secrets"
sudo install -d -m 0750 /srv/nextcloud /srv/nextcloud/html /srv/nextcloud/data /srv/nextcloud/db
sudo install -d -m 0700 /etc/nextcloud
if [ ! -f /etc/nextcloud/nextcloud.env ]; then
  DBPW=$(openssl rand -hex 24); ADMINPW=$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-20)
  sudo tee /etc/nextcloud/nextcloud.env >/dev/null <<EOF
POSTGRES_DB=nextcloud
POSTGRES_USER=nextcloud
POSTGRES_PASSWORD=${DBPW}
POSTGRES_HOST=127.0.0.1
REDIS_HOST=127.0.0.1
NEXTCLOUD_ADMIN_USER=admin
NEXTCLOUD_ADMIN_PASSWORD=${ADMINPW}
NEXTCLOUD_TRUSTED_DOMAINS=${NAME}
TRUSTED_PROXIES=127.0.0.1 10.88.0.0/16
OVERWRITEPROTOCOL=https
OVERWRITECLIURL=https://${NAME}
APACHE_DISABLE_REWRITE_IP=1
PHP_MEMORY_LIMIT=1G
PHP_UPLOAD_LIMIT=10G
EOF
  sudo chmod 0600 /etc/nextcloud/nextcloud.env
fi

echo "==> Quadlet units"
sudo install -d /etc/containers/systemd
sudo tee /etc/containers/systemd/nextcloud.pod >/dev/null <<EOF
[Pod]
PodName=nextcloud
PublishPort=127.0.0.1:8081:80
# Nextcloud's self-checks call its own URL: send them through the tailnet IP, not the public one
AddHost=${NAME}:${TSIP}
EOF
sudo tee /etc/containers/systemd/nextcloud-db.container >/dev/null <<EOF
[Unit]
Description=Nextcloud PostgreSQL

[Container]
ContainerName=nextcloud-db
Image=${DB_IMAGE}
Pod=nextcloud.pod
EnvironmentFile=/etc/nextcloud/nextcloud.env
Volume=/srv/nextcloud/db:/var/lib/postgresql/data:Z

[Service]
Restart=always

[Install]
WantedBy=multi-user.target
EOF
sudo tee /etc/containers/systemd/nextcloud-redis.container >/dev/null <<EOF
[Unit]
Description=Nextcloud Redis cache

[Container]
ContainerName=nextcloud-redis
Image=${REDIS_IMAGE}
Pod=nextcloud.pod
Exec=redis-server --save "" --appendonly no

[Service]
Restart=always

[Install]
WantedBy=multi-user.target
EOF
sudo tee /etc/containers/systemd/nextcloud-app.container >/dev/null <<EOF
[Unit]
Description=Nextcloud
Requires=nextcloud-db.service nextcloud-redis.service
After=nextcloud-db.service nextcloud-redis.service

[Container]
ContainerName=nextcloud-app
Image=${NC_IMAGE}
Pod=nextcloud.pod
EnvironmentFile=/etc/nextcloud/nextcloud.env
Volume=/srv/nextcloud/html:/var/www/html:Z
Volume=/srv/nextcloud/data:/var/www/html/data:Z

[Service]
Restart=always
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
EOF

echo "==> Background jobs timer (every 5 min)"
sudo tee /etc/systemd/system/nextcloud-cron.service >/dev/null <<'EOF'
[Unit]
Description=Nextcloud background jobs
Requires=nextcloud-app.service
After=nextcloud-app.service

[Service]
Type=oneshot
ExecStart=/usr/bin/podman exec -u www-data nextcloud-app php -f /var/www/html/cron.php
EOF
sudo tee /etc/systemd/system/nextcloud-cron.timer >/dev/null <<'EOF'
[Unit]
Description=Run Nextcloud background jobs every 5 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF

echo "==> Pull images and start"
for i in "$NC_IMAGE" "$DB_IMAGE" "$REDIS_IMAGE"; do sudo podman pull -q "$i" >/dev/null; done
sudo systemctl daemon-reload
sudo systemctl start nextcloud-pod.service nextcloud-db.service nextcloud-redis.service nextcloud-app.service

echo "==> Caddy site (tailnet only)"
if ! sudo grep -q "^${NAME} {" /etc/caddy/Caddyfile; then
  sudo cp /etc/caddy/Caddyfile /etc/caddy/Caddyfile.bak-pre-nextcloud
  sudo tee -a /etc/caddy/Caddyfile >/dev/null <<EOF

${NAME} {
	@outside not remote_ip 100.64.0.0/10 fd7a:115c:a1e0::/48 10.88.0.0/16
	respond @outside "Nextcloud is only reachable over the VPN" 403
	redir /.well-known/carddav /remote.php/dav 301
	redir /.well-known/caldav /remote.php/dav 301
	header Strict-Transport-Security "max-age=31536000"
	request_body {
		max_size 10GB
	}
	reverse_proxy 127.0.0.1:8081
}
EOF
fi
sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
sudo systemctl reload caddy

echo "==> Headscale DNS: ${NAME} -> ${TSIP} for tailnet devices"
CFG=/etc/headscale/config.yaml
if ! sudo grep -q "name: \"${NAME}\"" "$CFG"; then
  sudo cp "$CFG" "$CFG.bak-pre-nextcloud"
  sudo sed -i "s|^  extra_records: \[\]|  extra_records:\n    - name: \"${NAME}\"\n      type: \"A\"\n      value: \"${TSIP}\"|" "$CFG"
  sudo systemctl restart headscale
fi

echo "After install run: occ background:cron; occ config:system:set default_phone_region --value=SA; occ db:add-missing-indices; then: sudo systemctl enable --now nextcloud-cron.timer"
echo "Started. First start installs Nextcloud (1-3 min): sudo journalctl -u nextcloud-app -f"
