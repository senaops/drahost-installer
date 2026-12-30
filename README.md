# DraHost Installer

**Pterodactyl Automated Deployment System** for `svk.my.id` — a one-command,
production-oriented installer that provisions a complete Pterodactyl 1.x stack on
a fresh Ubuntu 22.04 / 24.04 server. It supports **direct** ingress (default)
and **Cloudflare Tunnel** ingress (`--tunnel`) for servers behind provider NAT
where inbound `80/443/8080` cannot be opened.

```
╔══════════════════════════════════════════════════════════════╗
║                   D R A H O S T   I N S T A L L E R          ║
║            Pterodactyl Automated Deployment System           ║
╚══════════════════════════════════════════════════════════════╝
```

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/senaops/drahost-installer/main/install.sh)
```

Run on a **fresh Ubuntu 22.04 or 24.04 server as root** (use `sudo -i` first,
or prefix with `sudo`). The script bootstraps itself into
`/opt/drahost-installer` and re-executes from there.

---

## What it does

The installer runs a 13-stage pipeline with a branded terminal UI, a persistent
log (`/var/log/drahost-installer/`), a lock file, resumable state
(`/etc/drahost/`), and strict failure handling (`set -Eeuo pipefail` + ERR trap).

| # | Stage | What happens |
|---|-------|--------------|
| 1 | Preflight | OS/arch/RAM/disk/systemd checks, public IPv4 detection, foreign Panel / Wings guards |
| 2 | Config + Cloudflare validation | Ask only **panel** and **node** subdomains (base domain fixed to `svk.my.id`), admin email/username/password, node RAM/disk, Cloudflare API token (hidden input, verified, never persisted) and, in tunnel mode, the tunnel token (hidden, persisted only for `cloudflared`), DNS change plan + confirmation |
| 3 | DNS | Direct: idempotent DNS-only (`proxied=false`) A records. Tunnel: proxied CNAMEs to `<tunnel-id>.cfargotunnel.com` (existing A records replaced by proxied CNAMEs: delete A + create CNAME), then DNS propagation wait |
| 4 | Requirements | apt packages, PHP 8.3 + extensions, MariaDB, Redis, Nginx, Composer (signature-verified), Certbot, Docker (official repo) + Docker smoke test |
| 5 | Database | MariaDB database + least-privilege user with a random password stored only in `/etc/drahost/secrets.env` |
| 6 | Panel | Pterodactyl **v1.15.3** (SHA-256 verified), Composer install, `.env` written, `artisan migrate --seed --force`, queue worker `pteroq.service`, cron, temporary HTTP vhost |
| 7 | Theme | Inspects `senaops/drahost-panel` and deploys it **honestly** (see below) |
| 8 | Eggs | Resolves the configured egg source, validates Pterodactyl egg JSON (PTDL_v1/v2), imports into a nest via Pterodactyl's own import services, confirms via the Panel API |
| 9 | Wings | Pterodactyl Wings **v1.13.6** (`amd64`/`arm64`, SHA-256 verified), systemd unit written (not started yet) |
| 10 | Node | Location, node (FQDN = node subdomain), port range allocations and `/etc/pterodactyl/config.yml` created via the Panel Application API with a least-privilege API key. Daemon port `8080` direct, `8443` tunnel (Cloudflare HTTPS port) |
| 11 | SSL | Direct: Let's Encrypt certificates for panel + node, final Nginx HTTPS config, deploy hook + renewal timer, Wings started, real Panel → Wings and external HTTPS verification. Tunnel: local origin CA + 10-year origin certificates, `cloudflared` installed and started as a systemd service, public Panel/Wings verified through Cloudflare Tunnel, Wings started |
| 12 | Firewall | Adds rules without ever resetting existing rules: direct — 80/443, Wings daemon `8080`, SFTP `2022`, game allocation range TCP+UDP, SSH preserved. Tunnel — SSH, SFTP and allocations only (inbound web/daemon ports stay closed). MariaDB/Redis are never exposed |
| 13 | Verify | End-to-end health checks, then final summary and temp-secret cleanup |

See [docs/installation.md](docs/installation.md) for the full walkthrough.

---

## Requirements at a glance

- **OS:** Ubuntu 22.04 LTS or 24.04 LTS only (other systems are refused; the
  `DRAHOST_SKIP_OS_CHECK=1` override exists for testing only).
- **Architecture:** `x86_64`/`amd64` or `aarch64`/`arm64`.
- **Resources:** at least 1 GiB RAM and 8 GiB free disk to proceed (2 GiB+ RAM
  and 20 GiB+ disk recommended).
- **Access:** root, systemd, outbound HTTPS to GitHub, Packagist, Docker,
  Cloudflare and Let's Encrypt.
- **Cloudflare:** the `svk.my.id` zone must be active on Cloudflare. Create an
  API token scoped to the zone with **Zone:Read** and **DNS:Edit**.
- **Network (direct mode):** ports 80/tcp and 443/tcp reachable (Let's
  Encrypt), 8080/tcp (Wings daemon) and 2022/tcp (SFTP) open in the cloud
  provider firewall, game ports (default `25565-25614` TCP+UDP), and SSH
  preserved. If inbound `80/443` are blocked by your provider (NAT VPS), use
  tunnel mode instead.
- **Network (tunnel mode):** outbound HTTPS/UDP to Cloudflare only; inbound
  web/daemon ports are not needed. Requires a Cloudflare Tunnel token and the
  public hostnames configured in the Zero Trust dashboard
  (`panel → https://127.0.0.1:443`, `node → https://127.0.0.1:8443`). SFTP and
  game allocation ports still need provider port forwarding for external
  clients.

Full details: [docs/requirements.md](docs/requirements.md).

---

## Important behaviour you should know

### Fixed base domain, minimal questions
The base domain is always `svk.my.id`. You are asked only for the **panel**
subdomain and the **node** subdomain (both validated DNS labels, non-empty,
distinct). Nothing is hard-coded to `panel`/`node`.

### Cloudflare records: DNS-only direct, proxied CNAME in tunnel mode
In the default **direct mode**, both records are created/updated as **A records
with `proxied=false`**. Wings requires a direct connection for its API/websocket
and SFTP traffic, and Certbot uses HTTP-01 on port 80. `CF_PROXIED_PANEL` /
`CF_PROXIED_NODE` exist for advanced setups, but DNS-only is the default and
the recommended configuration.

In **tunnel mode** (`--tunnel`, `INGRESS_MODE=tunnel`) the records become
proxied CNAMEs to `<tunnel-id>.cfargotunnel.com`; existing A records are
replaced by proxied CNAMEs (delete old A, create CNAME, since Cloudflare no
longer allows in-place A → CNAME type changes via the API). Origin TLS uses a
local CA generated by the installer (`/etc/drahost/tls`, trusted system-wide)
because no inbound port is available for Let's Encrypt. `cloudflared` runs
outbound to Cloudflare. See
[docs/cloudflare.md](docs/cloudflare.md).

### Cloudflare Tunnel mode
Tunnel mode is opt-in and direct mode remains the default:

```bash
sudo -E bash /tmp/drahost-install.sh --tunnel
sudo -E bash /tmp/drahost-install.sh --resume --tunnel   # migrate an existing direct state
```

- DNS A records are replaced by proxied CNAMEs targeting
  `<tunnel-id>.cfargotunnel.com`; Wings daemon port moves from `8080` to
  `8443` (accepted Cloudflare HTTPS ports: `2053`, `2083`, `2087`, `2096`,
  `8443`) and the existing Panel node is updated on resume.
- `CF_TUNNEL_TOKEN` is entered hidden (or via env), validated locally as
  base64 JSON, and persisted only in mode-0600 files
  (`/etc/drahost/secrets.env` and `/etc/drahost/cloudflared.env`) because
  `cloudflared` needs it at boot. `CF_API_TOKEN` is still never persisted.
- Create the tunnel and its **Public Hostnames** in the Zero Trust dashboard
  before running: panel host → `https://127.0.0.1:443`, node host →
  `https://127.0.0.1:8443`. The SSL stage waits for both public endpoints and
  stops with exact instructions if a hostname is missing.
- Firewall rules omit inbound `80/443` and the daemon port in tunnel mode.
  SFTP and game allocation ports remain direct inbound services and still
  require provider NAT/port forwarding; outbound-only bots (for example
  WhatsApp bots) work without them.
- Switching back with `--ingress=direct` archives the local-CA certificates
  before Certbot runs and returns the daemon port to `8080`.

### The DraHost theme repository is a static HTML prototype
`senaops/drahost-panel` currently contains a single static `index.html` demo
with mock data and a cron updater script — **it is not a Pterodactyl Blade
theme** and cannot replace the Panel UI. The installer:

- keeps the original checkout untouched at `/opt/drahost-theme`;
- classifies what the repository actually contains (`static`, `blade`,
  `unknown`, `empty`);
- for `static`, deploys a patched copy as a clearly labelled preview at
  `https://<panel-domain>/drahost-preview/` and leaves the real Panel at `/`;
- never installs the repository's own update cron job;
- supports `THEME_MODE=skip|preview|auto` and `--update --theme` with backup
  and rollback.

If the repository changes to a Blade theme or unknown structure, it is **not**
auto-applied; the installer reports the actual state.

### Egg source
The default source `https://autoresbot.com/download/egg-pterodactyl-panel` is
checked and sniffed at install time. At the time of writing it does **not**
return a downloadable egg JSON (it serves an HTML page whose download link
redirects to blog content). The installer validates whatever it gets, tries
ranked candidate links, and **never invents eggs or claims success**:

- if the source is unavailable during an implicit install, the egg stage is
  reported as **INCOMPLETE** (not marked done, so `--resume` retries it) and the
  rest of the installation continues;
- if you pass an explicit `--egg-file=<path>` or `--egg-url=<url>` and it
  fails, the installer aborts with the real error;
- imports are performed with Pterodactyl's own `EggImporterService` /
  `EggUpdateImporterService` through `lib/panel-helper.php`, then **confirmed
  through the Panel Application API** before success is reported;
- existing nests/eggs are detected and reused/updated rather than duplicated.

To supply a real egg JSON:

```bash
sudo bash /opt/drahost-installer/install.sh --resume --egg-file=/root/my-egg.json
```

### Existing installations are protected
- An existing **Panel** not created by DraHost in `/var/www/pterodactyl` is
  never overwritten: the installer refuses and tells you to move/back it up.
- An existing **Wings** binary/config/unit not managed by DraHost requires a
  typed `REPLACE-WINGS` confirmation (or `DRAHOST_REPLACE_WINGS=1`).
- Existing firewalls are **never reset or removed**: when UFW/firewalld is
  already active, rules are only added (SSH first). If no firewall is active,
  the installer asks whether to enable UFW (`ENABLE_UFW=ask|yes|no`).
- No backup, Panel data, database dump or configuration is ever deleted
  automatically.

### Updates and restores are opt-in and reversible
- `--update --panel` only moves within the **1.x** series, requires a typed
  `UPDATE` confirmation, creates a backup, uses maintenance mode, stages the
  new release, runs migrations, verifies health and rolls back files **and**
  database on failure. Pterodactyl 2.x is refused, never silently migrated.
- `--restore <dir>` requires a typed `RESTORE` confirmation (or
  `DRAHOST_RESTORE_CONFIRM=RESTORE`), creates a mandatory pre-restore backup,
  and automatically rolls back to that backup if the restore fails.
- `--resume` continues an interrupted installation, skipping stages recorded as
  done in `/etc/drahost/state.env`. Re-running without `--resume` when completed
  state exists is refused.

---

## Usage

```text
sudo bash install.sh [options]
```

| Option | Description |
|--------|-------------|
| `--dry-run` | Validate inputs and print every action without changing the system |
| `--resume` | Continue an interrupted installation (completed stages are skipped) |
| `--noninteractive` | Never prompt; requires values via env/config and `--yes` |
| `-y`, `--yes` | Auto-confirm the plan prompt (never destructive confirmations) |
| `--panel-subdomain=NAME` | Panel subdomain label |
| `--node-subdomain=NAME` | Node subdomain label |
| `--tunnel` | Use Cloudflare Tunnel ingress (equivalent to `--ingress=tunnel`) |
| `--ingress=direct\|tunnel` | Select ingress mode (default `direct`) |
| `--egg-file=PATH` | Import egg JSON from a local file |
| `--egg-url=URL` | Override the remote egg source URL for this run |
| `--keep-temp` | Keep the private temp dir (contains secrets, mode 700) for debugging |
| `--debug` | Verbose debug logging |
| `--no-color` | Disable ANSI colours |
| `--verify` | Run all health checks and write a verification report |
| `--backup [--label=TEXT]` | Create a backup under `/var/backups/drahost` and print its path |
| `--restore <dir>` | Restore a backup (typed `RESTORE` confirmation; safety backup first) |
| `--update [opts]` | `--check`, `--self`, `--theme`, `--eggs`, `--panel[=1.x.y]`, `--all` |
| `--config` | Show configuration (and edit safe fields before installation) |
| `--version` | Print installer version |
| `-h`, `--help` | Show help |

### Key environment variables

| Variable | Purpose |
|----------|---------|
| `CF_API_TOKEN` | Cloudflare API token (Zone:Read + DNS:Edit). Hidden prompt by default; never written to disk or logs |
| `CF_TUNNEL_TOKEN` | Cloudflare Tunnel connector token (tunnel mode only). Hidden prompt by default; persisted only in mode-0600 `/etc/drahost/secrets.env` and `/etc/drahost/cloudflared.env` |
| `INGRESS_MODE` | `direct` (default) or `tunnel` (same as `--ingress`) |
| `PANEL_SUBDOMAIN`, `NODE_SUBDOMAIN` | Subdomain labels for non-interactive runs |
| `ADMIN_EMAIL`, `ADMIN_USERNAME`, `ADMIN_PASSWORD` | Panel administrator. The password is not stored by the installer |
| `PUBLIC_IPV4` | Override auto-detected public IPv4 |
| `NODE_MEMORY_MB`, `NODE_DISK_MB`, `NODE_ALLOC_RANGE_START`, `NODE_ALLOC_RANGE_END` | Node capacity and allocation range |
| `EGG_FILE`, `DRAHOST_EGG_URL` | Egg overrides (same as `--egg-file` / `--egg-url`) |
| `THEME_MODE` | `auto` (default), `preview`, `skip` |
| `ENABLE_UFW` | `ask` (default), `yes`, `no` |
| `CF_PROXIED_PANEL`, `CF_PROXIED_NODE` | `false` (default) = DNS-only |
| `DRAHOST_NONINTERACTIVE=1`, `DRAHOST_YES=1` | Unattended mode. Every required value must come from env/config |
| `DRAHOST_RESTORE_CONFIRM=RESTORE`, `DRAHOST_UPDATE_CONFIRM=UPDATE` | Non-interactive confirmation tokens |
| `DRAHOST_REPLACE_WINGS=1` | Approve replacing an unmanaged existing Wings installation |
| `DRAHOST_SKIP_OS_CHECK=1` | Bypass the Ubuntu version check (testing only) |
| `DRAHOST_DRY_RUN=1` | Same as `--dry-run` |

Non-interactive install example:

```bash
sudo env \
  PANEL_SUBDOMAIN=panel NODE_SUBDOMAIN=node \
  ADMIN_EMAIL=you@example.com ADMIN_USERNAME=admin ADMIN_PASSWORD='…' \
  CF_API_TOKEN='…' \
  DRAHOST_NONINTERACTIVE=1 DRAHOST_YES=1 \
  bash /opt/drahost-installer/install.sh
```

If the egg source is unavailable and `--egg-file` is not given, the egg stage
stays incomplete and can be retried with `--resume --egg-file=…` later.

### Exit codes

| Code | Meaning |
|------|---------|
| 0 | Success |
| 1 | Unexpected failure caught by the ERR trap (see log for stage/line) |
| 2 | Usage / configuration / confirmation error |
| 3 | Unsupported system or protected existing installation |
| 4 | Requirements, database or Panel installation failure |
| 5 | Cloudflare validation/DNS failure or theme download failure |
| 6 | Egg validation/import failure |
| 7 | Wings download/installation failure |
| 8 | SSL / Certbot / Nginx failure |
| 9 | Firewall failure or installer lock held by another instance |
| 10 | Backup/restore failure (including automatic rollback notices) |
| 11 | Verification failed |
| 130 / 143 | Interrupted (SIGINT / SIGTERM) |

See [docs/troubleshooting.md](docs/troubleshooting.md) for details.

---

## Files created

| Path | Content |
|------|---------|
| `/etc/drahost/config.env` | Non-secret configuration (mode 600, dir 700) |
| `/etc/drahost/secrets.env` | DB password, Panel API key, tunnel token, etc. (mode 600) |
| `/etc/drahost/cloudflared.env` | `TUNNEL_TOKEN=...` for the cloudflared unit (mode 600, tunnel mode only) |
| `/etc/drahost/tls/` | Local origin CA key/certificate (mode 700, tunnel mode only) |
| `/usr/local/bin/cloudflared`, `/etc/systemd/system/cloudflared.service` | Pinned cloudflared binary and unit (tunnel mode only) |
| `/etc/drahost/state.env` | Resume state (mode 600) |
| `/var/log/drahost-installer/` | Installer logs (`latest.log` symlink), secrets redacted |
| `/var/backups/drahost/<type>-<timestamp>/` | Backups including `manifest.txt`, database dump, Panel files, `.env`, Wing config, installer config, egg export, theme preview |
| `/var/www/pterodactyl` | Pterodactyl Panel |
| `/var/www/drahost-theme` | Deployed static theme preview (if applicable) |
| `/opt/drahost-theme` | Original theme checkout |
| `/etc/pterodactyl/config.yml` | Wings configuration (mode 600) |
| `/usr/local/bin/wings` | Wings binary |
| `/opt/drahost-installer` | Installer copy used by the bootstrap |

The repository's `.gitignore` excludes `.env*`, `secrets/`, `backups/`,
`*.log`, local config overrides and temporary files.

---

## Backups, restore and updates

```bash
# Create a backup
sudo bash /opt/drahost-installer/install.sh --backup --label before-changes

# Restore (asks you to type RESTORE; safety backup made first)
sudo bash /opt/drahost-installer/install.sh --restore /var/backups/drahost/restore-...

# Check for installer / Panel 1.x updates (read-only)
sudo bash /opt/drahost-installer/install.sh --update --check

# Update the static theme preview (backup + rollback on failure)
sudo bash /opt/drahost-installer/install.sh --update --theme

# Re-fetch and update changed eggs (old exports backed up under /var/backups/drahost/eggs)
sudo bash /opt/drahost-installer/install.sh --update --eggs

# Opt-in Panel 1.x update (typed UPDATE confirmation, backup, rollback on failure)
sudo bash /opt/drahost-installer/install.sh --update --panel
```

Restore overwrites the Panel database, Panel files, Wings config and installer
config. A pre-restore backup is always taken first, and a failed restore is
automatically rolled back to it.

---

## Documentation

- [docs/installation.md](docs/installation.md) — step-by-step installation, non-interactive use, resume, backups, updates
- [docs/requirements.md](docs/requirements.md) — OS, hardware, network, DNS, versions and checksums
- [docs/cloudflare.md](docs/cloudflare.md) — token setup, direct vs tunnel records, Zero Trust public hostnames, conflict handling
- [docs/troubleshooting.md](docs/troubleshooting.md) — failure modes, logs, exit codes, recovery
- [docs/development.md](docs/development.md) — project layout, tests, mocks, helper commands, release process

---

## Testing status (honest summary)

- **Executed on the development host (Ubuntu 26.04, aarch64):**
  - `bash -n` on every script, `php -l` on `lib/panel-helper.php`, Python
    syntax checks, ShellCheck (0 errors; remaining warnings are cross-file
    global usage, SC2034).
  - Unit tests: `tests/test-system.sh`, `tests/test-domain.sh`,
    `tests/test-cloudflare.sh`, `tests/test-eggs.sh`, `tests/test-tunnel.sh`,
    `tests/test-installer.sh` (112 tests total).
  - Simulated with mocks: Cloudflare API, Panel Application API, download
    pages, HTTP responses and failure injection through
    `tests/mocks/mock_server.py`.
  - Real `lib/panel-helper.php validate-egg` against JSON fixtures using the
    local PHP CLI.
- **Not executed here (requires a real Ubuntu 22.04/24.04 VM and is outside
  this development host's rules):** actual Pterodactyl Panel installation,
  Docker/Wings execution, Nginx/Certbot issuance, cloudflared execution,
  systemd services, real Cloudflare API calls. These paths are implemented
  against the official Pterodactyl v1.15.3 / Wings v1.13.6 code and documented
  APIs but were not end-to-end executed in this environment.

See [docs/development.md](docs/development.md) for details and how to run the
suite.

---

## License

MIT — see [LICENSE](LICENSE). Copyright (c) 2026 senaops.
