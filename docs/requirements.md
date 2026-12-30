# Requirements

## Supported operating systems

| OS | Status |
|----|--------|
| Ubuntu 22.04 LTS | Supported |
| Ubuntu 24.04 LTS | Supported |
| Any other OS / version | Refused during preflight (exit 3) |

`DRAHOST_SKIP_OS_CHECK=1` bypasses the OS check with a warning for testing
only. It is never recommended on a production server.

The host must boot with **systemd**; the installer manages Nginx, PHP-FPM,
MariaDB, Redis, the queue worker and Wings through systemd units.

## CPU architecture

| `uname -m` | Wings binary |
|------------|--------------|
| `x86_64` / `amd64` | `wings_linux_amd64` |
| `aarch64` / `arm64` | `wings_linux_arm64` |
| anything else | Refused during preflight |

## Hardware

| Resource | Hard minimum | Recommended |
|----------|--------------|-------------|
| RAM | 1 GiB to proceed (below → refused) | 2 GiB or more for Panel + Wings |
| Free disk on `/` | 8 GiB (below → refused) | 20 GiB or more (plus space for game servers) |
| CPU | 64-bit | 2 cores or more |

The preflight reports memory/disk values and warns below the recommended
thresholds. Node memory/disk allocations default to 80% of detected RAM/free
disk and are validated (memory 256–16777216 MiB, disk 512–16777216 MiB).

## Virtualisation

Docker must be able to run containers. The installer installs Docker from
Docker's official apt repository and runs a `hello-world` smoke test (timeout
180 s). The installation stops if the smoke test fails — this is common on
restricted OpenVZ/LXC containers or kernels without the required modules.
KVM/VMware/Hyper-V/bare metal are typical supported environments.

## Network requirements

Ingress can be **direct** (default) or **Cloudflare Tunnel** (`--tunnel`).
Direct mode needs inbound web/daemon ports; tunnel mode only needs outbound
connectivity to Cloudflare and a tunnel token plus Zero Trust public hostnames.
See [cloudflare.md](cloudflare.md) for tunnel setup.

### Inbound ports — direct mode

| Port / range | Protocol | Purpose |
|--------------|----------|---------|
| `22/tcp` (or your SSH port) | TCP | SSH — existing SSH rules are preserved and added first |
| `80/tcp` | TCP | ACME HTTP-01 challenge and HTTP → HTTPS redirect |
| `443/tcp` | TCP | Panel HTTPS (Nginx) |
| `8080/tcp` (`DAEMON_PORT`) | TCP | Wings daemon API (HTTPS with certificate) |
| `2022/tcp` (`WINGS_SFTP_PORT`) | TCP | Wings SFTP |
| `25565-25614/tcp` and `/udp` (`NODE_ALLOC_RANGE_START`/`END`) | TCP + UDP | Game server allocations (configurable) |

MariaDB (`3306`) and Redis (`6379`) are bound locally and are **never opened**
by the installer. Verify warns if UFW allows them.

The firewall stage behaviour:

- **UFW active:** adds missing allow rules only (SSH ports first, then
  `80/tcp`, `443/tcp`, daemon port, SFTP port and the allocation range). It
  never runs `ufw reset`, `ufw delete` or `ufw disable`.
- **firewalld active:** adds missing ports permanently and reloads. It never
  removes zones/services/rules.
- **No active firewall:** asks whether to enable UFW (`ENABLE_UFW=ask|yes|no`).
  If enabled, default incoming deny / outgoing allow is set **after** SSH ports
  are allowed.
- **Docker coexistence:** Docker inserts its own iptables rules; the installer
  only manages the host firewall (UFW/firewalld) and does not flush iptables.
  If you use UFW with Docker, remember that Docker-published ports can bypass
  UFW; Pterodactyl game servers rely on Wings allocation bindings.

During the SSL stage, if UFW or firewalld is already active, `80/tcp` and
`443/tcp` are allowed before Certbot runs so certificate validation can
succeed.

### Inbound ports — tunnel mode (`--tunnel`)

| Port / range | Protocol | Purpose |
|--------------|----------|---------|
| `22/tcp` (or your SSH port) | TCP | SSH — kept open |
| `2022/tcp` (`WINGS_SFTP_PORT`) | TCP | Wings SFTP (still direct inbound; requires provider NAT/port forwarding for external clients) |
| `25565-25614/tcp` and `/udp` | TCP + UDP | Game server allocations (still direct inbound; requires provider NAT/port forwarding for external clients) |

- `80/tcp`, `443/tcp` and the Wings daemon port are **not** required or opened
  by the firewall stage. Nginx still listens on `443` locally for the Panel
  origin (`https://127.0.0.1:443`), and Wings listens on `8443` by default
  (`https://127.0.0.1:8443`) behind the tunnel.
- `DAEMON_PORT` must be a Cloudflare-supported HTTPS port: `2053`, `2083`,
  `2087`, `2096` or `8443` (default `8443`). `8080` is HTTP-only on Cloudflare
  and is rejected; migrating from direct mode changes `8080` → `8443`.
- Certbot / Let's Encrypt is not used. A local origin CA is created under
  `/etc/drahost/tls` and trusted system-wide
  (`/usr/local/share/ca-certificates/drahost-local-ca.crt` +
  `update-ca-certificates`); per-domain 10-year origin certificates are
  written to `/etc/letsencrypt/live/<domain>/{fullchain,privkey}.pem`.
- The host firewall does not need inbound `80/443/8443`; the cloudflared
  service connects outbound only. Outbound-only game servers (e.g. WhatsApp
  bots) work without inbound allocations; players joining game ports or
  external SFTP clients still need provider port forwarding/NAT.

### Outbound

The server needs HTTPS access to:

- `github.com`, `objects.githubusercontent.com` (installer bootstrap, Panel,
  Wings, theme, egg source)
- `api.cloudflare.com`
- Cloudflare Tunnel endpoints when using `--tunnel`: `region1.v2.argotunnel.com`,
  `region2.v2.argotunnel.com` (TCP `7844`/UDP `7844` QUIC, plus HTTPS `443`)
  and `update.argotunnel.com` / Cloudflare downloads for the pinned
  `cloudflared` release (`github.com` release assets)
- `packagist.org`, `repo.packagist.org`, `getcomposer.org`
- Ubuntu apt mirrors and `ppa.launchpadcontent.net` (22.04 PHP PPA)
- `download.docker.com`
- `packages.redis.io` (falls back to the distribution package if the repo key
  cannot be fetched)
- `acme-v02.api.letsencrypt.org` and Let's Encrypt validation servers
- `raw.githubusercontent.com` (one-command bootstrap)
- `api.github.com` (update checks)
- The configured egg URL (`autoresbot.com` by default)

DNS resolution must work for public resolvers (`1.1.1.1`, `8.8.8.8` by default)
and locally.

## DNS and Cloudflare

- The base domain is **fixed to `svk.my.id`**. There is no option to change it.
- The zone `svk.my.id` must be active on Cloudflare and accessible by the API
  token.
- A Cloudflare API token with **Zone:Read** and **DNS:Edit** scoped to the
  `svk.my.id` zone is required. See [cloudflare.md](cloudflare.md).
- No conflicting `CNAME` or `AAAA` records may exist for the chosen panel/node
  hostnames unless you explicitly approve their removal during the DNS stage.
  Multiple `A` records for the same name also require explicit conflict
  approval.
- Direct mode creates **DNS-only** (`proxied=false`) A records. This is required
  for the node and recommended for the panel.
- Tunnel mode creates **proxied** (`proxied=true`) CNAMEs to
  `<tunnel-id>.cfargotunnel.com`. Existing A records for the same hostnames are
  replaced (delete old A, create proxied CNAME; Cloudflare no longer supports
  in-place API type changes); other CNAME/AAAA conflicts still require explicit
  approval. A separate tunnel connector token (`CF_TUNNEL_TOKEN`) from
  Zero Trust → Networks → Tunnels is required, and the tunnel's **Public
  Hostnames** must map the panel host to `https://127.0.0.1:443` and the node
  host to `https://127.0.0.1:8443` (or your chosen tunnel `DAEMON_PORT`).

## Software installed by the installer

| Component | Version / source | Notes |
|-----------|------------------|-------|
| Pterodactyl Panel | **v1.15.3** from `pterodactyl/panel` GitHub release | SHA-256 `0d15913f352ff66c050a81487c2c4cf9790a23dba12fd64cc9d3fec4ded68935` |
| Pterodactyl Wings | **v1.13.6** from `pterodactyl/wings` GitHub release | amd64 SHA-256 `ce89437f232227cb7a5939e37babbdf4ec320f4b78a096ba1805840579a27ef3`<br>arm64 SHA-256 `49f0c89345b4f4e5197e25f6e5a36e4564feae5a0b7859118c25d401de40432a` |
| PHP | **8.3** with CLI, FPM and packages `cli`, `common`, `fpm`, `mysql`, `mbstring`, `bcmath`, `xml`, `curl`, `gd`, `zip` | Ubuntu 24.04 distribution packages; Ubuntu 22.04 uses `ppa:ondrej/php`. Required extensions checked after install: `json`, `mbstring`, `openssl`, `PDO`, `pdo_mysql`, `posix`, `zip`, `gd`, `bcmath`, `xml`, `curl`, `tokenizer`, `dom` |
| Composer | Latest installer from `getcomposer.org` | Installer signature verified against `composer.github.io/installer.sig` |
| MariaDB | Distribution package | Database `panel`, user `pterodactyl@127.0.0.1` |
| Redis | Official `packages.redis.io` repository, distribution package fallback | Local only |
| Nginx | Distribution package | Site configs in `sites-available`/`sites-enabled` |
| Certbot | Distribution package with Nginx plugin | Let's Encrypt, webroot `/var/www/letsencrypt` (direct mode; bypassed in tunnel mode) |
| cloudflared | **2026.12.2** from GitHub release | Tunnel mode only. Installed to `/usr/local/bin/cloudflared`; amd64 SHA-256 `758796d8fdea3c095a6899865e50a7a80b99d12d63a6e0e881ac14dcb1da51c2`; arm64 SHA-256 `4dcab96c353485a9b7f3919c2762f2875560553469460c821a696b6f16e2d947` |
| Docker | Official `download.docker.com` apt repository (keyring `/etc/apt/keyrings/docker.gpg`) | Installs `docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin`, `docker-compose-plugin`; smoke test runs after installation |
| DraHost theme | `https://github.com/senaops/drahost-panel.git` (branch `main`) | Currently a static HTML prototype → preview only |
| Eggs | `https://autoresbot.com/download/egg-pterodactyl-panel` by default | Override with `--egg-file` / `--egg-url`; see below |

Base packages installed by the requirements stage: `software-properties-common`,
`curl`, `apt-transport-https`, `ca-certificates`, `gnupg`, `lsb-release`, `tar`,
`unzip`, `git`, `cron`, `ufw`, `python3`, `openssl`, `dnsutils`, `jq`.
Exact package lists live in `modules/requirements.sh`.

## Existing software

The installer can run on a server that already has Nginx, MariaDB, Redis,
Docker or Certbot installed:

- Existing Nginx sites are preserved; only DraHost site files
  (`drahost-panel`, `drahost-node` and `/etc/nginx/drahost-theme.d/*.conf`)
  are written.
- Existing Docker is reused.
- Existing Composer is reused.
- Existing MariaDB/Redis services are reused.

Protected resources:

- **Existing Panel** in `/var/www/pterodactyl` without a DraHost ownership
  marker (`/etc/drahost/panel.managed` containing that exact path) → refused.
- **Existing Wings** binary `/usr/local/bin/wings`, config
  `/etc/pterodactyl/config.yml` or `wings.service` not created by DraHost →
  requires typed `REPLACE-WINGS` (or `DRAHOST_REPLACE_WINGS=1`).
- **Existing firewall rules** are never reset.

## Ports and services summary

| Service | Unit | Listener |
|---------|------|----------|
| Nginx | `nginx.service` | `:80`, `:443` (direct); `:443` origin only (tunnel) |
| PHP-FPM | `php8.3-fpm.service` | Unix socket |
| MariaDB | `mariadb.service` | `127.0.0.1:3306` |
| Redis | `redis-server.service` | `127.0.0.1:6379` |
| Panel queue worker | `pteroq.service` | — |
| Wings | `wings.service` | `:8080` direct / `:8443` tunnel (daemon), `:2022` (SFTP), allocation ports |
| cloudflared | `cloudflared.service` | no inbound listener; outbound tunnel connector (tunnel mode only) |

## Version pinning rationale

- Panel **v1.15.3** is the pinned stable 1.x release the installer is written
  and tested against. Updates beyond it are opt-in and restricted to the 1.x
  series (`--update --panel`). Pterodactyl 2.x is a different major release and
  is intentionally refused so a server is never silently migrated.
- Wings **v1.13.6** matches the Panel 1.x series and is verified against
  per-architecture SHA-256 digests.
- PHP **8.3** satisfies the Panel's minimum requirement while being available
  from both supported Ubuntu releases.

If you need to change a pin for a test environment, override `PANEL_VERSION`,
`PANEL_SHA256`, `WINGS_VERSION`, `WINGS_SHA256_AMD64`, `WINGS_SHA256_ARM64` and
`PHP_VERSION` in the environment or `/etc/drahost/config.env`. Verification
will still require matching digests.
