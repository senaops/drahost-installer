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
- Multiple A/CNAME records must be resolved manually. In tunnel mode a single
  existing A record is converted to a CNAME automatically, and an existing
  `*.cfargotunnel.com` CNAME is retargeted to the selected tunnel.
- Check that `svk.my.id` uses Cloudflare nameservers and that direct-mode
  records are **DNS-only** (grey cloud). Tunnel-mode CNAMEs must be **proxied**
  (orange cloud) and point to `<tunnel-id>.cfargotunnel.com`.
- Check public DNS directly:

  ```bash
  # direct mode
  dig +short @1.1.1.1 panel.svk.my.id A
  dig +short @8.8.8.8 node.svk.my.id A
  # tunnel mode: proxied CNAMEs are flattened to Cloudflare edge IPs;
  # `dig CNAME` is empty by design. Answers must NOT be the server's own IPv4.
  dig +short @1.1.1.1 panel.svk.my.id A
  dig +short @8.8.8.8 node.svk.my.id A
  ```

Then `--resume` (the DNS stage is idempotent).

### Cloudflare Tunnel mode issues

**First check the mode and service state:**

```bash
grep -E 'INGRESS_MODE|DAEMON_PORT|TLS_PROVIDER|CF_TUNNEL_ID' /etc/drahost/config.env
systemctl status cloudflared --no-pager
journalctl -u cloudflared -n 100 --no-pager
sudo bash /opt/drahost-installer/install.sh --verify
```

- **"Invalid CF_TUNNEL_TOKEN" / token prompt repeated** — the connector token
  must be the full base64 JSON token from Zero Trust → Networks → Tunnels →
  your tunnel → Install connector. Copy it from the `cloudflared service
  install` command (not the tunnel id or an API token). It is stored in
  mode-600 `/etc/drahost/secrets.env` and `/etc/drahost/cloudflared.env`; on
  `--resume` it is restored automatically. `CF_API_TOKEN` is still not stored
  and is asked for again if the DNS stage is unfinished.
- **SSL stage stops waiting for the public Panel / "public hostname not
  configured" (exit 8)** — create the missing **Public Hostname** in the Zero
  Trust dashboard on the tunnel:
  - panel host (e.g. `sena.svk.my.id`) → `https://127.0.0.1:443`
  - node host (e.g. `nodeku.svk.my.id`) → `https://127.0.0.1:8443` (or your
    configured tunnel `DAEMON_PORT`)

  Keep TLS verification enabled; the local origin CA is trusted system-wide.
  Then run `--resume`.
- **cloudflared exits immediately / inactive** — check
  `journalctl -u cloudflared`; typical causes are an expired/revoked tunnel
  token, no outbound access to Cloudflare (`region1.v2.argotunnel.com`,
  `region2.v2.argotunnel.com`, UDP/TCP `7844` and HTTPS `443`), or the tunnel
  was deleted in Zero Trust. Recreate/re-copy the token and run
  `--resume --tunnel` with the new token. On a very restrictive network, add
  `protocol: http2` to the tunnel configuration via the Zero Trust dashboard.
- **HTTP 502 from Cloudflare** — cloudflared is up but the origin is not
  reachable locally. Check `curl -k https://127.0.0.1/` (Panel via Nginx) and
  `curl -k https://127.0.0.1:8443/api/system` (expect `401` from Wings), plus
  `nginx -t`, `systemctl status wings nginx`. Ensure the public hostname's
  service URL uses `https://127.0.0.1:<port>` and that the origin certificate
  is valid (re-run `--resume` to reissue local-CA certs if deleted).
- **Certificate errors at the origin** — tunnel origin certificates are
  issued by the local CA `/etc/drahost/tls/ca.crt`, installed as
  `/usr/local/share/ca-certificates/drahost-local-ca.crt`. Check
  `update-ca-certificates` and that `/etc/letsencrypt/live/<domain>/fullchain.pem`
  chains to that CA. The origin certs include the domain, `localhost` and
  `127.0.0.1`.
- **Node unreachable in tunnel mode** — the daemon port defaults to `8443`
  (Cloudflare HTTPS ports: `2053`, `2083`, `2087`, `2096`, `8443`; `8080` is
  not supported for HTTPS). Verify the existing node was updated:
  `grep daemon_port /etc/pterodactyl/config.yml` (or Panel → Admin → Nodes),
  and that the Zero Trust public hostname points to
  `https://127.0.0.1:${DAEMON_PORT}`.
- **Checking public endpoints through the tunnel:**

  ```bash
  curl -sS -o /dev/null -w '%{http_code}\n' https://sena.svk.my.id
  curl -sS -o /dev/null -w '%{http_code}\n' https://nodeku.svk.my.id:8443/api/system
  ```

  Expected: `200` for the Panel, `401` for Wings (TLS valid, no token).
- **Tunnel DNS propagation timeout** — after converting an existing DNS-only A
  record, resolvers may keep returning the old server IPv4 until the record's
  TTL expires (auto TTL is up to 300 s). Confirm the record is a proxied CNAME
  in the Cloudflare dashboard and that `dig +short <host> A @1.1.1.1` returns
  Cloudflare edge IPs (for example `104.16.x.x`, `172.64.x.x`), wait a few
  minutes, then run `--resume`. The API token is asked again because it is
  never stored.
- **SFTP / game ports still unreachable** — Cloudflare Tunnel only proxies the
  HTTP/HTTPS hostnames in its public hostname rules. SFTP (`2022/tcp`) and
  allocation ports remain direct inbound services; if your provider NAT only
  forwards SSH, those ports cannot be reached externally. Outbound-only bot
  servers (e.g. WhatsApp bots) work through the tunnel/outbound network.
- **Switching back to direct mode** — run `--resume --ingress=direct` once
  inbound `80/443/8080` are reachable. The daemon port returns to `8080`,
  local-CA certificates are archived aside
  (`*.local-ca.<timestamp>` / renewal `.bak`), Certbot issues public
  certificates, and DNS is switched back to DNS-only A records. Conversely,
  migrating direct → tunnel archives any existing Let's Encrypt certificate
  lineage and renewal config as `*.pre-tunnel.<timestamp>` before issuing
  local-CA origin certificates.

### Certbot / Let's Encrypt fails (exit 8)

- **Provider NAT blocks inbound ports** — if the VPS is behind provider NAT
  and only SSH is forwarded, no host firewall change can make port 80
  reachable. Use Cloudflare Tunnel mode instead:
  `--resume --tunnel` after creating the tunnel token and public hostnames
  (see the tunnel section above). No Certbot or inbound port is needed.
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
- **Direct mode:** port `8080` must be open in your provider firewall and host
  firewall, and the node FQDN must resolve directly to the server IPv4
  (DNS-only, no proxy) and match the certificate.
- **Tunnel mode:** the node daemon port defaults to `8443` (accepted:
  `2053`, `2083`, `2087`, `2096`, `8443`). Check the Zero Trust public hostname
  points to `https://127.0.0.1:8443`, `cloudflared` is active, and the Panel
  node was updated to the tunnel port (`--resume --tunnel` updates it).
- Verify from outside, e.g.:

  ```bash
  # direct mode
  curl -sS -o /dev/null -w '%{http_code}\n' https://node.svk.my.id:8080/api/system
  # tunnel mode
  curl -sS -o /dev/null -w '%{http_code}\n' https://nodeku.svk.my.id:8443/api/system
  ```

  Expected without a token: `401` over valid TLS. A TLS error means DNS/firewall
  or certificate problems.
- `install.sh --verify` checks: Wings config SSL enabled, external HTTPS 401
  (through the tunnel in tunnel mode), and an authenticated Panel → Wings call
  via Pterodactyl's own daemon configuration.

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
- `node`/`wings`/`ssl` (direct mode) → DNS must resolve to this server and
  ports 80/443/8080 must be reachable, then `--resume`. If the provider blocks
  inbound web ports, switch to `--resume --tunnel` after configuring the tunnel
  token and public hostnames.
- `node`/`wings`/`ssl` (tunnel mode) → `cloudflared` must be active, the
  Zero Trust public hostnames must point at `https://127.0.0.1:443` and
  `https://127.0.0.1:${DAEMON_PORT}` (default `8443`), then `--resume`.
- Other stages → review the log and re-run with `--resume`.
