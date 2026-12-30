#!/usr/bin/env bash
# DraHost Installer - Cloudflare Tunnel ingress mode.
# In tunnel mode (INGRESS_MODE=tunnel):
#   * DNS records are proxied CNAMEs -> <tunnel-id>.cfargotunnel.com
#   * cloudflared runs as an outbound systemd service using a persistent token
#   * origin TLS uses a local CA trusted by the system (installed into the
#     system CA store so cloudflared and the Panel trust it) with certificates
#     for <domain>, localhost and 127.0.0.1 at the usual Let's Encrypt paths
#   * Panel and Wings stay bound locally; no inbound 80/443/8443 ports are needed
#
# Tokens: CF_API_TOKEN is never persisted. CF_TUNNEL_TOKEN is a separate
# persistent secret required by cloudflared at boot; it lives only in
# secrets.env and the mode-0600 cloudflared EnvironmentFile.

TUNNEL_TOKEN_ACCOUNT=""
TUNNEL_TOKEN_ID=""
TUNNEL_ERROR=""
TUNNEL_LAST_PUBLIC_CODE=""

tunnel_default_daemon_port() { printf '8443'; }

# Cloudflare proxied HTTPS ports that do not collide with system ports.
# 443 is supported by Cloudflare but reserved here for the Panel vhost.
tunnel_daemon_port_allowed() {
    case "${1:-}" in
        2053|2083|2087|2096|8443) return 0 ;;
        *) return 1 ;;
    esac
}

tunnel_ingress_requested() {
    if [[ -n "${DRAHOST_INGRESS_OVERRIDE:-}" ]]; then
        printf '%s' "$DRAHOST_INGRESS_OVERRIDE"
    else
        printf '%s' "${INGRESS_MODE:-direct}"
    fi
}

# tunnel_parse_token <token> - decode the base64 JSON tunnel token.
# Sets TUNNEL_TOKEN_ACCOUNT and TUNNEL_TOKEN_ID. Never logs the token or the
# tunnel secret; on failure sets TUNNEL_ERROR and returns 1.
tunnel_parse_token() {
    local token="${1:-}" out rc=0 account tid
    TUNNEL_TOKEN_ACCOUNT=""
    TUNNEL_TOKEN_ID=""
    TUNNEL_ERROR=""
    if [[ -z "$token" ]]; then
        TUNNEL_ERROR="token is empty"
        return 1
    fi
    out=$(printf '%s' "$token" | python3 -c '
import base64, json, re, sys
tok = sys.stdin.read().strip()
if not re.fullmatch(r"[A-Za-z0-9+/=_-]{20,4096}", tok):
    print("token contains invalid characters or is too short", file=sys.stderr)
    sys.exit(1)
try:
    raw = base64.urlsafe_b64decode(tok + "=" * (-len(tok) % 4))
    data = json.loads(raw.decode("utf-8"))
except Exception:
    print("token is not base64-encoded JSON", file=sys.stderr)
    sys.exit(1)
if not isinstance(data, dict):
    print("token payload is not a JSON object", file=sys.stderr)
    sys.exit(1)
a, t, s = data.get("a"), data.get("t"), data.get("s")
if not all(isinstance(v, str) and v for v in (a, t, s)):
    print("token payload is missing account, tunnel id or secret", file=sys.stderr)
    sys.exit(1)
if not re.fullmatch(r"[A-Za-z0-9_-]{8,128}", a) or not re.fullmatch(r"[A-Za-z0-9_-]{8,128}", t):
    print("token payload contains an invalid account or tunnel id", file=sys.stderr)
    sys.exit(1)
if len(s) < 8 or len(s) > 512:
    print("token payload contains an invalid tunnel secret", file=sys.stderr)
    sys.exit(1)
print(f"{a}|{t}")
' 2>&1) || rc=$?
    if (( rc != 0 )); then
        TUNNEL_ERROR="${out:-invalid token}"
        return 1
    fi
    account="${out%%|*}"
    tid="${out#*|}"
    if [[ -z "$account" || -z "$tid" || "$out" != *"|"* ]]; then
        TUNNEL_ERROR="token payload did not contain a tunnel id"
        return 1
    fi
    TUNNEL_TOKEN_ACCOUNT="$account"
    TUNNEL_TOKEN_ID="$tid"
    return 0
}

# tunnel_ensure_token - obtain/validate the tunnel token, persist it as a
# secret and record the non-secret tunnel id in config.env.
tunnel_ensure_token() {
    local tok="${CF_TUNNEL_TOKEN:-}"
    tok="${tok//$'\r'/}"
    tok="${tok//$'\n'/}"
    if [[ -z "$tok" ]]; then
        if (( DRAHOST_NONINTERACTIVE )); then
            die "CF_TUNNEL_TOKEN is required for tunnel mode. Create a Cloudflare Tunnel in the Zero Trust dashboard and provide its token (CF_TUNNEL_TOKEN=...)." 2
        fi
        while true; do
            ask_secret "Enter Cloudflare Tunnel token (Zero Trust dashboard, input hidden)" || true
            tok="${PROMPT_ANSWER:-}"
            tok="${tok//$'\r'/}"
            tok="${tok//$'\n'/}"
            if [[ -z "$tok" ]]; then
                err "Cloudflare Tunnel token cannot be empty."
                continue
            fi
            if tunnel_parse_token "$tok"; then
                break
            fi
            err "Invalid Cloudflare Tunnel token: ${TUNNEL_ERROR}"
        done
    else
        register_secret "$tok"
        if ! tunnel_parse_token "$tok"; then
            die "Invalid CF_TUNNEL_TOKEN: ${TUNNEL_ERROR}" 2
        fi
    fi
    register_secret "$tok"
    CF_TUNNEL_TOKEN="$tok"
    CF_TUNNEL_ID="$TUNNEL_TOKEN_ID"
    CF_TUNNEL_ACCOUNT_ID="$TUNNEL_TOKEN_ACCOUNT"
    config_set CF_TUNNEL_ID "$CF_TUNNEL_ID"
    secret_set CF_TUNNEL_TOKEN "$CF_TUNNEL_TOKEN"
    ok "Cloudflare Tunnel token valid (tunnel ${CF_TUNNEL_ID})."
    return 0
}

# ingress_prepare - validate INGRESS_MODE/--tunnel, adjust the Wings daemon
# port for tunnel mode, and on --resume migrate an existing installation by
# unmarking the stages that depend on the ingress mode.
ingress_prepare() {
    local desired recorded mode_changed=0 port_changed=0 completed=0
    desired=$(tunnel_ingress_requested)
    validate_choice "$desired" "direct|tunnel" || die "INGRESS_MODE must be 'direct' or 'tunnel': $VALIDATE_ERROR" 2
    recorded=$(config_file_peek INGRESS_MODE "$CONFIG_FILE" 2>/dev/null || true)
    [[ -n "$recorded" ]] || recorded="direct"
    if [[ -f "$STATE_FILE" ]] && grep -Eq '^STATE_[A-Z0-9_]+=done$' "$STATE_FILE" 2>/dev/null; then
        completed=1
    fi

    local original_port="${DAEMON_PORT:-8080}"
    INGRESS_MODE="$desired"
    if [[ "$desired" == "tunnel" ]]; then
        if ! tunnel_daemon_port_allowed "${DAEMON_PORT:-}"; then
            if [[ "${DAEMON_PORT:-8080}" == "8080" ]]; then
                DAEMON_PORT=$(tunnel_default_daemon_port)
                info "Tunnel mode: Wings daemon port changed from 8080 to ${DAEMON_PORT} (Cloudflare-supported HTTPS port)."
            else
                die "Tunnel mode requires DAEMON_PORT to be a Cloudflare-supported HTTPS port (2053, 2083, 2087, 2096, 8443); '${DAEMON_PORT:-}' is not supported." 2
            fi
        fi
    else
        if [[ "${DAEMON_PORT:-}" == "8443" ]]; then
            DAEMON_PORT="8080"
            info "Direct mode: Wings daemon port changed back from 8443 to 8080."
        fi
    fi
    [[ "$DAEMON_PORT" != "$original_port" ]] && port_changed=1
    [[ "$desired" != "$recorded" ]] && mode_changed=1

    if (( mode_changed )); then
        info "Ingress mode selected: ${desired} (previously configured: ${recorded})."
    fi

    if (( mode_changed || port_changed )); then
        config_set INGRESS_MODE "$desired"
        config_set DAEMON_PORT "$DAEMON_PORT"
    fi

    if (( (mode_changed || port_changed) && completed )); then
        local stage
        for stage in dns node ssl firewall verify; do
            state_unmark_done "$stage"
        done
        if (( mode_changed )); then
            warn "Ingress mode changed to '${desired}': DNS, node, TLS, firewall and verification stages will run again."
        else
            warn "Wings daemon port changed to ${DAEMON_PORT}: node, TLS and verification stages will run again."
        fi
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Local origin CA and per-domain origin certificates
# ---------------------------------------------------------------------------
_tunnel_cert_san_text() {
    openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null || true
}

tunnel_setup_local_ca() {
    local dir="${LOCAL_TLS_DIR:-/etc/drahost/tls}"
    local key="${dir}/ca.key" cert="${dir}/ca.crt"
    local trust="${LOCAL_CA_TRUST_FILE:-/usr/local/share/ca-certificates/drahost-local-ca.crt}"
    local update_bin="${UPDATE_CA_BIN:-update-ca-certificates}"
    if dry_run_skip "create/verify local origin CA in ${dir} and install trust into ${trust}"; then
        return 0
    fi
    mkdir -p "$dir"
    chmod 700 "$dir"
    if [[ -s "$key" && -s "$cert" ]] && openssl x509 -in "$cert" -noout -checkend $((86400 * 30)) >/dev/null 2>&1; then
        chmod 600 "$key"
        chmod 644 "$cert"
        ok "Local origin CA already present at ${cert}."
    else
        info "Generating local origin CA (10-year validity) at ${cert}..."
        local tmp
        tmp=$(mktemp -d "${DRAHOST_TMP}/local-ca.XXXXXX")
        chmod 700 "$tmp"
        if ! openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp/ca.key" -out "$tmp/ca.crt" \
            -days 3650 -sha256 -subj "/CN=DraHost Local Origin CA/O=DraHost Installer" \
            -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
            -addext "keyUsage=critical,keyCertSign,cRLSign" \
            -addext "subjectKeyIdentifier=hash" >/dev/null 2>&1; then
            rm -rf "$tmp"
            die "Could not generate the local origin CA certificate with openssl." 8
        fi
        if ! install -m 0600 -o root -g root "$tmp/ca.key" "$key"; then
            rm -rf "$tmp"
            die "Could not install local origin CA key at ${key}." 8
        fi
        if ! install -m 0644 -o root -g root "$tmp/ca.crt" "$cert"; then
            rm -rf "$tmp"
            die "Could not install local origin CA certificate at ${cert}." 8
        fi
        shred_secret_file "$tmp/ca.key" || true
        rm -rf "$tmp"
        ok "Generated local origin CA at ${cert} (valid 10 years)."
    fi

    if [[ ! -s "$trust" ]] || ! cmp -s "$cert" "$trust"; then
        mkdir -p "$(dirname "$trust")"
        install -m 0644 -o root -g root "$cert" "$trust" || die "Could not install local CA trust file ${trust}." 8
        if ! run_logged "update system CA trust store" "$update_bin"; then
            die "Could not update the system CA trust store: $(printf '%s' "${DRAHOST_LAST_ERROR:-}" | tail -c 500)" 8
        fi
        ok "Local origin CA installed in the system trust store (${trust})."
    else
        ok "Local origin CA is already installed in the system trust store."
    fi
    return 0
}

tunnel_origin_cert_valid() {
    local domain="$1"
    local live="${LETSENCRYPT_LIVE_DIR:-/etc/letsencrypt/live}/${domain}"
    local cert="${live}/fullchain.pem" key="${live}/privkey.pem"
    local ca="${LOCAL_TLS_DIR:-/etc/drahost/tls}/ca.crt" sans
    [[ -s "$cert" && -s "$key" && -s "$ca" ]] || return 1
    openssl x509 -in "$cert" -noout -checkend $((86400 * 30)) >/dev/null 2>&1 || return 1
    openssl verify -CAfile "$ca" "$cert" >/dev/null 2>&1 || return 1
    sans=$(_tunnel_cert_san_text "$cert")
    [[ "$sans" == *"DNS:${domain}"* && "$sans" == *"DNS:localhost"* && "$sans" == *"IP Address:127.0.0.1"* ]] || return 1
    return 0
}

tunnel_issue_origin_cert() {
    local domain="$1"
    local live="${LETSENCRYPT_LIVE_DIR:-/etc/letsencrypt/live}/${domain}"
    local cert="${live}/fullchain.pem" key="${live}/privkey.pem"
    local ca="${LOCAL_TLS_DIR:-/etc/drahost/tls}/ca.crt"
    local cakey="${LOCAL_TLS_DIR:-/etc/drahost/tls}/ca.key"
    if tunnel_origin_cert_valid "$domain"; then
        ok "Valid local-CA origin certificate already present for ${domain}."
        return 0
    fi
    if dry_run_skip "issue local-CA origin certificate for ${domain} (SAN ${domain}, localhost, 127.0.0.1)"; then
        return 0
    fi
    if [[ ! -s "$ca" || ! -s "$cakey" ]]; then
        die "Local origin CA is missing (${ca}); cannot issue certificate for ${domain}." 8
    fi
    if [[ -d "$live" ]] && ! dry_run_skip "archive existing non-local-CA certificate directory ${live}"; then
        local suffix rconf
        suffix=".pre-tunnel.$(date -u +%Y%m%d%H%M%S)"
        mv "$live" "${live}${suffix}" || die "Could not archive existing certificate directory ${live}." 8
        rconf="${LETSENCRYPT_RENEWAL_DIR:-/etc/letsencrypt/renewal}/${domain}.conf"
        if [[ -f "$rconf" ]]; then
            mv "$rconf" "${rconf}${suffix}.bak" 2>/dev/null || true
        fi
        ok "Archived existing certificate for ${domain} to ${live}${suffix} before issuing a local-CA origin certificate."
    fi
    local tmp
    tmp=$(mktemp -d "${DRAHOST_TMP}/origin-${domain}.XXXXXX")
    chmod 700 "$tmp"
    cat > "$tmp/ext.cnf" <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:${domain},DNS:localhost,IP:127.0.0.1
EOF
    if ! openssl req -new -newkey rsa:2048 -nodes -keyout "$tmp/leaf.key" -out "$tmp/leaf.csr" \
        -subj "/CN=${domain}" >/dev/null 2>&1; then
        rm -rf "$tmp"
        die "Could not generate a certificate signing request for ${domain}." 8
    fi
    if ! openssl x509 -req -in "$tmp/leaf.csr" -CA "$ca" -CAkey "$cakey" \
        -set_serial "0x$(openssl rand -hex 16)" -days 3650 -sha256 \
        -extfile "$tmp/ext.cnf" -out "$tmp/leaf.crt" >/dev/null 2>&1; then
        rm -rf "$tmp"
        die "Could not sign the origin certificate for ${domain} with the local CA." 8
    fi
    {
        cat "$tmp/leaf.crt"
        cat "$ca"
    } > "$tmp/fullchain.pem"
    mkdir -p "$live"
    chmod 700 "$live"
    if ! install -m 0600 -o root -g root "$tmp/leaf.key" "$key"; then
        rm -rf "$tmp"
        die "Could not install origin private key for ${domain}." 8
    fi
    if ! install -m 0644 -o root -g root "$tmp/fullchain.pem" "$cert"; then
        rm -rf "$tmp"
        die "Could not install origin certificate chain for ${domain}." 8
    fi
    shred_secret_file "$tmp/leaf.key" || true
    rm -rf "$tmp"
    if ! tunnel_origin_cert_valid "$domain"; then
        die "Issued origin certificate for ${domain} but it failed local verification." 8
    fi
    ok "Issued local-CA origin certificate for ${domain} (SAN ${domain}, localhost, 127.0.0.1; valid 10 years)."
    return 0
}

# ---------------------------------------------------------------------------
# cloudflared binary, environment file and systemd service
# ---------------------------------------------------------------------------
_tunnel_arch() {
    local arch="${ARCH_WINGS:-}"
    if [[ -z "$arch" ]]; then
        case "$(uname -m)" in
            x86_64|amd64) arch="amd64" ;;
            aarch64|arm64) arch="arm64" ;;
            *) return 1 ;;
        esac
    fi
    case "$arch" in
        amd64|arm64) printf '%s' "$arch" ;;
        *) return 1 ;;
    esac
}

_tunnel_expected_sha256() {
    case "$(_tunnel_arch)" in
        amd64) printf '%s' "${CLOUDFLARED_SHA256_AMD64:-}" ;;
        arm64) printf '%s' "${CLOUDFLARED_SHA256_ARM64:-}" ;;
        *) return 1 ;;
    esac
}

tunnel_download_url() {
    printf 'https://github.com/cloudflare/cloudflared/releases/download/%s/cloudflared-linux-%s' \
        "${CLOUDFLARED_VERSION:-}" "$(_tunnel_arch)"
}

tunnel_install_cloudflared() {
    local arch url expected tmp actual
    arch=$(_tunnel_arch) || die "Unsupported architecture for cloudflared: $(uname -m)" 8
    url=$(tunnel_download_url)
    expected=$(_tunnel_expected_sha256)
    if [[ -z "$expected" ]]; then
        die "No pinned SHA256 configured for cloudflared ${CLOUDFLARED_VERSION} (${arch})." 8
    fi
    if [[ -x "$CLOUDFLARED_BIN" ]] && [[ "$(file_sha256 "$CLOUDFLARED_BIN" 2>/dev/null || true)" == "${expected,,}" ]]; then
        ok "cloudflared v${CLOUDFLARED_VERSION} (${arch}) is already installed at ${CLOUDFLARED_BIN} (checksum verified)."
        return 0
    fi
    if dry_run_skip "download cloudflared v${CLOUDFLARED_VERSION} (${arch}) from ${url}, verify SHA256, install to ${CLOUDFLARED_BIN}"; then
        return 0
    fi
    tmp="${DRAHOST_TMP}/cloudflared-linux-${arch}"
    download_verified "$url" "$tmp" "$expected" "cloudflared v${CLOUDFLARED_VERSION} (${arch})" || {
        die "Failed to download or verify cloudflared v${CLOUDFLARED_VERSION}: ${DRAHOST_LAST_ERROR:-unknown error}" 8
    }
    actual=$(file_sha256 "$tmp")
    if [[ "${actual,,}" != "${expected,,}" ]]; then
        die "cloudflared binary checksum mismatch (expected ${expected}, got ${actual})." 8
    fi
    install -m 0755 -o root -g root "$tmp" "$CLOUDFLARED_BIN" || die "Could not install cloudflared to ${CLOUDFLARED_BIN}." 8
    rm -f "$tmp"
    ok "cloudflared v${CLOUDFLARED_VERSION} (${arch}) installed to ${CLOUDFLARED_BIN} (SHA256 verified)."
    return 0
}

tunnel_write_env_file() {
    local env_file="${TUNNEL_ENV_FILE:-/etc/drahost/cloudflared.env}"
    [[ -n "${CF_TUNNEL_TOKEN:-}" ]] || die "Cloudflare Tunnel token is not available; cannot write ${env_file}." 8
    if dry_run_skip "write cloudflared environment file ${env_file} (mode 600)"; then
        return 0
    fi
    mkdir -p "$(dirname "$env_file")"
    chmod 700 "$(dirname "$env_file")" 2>/dev/null || true
    ( umask 077; printf 'TUNNEL_TOKEN=%s\n' "$CF_TUNNEL_TOKEN" > "$env_file" ) || die "Could not write ${env_file}." 8
    chown root:root "$env_file" 2>/dev/null || true
    chmod 600 "$env_file"
    ok "cloudflared environment file written to ${env_file} (mode 600, contains TUNNEL_TOKEN)."
    return 0
}

tunnel_install_service() {
    local service_file="${CLOUDFLARED_SERVICE_FILE:-/etc/systemd/system/cloudflared.service}"
    if dry_run_skip "install and enable systemd unit ${service_file}"; then
        return 0
    fi
    TPL_CLOUDFLARED_BIN="${CLOUDFLARED_BIN:-/usr/local/bin/cloudflared}" \
        TPL_TUNNEL_ENV_FILE="${TUNNEL_ENV_FILE:-/etc/drahost/cloudflared.env}" \
        render_template "${DRAHOST_ROOT_DIR}/assets/templates/cloudflared.service.tpl" > "${DRAHOST_TMP}/cloudflared.service"
    write_file_mode "$service_file" 644 root:root < "${DRAHOST_TMP}/cloudflared.service" || return 1
    run_logged "reload systemd units (cloudflared)" systemctl daemon-reload || return 1
    run_logged "enable cloudflared.service" systemctl enable cloudflared.service || return 1
    ok "cloudflared.service installed and enabled (outbound Cloudflare Tunnel)."
    return 0
}

tunnel_start_service() {
    if dry_run_skip "start cloudflared.service and verify the tunnel process is active"; then
        return 0
    fi
    run_logged "restart cloudflared" systemctl restart cloudflared.service || {
        local jlog
        jlog=$(journalctl -u cloudflared.service -n 30 --no-pager 2>&1 | tail -n 30 || true)
        log_error "$(redact_string "$jlog")"
        die "cloudflared failed to start: ${jlog}" 8
    }
    # Type=simple returns as soon as the process is spawned; wait briefly and
    # re-check so an immediate crash is detected.
    sleep 2
    local i active=0
    for ((i = 0; i < 15; i++)); do
        if systemctl is-active --quiet cloudflared.service; then
            active=1
            break
        fi
        sleep 1
    done
    if (( active )); then
        sleep 2
        if ! systemctl is-active --quiet cloudflared.service; then
            active=0
        fi
    fi
    if (( ! active )); then
        local jlog
        jlog=$(journalctl -u cloudflared.service -n 30 --no-pager 2>&1 | tail -n 30 || true)
        log_error "$(redact_string "$jlog")"
        die "cloudflared.service is not active after start. Journal: ${jlog}" 8
    fi
    ok "cloudflared.service is active (outbound connection to Cloudflare)."
    return 0
}

# tunnel_wait_public_status <url> <expected_code> [attempts] [interval]
# Polls a public URL (through Cloudflare Tunnel) for the expected HTTP status.
tunnel_wait_public_status() {
    local url="$1" expected="$2" attempts="${3:-12}" interval="${4:-5}" i code=""
    TUNNEL_LAST_PUBLIC_CODE=""
    for ((i = 1; i <= attempts; i++)); do
        code=$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 15 "$url" 2>/dev/null || true)
        TUNNEL_LAST_PUBLIC_CODE="$code"
        if [[ "$code" == "$expected" ]]; then
            return 0
        fi
        if (( i < attempts )); then
            sleep "$interval"
        fi
    done
    return 1
}

# tunnel_wait_public_panel [attempts] [interval]
# Polls https://<panel-domain>/ through Cloudflare Tunnel (following the login
# redirect) until it returns HTTP 200 with a Panel-like HTML page.
tunnel_wait_public_panel() {
    local attempts="${1:-18}" interval="${2:-5}" i code="" body="${DRAHOST_TMP}/tunnel-panel-public.html"
    TUNNEL_LAST_PUBLIC_CODE=""
    for ((i = 1; i <= attempts; i++)); do
        code=$(curl -sS -L -o "$body" -w '%{http_code}' --connect-timeout 5 --max-time 20 \
            "https://${PANEL_DOMAIN}/" 2>"${body}.err" || true)
        TUNNEL_LAST_PUBLIC_CODE="$code"
        if [[ "$code" == "200" ]] && grep -qi 'pterodactyl' "$body" 2>/dev/null; then
            return 0
        fi
        if (( i < attempts )); then
            sleep "$interval"
        fi
    done
    return 1
}
