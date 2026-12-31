# Self-hosted zero-trust home lab

A private mesh VPN that connects two physical sites, a laptop and a phone, built on **Headscale** (self-hosted Tailscale control server) running on an **Oracle Cloud Always Free** Arm VM for **$0/month**. On top of it: a VPN-only **Nextcloud**, least-privilege access rules, read-only monitoring, and an AI ops agent on Telegram that can observe everything but change nothing.

**Why:** the home ISP uses carrier-grade NAT, so nothing at home can accept inbound connections. A small cloud VM coordinates the mesh; every device connects *outbound*, and traffic flows directly peer-to-peer over WireGuard.

## Architecture

```mermaid
flowchart LR
    subgraph cloud["Oracle Cloud · Always Free Arm VM"]
        caddy["Caddy<br/>TLS (Let's Encrypt)"]
        hs["Headscale<br/>control server"]
        nc["Nextcloud<br/>VPN-only (Podman pod)"]
        ai["Hermes AI agent<br/>read-only"]
        caddy --> hs
        caddy --> nc
    end
    subgraph home["Home · behind CGNAT"]
        r1["Proxmox LXC<br/>subnet router"] --- lan1[("Home LAN")]
    end
    subgraph site2["Second site"]
        r2["RHEL server<br/>subnet router"] --- lan2[("Site LAN")]
    end
    laptop["Laptop"]
    phone["Phone"]

    laptop -. "WireGuard, direct P2P" .- r1
    laptop -. "WireGuard, direct P2P" .- r2
    phone -. "WireGuard" .- r1
    laptop & phone & r1 & r2 -- "coordination (HTTPS)" --> caddy
```

| Layer | Choice | Detail |
| --- | --- | --- |
| Control plane | Headscale + Caddy | Official release binary, hardened systemd unit, automatic HTTPS |
| Data plane | Tailscale clients (WireGuard) | Direct P2P via UDP 41641, DERP relay only as fallback |
| Routing | 2 subnet routers + 1 exit node | Both LANs reachable from anywhere; private browsing on public Wi-Fi |
| Apps | Nextcloud 35, PostgreSQL 17, Redis 8 | Podman Quadlet pod, systemd-managed, `403` to anything outside the VPN |
| Host | Oracle Linux 10 (aarch64) | SELinux enforcing, firewalld, SSH over the VPN only, nightly security updates |
| Cost guard | OCI quota policy | Blocks every non-free resource, so the account stays at $0 |

## Security design

- **Least-privilege ACLs** ([policy](headscale/policy.example.hujson)): personal devices reach everything; servers cannot start connections to personal devices or to each other, except two narrow paths.

  | From | To | Allowed |
  | --- | --- | --- |
  | Laptop, phone | All devices, both LANs, exit node | ✅ |
  | Cloud VM | Site-2 server SSH (backups) | ✅ |
  | Cloud VM | Metrics pages only, ports 9100 / 8006 | ✅ |
  | Site-2 server | Metrics pages only, port 9100 (Prometheus) | ✅ |
  | Cloud VM, site-2 server, hypervisor | Backup servers only, port 8000 (append-only restic) | ✅ |
  | Any server | Anything else | ❌ |

- **Nothing exposed at home:** no port forwarding; sites connect outbound only.
- **VPN-only apps:** Nextcloud answers `403` on the public IP ([Caddyfile](headscale/Caddyfile.example)).
- **Patch hygiene:** full upgrade with a boot-volume backup first, then nightly security updates from Ansible: `dnf-automatic` on RHEL (reboot only when needed), `unattended-upgrades` on the Proxmox host (Debian packages only, never an automatic reboot).
- **Backups that ransomware cannot erase:** nightly encrypted restic backups at 02:00 to an **append-only** rest-server on the other site; clients can add snapshots but never delete them, and the backup servers never hold the encryption keys.

## Read-only monitoring and an AI agent with an approval gate

Each machine publishes a **read-only metrics page** (Prometheus `node_exporter` + a root-owned status collector). The AI agent reads those pages over the VPN and has **no login or key on any machine**, so it can observe but never act.

```mermaid
flowchart LR
    m["Each machine<br/>node_exporter :9100<br/>+ status collector"] -- "HTTP GET over VPN<br/>(ACL: 9100 only)" --> f["fleet-status<br/>health report"]
    f --> h["Hermes agent<br/>(no sudo, no keys)"] -- "alerts · reports<br/>change proposals U-001" --> t["Owner on Telegram"]
    t -. "approves, then applies<br/>the change by hand" .-> m
```

The collector reports pending/security updates, reboot-required, failed systemd units, container state and restart loops, failed SSH logins, TLS days left, VPN device status (unknown device = CRITICAL) and component versions. Design rule: **enforce "no changes without approval" with permissions, not prompts.**

## Autonomous AIOps jobs: scripts watch, the AI thinks

Seven scheduled jobs run inside the agent's scheduler. **Plain scripts do the checking** (cheap, deterministic, silent when nothing changes); **the AI is woken only when something changes**, to investigate, research updates and write short reports.

```mermaid
flowchart LR
    s["Watch scripts<br/>every 5 min / hourly"] -- "state changed" --> a["Telegram alert<br/>(no AI)"]
    s -- "output changed<br/>(monitor mode)" --> h["Hermes investigates<br/>official sources only"]
    h --> t["Owner on Telegram<br/>verdict + U-001 proposal"]
    h -- "saves what worked" --> k["Skills"]
    k -. "daily root snapshot<br/>(agent can't rewrite)" .-> au["Audit repo<br/>weekly review"]
```

| Job | Schedule | AI? | Sends |
| --- | --- | --- | --- |
| device-watch | 5 min | No | Server offline after 2 failed checks, back online, unknown device on the VPN |
| device-investigate | 15 min | On change | Likely cause when a server stays down 30+ min |
| health-watch | hourly | No | New or cleared CRITICAL/WARN |
| issue-investigate | hourly | On change | Cause and proposed fix for each new problem |
| update-watch | hourly | On change | ✅ Safe / ⏳ Wait / ⚠️ Read first per new update, with the official advisory link |
| morning-brief | 07:00 | Yes | Day's status in at most 10 lines |
| weekly-review | Sunday | Yes | Self-review, including every skill it created or changed |

**Self-improvement with guardrails:** the agent saves research methods as skills, but its rules, scripts and configs are root-owned and immutable (`chattr +i`), a daily root-owned git snapshot records every change to its skills and memory, and no skill can grant a permission it does not have.

## Results

| Metric | Value |
| --- | --- |
| Monthly cost | **$0** (Always Free + quota policy) |
| Laptop to cloud VM latency | **20 ms direct** vs 218 ms through a relay (after opening UDP 41641) |
| Public exposure of the VM | 80/443 (Caddy) and UDP 41641 only; SSH over the VPN, serial console as break-glass |
| Nextcloud from the internet | `403`, reachable only over the VPN |
| Backups | 3 machines, 4 nightly copies across 2 sites; restore tested, delete refused by the server |
| Configuration | 4 Ansible playbooks, 4 roles; every rerun reports `changed=0` |

## Docs

- [Components](docs/components.md): what each part does and how it is secured
- [Design decisions](docs/decisions.md): why each choice was made, what was rejected, and the known gaps

## Repository

```
headscale/   setup.sh (Headscale + Caddy installer), policy.example.hujson, Caddyfile.example
nextcloud/   nextcloud-setup.sh (Podman Quadlet pod, VPN-only Caddy site, split DNS)
monitoring/  install-monitoring.sh, node-status.sh (read-only collector), fleet-status.py
ansible/     auto-updates.yml (RHEL + Debian/Proxmox), monitoring.yml (node_exporter + Prometheus/Grafana),
             backups.yml + backup-prune.yml (restic), resource-limits.yml (cgroup caps),
             oracle-watch.yml (outside down-watcher), proxmox-containers.yml (boot order), pihole.yml (ad-blocking DNS), roles/, host_vars/, group_vars/, inventory.example.ini
hermes/      SOUL.monitoring.md + SOUL.jobs.md (agent rules), jobs/ (watch scripts, prompts, audit, create-jobs.sh)
docs/        components.md, decisions.md
oci/         launch-retry.sh (retries Always Free A1 launches until capacity frees up)
```

## Quick start

1. Create the VM (Oracle Linux 10, Ampere A1); use `oci/launch-retry.sh` if the region is out of capacity.
2. `bash headscale/setup.sh vpn.example.com me` on the VM, then join devices with `tailscale up --login-server https://vpn.example.com`.
3. Apply `headscale/policy.example.hujson` (`headscale policy check`, then restart Headscale).
4. Optional: `bash nextcloud/nextcloud-setup.sh cloud.example.com <vm-vpn-ip>`.
5. Optional: `sudo bash monitoring/install-monitoring.sh --listen <vpn-ip>:9100 --allow-from <monitor-vpn-ip>` on each machine.
6. Optional: copy `hermes/jobs/*.py` to the agent's `~/.hermes/scripts/` (root-owned), install `hermes-audit.sh` with a daily timer, then `CHAT=<telegram-id> bash hermes/jobs/create-jobs.sh` as the agent user.

7. Automatic security updates everywhere: `cd ansible && cp inventory.example.ini inventory.ini`, edit it and `host_vars/`, then `ansible-playbook auto-updates.yml --check --diff -K` and the same without `--check`.
8. Metrics history and dashboards: `ansible-playbook monitoring.yml -K` (Grafana on the hub, port 3000, VPN-only; import dashboard 1860).
9. Nightly backups: `ansible-playbook backups.yml -K`; once a month `ansible-playbook backup-prune.yml -K`. Passwords are generated into `ansible/credentials/` (git-ignored): copy them to a password manager.

Names, IPs and domains in this repo are placeholders.

## License

MIT
