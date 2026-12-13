<p align="center">
  <img src="assets/banner.jpeg" alt="Omega_Proxy" width="100%">
</p>

<p align="center">
  <a href="README.md">Русский</a> | <strong>English</strong>
</p>

# Omega_Proxy

**Omega_Proxy** is a self-hosted installer for deploying your own private proxy and VPN server on a clean Linux VPS. You download a single script, answer a few simple prompts in an interactive menu, and get a ready-to-use server with modern connection protocols, automatic HTTPS certificates, built-in server protection, and a personal web dashboard with ready-made connection links.

---

## Key Features

- **Simple step-by-step setup.** An interactive menu guides you through initial server hardening and service installation — no manual config editing required.
- **One-file launch.** Only `omega-proxy.sh` needs to be downloaded; the remaining modules are fetched automatically from GitHub and verified with SHA-256 checksums.
- **Choose only what you need.** Basic proxy protocols work out of the box, while optional components (VPN tunnel, Telegram proxies, additional transports) can be enabled or skipped during setup.
- **Personal web dashboard.** After installation, you get a password-protected web page with subscription links and QR codes for your devices (phone, laptop, router).
- **Safe updates and rollback.** Before any change, the script creates an encrypted backup and automatically restores the previous working state if anything goes wrong.
- **Built-in server protection.** Configures firewall rules, brute-force protection, and a dedicated non-root administrator account automatically.

---

## What You Need Before Starting

- A clean VPS running **Debian 13** or **Ubuntu 24.04** (`x86_64` / `amd64`).
- At least **1 GB RAM** (the installer will offer to add swap memory automatically if RAM is under 2 GB) and **10 GB free disk space**.
- A **domain name** pointed to your server's IPv4 address (with DNS access to create subdomains or wildcard records).

---

## Quick Start

Connect to your fresh server as `root` and run this command:

```bash
mkdir -p /root/omega-proxy && cd /root/omega-proxy && curl -fsSL https://raw.githubusercontent.com/EvgenyElizarenko/omega-proxy/v1.0.0-rc9/omega-proxy.sh -o omega-proxy.sh && chmod 0750 omega-proxy.sh && ./omega-proxy.sh
```

### Basic Setup Flow

1. **Select Option 1 (Initial server setup).** The script updates the system, creates an administrator account, changes the SSH port, enables the firewall, and asks to reboot the server.
2. **Reconnect as the new administrator.** Before rebooting, the installer automatically copies itself into the newly created user's home directory. When you log in over the new SSH port, the script starts automatically and prompts for your `sudo` password to complete system verification (if needed, you can also run it manually: `sudo ~/omega-proxy/omega-proxy.sh --resume-init`).
3. **Select Option 2 (Install Omega_Proxy).** Choose the protocols you want, enter your domain details, and wait for the installation to finish.
4. **Open your dashboard.** At the end of installation, the script prints the address and credentials for your personal configuration portal.

---

## Managing Your Server Later

Run `sudo ~/omega-proxy/omega-proxy.sh` at any time to:

- Check service health and view connection summaries (**Option 3**).
- Rotate passwords, subscription tokens, and protocol keys (**Option 3**).
- Update components or add optional protocols later (**Option 3**).
- Repair or reinstall the whole stack or a single component (**Option 4**).
- Change your server's IP address or domain without starting from scratch (**Option 5**).

---

## Technical Documentation

All technical details are organized in separate guides:

- [Architecture & Network Layout](docs/ARCHITECTURE.md) — traffic flow, ports, Unix sockets, directories, and systemd services.
- [Supported Protocols & Clients](docs/PROTOCOLS.md) — technical parameters for each protocol and compatible client apps.
- [Dynamic GitHub Loader](docs/LOADER.md) — how on-demand module loading and SHA-256 verification work.
- [Operations, Backups & Migration](docs/OPERATIONS.md) — maintenance menu, key rotation, reinstall modes, IP/domain migration, and encrypted `age` backups.
- [Mieru Guide](docs/MIERU.md) — dedicated technical reference for Mieru (`mita`).
- [TeleMT MTProto Guide](docs/TELEMT_MTPROTO.md) — dedicated technical reference for standalone TeleMT MTProto.
- [TrustTunnel Guide](docs/TRUSTTUNNEL.md) — dedicated technical reference for TrustTunnel (HTTP/3 + HTTP/2).
- [Troubleshooting](docs/TROUBLESHOOTING.md) — diagnostics, logs, firewall checks, and common issues.
- [Security Policy](SECURITY.md) — threat model, integrity verification, and vulnerability reporting.
