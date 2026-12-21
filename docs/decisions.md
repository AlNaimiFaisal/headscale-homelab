# Design decisions

Short records of what was chosen, what was rejected, and the trade-off accepted.

### 1. Headscale on a cloud VM, not port forwarding or Tailscale SaaS
- **Context:** the home ISP uses carrier-grade NAT; nothing at home can accept inbound IPv4.
- **Rejected:** port forwarding (impossible behind CGNAT); inbound IPv6 (exposes services directly, depends on the router's IPv6 firewall, fails on IPv4-only networks); Tailscale SaaS (works well, but a vendor holds the device list, keys metadata and access rules).
- **Decision:** a self-hosted control server on a free cloud VM. Devices connect outbound; traffic stays peer-to-peer.
- **Trade-off:** I run and patch the control plane myself. Traffic privacy is the same either way (WireGuard is end-to-end); what I gain is control of the metadata and no vendor lock-in.

### 2. Least-privilege access rules, not the default allow-all
- **Decision:** personal devices may reach everything; servers may not start connections to personal devices or to each other, except two narrow paths (backup SSH, metrics on 9100/8006).
- **Why:** a compromised server or container should not be a stepping stone.

### 3. A read-only AI agent: permissions, not prompts
- **Rejected:** giving the agent SSH with "never change anything" in its instructions. A prompt injection from a web page or log line could override that.
- **Decision:** the agent reads HTTP metrics pages over the VPN and holds no credentials. "No changes without my approval" is enforced by the absence of any write path.
- **Trade-off:** it can diagnose but not fix. A planned next step adds an executor that runs only allow-listed Ansible actions after an approval tap that never passes through the agent.

### 4. Metrics endpoints, not an SSH-based monitoring user
- **Why:** an HTTP GET cannot run commands, so a compromised monitor can read metrics but cannot log in anywhere. A restricted SSH user would still be a login to attack.

### 5. Podman Quadlet, not Docker Compose
- **Why:** native to Oracle Linux/RHEL, works with SELinux enforcing, no root daemon, and each container is a normal systemd service (logs, restarts, ordering).

### 6. Oracle Cloud Always Free, not a paid VPS
- **Why:** $0 for an Arm VM with 6 GB RAM in my region. A quota policy blocks every billable resource.
- **Trade-off:** capacity is scarce at launch (hence `launch-retry.sh`), and one VM runs both the control plane and apps.

### 7. Automatic security updates on the public server
- **Decision:** `dnf-automatic` applies security updates nightly and reboots only when needed, with a boot-volume backup taken before the first full upgrade.
- **Trade-off:** a rare unattended reboot briefly interrupts Nextcloud and new VPN logins.

### 8. Admin SSH over the VPN only
- **Context:** key-only SSH on the public IP drew thousands of bot attempts a day and stayed exposed to unauthenticated OpenSSH flaws such as regreSSHion (CVE-2024-6387).
- **Decision:** firewalld allows SSH only from the VPN ranges, and the cloud security list no longer allows port 22. The OCI serial console is the break-glass path when the VPN is down.
- **How it was rolled out:** runtime-only firewall change with a 10-minute automatic revert, tested over the VPN and from outside, then made permanent.
- **Trade-off:** if the VPN breaks, recovery goes through the slower serial console.

### 9. Scripts watch, the AI thinks
- **Rejected:** asking the AI agent to check every machine every hour. That is 24+ model runs a day against a subscription limit, and a language model can misread a number.
- **Decision:** deterministic scripts check and alert on state changes; the agent runs only when a script's output changes (monitor mode) or on the morning/weekly schedule.
- **Trade-off:** two messages for some events (the instant alert, then the investigation), in exchange for alerts that never depend on the model.

### 10. Self-improving agent, tamper-evident
- **Context:** the agent can write its own skills, and anything it reads while researching could try to poison them.
- **Decision:** its rules, scripts and configs are root-owned and immutable; a daily root-owned git snapshot records its skills, memories, rules and jobs; the weekly self-review is built from that diff and flags anything that touches changing systems.
- **Why it is safe to let it learn:** a skill is only instructions. Its permissions (no sudo, no keys, read-only network rules) are enforced by the OS and the VPN, so no skill can widen them.

### 11. Hermes Agent as the AI ops assistant
- **Need:** an assistant that runs on my own server, works on a schedule, reaches me on my phone, learns, and cannot change anything on its own.
- **Decision:** Hermes Agent (open source, self-hosted) as an unprivileged Linux user on the cloud VM: Telegram gateway locked to one user, built-in scheduler with script-only and monitor modes, self-written skills, and Claude through the official Claude Code plugin on an existing subscription.
- **Rejected:** a chat assistant app (no access to machines, no schedules); a custom bot calling an AI API (memory, tools, scheduling and safety would all be hand-built); a hosted AIOps product (infrastructure data and access outside my control).
- **Trade-off:** a young project that moves fast, so updates are researched before they are applied, and its own reports leave the network through the model provider and Telegram.

### 12. Append-only backups, keys kept off the backup servers
- **Chosen:** restic pushing to rest-server in append-only mode, each site backing up the other.
- **Rejected:** rsync copies (no history, no encryption) and backup servers that prune on their own (they would need every encryption key).
- **Why:** a compromised machine can add snapshots but cannot delete its history, and a stolen backup server cannot read anything. The cost is a monthly prune run from the laptop.

### 13. Prometheus and Grafana on the site-2 server, not the cloud VM
- **Chosen:** the metrics hub on the machine with the most RAM (30 GB), VPN-only.
- **Why:** the free cloud VM already carries Headscale, Nextcloud and the agent in 6 GB; the agent keeps reading live metrics pages, Prometheus adds history.

### 14. Capped apps, protected control plane
- **Chosen:** Nextcloud in its own systemd slice (1.8 GB soft / 2.2 GB hard, 80% CPU); the agent's user slice gets a memory cap (2.2 GB) and a low CPU weight but no CPU quota; `system.slice` gets CPU weight 500, and Headscale, Caddy and Tailscale an OOM score of -900 ([`resource-limits.yml`](../ansible/resource-limits.yml)).
- **Lesson:** a 60% CPU quota on the agent first looked safe, but a quota limits even when the CPU is idle: parallel cron jobs timed out after a reboot. Priority (weights) instead of a ceiling fixed it; three parallel agent starts went from 13.9 s to 8.4 s. Weights only compete between sibling cgroups, so the priority belongs on `system.slice`, not only on each service.
- **Why:** one 1-CPU / 6 GB VM runs the VPN and the apps; a runaway upload or agent task must never take the VPN down.

### 15. An outside watcher with its own bot
- **Chosen:** a 2-minute check from the home hypervisor (public `/health` and the VPN path) that alerts through a separate Telegram bot ([`oracle-watch.yml`](../ansible/oracle-watch.yml)).
- **Why:** the agent lives on the VM it would need to report; a separate bot keeps alerts working when the agent, its token or the VM is gone. A home internet outage is detected and not reported as a cloud outage.

## Known gaps (accepted for now, planned)
| Gap | Risk | Plan |
| --- | --- | --- |
| Backup cleanup is manual | Repositories grow if the monthly prune is skipped | A reminder in the agent's weekly review |
| The Proxmox host reaches the VPN through the subnet-router container | Its backups stop if that container's address changes | DHCP reservation for the container |
| Phone has the same access as the laptop | A lost phone could reach every server | Limit the phone to app ports and the exit node |
| Agent reports leave the network | Versions and hostnames reach the LLM provider and Telegram | Accepted for a home lab; local inference is the alternative |
| Relay fallback uses public DERP servers | Dependency on an external relay (traffic stays encrypted) | Enable Headscale's embedded DERP |
