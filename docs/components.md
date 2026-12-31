# Components

What each part does, why it is there, and how it is secured. Names and addresses are placeholders.

## Oracle Cloud VM (`cloud-vps`)
- **Does:** the only machine with a public IP. Hosts the VPN control server, Caddy, Nextcloud and the AI agent.
- **Spec:** Ampere A1 (Arm), 1 OCPU, 6 GB RAM, 100 GB boot volume, Oracle Linux 10. Always Free shapes, a quota policy blocks anything billable.
- **Secured by:** SELinux enforcing, firewalld, SSH reachable only over the VPN (closed on the public IP and in the cloud security list; serial console for break-glass), key-only login, nightly `dnf-automatic` security updates (reboot only when needed, 03:00 local).
- **Files:** [`oci/launch-retry.sh`](../oci/launch-retry.sh) creates it when the region has capacity.

## Headscale
- **Does:** the open-source Tailscale control server. Hands out VPN addresses, distributes WireGuard public keys, enforces the access rules. It never carries traffic.
- **Secured by:** official release binary, hardened systemd unit, listens on localhost behind Caddy, access rules in [`policy.example.hujson`](../headscale/policy.example.hujson).
- **Files:** [`headscale/setup.sh`](../headscale/setup.sh).

## Tailscale clients
- **Does:** WireGuard on every device. Connects outbound to Headscale, then straight to the other devices (UDP 41641), falling back to a relay only when a direct path fails.
- **Roles:** laptop and phone (clients), `home-router` (Proxmox LXC, routes the home LAN), `site2-server` (RHEL, routes the second site's LAN), `cloud-vps` (exit node for safe browsing on public Wi-Fi).

## Caddy
- **Does:** the only public web entry. Automatic Let's Encrypt certificates, reverse proxy to Headscale and Nextcloud.
- **Secured by:** the Nextcloud site answers `403` to any address outside the VPN ranges. See [`Caddyfile.example`](../headscale/Caddyfile.example).

## Nextcloud
- **Does:** private file sync, contacts and calendar.
- **Runs as:** a Podman Quadlet pod (Nextcloud 35, PostgreSQL 17, Redis 8), each container a systemd service, plus a systemd timer for background jobs.
- **Secured by:** reachable over the VPN only; split DNS points its name at the VM's VPN address. See [`nextcloud-setup.sh`](../nextcloud/nextcloud-setup.sh).

## Monitoring
- **Does:** each machine publishes a read-only metrics page: Prometheus `node_exporter` plus `node-status.sh`, a root-owned collector run every 10 minutes (updates, failed units, containers, failed SSH logins, certificate expiry, VPN devices, versions).
- **Secured by:** listens on a VPN or LAN address only; the access rules let only `cloud-vps` reach port 9100. The exporter runs as an unprivileged user in a sandboxed unit.
- **Files:** [`monitoring/`](../monitoring/).
- **History and dashboards:** Prometheus (90 days) and Grafana run as Podman Quadlet containers on the site-2 server, VPN-only, installed by [`monitoring.yml`](../ansible/monitoring.yml). The Grafana admin password is generated on the server and loaded as a Podman secret.

## Backups (restic)
- **Does:** every machine sends an encrypted restic backup at 02:00: `cloud-vps` to `site2-server`, `site2-server` to `cloud-vps`, the Proxmox host to both. Live databases are dumped first (Headscale SQLite backup API, Nextcloud `pg_dump`, Proxmox config DB, `vzdump` of the subnet-router container).
- **Secured by:** rest-server with `--append-only --private-repos` on a VPN address, port 8000 open only to the clients that use it; per-client logins; encryption keys exist only on the client and the laptop. Cleanup ([`backup-prune.yml`](../ansible/backup-prune.yml)) runs from the laptop.
- **Watched by:** the backup script writes `homelab_backup_*` metrics; the agent warns on a failed run or a backup older than 26 h.
- **Files:** [`backups.yml`](../ansible/backups.yml), [`roles/restic_server`](../ansible/roles/restic_server), [`roles/restic_client`](../ansible/roles/restic_client).

## Pi-hole (ad-blocking DNS)
- **Does:** one Pi-hole per network blocks ads, trackers, malware and phishing by DNS: an unprivileged Debian LXC on the Proxmox host (home) and a container on the site-2 server. 37 blocklists (Hagezi Pro++ and Threat Intelligence, OISD big, StevenBlack, the Firebog "ticked" set), about 3.85 million domains.
- **Secured by:** listening mode `LOCAL` (answers only its own network); IPv6 off in the LXC because the home router allows inbound IPv6; firewalld lets only the site LAN reach DNS and the web page on the site-2 server. The admin password is generated on the laptop and loaded as a Podman secret, so it never shows in the unit or `podman inspect`.
- **Files:** [`pihole.yml`](../ansible/pihole.yml) (play 1 creates the LXC, play 2 applies the role), [`roles/pihole`](../ansible/roles/pihole).

## Hermes (AI ops agent)
- **Does:** open-source Hermes Agent, reachable on Telegram (locked to one user ID). Runs `fleet-status`, which reads every metrics page and reports problems first; researches updates in official sources; proposes changes with an ID, risk and exact commands.
- **Secured by:** its own Linux user with no sudo and no SSH keys anywhere. It can read, it cannot change. Rules in [`SOUL.monitoring.md`](../hermes/SOUL.monitoring.md).

## Automated jobs (Hermes scheduler)
- **Does:** seven jobs (see the README table). Watch scripts in `~/.hermes/scripts/` alert directly; monitor-mode jobs wake the AI only when a script's output changes; morning brief and weekly self-review run on a clock. Quiet runs answer `[SILENT]` and send nothing.
- **State:** `~/.local/state/fleet/` (device and health state, events log, update cache). The status collector now publishes one `node_status_update_available{package,version,advisory,severity}` line per pending package, so updates can be researched by name.
- **Secured by:** scripts, rules (`SOUL.md`) and fleet configs are root-owned and `chattr +i`, so the agent can read but not edit or replace them. `hermes-audit.timer` (root, daily) snapshots its skills, memories, rules and job list into `/var/lib/hermes-audit`, a git repo it can read but not rewrite; the weekly review is built from that diff.
- **Files:** [`hermes/jobs/`](../hermes/jobs/), [`SOUL.jobs.md`](../hermes/SOUL.jobs.md).

## Ansible (configuration as code)
- **Does:** applies the same configuration to every server from the laptop, over the VPN. Playbooks: [`auto-updates.yml`](../ansible/auto-updates.yml) (`dnf-automatic` on RHEL, `unattended-upgrades` without reboots on the Proxmox host, a per-machine time), [`monitoring.yml`](../ansible/monitoring.yml), [`backups.yml`](../ansible/backups.yml), [`backup-prune.yml`](../ansible/backup-prune.yml), [`resource-limits.yml`](../ansible/resource-limits.yml), [`oracle-watch.yml`](../ansible/oracle-watch.yml), [`proxmox-containers.yml`](../ansible/proxmox-containers.yml) and [`pihole.yml`](../ansible/pihole.yml). Per-machine settings live in `host_vars/`; secrets are generated with the `password` lookup and hidden with `no_log`.
- **Why from the laptop:** the cloud VM hosts the AI agent and holds no keys that can change other machines; the control node stays with the owner.
- **Workflow:** `--check --diff` first (dry run), then the real run, then a second run that must report `changed=0` (idempotent).

