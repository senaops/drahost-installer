# Changelog

All notable changes to DraHost Installer are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and this project adheres to [Semantic Versioning](https://semver.org/).

## [1.1.0] - 2026-12-30

### Added

- **Cloudflare Tunnel ingress mode** (`--tunnel`, `--ingress=direct|tunnel` or
  `INGRESS_MODE=tunnel`). Direct mode remains the default and is unchanged for
  compatible deployments. Tunnel mode is aimed at servers behind provider NAT
  where inbound ports 80/443/8080 cannot be opened.
  - Separate persistent tunnel credential `CF_TUNNEL_TOKEN` (hidden prompt or
    env). It is validated/decoded, registered for redaction, persisted only in
    `/etc/drahost/secrets.env` (mode 600) and the cloudflared EnvironmentFile
    `/etc/drahost/cloudflared.env` (mode 600); the non-secret `CF_TUNNEL_ID` is
    stored in `config.env`. `CF_API_TOKEN` is still never persisted.
  - DNS becomes proxied CNAMEs to `<tunnel-id>.cfargotunnel.com`. Existing A
    records for the panel/node hostnames are replaced (DELETE old A + POST
    proxied CNAME, because Cloudflare removed in-place A→CNAME type changes
    from the API on 2026-06-30); unrelated CNAME/AAAA conflicts still require
    explicit per-record approval. Existing
    tunnel CNAMEs are retargeted idempotently. Because Cloudflare flattens
    proxied CNAMEs to edge A/AAAA records, public propagation waits until both
    hostnames resolve to Cloudflare edge IPs (`CF_EDGE_IPV4_CIDRS`, default
    timeout `TUNNEL_DNS_PROPAGATION_TIMEOUT=420`) and rejects stale origin IPs.
  - Wings daemon port defaults to `8443` in tunnel mode (Cloudflare HTTPS
    ports 2053/2083/2087/2096/8443 are accepted; `8443` is migrated back to
    `8080` when switching to direct mode). The existing Panel node is updated
    through the API on resume, and Wings config is regenerated.
  - Origin TLS uses a generated local CA (`/etc/drahost/tls`, 10 years) added
    to the system trust store, with 10-year per-domain certificates (SANs:
    domain, `localhost`, `127.0.0.1`) written to the standard
    `/etc/letsencrypt/live/<domain>/{fullchain,privkey}.pem` paths. No Certbot
    issuance or inbound port 80 is needed. Switching back to direct archives
    the local-CA lineage before Certbot runs; migrating direct → tunnel archives
    any existing Let's Encrypt lineage and renewal config as
    `*.pre-tunnel.<timestamp>`.
  - cloudflared `2026.12.2` (amd64/arm64 pinned SHA-256) installed to
    `/usr/local/bin/cloudflared` with a `Type=simple` systemd unit using
    `EnvironmentFile`, restart-on-failure, and start/active verification.
  - SSL stage verifies the public Panel and Wings endpoints through
    Cloudflare Tunnel before marking TLS complete, with explicit Zero Trust
    dashboard instructions when public hostnames are missing.
  - Firewall required ports omit 80/443 and the daemon port in tunnel mode
    (only SSH, SFTP and allocation rules remain) and pre-SSL port opening is
    skipped. Verification, reports and the final summary are tunnel-aware.
  - `install.sh --tunnel` / `--ingress=MODE`; `ingress_prepare` migrates a
    resumable installation between modes, persists the mode/port and unmarks
    `dns`, `node`, `ssl`, `firewall` and `verify` for rerun.
- New module `modules/tunnel.sh`, template
  `assets/templates/cloudflared.service.tpl`, and `tests/test-tunnel.sh`
  covering token parsing/persistence (including env override precedence),
  ingress migration, local CA/certificate generation/archiving, cloudflared
  env/unit, tunnel firewall/verify/summary helpers and edge-IP propagation.
- Tunnel CNAME planning/applying tests in `tests/test-cloudflare.sh`.

### Fixed

- Backup/restore helpers detect origin certificates through `cert_exists_for`
  instead of hardcoding the Let's Encrypt live directory.

## [1.0.3] - 2026-12-30

### Fixed

- Stop bogus repeated `[FAIL] Installation failed` blocks during template
  rendering (seen at the SSL stage as `Stopped at line 353 (sort -u; exit 1)`
  with a stale `Last error`). `render_template()` piped through `grep` under
  `set -o pipefail`; lines without `__PLACEHOLDER__` tokens made `grep` exit 1,
  firing the inherited ERR trap inside the command-substitution subshell.
  Rendering is now pure Bash, and `on_err()` exits subshells quietly so only
  the main shell prints a failure report.
- Retry the local theme preview verification briefly after `nginx` reload so a
  reload race does not produce a false `theme preview check failed` warning.

## [1.0.2] - 2026-12-30

### Fixed

- Panel installation no longer fails at `php artisan key:generate` with
  `No application encryption key has been specified`. Pterodactyl's
  `SettingsServiceProvider` resolves the `Encrypter` at boot when
  `APP_ENVIRONMENT_ONLY=false`, so it crashed while `APP_KEY` was still empty.
  The installer now generates a valid Laravel `base64:` key (32 random bytes)
  before writing `.env`, keeps an existing key on resume, repairs an existing
  `.env` with an empty key, and refuses to overwrite an unexpected non-base64
  key. Covered by a regression test that runs without PHP/artisan.

## [1.0.1] - 2026-12-30

### Fixed

- PHP extension verification now compares extension names case-insensitively.
  `php -m` prints the built-in `PDO` extension in upper case, while the check
  compared it against a lower-cased module list, falsely reporting `PDO` as
  missing after PHP 8.3 had installed successfully and aborting the
  requirements stage. The shared helper is used by both the requirements
  module and the pipeline check, with a regression test.

## [1.0.0] - 2026-12-30

Initial public release.

### Added

- One-command installer for fresh Ubuntu 22.04 / 24.04 servers with a
  self-bootstrapping entry point (`install.sh`), branded terminal UI and a
  13-stage resumable pipeline.
- Fixed base domain `svk.my.id`; interactive prompts only for the panel and node
  subdomains (validated, non-empty, distinct) plus admin credentials, IPv4,
  node capacity and Cloudflare token.
- Cloudflare DNS management: token verification, idempotent DNS-only
  (`proxied=false`) A records, conflict detection (CNAME/AAAA/multiple A),
  propagation checks and confirmation of the DNS plan before any change.
- Requirements stage: apt dependencies, PHP 8.3 + extensions, MariaDB, Redis,
  Nginx, signature-verified Composer, Certbot, official Docker repository and a
  Docker smoke test.
- Pterodactyl Panel v1.15.3 installation with pinned SHA-256 verification,
  generated `.env`, `artisan migrate --seed --force`, `pteroq` queue worker,
  scheduler cron and temporary HTTP vhost.
- DraHost theme repository inspection and honest static-preview deployment at
  `https://<panel-domain>/drahost-preview/` with backup, rollback and update
  support; never replaces the real Panel UI; never installs the repository's
  cron updater.
- Egg resolver: direct JSON, embedded JSON in HTML and ranked candidate link
  extraction with redirect/token handling, safe URL logging and clear
  diagnostics. Validation for PTDL_v1 / PTDL_v2 eggs (single or arrays) with
  standalone PHP helper. Import via Pterodactyl's own services through a
  bootstrapped Laravel helper, duplicate detection, per-egg update path, and
  confirmation through the Panel Application API before reporting success.
- Wings v1.13.6 installation (`amd64` / `arm64` pinned SHA-256), systemd unit,
  node/location/allocation creation through the Panel Application API with a
  least-privilege API key, generated `config.yml` (`scheme=https`,
  `behind_proxy=false`) and real Panel↔Wings communication verification.
- Let's Encrypt certificates for panel and node domains, final Nginx HTTPS
  configuration, deploy hook and renewal timer, automatic HTTP→HTTPS redirect
  checks.
- Firewall management for UFW and firewalld that only adds rules (80/443, Wings
  daemon 8080, SFTP 2022, configurable game allocation range TCP+UDP, existing
  SSH preserved). MariaDB/Redis are never opened; existing rules are never reset.
- Backup and restore: database, `.env`, Panel files, Wings config, installer
  configuration, egg exports and theme preview. Restore requires typed `RESTORE`,
  creates a mandatory pre-restore backup and auto-rolls back on failure.
- Update workflow: version check, self-update, theme update, egg update and
  opt-in Panel 1.x updates (typed `UPDATE`, pre-update backup, maintenance mode,
  staged install, migrations, health check, file + database rollback). Panel
  2.x and unsupported formats are refused.
- Robustness and security: `set -Eeuo pipefail`, ERR trap, installer lock,
  restrictive permissions (`/etc/drahost` 700/600, `.env` 640, secrets
  `secrets.env` 600), secret registry with log/terminal redaction, shredding of
  temporary secrets, no secrets in argv, no `eval` when parsing config, protected
  keys in config loader, strict foreign Panel/Wings guards.
- Test suite (`tests/test-system.sh`, `test-domain.sh`, `test-cloudflare.sh`,
  `test-eggs.sh`, `test-installer.sh`) with a stateful mock HTTP server
  (`tests/mocks/mock_server.py`) covering Cloudflare and Panel APIs, static
  download pages, redirects and failure injection.
- Documentation: README, installation, requirements, Cloudflare, troubleshooting
  and development guides.

### Known limitations

- The default egg source `https://autoresbot.com/download/egg-pterodactyl-panel`
  does not currently serve a downloadable egg JSON. The installer reports the
  egg stage as incomplete and supports `--egg-file` / `--egg-url` overrides.
- The `senaops/drahost-panel` repository is a static HTML prototype, not a
  Pterodactyl Blade theme; it is deployed only as a labelled preview.
- End-to-end validation on a real Ubuntu 22.04/24.04 server with live
  Cloudflare, Docker, Wings and Let's Encrypt was not performed in the
  development environment; the test suite uses mocks and unit tests. See
  `docs/development.md`.

[1.1.0]: https://github.com/senaops/drahost-installer/releases/tag/v1.1.0
[1.0.3]: https://github.com/senaops/drahost-installer/releases/tag/v1.0.3
[1.0.2]: https://github.com/senaops/drahost-installer/releases/tag/v1.0.2
[1.0.1]: https://github.com/senaops/drahost-installer/releases/tag/v1.0.1
[1.0.0]: https://github.com/senaops/drahost-installer/releases/tag/v1.0.0
