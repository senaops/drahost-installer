# Cloudflare DNS and Tunnel Setup

DraHost Installer manages DNS records for the fixed base domain **`svk.my.id`**
through the Cloudflare API v4. It supports two ingress modes:

| Mode | When to use | DNS records | Certificates |
|------|-------------|-------------|--------------|
| **Direct** (default) | Inbound `80/443/8080` are reachable from the internet | DNS-only A records (`proxied=false`) | Let's Encrypt HTTP-01 |
| **Tunnel** (`--tunnel`) | Server is behind provider NAT / no inbound web ports | Proxied CNAMEs to `<tunnel-id>.cfargotunnel.com` | Local origin CA (cloudflared connects outbound) |

## 1. Create the API token

1. Sign in to the [Cloudflare dashboard](https://dash.cloudflare.com/).
2. Go to **My Profile → API Tokens → Create Token**.
3. Use **Create Custom Token** with these permissions:

   | Scope | Permission |
   |-------|------------|
   | Zone → Zone | **Read** |
   | Zone → DNS | **Edit** |

4. Under **Zone Resources**, select **Include → Specific zone → `svk.my.id`**.
5. Create the token and copy it once (it is not shown again).

The installer only calls:

- `GET /user/tokens/verify` — verify the token is active;
- `GET /zones?name=svk.my.id` — find the zone ID;
- `GET /zones/{zone_id}/dns_records?name=...&per_page=100` — list existing records for the exact hostnames;
- `POST /zones/{zone_id}/dns_records` — create an A or CNAME record;
- `PUT /zones/{zone_id}/dns_records/{id}` — update an existing A/CNAME record (same type, or proxied flag/content changes);
- `DELETE /zones/{zone_id}/dns_records/{id}` — remove an old A record being migrated to a proxied tunnel CNAME, or (only after explicit confirmation) a conflicting CNAME/AAAA record; followed by `POST` to create the replacement record when migrating A → CNAME.

No other zone or account-level endpoint is used. A token restricted to that
single zone with only these two permissions is sufficient. In particular, the
DNS API token cannot configure tunnel ingress rules — those are added in the
Zero Trust dashboard (see section 8).

## 2. How the tokens are handled

### Cloudflare API token (`CF_API_TOKEN`)

- Interactive runs prompt with hidden input (`ask_secret`): the token is not
  echoed and is registered with the redaction engine.
- `CF_API_TOKEN` (environment) is supported for unattended runs.
- The token is **never** written to `/etc/drahost/config.env`,
  `/etc/drahost/secrets.env`, backups, logs or the process argument list. It
  lives in memory as `CF_TOKEN` and in a temporary curl config file
  (`$DRAHOST_TMP/.../cloudflare.curl`, mode 600) that is shredded during cleanup.
- Log output redacts `Authorization: Bearer …`, `x-auth-token`, and
  `password=` patterns as a safety net.
- **The token is not persisted across runs.** If an installation is interrupted
  before the DNS stage completes and you later run `--resume`, you will be asked
  for the token again (or you must supply `CF_API_TOKEN`).
- The token is validated with `GET /user/tokens/verify` before any DNS call. A
  `401`/`403` or an inactive token aborts the run with exit code 5 (or 2 for
  configuration errors) and a hint to check permissions.

### Tunnel token (`CF_TUNNEL_TOKEN`, tunnel mode only)

- Create the tunnel in **Cloudflare Zero Trust → Networks → Tunnels**, choose
  the `cloudflared` connector, and copy the connector token from the install
  instructions. The token is a base64 JSON object containing the account tag,
  tunnel id and tunnel secret.
- Provide it through the hidden prompt or `CF_TUNNEL_TOKEN` in the environment.
  The installer decodes it (without logging it), stores the non-secret tunnel
  id as `CF_TUNNEL_ID` in `/etc/drahost/config.env`, and stores the token only
  in:
  - `/etc/drahost/secrets.env` (mode 600), and
  - `/etc/drahost/cloudflared.env` (mode 600), read by the systemd unit as
    `TUNNEL_TOKEN=...`.
- The token is registered with the redaction engine and is never printed in
  logs, summaries or argv. Unlike `CF_API_TOKEN`, cloudflared needs it at boot,
  so it is a persistent secret.
- Supplying a token with invalid characters, invalid base64, missing fields or
  an empty value fails with exit code 2 before any secret is persisted.

## 3. DNS records created — direct mode

| Hostname | Type | Content | Proxied | TTL |
|----------|------|---------|---------|-----|
| `<panel-subdomain>.svk.my.id` | A | server public IPv4 | `false` | `1` (auto) |
| `<node-subdomain>.svk.my.id` | A | server public IPv4 | `false` | `1` (auto) |

Defaults are controlled by:

- `CF_PROXIED_PANEL=false`
- `CF_PROXIED_NODE=false`
- `CF_TTL=1`

### Why DNS-only for the node (and recommended for the panel)

Pterodactyl Wings exposes its own HTTPS API on port `8080` with a TLS
certificate issued for the node hostname, plus SFTP on `2022` and direct game
server allocation ports. Cloudflare's HTTP proxy:

- does not proxy arbitrary non-HTTP ports such as game ports or SFTP;
- terminates TLS at the edge with a Cloudflare certificate, which breaks the
  Panel's direct certificate-validated connection to Wings
  (`https://<node>:8080`) and the Wings API authentication flow;
- can interfere with WebSocket traffic used by the console.

Setting `CF_PROXIED_NODE=true` is therefore unsupported for a standard direct
installation. `CF_PROXIED_PANEL=true` can work for the Panel web UI (with
Cloudflare SSL mode **Full (strict)** and port 443), but DNS-only is the
default and the recommended configuration for both records, as it keeps
certificate issuance, renewals and node communication straightforward.

## 4. DNS records created — tunnel mode

In tunnel mode (`INGRESS_MODE=tunnel`, `--tunnel`), both hostnames become
proxied CNAMEs pointing at the tunnel:

| Hostname | Type | Content | Proxied | TTL |
|----------|------|---------|---------|-----|
| `<panel-subdomain>.svk.my.id` | CNAME | `<tunnel-id>.cfargotunnel.com` | `true` | `1` (auto) |
| `<node-subdomain>.svk.my.id` | CNAME | `<tunnel-id>.cfargotunnel.com` | `true` | `1` (auto) |

`<tunnel-id>` comes from the tunnel token (`CF_TUNNEL_ID`). Conversion rules:

- Existing **A** records for the exact hostnames (for example from an earlier
  direct attempt) are replaced with the proxied CNAME: the installer deletes
  the A record and creates the CNAME (Cloudflare removed in-place record type
  changes from the API on 2026-06-30, so a `PUT` A → CNAME is rejected). This
  is not treated as a conflict. If the create fails after the delete, re-running
  `--resume` creates the missing CNAME (the stage is idempotent).
- An existing CNAME pointing to another `*.cfargotunnel.com` tunnel is updated
  to the selected tunnel id (`PUT`).
- An existing CNAME pointing elsewhere, or any `AAAA` record, is a conflict and
  is only deleted after an explicit per-record confirmation (default **No**).
  Multiple CNAME or multiple A records must be resolved manually.
- Re-running the DNS stage is idempotent: matching proxied CNAMEs report
  `no change` and no writes occur.

Wings listens on a Cloudflare-supported HTTPS port in tunnel mode. The default
is **8443**; `2053`, `2083`, `2087`, `2096` and `8443` are accepted
(`DAEMON_PORT=...`). Port `8080` is HTTP-only on Cloudflare and is therefore
rejected for tunnel mode. The Panel origin uses `https://127.0.0.1:443` and
Wings uses `https://127.0.0.1:<daemon port>`.

> **Note:** Cloudflare Tunnel only proxies the HTTP/HTTPS hostnames configured
> in its ingress rules. SFTP (`2022/tcp`) and game allocation ports remain
> direct inbound services; they still require reachability through your
> provider's NAT/firewall if you need external game/SFTP clients. Bot servers
> that only make outbound connections can run without them.

## 5. Planning and applying changes

Before making any change, the installer lists existing records for each target
FQDN and prints a plan. Direct mode plans:

- `create A record` — no A record exists;
- `no change` — exactly one A record already points to this server with the
  desired proxy mode;
- `update existing A record` — one A record exists with a different IP;
- `update proxy mode` — IP matches but the `proxied` flag differs;
- `CONFLICT — remove existing CNAME/AAAA ... (explicit confirmation required)`;
- `CONFLICT — multiple A records exist ... resolve manually`.

Tunnel mode plans:

- `create CNAME record` — nothing exists for the hostname;
- `convert A record to CNAME` — a single A record is deleted and replaced by
  the proxied CNAME (automatically, no conflict prompt);
- `update existing CNAME` — an old `*.cfargotunnel.com` target is retargeted;
- `update proxy mode` — target matches but `proxied` is not `true`;
- `no change` — proxied CNAME already matches;
- `CONFLICT — replace existing CNAME ...` / `CONFLICT — remove existing AAAA ...`
  (explicit confirmation required).

During the plan step you confirm the overall plan (default yes). Existing
`CNAME` or `AAAA` records for the same hostname can only be removed during the
DNS stage after an **explicit question per record**, whose default is **No**.
`--yes`, `DRAHOST_YES=1` and non-interactive mode never approve conflict
deletion. If a conflict is not approved, the DNS stage fails with a non-zero
exit and the conflicting record is left untouched. Multiple A/CNAME records are
never deleted or guessed around; resolve them manually first.

Applying is idempotent: re-running the DNS stage (for example after `--resume`)
detects matching records and reports `no change` instead of creating
duplicates.

## 6. Propagation check

After applying, the installer queries public resolvers (`DNS_RESOLVERS`,
default `1.1.1.1 8.8.8.8`; using `dig` if available, otherwise a built-in
Python DNS query):

- **Direct mode:** requires the A answers for both hostnames to equal the
  server's public IPv4.
- **Tunnel mode:** proxied CNAMEs are flattened by Cloudflare, so public
  resolvers return Cloudflare edge A/AAAA records instead of the CNAME target
  (`dig +short CNAME` returns nothing for a proxied record). The installer
  therefore requires every A answer for both hostnames to fall inside
  Cloudflare's published IPv4 ranges (`CF_EDGE_IPV4_CIDRS`); answers that still
  point at the origin IPv4 (cached from an earlier DNS-only record) do not
  count as propagated. The authoritative record is verified as a proxied CNAME
  to `<tunnel-id>.cfargotunnel.com` through the Cloudflare API when it is
  applied.

Timing is controlled by `DNS_PROPAGATION_TIMEOUT` (default `180` seconds),
`TUNNEL_DNS_PROPAGATION_TIMEOUT` (tunnel mode default `420` seconds, allowing a
cached DNS-only A record with auto TTL up to 300 s to expire) and
`DNS_PROPAGATION_INTERVAL` (default `5` seconds).

If propagation does not complete in time, the stage fails with exit code 7 and
the last resolver answers are logged. Typical causes: registrar nameservers not
pointing to Cloudflare, a conflicting record, or slow TTL propagation. Fix the
cause and run `--resume` (the API token is asked again).

## 7. Common Cloudflare API/DNS errors

| Symptom | Likely cause | Fix |
|---------|--------------|-----|
| `Invalid API token` / HTTP 401 | Token wrong, expired or revoked | Create a new token with Zone:Read + DNS:Edit for `svk.my.id` |
| HTTP 403 / `Authentication error` | Token lacks Zone:Read or DNS:Edit, or wrong zone scope | Recreate the token scoped to `svk.my.id` |
| `zone 'svk.my.id' could not be found/accessed` | Domain not on Cloudflare account or token scoped to another zone | Check the zone is active in the same account and token scope includes it |
| `multiple A records exist` / `multiple CNAME records exist` | Pre-existing duplicate records | Delete extras in the Cloudflare dashboard, then `--resume` |
| `conflicting DNS record left in place` | You answered No to deleting a CNAME/AAAA | Remove it manually (or re-run and approve), then `--resume` |
| `CF_TUNNEL_ID is not set` | Tunnel token was not provided/validated | Run with `--tunnel`, enter `CF_TUNNEL_TOKEN` or set it in the environment |
| `Invalid CF_TUNNEL_TOKEN` | Token malformed or truncated | Copy the connector token again from Zero Trust → Tunnels |
| Tunnel DNS propagation timeout | Nameservers not Cloudflare, or a resolver still caches the old DNS-only A record | Check `dig +short <host> A @1.1.1.1` returns Cloudflare edge IPs (not the server IPv4), verify the record is a proxied CNAME in the dashboard, wait for the old TTL (up to 300 s), then `--resume` |
| Direct A propagation timeout | Nameservers not Cloudflare or record not visible yet | Check the domain's nameservers and the record in the dashboard |

## 8. Cloudflare Tunnel setup (Zero Trust dashboard)

The API token above does not need (and is not granted) Zero Trust tunnel
permissions. Create and route the tunnel manually once:

1. Open **Cloudflare Zero Trust → Networks → Tunnels → Create a tunnel**.
2. Choose **Cloudflared** as the connector, name the tunnel, and copy the
   connector **token** (it is shown in the install command for your OS).
3. On the tunnel's **Public Hostnames** tab add:
   - `sena.svk.my.id` (your panel hostname) → Service
     `https://127.0.0.1:443`
   - `nodeku.svk.my.id` (your node hostname) → Service
     `https://127.0.0.1:8443` (or your configured `DAEMON_PORT`)
4. Leave TLS verification enabled. The installer adds the local origin CA to
   the system trust store, and origin certificates include the hostnames
   `127.0.0.1`, `localhost` and the public domain names. If you cannot use the
   system trust store, `No TLS Verify` works as a fallback but is less strict.
5. Keep DNS for those hostnames managed by the installer (proxied CNAME to
   `<tunnel-id>.cfargotunnel.com`). Do not create conflicting A/AAAA records.

The installer waits for the public hostnames after starting cloudflared. If
they are not configured yet, the SSL stage stops with a message and the exact
hostnames to add; add them in Zero Trust and run `--resume`.

## 9. Dry-run and tests

`--dry-run` still validates the token(s), looks up the zone and prints the plan,
but performs no writes (records are reported as `DRY-RUN: would write ...`).

The Cloudflare client is covered by `tests/test-cloudflare.sh` against a local
mock HTTP server that emulates the API endpoints, pagination, conflict
behaviour, 401/403/404 errors, A→CNAME replacement (DELETE + POST) and CNAME
retargeting (PUT). Tunnel
token handling, local CA/certificate generation, ingress migration, edge-IP DNS
propagation checks and tunnel firewall/verification helpers are covered by
`tests/test-tunnel.sh`. No real Cloudflare API calls are made by the test
suite.
