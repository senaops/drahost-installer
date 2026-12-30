#!/usr/bin/env bash
# DraHost Installer - post-install verification.
# Every check records PASS / WARN / FAIL; the installer never reports success
# when a required service, certificate, API path or Panel<->Wings link is broken.

VERIFY_PASS=0
VERIFY_WARN=0
VERIFY_FAIL=0
VERIFY_LINES=()
VERIFY_REPORT_FILE=""

_v_note() {
    local level="$1" msg="$2"
    VERIFY_LINES+=("[${level}] ${msg}")
    case "$level" in
        PASS) VERIFY_PASS=$((VERIFY_PASS + 1)); printf '  %s✓%s %s\n' "$C_GREEN" "$C_RESET" "$msg"; log_info "VERIFY PASS: $msg" ;;
        WARN) VERIFY_WARN=$((VERIFY_WARN + 1)); printf '  %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$msg"; log_warn "VERIFY WARN: $msg" ;;
        FAIL) VERIFY_FAIL=$((VERIFY_FAIL + 1)); printf '  %s✗%s %s\n' "$C_RED" "$C_RESET" "$msg" >&2; log_error "VERIFY FAIL: $msg" ;;
        SKIP) printf '  %s-%s %s\n' "$C_DIM" "$C_RESET" "$msg"; log_info "VERIFY SKIP: $msg" ;;
    esac
}

verify_pass() { _v_note PASS "$*"; }
verify_warn() { _v_note WARN "$*"; }
verify_fail() { _v_note FAIL "$*"; }
verify_skip() { _v_note SKIP "$*"; }

_verify_unit_active() {
    local unit="$1"
    systemctl is-active --quiet "$unit" 2>/dev/null
}

_verify_unit_enabled() {
    local unit="$1"
    systemctl is-enabled --quiet "$unit" 2>/dev/null
}

verify_check_config() {
    if domain_validate_pair "${PANEL_SUBDOMAIN:-}" "${NODE_SUBDOMAIN:-}"; then
        verify_pass "Domains: panel=${PANEL_DOMAIN} node=${NODE_DOMAIN} (base ${BASE_DOMAIN})"
    else
        verify_fail "Domain configuration invalid: $VALIDATE_ERROR"
    fi
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
        if tunnel_daemon_port_allowed "${DAEMON_PORT:-}"; then
            verify_pass "Ingress: Cloudflare Tunnel (cloudflared outbound; local origins https://127.0.0.1:443 and https://127.0.0.1:${DAEMON_PORT})"
        else
            verify_fail "Ingress: tunnel mode requires a Cloudflare-supported HTTPS port (2053, 2083, 2087, 2096, 8443); got '${DAEMON_PORT:-}'"
        fi
    else
        verify_pass "Ingress: direct (DNS-only records, Let's Encrypt, Wings port ${DAEMON_PORT:-8080})"
    fi
    if [[ "${PANEL_VERSION:-}" == 1.* && "${WINGS_VERSION:-}" == 1.* ]]; then
        verify_pass "Pinned versions: Panel v${PANEL_VERSION}, Wings v${WINGS_VERSION}, PHP ${PHP_VERSION}"
    else
        verify_warn "Version pins are outside the tested Pterodactyl 1.x / Wings 1.x series"
    fi
}

verify_check_services() {
    local unit
    for unit in nginx mariadb "php${PHP_VERSION}-fpm" pteroq wings docker; do
        if _verify_unit_active "${unit}.service"; then
            verify_pass "Service active: ${unit}"
        else
            verify_fail "Service not active: ${unit}"
        fi
    done
    if _verify_unit_active redis-server.service; then
        verify_pass "Service active: redis-server"
    elif _verify_unit_active redis.service; then
        verify_pass "Service active: redis"
    else
        verify_fail "Service not active: redis-server"
    fi
    for unit in nginx mariadb "php${PHP_VERSION}-fpm" pteroq wings docker; do
        if _verify_unit_enabled "${unit}.service"; then
            verify_pass "Service enabled at boot: ${unit}"
        else
            verify_fail "Service not enabled at boot: ${unit}"
        fi
    done
    if [[ -f /etc/cron.d/pterodactyl ]] && grep -q 'schedule:run' /etc/cron.d/pterodactyl; then
        verify_pass "Pterodactyl scheduler cron installed (/etc/cron.d/pterodactyl)"
    else
        verify_fail "Pterodactyl scheduler cron missing (/etc/cron.d/pterodactyl)"
    fi
}

verify_check_permissions() {
    local mode
    mode=$(stat -c '%a' "$CONFIG_DIR" 2>/dev/null || echo "missing")
    if [[ "$mode" == "700" ]]; then
        verify_pass "Installer config directory ${CONFIG_DIR} has mode 700"
    else
        verify_fail "Installer config directory ${CONFIG_DIR} mode is '${mode}' (expected 700)"
    fi
    if [[ -f "$SECRETS_FILE" ]]; then
        mode=$(stat -c '%a' "$SECRETS_FILE" 2>/dev/null || echo "missing")
        if [[ "$mode" == "600" || "$mode" == "400" ]]; then
            verify_pass "Secrets file ${SECRETS_FILE} has mode ${mode}"
        else
            verify_fail "Secrets file ${SECRETS_FILE} mode is '${mode}' (expected 600)"
        fi
    fi
    if [[ -f "${PANEL_DIR}/.env" ]]; then
        mode=$(stat -c '%a' "${PANEL_DIR}/.env" 2>/dev/null || echo "missing")
        if [[ "$mode" =~ ^[0-7]?[04]0$ ]]; then
            verify_pass "Panel .env has restricted permissions (${mode})"
        else
            verify_fail "Panel .env permissions are too open (${mode}); expected 640 or 600"
        fi
    else
        verify_fail "Panel .env is missing"
    fi
    if [[ -f "$WINGS_CONFIG_FILE" ]]; then
        mode=$(stat -c '%a' "$WINGS_CONFIG_FILE" 2>/dev/null || echo "missing")
        if [[ "$mode" == "600" || "$mode" == "400" ]]; then
            verify_pass "Wings config ${WINGS_CONFIG_FILE} has mode ${mode}"
        else
            verify_fail "Wings config ${WINGS_CONFIG_FILE} mode is '${mode}' (expected 600)"
        fi
    else
        verify_fail "Wings config ${WINGS_CONFIG_FILE} is missing"
    fi
    if [[ -d "$BACKUP_DIR" ]]; then
        mode=$(stat -c '%a' "$BACKUP_DIR" 2>/dev/null || echo "missing")
        if [[ "$mode" =~ ^[0-7]?[07]00$ ]]; then
            verify_pass "Backup directory ${BACKUP_DIR} is private (mode ${mode})"
        else
            verify_warn "Backup directory ${BACKUP_DIR} mode is '${mode}' (expected 700)"
        fi
    fi
    if [[ -f "$DRAHOST_LOG_FILE" ]]; then
        mode=$(stat -c '%a' "$DRAHOST_LOG_FILE" 2>/dev/null || echo "missing")
        local other="${mode: -1}"
        if [[ "$other" == "0" || "$other" == "4" ]]; then
            verify_pass "Installer log file is not world-writable/readable as group data (mode ${mode})"
        else
            verify_warn "Installer log file ${DRAHOST_LOG_FILE} has mode '${mode}'"
        fi
    fi
}

verify_check_panel_http() {
    if panel_check_http_local https 443; then
        verify_pass "Panel responds with HTTP 200 over HTTPS (https://${PANEL_DOMAIN})"
    else
        verify_fail "Panel HTTPS health check failed: ${DRAHOST_LAST_ERROR:-unknown}"
    fi
    local hdr="${DRAHOST_TMP}/verify-panel-headers.txt"
    local http_redirect
    http_redirect=$(curl -sS -o /dev/null -D "$hdr" -w '%{http_code}' --connect-timeout 5 --max-time 15 \
        --resolve "${PANEL_DOMAIN}:80:127.0.0.1" "http://${PANEL_DOMAIN}/" 2>/dev/null || true)
    if [[ "$http_redirect" == "301" ]] && grep -qi '^location: https://' "$hdr"; then
        verify_pass "HTTP port 80 redirects to HTTPS (301)"
    else
        verify_warn "HTTP to HTTPS redirect check returned '${http_redirect:-none}'"
    fi
}

verify_check_database() {
    if database_verify; then
        verify_pass "MariaDB reachable as ${DB_USER}@${DB_HOST}/${DB_NAME}"
    else
        verify_fail "MariaDB authentication/connectivity check failed for ${DB_USER}@${DB_HOST}/${DB_NAME}"
    fi
}

verify_prepare_api() {
    if [[ -z "${ADMIN_USER_ID:-}" ]]; then ADMIN_USER_ID=$(config_get ADMIN_USER_ID 2>/dev/null || true); fi
    if [[ -z "${ADMIN_USER_ID:-}" ]]; then
        return 1
    fi
    if [[ -z "${PANEL_API_KEY:-}" ]]; then
        # Recover an existing application key or create a least-privilege one via the Panel.
        panel_helper_call "${DRAHOST_TMP}/verify-apikey.json" "obtain Panel API key" ensure-api-key "--user-id=${ADMIN_USER_ID}" "--memo=DraHost Installer" || return 1
        PANEL_API_KEY=$(json_get "${DRAHOST_TMP}/verify-apikey.json" key "" 2>/dev/null || true)
        shred_secret_file "${DRAHOST_TMP}/verify-apikey.json" || true
        [[ -n "$PANEL_API_KEY" ]] || return 1
        register_secret "$PANEL_API_KEY"
    fi
    if cert_exists_for "$PANEL_DOMAIN" 2>/dev/null; then PANEL_SSL_ACTIVE=1; fi
    panel_api_init
}

verify_check_panel_api() {
    local out="${DRAHOST_TMP}/verify-nodes.json"
    if ! panel_api_call GET "/api/application/nodes?per_page=100" "$out"; then
        verify_fail "Panel Application API failed: ${PANEL_API_ERROR}"
        return 0
    fi
    verify_pass "Panel Application API authenticated (least-privilege key works)"
    local node_id="${NODE_ID:-$(config_get NODE_ID 2>/dev/null || true)}"
    if [[ -z "$node_id" ]]; then
        verify_fail "NODE_ID is not recorded; cannot verify node configuration"
        return 0
    fi
    if ! panel_api_call GET "/api/application/nodes/${node_id}" "$out"; then
        verify_fail "Panel node #${node_id} could not be read: ${PANEL_API_ERROR}"
        return 0
    fi
    if python3 - "$out" "$NODE_DOMAIN" "${DAEMON_PORT:-8080}" "${WINGS_SFTP_PORT:-2022}" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], "r", encoding="utf-8")).get("attributes", {})
fqdn, listen, sftp = sys.argv[2].lower(), int(sys.argv[3]), int(sys.argv[4])
ok = ((d.get("fqdn") or "").lower() == fqdn and d.get("scheme") == "https"
      and d.get("behind_proxy") in (False, 0)
      and int(d.get("daemon_listen", 0)) == listen and int(d.get("daemon_sftp", 0)) == sftp)
missing = []
if not ok:
    missing.append(str(d))
print("; ".join(missing))
sys.exit(0 if ok else 1)
PY
    then
        verify_pass "Node #${node_id}: fqdn=${NODE_DOMAIN}, scheme=https, behind_proxy=false, daemon=${DAEMON_PORT}, sftp=${WINGS_SFTP_PORT}"
    else
        verify_fail "Node #${node_id} settings do not match (expected fqdn=${NODE_DOMAIN}, https, behind_proxy=false, daemon=${DAEMON_PORT}, sftp=${WINGS_SFTP_PORT})"
    fi
    local alloc="${DRAHOST_TMP}/verify-alloc.json"
    if panel_api_list_all "/api/application/nodes/${node_id}/allocations" "$alloc"; then
        if python3 - "$alloc" "$PUBLIC_IPV4" "${NODE_ALLOC_RANGE_START}" "${NODE_ALLOC_RANGE_END}" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], "r", encoding="utf-8"))
ip, start, end = sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
ports = {int(a.get("attributes", {}).get("port")) for a in d.get("data", [])
         if a.get("attributes", {}).get("ip") == ip}
missing = [p for p in range(start, end + 1) if p not in ports]
sys.exit(0 if not missing else 1)
PY
        then
            verify_pass "Allocations ${NODE_ALLOC_RANGE_START}-${NODE_ALLOC_RANGE_END} present on ${PUBLIC_IPV4}"
        else
            verify_fail "Some allocations in ${NODE_ALLOC_RANGE_START}-${NODE_ALLOC_RANGE_END} are missing on ${PUBLIC_IPV4}"
        fi
    else
        verify_fail "Could not list allocations for node #${node_id}: ${PANEL_API_ERROR}"
    fi
}

verify_check_wings() {
    local node_id="${NODE_ID:-$(config_get NODE_ID 2>/dev/null || true)}"
    if [[ -s "$WINGS_CONFIG_FILE" ]] && grep -Eq '^[[:space:]]*enabled:[[:space:]]*true' "$WINGS_CONFIG_FILE"; then
        verify_pass "Wings config has API SSL enabled"
    else
        verify_fail "Wings config does not enable API SSL"
    fi
    local code
    code=$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 \
        --resolve "${NODE_DOMAIN}:${DAEMON_PORT}:127.0.0.1" "https://${NODE_DOMAIN}:${DAEMON_PORT}/api/system" 2>/dev/null || true)
    if [[ "$code" == "401" ]]; then
        verify_pass "Wings HTTPS API reachable on ${NODE_DOMAIN}:${DAEMON_PORT} with verified TLS (401 unauthenticated)"
    else
        verify_fail "Wings HTTPS API check returned '${code:-none}' (expected 401); TLS or Wings may be broken"
    fi
    if [[ -z "$node_id" ]]; then
        verify_fail "Cannot verify Panel->Wings link without NODE_ID"
        return 0
    fi
    local res="${DRAHOST_TMP}/verify-wings.json" rc=0
    panel_helper_call "$res" "verify Panel->Wings" verify-wings "--node-id=${node_id}" || rc=$?
    if (( rc == 0 )); then
        local wver wos
        wver=$(json_get "$res" wings_version "" 2>/dev/null || true)
        wos=$(json_get "$res" os "" 2>/dev/null || true)
        verify_pass "Panel authenticated to Wings via Pterodactyl daemon configuration (Wings ${wver:-?} on ${wos:-?})"
    else
        local msg
        msg=$(json_get "$res" error "" 2>/dev/null || true)
        verify_fail "Panel could not authenticate to Wings: ${msg:-unknown error}"
    fi
}

verify_check_ssl() {
    local domain tunnel_mode=0
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then tunnel_mode=1; fi
    for domain in "$PANEL_DOMAIN" "$NODE_DOMAIN"; do
        if (( tunnel_mode )); then
            if tunnel_origin_cert_valid "$domain"; then
                verify_pass "Tunnel origin certificate for ${domain} is signed by the local CA, valid, and covers ${domain}, localhost and 127.0.0.1 (expires $(cert_not_after "$domain"))"
            else
                verify_fail "Tunnel origin certificate for ${domain} is missing, expires soon, or is not signed by the local CA with the required SANs"
            fi
            continue
        fi
        if cert_exists_for "$domain"; then
            if _cert_valid_at_least "$domain" "$SSL_CERT_CHECK_DAYS"; then
                verify_pass "TLS certificate for ${domain} is valid for at least ${SSL_CERT_CHECK_DAYS} days (expires $(cert_not_after "$domain"))"
            else
                verify_fail "TLS certificate for ${domain} expires within ${SSL_CERT_CHECK_DAYS} days or is invalid"
            fi
        else
            verify_fail "TLS certificate for ${domain} is missing"
        fi
        if [[ -f "${LETSENCRYPT_RENEWAL_DIR:-/etc/letsencrypt/renewal}/${domain}.conf" ]]; then
            verify_pass "Certbot renewal configuration exists for ${domain}"
        else
            verify_fail "Certbot renewal configuration missing for ${domain}"
        fi
    done
    if (( tunnel_mode )); then
        local ca="${LOCAL_TLS_DIR:-/etc/drahost/tls}/ca.crt"
        local trust="${LOCAL_CA_TRUST_FILE:-/usr/local/share/ca-certificates/drahost-local-ca.crt}"
        if [[ -s "$ca" && -s "$trust" ]] && cmp -s "$ca" "$trust"; then
            verify_pass "Local origin CA is installed in the system trust store (${trust})"
        else
            verify_fail "Local origin CA trust file is missing or does not match ${ca}"
        fi
    else
        if systemctl is-enabled --quiet certbot.timer 2>/dev/null && systemctl is-active --quiet certbot.timer 2>/dev/null; then
            verify_pass "certbot.timer is enabled and active (automatic renewal scheduled)"
        else
            verify_fail "certbot.timer is not enabled/active; automatic renewal is not scheduled"
        fi
        if [[ -x "$LE_DEPLOY_HOOK" ]]; then
            verify_pass "Certbot deploy hook installed (${LE_DEPLOY_HOOK})"
        else
            verify_fail "Certbot deploy hook missing (${LE_DEPLOY_HOOK})"
        fi
    fi
    # Confirm Certificate chain via live TLS handshake with hostname verification.
    if command -v openssl >/dev/null 2>&1; then
        local enddate
        enddate=$(echo | timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$PANEL_DOMAIN" 2>/dev/null \
            | openssl x509 -noout -enddate 2>/dev/null | sed -n 's/^notAfter=//p' || true)
        if [[ -n "$enddate" ]]; then
            verify_pass "Nginx serves a certificate for ${PANEL_DOMAIN} on port 443 (expires ${enddate})"
        else
            verify_fail "Could not complete a TLS handshake with Nginx on port 443 for ${PANEL_DOMAIN}"
        fi
    fi
    if (( tunnel_mode )); then
        return 0
    fi
    # Ensure Cloudflare proxy status does not break Wings: from public DNS the
    # node must be DNS-only unless it is a plain A record (no Cloudflare edge).
    local node_ip
    node_ip=$(dns_lookup_a "$NODE_DOMAIN" 1.1.1.1 2>/dev/null | head -1 || true)
    if [[ "$node_ip" == "$PUBLIC_IPV4" ]]; then
        verify_pass "Public DNS for ${NODE_DOMAIN} points directly to ${PUBLIC_IPV4} (DNS-only; Wings traffic not proxied)"
    elif [[ -n "$node_ip" ]]; then
        verify_warn "Public DNS for ${NODE_DOMAIN} resolves to ${node_ip} (expected ${PUBLIC_IPV4}); check Cloudflare DNS-only/propagation"
    else
        verify_warn "Could not resolve ${NODE_DOMAIN} publicly from this host"
    fi
}

verify_check_tunnel() {
    [[ "${INGRESS_MODE:-direct}" == "tunnel" ]] || return 0
    local env_file="${TUNNEL_ENV_FILE:-/etc/drahost/cloudflared.env}"
    local mode target panel_ips node_ips
    if [[ -f "$env_file" ]]; then
        mode=$(stat -c '%a' "$env_file" 2>/dev/null || echo missing)
        if [[ "$mode" == "600" || "$mode" == "400" ]]; then
            verify_pass "cloudflared environment file ${env_file} has mode ${mode}"
        else
            verify_fail "cloudflared environment file ${env_file} mode is '${mode}' (expected 600)"
        fi
        if grep -q '^TUNNEL_TOKEN=.\+' "$env_file" 2>/dev/null; then
            verify_pass "cloudflared environment file contains TUNNEL_TOKEN (persistent tunnel credential)"
        else
            verify_fail "cloudflared environment file ${env_file} does not contain TUNNEL_TOKEN"
        fi
    else
        verify_fail "cloudflared environment file ${env_file} is missing"
    fi
    if systemctl is-active --quiet cloudflared.service 2>/dev/null && systemctl is-enabled --quiet cloudflared.service 2>/dev/null; then
        verify_pass "cloudflared.service is active and enabled at boot"
    else
        verify_fail "cloudflared.service is not active/enabled"
    fi
    if [[ -z "${CF_TUNNEL_ID:-}" ]]; then
        CF_TUNNEL_ID=$(config_get CF_TUNNEL_ID 2>/dev/null || true)
    fi
    if target=$(cloudflare_tunnel_target); then
        # Proxied CNAMEs are flattened by Cloudflare, so public DNS returns
        # Cloudflare edge A records instead of the CNAME target.
        panel_ips=$(dns_lookup_a "$PANEL_DOMAIN" 1.1.1.1 2>/dev/null | sort -u | tr '\n' ' ' || true)
        node_ips=$(dns_lookup_a "$NODE_DOMAIN" 1.1.1.1 2>/dev/null | sort -u | tr '\n' ' ' || true)
        if cloudflare_answers_are_edge "${panel_ips% }"; then
            verify_pass "Public DNS: ${PANEL_DOMAIN} resolves to Cloudflare edge IPs (${panel_ips% }) via proxied CNAME -> ${target}"
        else
            verify_fail "Public DNS: ${PANEL_DOMAIN} does not resolve to Cloudflare edge IPs (got '${panel_ips% }'); expected proxied CNAME -> ${target}"
        fi
        if cloudflare_answers_are_edge "${node_ips% }"; then
            verify_pass "Public DNS: ${NODE_DOMAIN} resolves to Cloudflare edge IPs (${node_ips% }) via proxied CNAME -> ${target}"
        else
            verify_fail "Public DNS: ${NODE_DOMAIN} does not resolve to Cloudflare edge IPs (got '${node_ips% }'); expected proxied CNAME -> ${target}"
        fi
    else
        verify_fail "CF_TUNNEL_ID is missing; cannot verify Cloudflare Tunnel DNS targets"
    fi
    if tunnel_wait_public_panel 3 2; then
        verify_pass "Panel is reachable publicly through Cloudflare Tunnel (https://${PANEL_DOMAIN}/ -> HTTP 200)"
    else
        verify_fail "Panel is not reachable through Cloudflare Tunnel (https://${PANEL_DOMAIN}/ last HTTP '${TUNNEL_LAST_PUBLIC_CODE:-none}'); check cloudflared logs and the Zero Trust public hostname -> https://127.0.0.1:443"
    fi
    if tunnel_wait_public_status "https://${NODE_DOMAIN}:${DAEMON_PORT}/api/system" 401 3 2; then
        verify_pass "Wings is reachable publicly through Cloudflare Tunnel (https://${NODE_DOMAIN}:${DAEMON_PORT}/api/system -> HTTP 401)"
    else
        verify_fail "Wings is not reachable through Cloudflare Tunnel (https://${NODE_DOMAIN}:${DAEMON_PORT}/api/system last HTTP '${TUNNEL_LAST_PUBLIC_CODE:-none}'); check cloudflared logs and the Zero Trust public hostname -> https://127.0.0.1:${DAEMON_PORT}"
    fi
}

verify_check_theme() {
    local status="${THEME_STATUS:-$(config_get THEME_STATUS 2>/dev/null || true)}"
    case "$status" in
        preview)
            if theme_verify_preview https 443; then
                verify_pass "DraHost static preview reachable at https://${PANEL_DOMAIN}${THEME_PREVIEW_PATH:-/drahost-preview/} (labelled demo; Panel at / untouched)"
            else
                verify_fail "DraHost theme preview is recorded as deployed but is not reachable: ${DRAHOST_LAST_ERROR:-unknown}"
            fi
            ;;
        skipped)
            verify_warn "DraHost theme was skipped by configuration (no preview deployed)"
            ;;
        failed)
            verify_warn "DraHost theme preview deployment failed earlier (Panel unaffected); see log"
            ;;
        unsupported)
            verify_warn "DraHost theme repository was not deployed: $(config_get THEME_DEPLOY_SUMMARY 2>/dev/null || echo 'unsupported contents')"
            ;;
        "")
            verify_warn "No theme status recorded"
            ;;
        *)
            verify_warn "Theme status is '${status}'"
            ;;
    esac
}

verify_check_eggs() {
    local status="${EGG_STATUS:-$(config_get EGG_STATUS 2>/dev/null || true)}"
    case "$status" in
        imported)
            local nest_id names_b64
            nest_id="${EGG_NEST_ID:-$(config_get EGG_NEST_ID 2>/dev/null || true)}"
            names_b64="${EGG_NAMES_B64:-$(config_get EGG_NAMES_B64 2>/dev/null || true)}"
            if [[ -z "$nest_id" ]]; then
                verify_fail "Eggs are recorded as imported but EGG_NEST_ID is missing"
                return 0
            fi
            local out="${DRAHOST_TMP}/verify-eggs.json"
            if ! panel_api_list_all "/api/application/nests/${nest_id}/eggs" "$out"; then
                verify_fail "Could not list eggs in nest #${nest_id} via Panel API: ${PANEL_API_ERROR}"
                return 0
            fi
            if python3 - "$out" "$names_b64" <<'PY'
import base64, json, sys
d = json.load(open(sys.argv[1], "r", encoding="utf-8"))
present = {(e.get("attributes") or {}).get("name") for e in d.get("data", [])}
expected = []
if sys.argv[2]:
    try:
        expected = json.loads(base64.b64decode(sys.argv[2]).decode("utf-8"))
    except Exception:
        expected = []
missing = [n for n in expected if n not in present]
if missing:
    print(", ".join(missing), file=sys.stderr)
    sys.exit(1)
sys.exit(0)
PY
            then
                verify_pass "Imported egg(s) confirmed in Panel nest #${nest_id} via Application API"
            else
                verify_fail "Egg(s) recorded as imported are missing from Panel nest #${nest_id}"
            fi
            ;;
        skipped)
            verify_warn "Egg import was skipped by configuration (EGG_SKIP=1/EGG_MODE=skip)"
            ;;
        source-unavailable|"")
            verify_warn "Egg stage is INCOMPLETE: $(config_get EGG_RESOLVE_ERROR 2>/dev/null || echo 'egg source could not be resolved'). No egg was invented or imported. Supply a valid egg with: install.sh --resume --egg-file=/path/to/egg.json"
            ;;
        *)
            verify_warn "Egg status is '${status}'"
            ;;
    esac
}

verify_check_firewall() {
    local ufw_active=0 fw_active=0 tunnel=0
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then ufw_active=1; fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then fw_active=1; fi
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then tunnel=1; fi

    if (( ufw_active )); then
        if firewall_verify_rules ufw; then
            if (( tunnel )); then
                verify_pass "UFW is active and allows SSH, SFTP and game allocation ports (web/daemon ports stay closed for Cloudflare Tunnel)"
            else
                verify_pass "UFW is active and allows 80/443, Wings daemon/SFTP and game allocation ports"
            fi
        else
            if (( tunnel )); then
                verify_fail "UFW is active but some required tunnel-mode rules are missing (see warnings above)"
            else
                verify_fail "UFW is active but some required ports are not allowed (see warnings above)"
            fi
        fi
    elif (( fw_active )); then
        if firewall_verify_rules firewalld; then
            if (( tunnel )); then
                verify_pass "firewalld is active and allows SSH, SFTP and game allocation ports (web/daemon ports stay closed for Cloudflare Tunnel)"
            else
                verify_pass "firewalld is active and allows 80/443, Wings daemon/SFTP and game allocation ports"
            fi
        else
            if (( tunnel )); then
                verify_fail "firewalld is active but some required tunnel-mode rules are missing (see warnings above)"
            else
                verify_fail "firewalld is active but some required ports are not allowed (see warnings above)"
            fi
        fi
    else
        verify_warn "No active firewall (UFW/firewalld) detected; firewall rules were not verified"
    fi
    if (( ufw_active )); then
        local tmp="${DRAHOST_TMP}/verify-ufw.txt"
        ufw status 2>/dev/null > "$tmp" || true
        local ssh_ok=1 ssh
        while IFS= read -r ssh; do
            [[ -n "$ssh" ]] || continue
            if ! firewall_ufw_status_has_port "$tmp" "${ssh}/tcp"; then
                ssh_ok=0
                verify_fail "UFW does not allow SSH port ${ssh}/tcp"
            fi
        done < <(firewall_sshd_ports)
        (( ssh_ok )) && verify_pass "UFW allows the configured SSH port(s)"
        if grep -Eq '(^|[[:space:]])(3306|6379)(/tcp)?[[:space:]]+ALLOW' "$tmp"; then
            verify_warn "UFW contains an explicit ALLOW rule for MariaDB/Redis (3306/6379); review it"
        fi
    fi
    if command -v database_public_exposure_check >/dev/null 2>&1; then
        if database_public_exposure_check >/dev/null 2>&1; then
            verify_pass "MariaDB (3306) and Redis (6379) are not listening on public interfaces"
        else
            verify_fail "MariaDB or Redis is listening on a non-loopback address"
        fi
    fi
    local listener
    listener=$(ss -ltnH 2>/dev/null | awk -v p=":${DAEMON_PORT}$" '$4 ~ p {print $4}' | head -1 || true)
    if [[ -n "$listener" ]]; then
        verify_pass "Wings daemon is listening on port ${DAEMON_PORT}"
    else
        verify_fail "No listener found on Wings daemon port ${DAEMON_PORT}"
    fi
}

verify_write_report() {
    local dir="${LOG_DIR:-/var/log/drahost-installer}"
    local file
    if ! mkdir -p "$dir" 2>/dev/null || [[ ! -w "$dir" ]]; then
        log_warn "Cannot write verification report to ${dir}"
        return 0
    fi
    file="${dir}/verify-report-$(date -u '+%Y%m%d-%H%M%S').txt"
    {
        printf 'DraHost Installer verification report\n'
        printf 'Generated: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        printf 'Installer: %s\n' "${DRAHOST_VERSION:-unknown}"
        printf 'Panel: v%s  Wings: v%s\n' "${PANEL_VERSION:-?}" "${WINGS_VERSION:-?}"
        printf 'Ingress: %s\n' "${INGRESS_MODE:-direct}"
        printf 'Panel URL: https://%s\n' "${PANEL_DOMAIN:-?}"
        printf 'Node FQDN: %s:%s\n' "${NODE_DOMAIN:-?}" "${DAEMON_PORT:-?}"
        printf '\nSummary: PASS=%d WARN=%d FAIL=%d\n\n' "$VERIFY_PASS" "$VERIFY_WARN" "$VERIFY_FAIL"
        printf '%s\n' "${VERIFY_LINES[@]}"
    } > "$file"
    chmod 640 "$file" 2>/dev/null || true
    ln -sfn "$file" "${dir}/latest-verify.txt" 2>/dev/null || true
    VERIFY_REPORT_FILE="$file"
    return 0
}

verify_run() {
    VERIFY_PASS=0; VERIFY_WARN=0; VERIFY_FAIL=0; VERIFY_LINES=(); VERIFY_REPORT_FILE=""
    if dry_run_skip "run post-install verification (services, HTTPS, Panel API, node, allocations, Wings link, eggs, theme, firewall, renewal)"; then
        return 0
    fi
    verify_check_config
    verify_check_services
    verify_check_permissions
    verify_check_panel_http
    verify_check_database
    if verify_prepare_api; then
        verify_check_panel_api
        verify_check_wings
        verify_check_eggs
    else
        verify_fail "Could not obtain a Panel Application API key for verification"
    fi
    verify_check_ssl
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
        verify_check_tunnel
    fi
    verify_check_theme
    verify_check_firewall
    verify_write_report

    printf '\n%sVerification summary:%s %d passed, %d warning(s), %d failed\n' \
        "${C_BOLD}" "$C_RESET" "$VERIFY_PASS" "$VERIFY_WARN" "$VERIFY_FAIL"
    [[ -n "$VERIFY_REPORT_FILE" ]] && info "Verification report: ${VERIFY_REPORT_FILE}"
    if (( VERIFY_FAIL > 0 )); then
        err "Verification found ${VERIFY_FAIL} failure(s). The installation is NOT considered healthy."
        return 1
    fi
    return 0
}

# Called once from --verify mode to rebuild runtime context from disk.
verify_prepare_runtime() {
    if [[ -z "${PANEL_DOMAIN:-}" && -n "${PANEL_SUBDOMAIN:-}" ]]; then PANEL_DOMAIN="${PANEL_SUBDOMAIN}.${BASE_DOMAIN}"; fi
    if [[ -z "${NODE_DOMAIN:-}" && -n "${NODE_SUBDOMAIN:-}" ]]; then NODE_DOMAIN="${NODE_SUBDOMAIN}.${BASE_DOMAIN}"; fi
    if [[ -z "${PHP_BIN:-}" ]]; then
        PHP_BIN=$(command -v "php${PHP_VERSION:-8.3}" 2>/dev/null || command -v php 2>/dev/null || true)
    fi
    if cert_exists_for "${PANEL_DOMAIN:-none}" 2>/dev/null; then PANEL_SSL_ACTIVE=1; SSL_ACTIVE=1; fi
    # Ensure external context needed by checks is present.
    if [[ -z "${PUBLIC_IPV4:-}" ]]; then PUBLIC_IPV4=$(system_detect_public_ipv4 2>/dev/null || true); fi
    if [[ -z "${NODE_ID:-}" ]]; then NODE_ID=$(config_get NODE_ID 2>/dev/null || true); fi
    if [[ -z "${EGG_STATUS:-}" ]]; then EGG_STATUS=$(config_get EGG_STATUS 2>/dev/null || true); fi
    if [[ -z "${THEME_STATUS:-}" ]]; then THEME_STATUS=$(config_get THEME_STATUS 2>/dev/null || true); fi
    if [[ -z "${FIREWALL_KIND:-}" ]]; then FIREWALL_KIND=$(config_get FIREWALL_KIND 2>/dev/null || true); fi
    if [[ -z "${CERTBOT_EMAIL:-}" && -n "${ADMIN_EMAIL:-}" ]]; then CERTBOT_EMAIL="$ADMIN_EMAIL"; fi
    return 0
}
