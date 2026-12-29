# Installation Guide

This guide walks through a complete DraHost Installer deployment on a fresh
Ubuntu 22.04 or 24.04 server for the fixed base domain `svk.my.id`.

## 1. Before you start

Prepare the following:

1. **A fresh server** running Ubuntu 22.04 LTS or 24.04 LTS (`x86_64` or
   `arm64`), accessible as `root` (or via `sudo -i`), with at least 2 GiB RAM
   and 20 GiB free disk recommended (1 GiB / 8 GiB is the hard minimum).
2. **Public IPv4 address** of the server. The installer detects it
   automatically; if detection fails you will be asked for it. You can override
   it with `PUBLIC_IPV4=203.0.113.10`.
3. **Cloudflare zone `svk.my.id`** active on Cloudflare, with an API token
   scoped to that zone and permissions **Zone:Read** + **DNS:Edit**. See
   [cloudflare.md](cloudflare.md).
4. **Ports** opened in your provider's firewall / security group: `22/tcp`
   (SSH), `80/tcp`, `443/tcp`, `8080/tcp` (Wings daemon), `2022/tcp` (SFTP) and
   your game allocation range (default `25565-25614` TCP+UDP). If the host
   itself runs UFW or firewalld, the installer adds rules without resetting it;
   cloud security groups must be adjusted by you.
5. **No existing Pterodactyl Panel** in `/var/www/pterodactyl`, unless it was
   created by DraHost Installer (detected through
   `/etc/drahost/panel.managed`). Existing foreign Panels are never overwritten.
   An existing unmanaged Wings installation requires a typed `REPLACE-WINGS`
   confirmation.
6. **An egg JSON file (optional but recommended).** The default remote egg
   source does not currently serve a valid egg (see step 5 below). If you have
   a Pterodactyl egg JSON (PTDL_v1 or PTDL_v2), keep it on the server and pass
   `--egg-file=/root/my-egg.json` or set `EGG_FILE`.

Check the system date and time (`timedatectl`) — TLS issuance fails with a
clock that is far off.

## 2. Run the installer

The canonical one-command invocation:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/senaops/drahost-installer/main/install.sh)
```

When started through process substitution, `install.sh` downloads the installer
tarball from GitHub into `/opt/drahost-installer` (keeping a previous copy at
`/opt/drahost-installer.prev`) and re-executes itself. If it cannot write to
`/opt`, it runs from a temporary directory instead.

You can also download the repository first:

```bash
git clone https://github.com/senaops/drahost-installer.git
cd drahost-installer
sudo bash install.sh
```

The installer must run as root. `--version` and `--help` work without root.

### Preview what will happen (recommended for first-time users)

```bash
sudo bash /opt/drahost-installer/install.sh --dry-run
```

Dry-run still validates the OS, asks for configuration (including the
Cloudflare token), checks the Cloudflare zone and prints the DNS plan, but does
not change DNS, packages, files or services.

## 3. Interactive prompts

You will be asked for only what cannot be derived:

| Prompt | Notes |
|--------|-------|
| Panel subdomain | A single DNS label (e.g. `panel`, `cp`, `game`). The full host becomes `<label>.svk.my.id`. Empty is not allowed. |
| Node subdomain | A single DNS label distinct from the panel subdomain. The node FQDN becomes `<label>.svk.my.id`. |
| Administrator email address | Used for the Panel admin account and as the Let's Encrypt contact when `CERTBOT_EMAIL` is not set. |
| Administrator username | Default `admin`, 3–32 chars `[A-Za-z0-9_.-]`. |
| Administrator password | Entered hidden twice, minimum 8 characters with upper, lower and a digit. **Not stored on disk.** |
| Public IPv4 address | Only asked when detection fails. |
| Memory for game servers (MiB) | Default 80% of installed RAM. |
| Disk for game servers (MiB) | Default 80% of free disk at install time. |
| Cloudflare API token | Entered hidden, verified immediately, **never written to disk or logs**. |
| DNS plan confirmation | Shows the planned A record changes (create/update/no-op/conflict). Default yes. |
| UFW prompt | Only shown when no firewall is currently active and `ENABLE_UFW=ask` (default). |

Before any system change, the DNS plan is shown. Existing conflicting records
(CNAME/AAAA for the same name) are never deleted automatically: the installer
asks a separate question (default **no**) during the DNS stage. `--yes` does
**not** approve DNS conflict deletion.

## 4. Stages and what to expect

1. **Preflight** — prints a system report (OS, kernel, CPU, RAM, disk, IPv4,
   virtualisation, Docker/Nginx/MariaDB presence, firewall status), checks
   compatibility and aborts before changing anything if unsupported.
2. **Configuration and Cloudflare validation** — collects the values above,
   validates the token (`GET /user/tokens/verify`), finds the zone and plans the
   DNS changes.
3. **Cloudflare DNS** — applies records (`proxied=false`, TTL `1` = auto) and
   waits until public resolvers return the server IPv4 (defaults: 1.1.1.1,
   8.8.8.8; up to 180 s).
4. **Dependencies and Docker** — apt packages, PHP 8.3, MariaDB, Redis, Nginx,
   Composer (installer signature verified), Certbot, Docker from Docker's
   official repository, then a `hello-world` smoke test to prove Docker works.
   On Ubuntu 22.04 PHP 8.3 comes from `ppa:ondrej/php`; on 24.04 it comes from
   the distribution.
5. **Database** — creates the `panel` database and a `pterodactyl` user bound to
   `127.0.0.1` with a random 48-hex-character password stored in
   `/etc/drahost/secrets.env` (mode 600).
6. **Panel** — downloads Pterodactyl v1.15.3 (`panel.tar.gz`), verifies the
   pinned SHA-256, extracts to `/var/www/pterodactyl`, installs Composer
   dependencies, writes `.env` (APP_URL `https://<panel-domain>`, Redis queue,
   file cache/session, secure cookies, telemetry off, random `HASHIDS_SALT`),
   generates `APP_KEY`, runs `php artisan migrate --seed --force`, installs the
   `pteroq` queue worker and `/etc/cron.d/pterodactyl`, creates the admin user
   and serves the Panel over a temporary HTTP-only Nginx vhost on port 80.
7. **Theme** — clones/updates `https://github.com/senaops/drahost-panel.git`
   into `/opt/drahost-theme` and classifies its contents. The repository is
   currently a static HTML prototype, so it is deployed as a labelled preview at
   `https://<panel-domain>/drahost-preview/` (never replacing the Panel at `/`).
   `THEME_MODE=skip` disables this. The repository's own cron updater is never
   installed.
8. **Eggs** — resolves the egg source (`EGG_SOURCE_URL` or `--egg-url`, or a
   local `--egg-file`), sniffs the content (JSON egg or HTML page), validates
   egg JSON, imports it into a nest (default `DraHost`) through Pterodactyl's
   own import services, then confirms every egg exists via the Panel
   Application API. If the default remote source is unavailable during an
   implicit install, this stage reports **INCOMPLETE** and continues; pass a
   valid `--egg-file` later with `--resume` (see step 5).
9. **Wings** — downloads Wings v1.13.6 (`wings_linux_amd64` or
   `wings_linux_arm64`), verifies the pinned SHA-256, installs
   `/usr/local/bin/wings` and the systemd unit (not started yet).
10. **Node** — creates the location (`DraHost Default Location`), the node
    (FQDN = node subdomain, `scheme=https`, `behind_proxy=false`, RAM/disk from
    the prompts) and the allocation range through the Panel Application API
    using a generated least-privilege API key (permissions limited to
    locations, nodes, allocations and nests/eggs read). It then writes
    `/etc/pterodactyl/config.yml` (mode 600) using the node's own YAML generator.
11. **SSL** — obtains Let's Encrypt certificates for both domains with Certbot
    (webroot `/var/www/letsencrypt`), installs the final HTTPS Nginx vhosts and
    deploy hook, starts Wings, verifies Wings' TLS endpoint on port 8080 and
    verifies Panel → Wings authentication through Pterodactyl's daemon
    configuration.
12. **Firewall** — adds rules only (see [requirements.md](requirements.md)).
13. **Verify** — writes `/var/log/drahost-installer/verify-report-*.txt`
    (also linked as `latest-verify.txt`) and fails the installation if required
    checks fail. A final summary is printed and the private temp directory
    (containing any temporary secrets) is shredded.

## 5. Handling the egg source limitation

At the time of writing `https://autoresbot.com/download/egg-pterodactyl-panel`
returns an HTML page whose download links lead to blog content rather than egg
JSON. The installer detects this and reports:

```text
[WARN] Stage 'Egg download, validation and import' finished with an incomplete step; it is NOT marked done so '--resume' can retry it.
```

No egg is invented and the stage is not marked done. After the install finishes,
provide a real egg JSON (Pterodactyl PTDL_v1 or PTDL_v2, single object or array)
and resume:

```bash
sudo bash /opt/drahost-installer/install.sh --resume --egg-file=/root/my-egg.json
```

or point `--egg-url` at a direct JSON URL. The resolver also understands HTML
pages that embed a JSON egg or link to a downloadable JSON (including
tokenised `process-download` redirects), and it logs only URLs with query
strings stripped.

## 6. After installation

The final summary lists:

- Panel URL: `https://<panel-domain>`
- Admin user and email (password is not stored)
- Wings endpoint: `<node-domain>:8080`, SFTP port `2022`
- Allocation range and public IPv4
- Theme preview URL (if deployed) with a reminder that it is a static demo
- Egg import status
- Config directory, log file and backup directory

Next steps:

1. Sign in at the Panel URL with the administrator credentials.
2. Create servers using the imported nest/eggs (or import an egg manually via
   the Panel if the egg stage was left incomplete).
3. Run a verification pass at any time:

   ```bash
   sudo bash /opt/drahost-installer/install.sh --verify
   ```

4. Take backups regularly:

   ```bash
   sudo bash /opt/drahost-installer/install.sh --backup --label weekly
   ```

## 7. Resuming an interrupted installation

Progress is stored in `/etc/drahost/state.env`. If a run fails or is
interrupted:

```bash
sudo bash /opt/drahost-installer/install.sh --resume
```

- Stages marked `done` are skipped.
- The current stage and all later stages run again.
- Any successful stage after `verify` clears the `verify` marker so
  verification runs again on resume.
- An egg stage that was left incomplete is retried (its state is not marked
  done).
- **The Cloudflare API token is never persisted.** If the DNS stage has not
  completed yet, `--resume` asks for the token again (or reads `CF_API_TOKEN`
  from the environment).
- If all stages are done, `--resume` prints an informational message; use
  `--verify` or `--update` instead.
- Running `install.sh` again *without* `--resume` when completed state exists is
  refused (exit 2) so a finished installation cannot be accidentally
  re-provisioned.

## 8. Non-interactive installations

Set `DRAHOST_NONINTERACTIVE=1` and `DRAHOST_YES=1`, and supply every value
through the environment or config file. Missing interactive input causes an
immediate exit with code 2 instead of hanging.

```bash
sudo env \
  PANEL_SUBDOMAIN=panel \
  NODE_SUBDOMAIN=node \
  ADMIN_EMAIL=admin@example.com \
  ADMIN_USERNAME=admin \
  ADMIN_PASSWORD='StrongPassw0rd!' \
  PUBLIC_IPV4=203.0.113.10 \
  NODE_MEMORY_MB=8192 \
  NODE_DISK_MB=80000 \
  CF_API_TOKEN='xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx' \
  EGG_FILE=/root/egg.json \
  ENABLE_UFW=yes \
  DRAHOST_NONINTERACTIVE=1 \
  DRAHOST_YES=1 \
  bash /opt/drahost-installer/install.sh
```

Notes:

- `DRAHOST_YES=1` only auto-confirms questions whose default is *yes* (the plan
  confirmation). It never confirms DNS conflict deletion.
- `ADMIN_PASSWORD` is read from the environment; the installer never writes it
  to disk. Do not leave it in shell history — use an env file or a secrets
  manager.
- `CF_API_TOKEN` is validated and used in-process only. It is never written to
  `config.env`, `secrets.env` or logs.
- If no firewall is active and `ENABLE_UFW` is not `yes`, UFW is not enabled in
  non-interactive mode.
- Destructive operations have their own confirmation tokens:
  `DRAHOST_UPDATE_CONFIRM=UPDATE` for Panel updates and
  `DRAHOST_RESTORE_CONFIRM=RESTORE` for restores.

## 9. Backups, restore and updates

### Backup

```bash
sudo bash /opt/drahost-installer/install.sh --backup --label manual
```

Backups are written to `/var/backups/drahost/<UTC timestamp>-<type>/` (for
example `20261230-120000-manual`) with mode 700. Contents (when present):

- `manifest.txt` (format, type, label, timestamp, host, installer version, file list)
- `database.sql` (mariadb-dump of the `panel` database)
- `panel-files.tar.gz` (Panel directory including `.env` and `storage`)
- `wings-config.yml` (Wings `config.yml`)
- `installer/` (`config.env`, `state.env`, `secrets.env`, mode 600)
- `eggs/*.json` (exported eggs from the managed nest, if any)
- `theme-preview.tar.gz` (deployed static preview, if any)

Backups are never uploaded anywhere and are never deleted automatically.

### Restore

```bash
sudo bash /opt/drahost-installer/install.sh --restore /var/backups/drahost/backup-20261230-120000
```

The restore:

1. validates the backup directory and manifest;
2. requires you to type `RESTORE` exactly (or
   `DRAHOST_RESTORE_CONFIRM=RESTORE` in non-interactive mode);
3. creates a mandatory pre-restore safety backup;
4. restores Panel files, database, Wings config, installer configuration and
   theme preview, then restarts services and checks the Panel health;
5. on any failure, automatically restores the pre-restore safety backup and
   exits non-zero (10).

### Update

```bash
# Read-only version check
sudo bash /opt/drahost-installer/install.sh --update --check

# Self-update (installer files only; requires a published release asset)
sudo bash /opt/drahost-installer/install.sh --update --self

# Theme preview update (backup + rollback on failure)
sudo bash /opt/drahost-installer/install.sh --update --theme

# Egg update (compares exports, updates changed eggs, keeps old exports)
sudo bash /opt/drahost-installer/install.sh --update --eggs

# Panel 1.x update (opt-in, typed UPDATE, backup, maintenance mode, rollback)
sudo bash /opt/drahost-installer/install.sh --update --panel
sudo bash /opt/drahost-installer/install.sh --update --panel=1.16.0

# All of theme + eggs + panel (each with its own confirmation where required)
sudo bash /opt/drahost-installer/install.sh --update --all
```

With no flags, `--update` runs theme + eggs. Panel updates are never silent:

- Only stable `1.x.y` versions are accepted. `2.x` is refused with an
  explanation; malformed versions are rejected before any network call or
  backup.
- A SHA-256 digest must be available from the GitHub release asset (or
  `PANEL_UPDATE_SHA256`); otherwise the update is refused.
- If the target is not newer than the installed version, nothing is changed.
- A pre-update backup is created before any mutation.
- Maintenance mode is enabled, the release is staged and `composer install`
  runs in the staged tree, then files are swapped, migrations run, caches are
  cleared and health is verified.
- On migration or health failure, files **and** database are rolled back to the
  pre-update state.
- `DRAHOST_UPDATE_CONFIRM=UPDATE` is required for non-interactive updates.

## 10. Removing or rebuilding

The installer has no automatic uninstall step and never deletes user data. To
rebuild a server, reinstall the OS (or manually stop/remove services and take a
backup first). If you only want to retry the installer on a half-configured
server, prefer `--resume` and check the log first.

See [troubleshooting.md](troubleshooting.md) for failure handling.
