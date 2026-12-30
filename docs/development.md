# Development Guide

## Project layout

```text
install.sh                     Entry point: bootstrap + CLI + pipeline + modes
VERSION                        Installer version (semver)
README.md, LICENSE, CHANGELOG.md
config/defaults.conf           Defaults and documentation of every setting
assets/banner.txt              Terminal banner
assets/templates/              Nginx, systemd, cron and deploy-hook templates
lib/
  core.sh                      UI, prompts, logging, redaction, run_logged, helpers
  config.sh                    No-eval config loader, config_set, secrets, state
  validate.sh                  Pure validators (subdomains, email, username, password, IPv4, port ranges)
  http.sh                      curl config-file wrapper, JSON helpers, verified downloads, DNS lookup
  panel_api.sh                 Panel Application API client (pagination, error parsing)
  panel-helper.php             Laravel-bootstrapped helper for Panel-internal operations
  env_writer.py                Writes Panel .env from .env.example without exposing values in argv
  json_helper.py               JSON get/len/keys/type/validate used by shell code
  egg_extract.py               Extracts embedded eggs / candidate links from HTML pages
modules/
  system.sh                    OS/arch/hardware/network/Docker detection, compatibility checks
  domain.sh                    Prompts for panel/node subdomains, validation, preview
  cloudflare.sh                Token validation, zone lookup, DNS plan/apply, propagation
  tunnel.sh                    Ingress mode selection/migration, tunnel token, local origin CA/certs, cloudflared install/service
  requirements.sh              apt packages, PHP 8.3, MariaDB, Redis, Nginx, Composer, Certbot, Docker
  database.sh                  MariaDB database/user provisioning and checks
  panel.sh                     Panel v1.15.3 install, .env, migrate/seed, admin, API key helpers
  theme.sh                     Theme classify/deploy preview/backup/rollback/update
  eggs.sh                      Egg resolve/validate/import/update/confirm
  wings.sh                     Wings v1.13.6 install, systemd unit, config generation/verification
  node.sh                      Location/node/allocations via Panel API, config.yml
  ssl.sh                       Certbot or tunnel local-CA origin TLS, final Nginx HTTPS vhosts, deploy hook, Wings start
  firewall.sh                  UFW/firewalld detection, add-only rules, verification
  backup.sh                    Backup create/list/restore with rollback
  verify.sh                    Post-install verification and report
  cleanup.sh                   Temp secret shredding, permission hardening, summary
  update.sh                    Version check, self/theme/eggs/panel updates
tests/
  lib.sh                       Minimal test harness + mock server helpers
  mocks/mock_server.py         Stateful Cloudflare + Panel API + static HTTP mock server
  fixtures/                    Egg JSON, HTML download pages, os-release samples
  test-system.sh               System detection/compatibility tests
  test-domain.sh               Subdomain/credential/network validators and prompts
  test-cloudflare.sh           DNS planning, idempotency, conflicts, propagation (mock API)
  test-eggs.sh                 Resolver, extraction, validation (real PHP), import stubs, updates
  test-tunnel.sh               Tunnel token, ingress migration, local CA/certs, cloudflared unit, tunnel firewall/DNS/verify helpers
  test-installer.sh            CLI, config safety, state, redaction, prompts, JSON/env helpers, updates, cleanup
docs/                          This documentation
```

## Coding conventions

- Bash 5 (`set -Eeuo pipefail` in `install.sh`), compatible with Ubuntu 22.04.
- Functions are `snake_case`, prefixed by module (`cloudflare_`, `panel_`,
  `eggs_`, ...). Private helpers start with `_`.
- Modules only define functions and constants at source time. Keep top-level
  code side-effect free (variables must have defaults because `set -u` is on).
- Never use `eval` or `source` on untrusted/file data. Config parsing is
  line-based in `config_file_load` with a protected-key list.
- **Prompts:** `ask_input` and `ask_secret` store the answer in the global
  `PROMPT_ANSWER` and never print it. Call them directly, never inside
  `$(...)`: `die` inside `_prompt_guard` must terminate the installer, not a
  subshell. Example:

  ```bash
  ask_input "Panel subdomain (${BASE_DOMAIN})" "$current" || true
  answer="${PROMPT_ANSWER:-}"
  ```

- Secrets must be registered with `register_secret` (or stored with
  `secret_set`, which registers them). Never pass secrets as command-line
  arguments. Credentials go into mode-0600 curl config files or environment
  files read by `env_writer.py`.
- Files containing secrets are written with `write_file_mode`/mode 600 and
  shredded with `shred_secret_file` or `cleanup_runtime`.
- ShellCheck must report no error-level findings. Remaining warnings are
  SC2034 (globals used across sourced files) and intentionally unused loop
  variables.

## Configuration safety

`config_file_load` parses `KEY=VALUE` without `eval`:

- keys must match `^[A-Z_][A-Z0-9_]*$`;
- protected shell/runtime variables (`PATH`, `IFS`, `BASH_ENV`, `LD_PRELOAD`,
  `DRAHOST_SECRETS`, `CONFIG_FILE`, ...) are ignored with a warning;
- values are literal; simple single-quoted values are unquoted once. Embedded
  single quotes or newlines are rejected by `_config_encode_value` and kept
  in memory only for `config_set`;
- `config_init` snapshots exported environment variables matching the config
  namespaces before loading defaults/file, then re-applies them so **explicit
  environment variables win over the config file**;
- files are written via a temp file + sort + rename, mode 600, directory 700.

## Installer helper (`lib/panel-helper.php`)

Pterodactyl's Application API is read-only for nests and eggs, so operations
that need Panel internals bootstrap Laravel (`bootstrap/app.php` +
`Kernel::bootstrap()`) and call Pterodactyl's own services:

| Command | Purpose |
|---------|---------|
| `validate-egg --file=F --output=O` | Standalone egg validation (no Laravel required); supports single egg or array, PTDL_v1/v2, duplicate-name checks |
| `ensure-user --email --username --password-stdin --output` | Create/find admin user, returns id/created |
| `ensure-api-key --user-id --memo --output` | Find existing or create least-privilege Application API key (mode 0600 JSON) |
| `import-egg --file --author --nest --output` | Create/reuse nest, import eggs with duplicate detection via `EggImporterService` |
| `update-egg --egg-id --file --output` | Update an existing egg via `EggUpdateImporterService` |
| `export-egg --egg-id --file --output` | Export one egg JSON via `EggExporterService` |
| `export-eggs --nest-name --dir --output` | Export all eggs of a nest (used by backups) |
| `node-yaml --node-id --yaml-output --output` | Generate Wings YAML using `Node::getYamlConfiguration()` |
| `verify-wings --node-id --output` | Real Panel → Wings authenticated call using `DaemonConfigurationRepository::getSystemInformation()` |

On the development host only `validate-egg` is exercised for real (PHP CLI
without Pterodactyl's vendor dependencies); the remaining commands require a
full Panel installation.

## Running tests

All tests run locally without root, without services and without network
access (except localhost mock servers).

```bash
cd drahost-installer
bash tests/test-system.sh
bash tests/test-domain.sh
bash tests/test-cloudflare.sh
bash tests/test-eggs.sh
bash tests/test-tunnel.sh
bash tests/test-installer.sh
```

Or run everything:

```bash
for t in tests/test-*.sh; do bash "$t" || exit 1; done
```

### Static checks

```bash
for f in install.sh lib/*.sh modules/*.sh tests/lib.sh tests/test-*.sh; do bash -n "$f" || exit 1; done
php -l lib/panel-helper.php
python3 -m py_compile lib/env_writer.py lib/json_helper.py lib/egg_extract.py tests/mocks/mock_server.py
shellcheck -x -S error install.sh lib/*.sh modules/*.sh tests/lib.sh tests/test-*.sh
shellcheck -x -S warning install.sh lib/*.sh modules/*.sh   # informational; SC2034 cross-file globals remain
```

The test harness (`tests/lib.sh`) provides:

- `test_init NAME` — temp dir, exported env defaults (`DRAHOST_NONINTERACTIVE=0`, ...), quiet `log_info`;
- `load_installer_libs` — sources defaults + libs + modules without `install.sh`;
- `source_installer` — sources `install.sh` with `DRAHOST_BOOTSTRAPPED=1` and `set +e`;
- `make_sandbox` — isolated config/log/backup/panel/wings/theme/nginx/ACME
  directories exported as `DRAHOST_*` variables, then `config_init`;
- assertions (`assert_eq`, `assert_contains`, `assert_cmd_fails`, ...),
  `skip_test`, `run_test` (runs each test in a subshell and stops any mock
  server on exit), `test_summary`;
- `start_mock_server CONFIG NAME` / `stop_mock_server` / `mock_state_get` /
  `mock_count_requests`.

### Mock HTTP server (`tests/mocks/mock_server.py`)

A self-contained Python `http.server` that supports:

- **Cloudflare v4:** `/user/tokens/verify`, `/zones`, `/zones/{id}/dns_records`
  (GET/POST/PUT/DELETE), token status (ok / 401 / 403 / inactive), forbidden
  paths, record state in `state.json`, request log in `requests.jsonl` (auth
  stored only as a SHA-256 prefix).
- **Panel Application API:** `/api/application/locations`,
  `/api/application/nodes`, `/api/application/nodes/{id}`,
  `/api/application/nodes/{id}/allocations` (204, port validation),
  `/api/application/nests`, `/api/application/nests/{id}/eggs`, with bearer auth
  and pagination (`max_per_page`).
- **Static routes:** exact paths or regex, `status`, `headers`, `body`,
  `body_file` (relative to the config file), redirects.
- **Failure injection:** `failures` list with method/path matching and `times`.

Configuration is a JSON file passed with `--config`; state goes to
`--state-dir`. The server writes its chosen port to `<state-dir>/port`.

## Simulated vs real tests

| Area | How it is verified |
|------|--------------------|
| OS/arch/memory/disk checks | Unit tests with fixture os-release data and overridden variables |
| Subdomain/email/password/memory validation, node settings | Pure unit tests |
| Cloudflare DNS plan/apply/conflict/propagation (direct A + tunnel CNAME) | Mock Cloudflare API (stateful) |
| Tunnel token parsing/persistence, ingress migration, local CA/origin certs, cloudflared env/unit, tunnel firewall/DNS/verify helpers | Unit tests with sandboxed paths and stubbed `dig`/commands |
| Egg resolver/extraction | Local mock HTTP server with real fixture files |
| Egg JSON validation (PTDL_v1/v2, arrays, invalid cases) | Real `php lib/panel-helper.php validate-egg` when `php` is available |
| Egg import/update flow | Stubbed `panel_helper_call`, `panel_helper` and `panel_api_call` (checks arguments, result parsing, backups, confirmation logic) |
| Config parsing, secrets, redaction, prompts, state, cleanup | Unit tests in isolated sandboxes |
| Update refusals / version selection / digest requirements | Stubbed `curl` shell function returning GitHub release JSON |
| `json_helper.py`, `env_writer.py` | Real Python execution against temporary files |
| **Actual Pterodactyl install, Laravel helper commands, Docker, Wings, Nginx/Certbot, cloudflared, systemd, real Cloudflare API** | **Not executed on the development host.** Code paths are written against the official Panel v1.15.3 / Wings v1.13.6 source and APIs. Validate on a disposable Ubuntu 22.04/24.04 VM before production use. |

### Development host rules

Do **not** run the full installer on the development host. It must not install
Pterodactyl or Docker, modify firewall rules or alter host services. Use
`--dry-run` only if needed for CLI checks, and rely on the test suite. The
suite itself never touches the network beyond localhost, never calls `apt`,
`systemctl`, `ufw`, `certbot` or `docker`, and never writes outside its
temporary directory.

## Adding a stage or module

1. Add `modules/<name>.sh` with a `<name>_stage` (or similar) function; keep
   top-level code limited to defaults.
2. Add the module to the source list in `install.sh` and to
   `load_installer_libs` in `tests/lib.sh`.
3. Add a pipeline function and a `run_stage id number "Title" function` call in
   `pipeline_run`; update `TOTAL_STAGES` if you add a stage.
4. Use `state_mark_done` (automatic via `run_stage`) for resume and set
   `STAGE_INCOMPLETE=1` when a stage finished without completing (so it is
   retried on `--resume`).
5. Handle dry-run with `dry_run_skip "..."` for every mutating step and make
   operations idempotent.
6. Add tests and document new settings in `config/defaults.conf` and README.

## Release process

1. Update `VERSION` and `CHANGELOG.md`.
2. Run the full test suite and static checks.
3. Commit locally and tag (`git tag v1.0.0`).
4. Publish **only after explicit authorization**: create
   `https://github.com/senaops/drahost-installer` (public) and push `main` and
   tags.
5. For `--update --self` to work, create a GitHub Release whose asset
   `drahost-installer.tar.gz` contains the installer files (with `VERSION` at
   the top level or in a single top-level directory) and has a GitHub-provided
   SHA-256 digest. The one-command bootstrap downloads
   `https://github.com/senaops/drahost-installer/archive/refs/heads/main.tar.gz`
   by default (`DRAHOST_BOOTSTRAP_REF` / `DRAHOST_BOOTSTRAP_URL` override it).

Publishing is intentionally not automated by the installer or test suite.
