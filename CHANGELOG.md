# Changelog

All notable changes to DraHost Installer are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and this project adheres to [Semantic Versioning](https://semver.org/).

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

[1.0.3]: https://github.com/senaops/drahost-installer/releases/tag/v1.0.3
[1.0.2]: https://github.com/senaops/drahost-installer/releases/tag/v1.0.2
[1.0.1]: https://github.com/senaops/drahost-installer/releases/tag/v1.0.1
[1.0.0]: https://github.com/senaops/drahost-installer/releases/tag/v1.0.0
