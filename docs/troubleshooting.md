# Troubleshooting

## First things to check

1. **The log file.** Every run writes to `/var/log/drahost-installer/` as
   `install-<UTC timestamp>-<pid>.log`; `latest.log` points to the newest one.
   Secrets are redacted before writing. The failure banner also prints the log
   path, the stage, the operation and (truncated) last error.
2. **Verification report.** After an install or `--verify`, read
   `/var/log/drahost-installer/latest-verify.txt` (symlink to
   `verify-report-<timestamp>.txt`). It lists every PASS/WARN/FAIL check.
3. **Configuration and state.** `/etc/drahost/config.env`, `state.env` and
   `secrets.env` (root only). `install.sh --config` prints the non-secret view.
4. **Re-run verification** without changing anything:

   ```bash
   sudo bash /opt/drahost-installer/install.sh --verify
   ```

5. **Resume** after fixing the cause:

   ```bash
   sudo bash /opt/drahost-installer/install.sh --resume
   ```

> The Cloudflare API token is never written to disk. If the DNS stage is not
> finished, `--resume` will ask for it again.

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Success |
| 1 | Unexpected failure caught by the ERR trap (see log for stage/line) |
| 2 | Usage error, invalid configuration value, refused prompt, or missing confirmation |
| 3 | Unsupported OS/system, or protected existing installation (foreign Panel, unapproved Wings) |
| 4 | Requirements, database, or Panel installation failure |
| 5 | Cloudflare validation/DNS/theme download failure |
| 6 | Egg validation/import failure |
| 7 | Wings download/installation failure |
| 8 | SSL / Certbot / Nginx failure |
| 9 | Firewall failure, or another installer instance holds the lock |
| 10 | Backup or restore failure (includes automatic rollback notices) |
| 11 | Final verification failed |
| 130 | Interrupted or cancelled by user (SIGINT) |
| 143 | Terminated (SIGTERM) |

## Common problems

### "This server does not meet the requirements" (exit 3)

The preflight output shows each check. Typical causes:

- OS is not Ubuntu 22.04 or 24.04 → reinstall a supported release.
- Architecture is not `x86_64`/`amd64` or `aarch64`/`arm64` → Wings has no
  binary for it.
- Less than 1 GiB RAM or 8 GiB free disk → resize the server or free space.
- systemd not running (some containers) → use a KVM/VM/bare-metal server.

`DRAHOST_SKIP_OS_CHECK=1` bypasses only the OS version check (testing only);
all other checks still apply.

### "Refusing to overwrite an existing Pterodactyl Panel" (exit 3)

`/var/www/pterodactyl` is not empty and `/etc/drahost/panel.managed` does not
point to it, so it is treated as a foreign installation. The installer will
never overwrite it. Options:

- Move or rename `/var/www/pterodactyl` after backing it up yourself, then
  re-run.
- If it is actually a previous DraHost installation, restore ownership marker
  from backup (`installer/config.env` backups do not contain the marker; the
  marker is written at `/etc/drahost/panel.managed` containing the Panel path).

### "Existing Wings installation detected" (exit 3)

Wings binary, config or unit exists without `/etc/drahost/wings.managed`.
Review the existing files. If you accept that Wings will be replaced (binary,
unit and `/etc/pterodactyl/config.yml`), re-run and type `REPLACE-WINGS`
exactly at the prompt, or set `DRAHOST_REPLACE_WINGS=1` before running.

### Cloudflare token rejected / DNS errors

See [cloudflare.md](cloudflare.md#6-common-cloudflare-errors). Quick checks:

```bash
# From the server, with the token in an env var (avoid shell history):
curl -sS -H "Authorization: Bearer $CF_API_TOKEN" \
  https://api.cloudflare.com/client/v4/user/tokens/verify | jq .
```

Required permissions: **Zone:Read** and **DNS:Edit**, scoped to `svk.my.id`.
If `--resume` asks for the token again, enter it; it is never stored.

### "conflicting DNS record left in place" / "did not propagate"

- Remove conflicting CNAME/AAAA records manually in the Cloudflare dashboard
  (or re-run and answer **y** to the specific deletion prompt — default is No).
- Multiple A records must be resolved manually.
- Check that `svk.my.id` uses Cloudflare nameservers and that the records are
  **DNS-only** (grey cloud).
- Check public DNS directly:

  ```bash
  dig +short @1.1.1.1 panel.svk.my.id A
  dig +short @8.8.8.8 node.svk.my.id A
  ```

Then `--resume` (the DNS stage is idempotent).

### Certbot / Let's Encrypt fails (exit 8)

- **DNS not pointing to this server** — fix DNS first (`--resume`).
- **Port 80 not reachable** — check your cloud provider firewall/security
  group and the host firewall. If UFW/firewalld was already active before the
  install, the installer adds 80/443 before Certbot; if you enabled a firewall
  afterwards yourself, allow 80/tcp and 443/tcp.
- **Cloudflare proxy enabled** — proxied records (orange cloud) for the node
  break the direct TLS/Wings path; use DNS-only for both as recommended.
- **Rate limits** — Let's Encrypt limits repeated issuance for the same domain
  (e.g. 5 duplicate certificates per week). Wait or use the staging/testing
  override if you set one manually; don't loop re-runs.
- **Clock skew** — ensure `timedatectl` shows a synced clock.
- Log details: run `certbot certificates` and `nginx -t`. Then `--resume`.
  Existing valid certificates are reused and not re-requested needlessly.

### Docker smoke test fails (exit 4)

The installer installs Docker and runs a `hello-world` container. Failure
usually means the host cannot run containers: OpenVZ/LXC without nested
virtualisation, missing kernel modules/overlayfs, or an incompatible kernel.
Chosen check:

```bash
docker run --rm hello-world
journalctl -u docker --no-pager | tail -50
```

Use a KVM/VM/bare-metal host or fix Docker, then `--resume`.

### Panel returns HTTP 500 after installation

- Check PHP-FPM: `systemctl status php8.3-fpm`, `/var/log/php8.3-fpm.log`.
- Check logs: `tail -n 100 /var/www/pterodactyl/storage/logs/laravel.log`.
- Permissions: `/var/www/pterodactyl/storage` and `bootstrap/cache` must be
  writable by `www-data`; `/var/www/pterodactyl/.env` is mode 640
  `root:www-data`.
- Nginx config: `nginx -t` and `/var/log/nginx/error.log`.
- Run `install.sh --verify` for a structured report.

### Panel is up but Wings is unreachable / node shows offline

- `systemctl status wings` and `journalctl -u wings -n 100 --no-pager`.
- Port 8080 must be open in your provider firewall and host firewall.
- The node FQDN must resolve directly to the server IPv4 (DNS-only, no proxy)
  and match the certificate.
- Verify from outside using the panel URL path, e.g.:

  ```bash
  curl -sS -o /dev/null -w '%{http_code}\n' https://node.svk.my.id:8080/api/system
  ```

  Expected without a token: `401` over valid TLS. A TLS error means DNS/firewall
  or certificate problems.
- `install.sh --verify` checks: Wings config SSL enabled, external HTTPS 401,
  and an authenticated Panel → Wings call via Pterodactyl's own daemon
  configuration.

### Firewall problems (exit 9)

- Existing rules are never reset. If a rule is missing, add it or re-run the
  firewall stage (`--resume` after unmarking `STATE_FIREWALL` from
  `/etc/drahost/state.env` or simply use `ufw allow` / `firewall-cmd`).
- UFW rule lines are listed in the log and in the verify report.
- MariaDB (3306) and Redis (6379) must never be exposed; verify warns/fails if
  UFW allows them.
- Docker-published ports can bypass UFW; the installer relies on Wings
  allocation bindings and does not flush Docker's iptables rules.

### Egg stage marked INCOMPLETE

The default source (`https://autoresbot.com/download/egg-pterodactyl-panel`)
does not currently deliver an egg JSON. The installer does not invent one and
leaves the stage unmarked so it can be retried. Provide an explicit egg:

```bash
sudo bash /opt/drahost-installer/install.sh --resume --egg-file=/root/egg.json
# or
sudo bash /opt/drahost-installer/install.sh --resume --egg-url=https://example.com/egg.json
```

Validate an egg JSON before importing using the helper (no Panel required):

```bash
php /opt/drahost-installer/lib/panel-helper.php validate-egg \
  --file=/root/egg.json --output=/tmp/egg-validation.json
cat /tmp/egg-validation.json
```

Common validation messages:

- `syntax error` / `Invalid JSON` — not valid JSON.
- `unsupported or missing meta.version` — must be `PTDL_v1` or `PTDL_v2`.
- `egg author must be a valid email address` — missing/invalid `author`.
- `PTDL_v1 egg must contain "image" or a non-empty "images" array.` / `PTDL_v2 egg must contain a non-empty "docker_images" object.`
- `egg config.files is not valid JSON` — `config.files` must be a JSON string.
- `Duplicate egg name ... inside the source file` — remove the duplicate.

Import failures are confirmed against the Panel API; if an error mentions
"could not be confirmed", check `/var/www/pterodactyl/storage/logs/laravel.log`
and that the Panel API key can list nests/eggs (`--verify` checks the API).

### Theme preview "unsupported" or missing

`/drahost-preview/` is only deployed when the theme repository contains a
static HTML prototype without `composer.json`. `blade`, `unknown` or `empty`
content is reported honestly and never applied over the Panel. To skip the
theme stage entirely set `THEME_MODE=skip` (on the initial run or in
`/etc/drahost/config.env`). Retry with `--update --theme` or `--resume`.

### Lock held (exit 9)

`/run/drahost-installer.lock` is held by another installer process. Check with
`ps aux | grep install.sh` / `fuser /run/drahost-installer.lock`. Do not delete
the lock while an installation is running.

### Update or restore failed

Both print a clear message about rollback:

- **Panel update:** migrations/health failure triggers automatic rollback of
  files and database from the pre-update backup. The pre-update backup is kept
  under `/var/backups/drahost/`. Logs show the failed step; fix the cause and
  retry. `2.x` and malformed target versions are refused before any change.
- **Restore:** failures automatically restore the pre-restore safety backup
  and exit 10. If even the rollback fails (rare), the message names the backup
  directory to restore manually.

### Need to debug with temporary files kept

`--keep-temp` preserves `$DRAHOST_TMP` (mode 700), which contains temporary
secrets such as the Cloudflare curl config and Panel API key file. Use it only
for debugging and remove the directory afterwards (`shred -u` the files).

## Recovery hints printed by the installer

The failure banner includes a stage-specific recovery hint:

- `dns`/`domain` → token permissions and existing DNS records, then `--resume`.
- `panel`/`requirements` → inspect log, fix package/service error, `--resume`.
  No data is deleted automatically.
- `node`/`wings`/`ssl` → DNS must resolve to this server and ports
  80/443/8080 must be reachable, then `--resume`.
- Other stages → review the log and re-run with `--resume`.
