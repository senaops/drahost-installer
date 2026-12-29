# Cloudflare DNS Setup

DraHost Installer manages DNS records for the fixed base domain **`svk.my.id`**
through the Cloudflare API v4. It creates/updates **DNS-only A records**
(`proxied=false`) for the chosen panel and node subdomains, waits for
propagation, and never proxies the node.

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
- `POST /zones/{zone_id}/dns_records` — create an A record;
- `PUT /zones/{zone_id}/dns_records/{id}` — update an existing A record;
- `DELETE /zones/{zone_id}/dns_records/{id}` — only after explicit confirmation to remove a conflicting CNAME/AAAA record.

No other zone or account-level endpoint is used. A token restricted to that
single zone with only these two permissions is sufficient.

## 2. How the token is handled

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

## 3. DNS records created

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

Setting `CF_PROXIED_NODE=true` is therefore unsupported for a standard
installation. `CF_PROXIED_PANEL=true` can work for the Panel web UI (with
Cloudflare SSL mode **Full (strict)** and port 443), but DNS-only is the
default and the recommended configuration for both records, as it keeps
certificate issuance, renewals and node communication straightforward.

## 4. Planning and applying changes

Before making any change, the installer lists existing records for each target
FQDN and prints a plan:

- `create A record` — no A record exists;
- `no change` — exactly one A record already points to this server with the
  desired proxy mode;
- `update existing A record` — one A record exists with a different IP;
- `update proxy mode` — IP matches but the `proxied` flag differs;
- `CONFLICT — remove existing CNAME/AAAA ... (explicit confirmation required)`;
- `CONFLICT — multiple A records exist ... resolve manually`.

During the plan step you confirm the overall plan (default yes). Existing
`CNAME` or `AAAA` records for the same hostname can only be removed during the
DNS stage after an **explicit question per record**, whose default is **No**.
`--yes`, `DRAHOST_YES=1` and non-interactive mode never approve conflict
deletion. If a conflict is not approved, the DNS stage fails with a non-zero
exit and the conflicting record is left untouched. Multiple A records are never
deleted or guessed around; resolve them manually first.

Applying is idempotent: re-running the DNS stage (for example after `--resume`)
detects matching records and reports `no change` instead of creating
duplicates.

## 5. Propagation check

After applying, the installer queries public resolvers (`DNS_RESOLVERS`,
default `1.1.1.1 8.8.8.8`; using `dig` if available, otherwise a built-in
Python DNS query) for both hostnames and requires every answer to equal the
server's public IPv4.

- `DNS_PROPAGATION_TIMEOUT` (default `180` seconds)
- `DNS_PROPAGATION_INTERVAL` (default `5` seconds)

If propagation does not complete in time, the stage fails with exit code 7 and
the last resolver answers are logged. Typical causes: registrar nameservers not
pointing to Cloudflare, a conflicting record, or slow TTL propagation. Fix the
cause and run `--resume` (the token is asked again).

## 6. Common Cloudflare errors

| Symptom | Likely cause | Fix |
|---------|--------------|-----|
| `Invalid API token` / HTTP 401 | Token wrong, expired or revoked | Create a new token with Zone:Read + DNS:Edit for `svk.my.id` |
| HTTP 403 / `Authentication error` | Token lacks Zone:Read or DNS:Edit, or wrong zone scope | Recreate the token scoped to `svk.my.id` |
| `zone 'svk.my.id' could not be found/accessed` | Domain not on Cloudflare account or token scoped to another zone | Check the zone is active in the same account and token scope includes it |
| `multiple A records exist` | Pre-existing duplicate A records | Delete extras in the Cloudflare dashboard, then `--resume` |
| `conflicting DNS record left in place` | You answered No to deleting a CNAME/AAAA | Remove it manually (or re-run and approve), then `--resume` |
| Propagation timeout | Nameservers not Cloudflare or record not visible yet | Check the domain's nameservers and the record in the dashboard |

## 7. Dry-run and tests

`--dry-run` still validates the token, looks up the zone and prints the plan,
but performs no writes (records are reported as `DRY-RUN: would write ...`).

The Cloudflare client is covered by `tests/test-cloudflare.sh` against a local
mock HTTP server that emulates the API endpoints, pagination, conflict
behaviour and 401/403/404 errors. No real Cloudflare API calls are made by the
test suite.
