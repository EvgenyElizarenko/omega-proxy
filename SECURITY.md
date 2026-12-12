# Security Policy / Политика безопасности

## Supported Versions

Security fixes are delivered on the latest `1.0.0-rc*` release tag on the `main` branch.

## Built-In Security Controls

1. **Cryptographic integrity of installer modules.** `omega-proxy.sh` embeds the exact SHA-256 digest of all 24 runtime scripts (`core/*.sh` and `modules/*.sh`) pinned to an immutable release tag (`OMEGA_REMOTE_REF`). Downloads require HTTPS (`TLS 1.2+`, `--proto-redir '=https'`) and reject any file that fails syntax (`bash -n`), CRLF, HTML, or SHA-256 checks.
2. **Least-privilege filesystem layout.** After Stage 1 (`init_server.sh`), scripts are moved to `/home/<admin>/omega-proxy` owned by `root:<admin>` with `0750` directories and `0640` files, preventing unprivileged modification. Secrets are stored under `/etc/omega-proxy/secrets` (`0600`/`0700`).
3. **Network perimeter (`nftables`, IPv4-only).** Default-deny `input` and `forward` policies, IPv6 disabled at kernel and firewall levels, SSH moved to a custom port with dynamic rate limiting and an automatic anti-lockout rollback watchdog (`180s`), and `Fail2ban` (`systemd` backend, `nftables` banaction) protecting SSH and the web portal.
4. **Encrypted backups.** Pre-operation snapshots are encrypted with `age` (`backup.age.pub` / `backup.age.key`) and verified with SHA-256 before restore.
5. **Internal service isolation.** Xray XHTTP/gRPC, the web portal backend, and internal SOCKS5/admin endpoints listen strictly on `127.0.0.1` or Unix domain sockets under `/run/`.

## Reporting a Vulnerability

Do not open public GitHub issues for security vulnerabilities or leaked credentials. Please contact the repository maintainer privately via GitHub Security Advisories (if enabled) or direct maintainer contact, including:

- affected release tag / commit SHA;
- reproduction steps;
- impact assessment and suggested remediation (if available).
