#!/usr/bin/env bash
# DraHost Installer - Let's Encrypt certificates, final Nginx vhosts, renewal
# hook, and starting Wings once its TLS certificate exists.

NODE_NGINX_SITE="drahost-node-acme"
LE_DEPLOY_HOOK="/etc/letsencrypt/renewal-hooks/deploy/drahost-reload.sh"
SSL_CERT_CHECK_DAYS="${SSL_CERT_CHECK_DAYS:-14}"

cert_exists_for() {
    local domain="$1"
    [[ -s "/etc/letsencrypt/live/${domain}/fullchain.pem" && -s "/etc/letsencrypt/live/${domain}/privkey.pem" ]]
}

cert_not_after() {
    local domain="$1"
    openssl x509 -in "/etc/letsencrypt/live/${domain}/fullchain.pem" -noout -enddate 2>/dev/null \
        | sed -n 's/^notAfter=//p'
}

_cert_valid_at_least() {
    local domain="$1" days="${2:-$SSL_CERT_CHECK_DAYS}"
    openssl x509 -in "/etc/letsencrypt/live/${domain}/fullchain.pem" -noout -checkend $((days * 86400)) >/dev/null 2>&1
}

ssl_prepare_acme() {
    if dry_run_skip "prepare ACME webroot ${ACME_WEBROOT} and node challenge vhost for ${NODE_DOMAIN}"; then
        return 0
    fi
    mkdir -p "${ACME_WEBROOT}/.well-known/acme-challenge"
    chmod 755 "$ACME_WEBROOT" "${ACME_WEBROOT}/.well-known" "${ACME_WEBROOT}/.well-known/acme-challenge"

    # If the Panel stage is being resumed, make sure its HTTP vhost is present.
    if [[ ! -f "${NGINX_SITES_AVAILABLE}/${PANEL_NGINX_SITE}.conf" ]]; then
        panel_write_nginx_http || return 1
    fi

    local target="${NGINX_SITES_AVAILABLE}/${NODE_NGINX_SITE}.conf"
    TPL_NODE_DOMAIN="$NODE_DOMAIN" TPL_ACME_WEBROOT="$ACME_WEBROOT" \
        render_template "${DRAHOST_ROOT_DIR}/assets/templates/nginx-node-acme.conf.tpl" > "${DRAHOST_TMP}/node-acme.conf"
    write_file_mode "$target" 644 root:root < "${DRAHOST_TMP}/node-acme.conf" || return 1
    ln -sfn "$target" "${NGINX_SITES_ENABLED}/${NODE_NGINX_SITE}.conf"
    if ! run_logged "nginx config test (ACME vhosts)" nginx -t; then
        die "Nginx configuration test failed while preparing ACME challenge vhosts: $(printf '%s' "${DRAHOST_LAST_ERROR:-}" | tail -c 500)" 8
    fi
    run_logged "reload nginx (ACME vhosts)" systemctl reload nginx || run_logged "restart nginx (ACME vhosts)" systemctl restart nginx || {
        die "Could not reload Nginx before requesting certificates." 8
    }
    return 0
}

ssl_install_deploy_hook() {
    if dry_run_skip "install Certbot deploy hook ${LE_DEPLOY_HOOK}"; then return 0; fi
    mkdir -p "$(dirname "$LE_DEPLOY_HOOK")"
    TPL_NODE_DOMAIN="$NODE_DOMAIN" \
        render_template "${DRAHOST_ROOT_DIR}/assets/templates/letsencrypt-deploy-hook.sh.tpl" > "${DRAHOST_TMP}/le-deploy-hook.sh"
    write_file_mode "$LE_DEPLOY_HOOK" 755 root:root < "${DRAHOST_TMP}/le-deploy-hook.sh" || return 1
    ok "Certbot renewal deploy hook installed (reloads Nginx, restarts Wings on node cert renewal)."
    return 0
}

ssl_request_cert() {
    local domain="$1"
    if [[ -z "${CERTBOT_EMAIL:-}" ]]; then
        die "CERTBOT_EMAIL (or ADMIN_EMAIL) is required to register with Let's Encrypt." 8
    fi
    validate_email "$CERTBOT_EMAIL" || die "Invalid certificate email '${CERTBOT_EMAIL}': $VALIDATE_ERROR" 8

    if cert_exists_for "$domain" && _cert_valid_at_least "$domain" "$SSL_CERT_CHECK_DAYS"; then
        ok "Valid Let's Encrypt certificate already present for ${domain} (expires $(cert_not_after "$domain"))."
        return 0
    fi
    if dry_run_skip "request Let's Encrypt certificate for ${domain} (webroot ${ACME_WEBROOT}, email ${CERTBOT_EMAIL})"; then
        return 0
    fi
    info "Requesting Let's Encrypt certificate for ${domain}..."
    if ! run_logged "obtain Let's Encrypt certificate for ${domain}" \
        certbot certonly --webroot --webroot-path "$ACME_WEBROOT" \
        --cert-name "$domain" -d "$domain" \
        --non-interactive --agree-tos --no-eff-email -m "$CERTBOT_EMAIL" \
        --keep-until-expiring; then
        local out
        out=$(printf '%s' "${DRAHOST_LAST_ERROR:-}" | tail -n 20)
        die "Certbot could not obtain a certificate for ${domain}. Ensure Cloudflare DNS is DNS-only (not proxied), the record resolves to this server, port 80 is reachable from the internet, and no other service occupies it. Certbot output: ${out}" 8
    fi
    if ! cert_exists_for "$domain"; then
        die "Certbot reported success but /etc/letsencrypt/live/${domain}/fullchain.pem is missing." 8
    fi
    local expiry
    expiry=$(cert_not_after "$domain")
    config_set "CERT_EXPIRY_$(printf '%s' "$domain" | tr '.-' '__')" "$expiry"
    ok "Certificate issued for ${domain} (expires ${expiry})."
    return 0
}

ssl_ensure_timer() {
    if dry_run_skip "enable Certbot renewal timer"; then return 0; fi
    if systemctl list-unit-files 2>/dev/null | grep -q '^certbot\.timer'; then
        run_logged "enable and start certbot.timer" systemctl enable --now certbot.timer || {
            warn "Could not enable certbot.timer; automatic renewal may not be scheduled."
            return 1
        }
        ok "Certbot renewal timer (certbot.timer) is enabled."
    else
        warn "certbot.timer was not found; check that automatic certificate renewal is scheduled."
        return 1
    fi
    return 0
}

ssl_write_panel_https() {
    local target="${NGINX_SITES_AVAILABLE}/${PANEL_NGINX_SITE}.conf"
    local prior="${DRAHOST_TMP}/panel-vhost.prior.conf" had_prior=0
    if dry_run_skip "activate final HTTPS Panel Nginx vhost for ${PANEL_DOMAIN}"; then return 0; fi
    if [[ -f "$target" ]]; then cp -f "$target" "$prior"; had_prior=1; fi
    TPL_PANEL_DOMAIN="$PANEL_DOMAIN" TPL_ACME_WEBROOT="$ACME_WEBROOT" TPL_PHP_VERSION="$PHP_VERSION" \
        TPL_THEME_NGINX_DIR="$THEME_NGINX_DIR" \
        render_template "${DRAHOST_ROOT_DIR}/assets/templates/nginx-panel-https.conf.tpl" > "${DRAHOST_TMP}/panel-https.conf"
    write_file_mode "$target" 644 root:root < "${DRAHOST_TMP}/panel-https.conf" || return 1
    ln -sfn "$target" "${NGINX_SITES_ENABLED}/${PANEL_NGINX_SITE}.conf"
    if ! run_logged "nginx config test (HTTPS Panel vhost)" nginx -t; then
        local err="${DRAHOST_LAST_ERROR:-}"
        if (( had_prior )); then
            cp -f "$prior" "$target"
            run_logged "restore previous Panel Nginx vhost" nginx -t || true
        fi
        die "Nginx configuration test failed for the HTTPS Panel vhost (previous config restored): $(printf '%s' "$err" | tail -c 600)" 8
    fi
    run_logged "reload nginx (HTTPS Panel vhost)" systemctl reload nginx || run_logged "restart nginx (HTTPS Panel vhost)" systemctl restart nginx || {
        die "Could not reload Nginx with the HTTPS Panel vhost." 8
    }
    ok "Panel HTTPS vhost active for https://${PANEL_DOMAIN}."
    return 0
}

ssl_start_wings() {
    if dry_run_skip "start Wings and verify TLS + Panel-to-Wings API"; then return 0; fi
    if [[ ! -s "$WINGS_CONFIG_FILE" ]]; then
        die "Wings configuration ${WINGS_CONFIG_FILE} is missing; cannot start Wings." 8
    fi
    if ! cert_exists_for "$NODE_DOMAIN"; then
        die "Node certificate is missing; refusing to start Wings without TLS." 8
    fi
    run_logged "enable and restart wings" systemctl enable wings.service >/dev/null 2>&1 || true
    run_logged "restart wings" systemctl restart wings.service || {
        die "Wings failed to start: $(journalctl -u wings.service -n 25 --no-pager 2>&1 | tail -n 25)" 8
    }

    # Wait for Wings HTTPS listener. Unauthenticated /api/system returns 401.
    local i code="" body="${DRAHOST_TMP}/wings-unauth.out"
    for ((i = 0; i < 30; i++)); do
        if systemctl is-active --quiet wings.service; then
            code=$(curl -sS -o "$body" -w '%{http_code}' --connect-timeout 3 --max-time 8 \
                --resolve "${NODE_DOMAIN}:${DAEMON_PORT}:127.0.0.1" \
                "https://${NODE_DOMAIN}:${DAEMON_PORT}/api/system" 2>"${body}.err" || true)
            if [[ "$code" == "401" ]]; then
                break
            fi
        fi
        sleep 2
    done
    if [[ "$code" != "401" ]]; then
        local jlog
        jlog=$(journalctl -u wings.service -n 30 --no-pager 2>&1 | tail -n 30)
        DRAHOST_LAST_ERROR="Wings /api/system did not return HTTP 401 over verified TLS (got '${code:-none}'). Journal: ${jlog}"
        log_error "$(redact_string "$DRAHOST_LAST_ERROR")"
        die "Wings is not responding correctly on https://${NODE_DOMAIN}:${DAEMON_PORT} (HTTP '${code:-none}' instead of 401). Check 'journalctl -u wings' and ensure port ${DAEMON_PORT} is not in use by another service." 8
    fi
    ok "Wings is listening on https://${NODE_DOMAIN}:${DAEMON_PORT} with a valid TLS certificate (401 without auth as expected)."

    # Real Panel -> Wings verification through Pterodactyl's own DaemonConfigurationRepository.
    if [[ -z "${ADMIN_USER_ID:-}" ]]; then ADMIN_USER_ID=$(config_get ADMIN_USER_ID); fi
    if [[ -z "${PANEL_API_KEY:-}" || -z "${NODE_ID:-}" ]]; then
        panel_ensure_api_key || die "Could not obtain Panel API credentials to verify Wings." 8
    fi
    local result="${DRAHOST_TMP}/verify-wings.json" rc=0
    panel_helper_call "$result" "verify Panel-to-Wings communication" verify-wings "--node-id=${NODE_ID}" || rc=$?
    if (( rc != 0 )); then
        local msg
        msg=$(json_get "$result" error "" 2>/dev/null || true)
        die "Panel could not authenticate to Wings through Pterodactyl's own daemon configuration: ${msg:-unknown error}" 8
    fi
    local wos wver warch
    wos=$(json_get "$result" os "" 2>/dev/null || true)
    wver=$(json_get "$result" wings_version "" 2>/dev/null || true)
    warch=$(json_get "$result" architecture "" 2>/dev/null || true)
    log_info "Wings /api/system via Panel: os=${wos} version=${wver} arch=${warch}"
    ok "Panel authenticated to Wings successfully through Pterodactyl (Wings ${wver:-?}, ${wos:-?} ${warch:-?})."
    return 0
}

ssl_verify_panel_https() {
    if dry_run_skip "verify HTTPS Panel endpoint"; then return 0; fi
    if ! panel_check_http_local https 443; then
        die "Panel is not healthy over HTTPS: ${DRAHOST_LAST_ERROR}" 8
    fi
    ok "Panel responds with HTTP 200 over HTTPS at https://${PANEL_DOMAIN}."
    return 0
}

ssl_stage() {
    if declare -F firewall_pre_ssl_allow >/dev/null 2>&1; then
        firewall_pre_ssl_allow || warn "Could not pre-open HTTP/HTTPS in the active firewall; certificate validation may fail."
    fi
    ssl_prepare_acme || return 1
    ssl_install_deploy_hook || return 1
    ssl_request_cert "$PANEL_DOMAIN" || return 1
    ssl_request_cert "$NODE_DOMAIN" || return 1
    ssl_write_panel_https || return 1
    ssl_ensure_timer || warn "Renewal timer check failed; verify manual/renewal scheduling later."
    ssl_verify_panel_https || return 1
    ssl_start_wings || return 1
    PANEL_SSL_ACTIVE=1
    SSL_ACTIVE=1
    config_set SSL_ACTIVE 1
    config_set PANEL_SSL_ACTIVE 1
    config_set CERT_PANEL_EXPIRY "$(cert_not_after "$PANEL_DOMAIN" 2>/dev/null || true)"
    config_set CERT_NODE_EXPIRY "$(cert_not_after "$NODE_DOMAIN" 2>/dev/null || true)"
    return 0
}
