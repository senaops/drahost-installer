#!/usr/bin/env bash
# DraHost Installer - subdomain prompts, validation and configuration preview.

domain_full_name() {
    local sub="$1"
    printf '%s.%s' "$sub" "${BASE_DOMAIN}"
}

domain_validate_pair() {
    local p="${1:-}" n="${2:-}"
    validate_subdomain "$p" || { VALIDATE_ERROR="panel subdomain: $VALIDATE_ERROR"; return 1; }
    validate_subdomain "$n" || { VALIDATE_ERROR="node subdomain: $VALIDATE_ERROR"; return 1; }
    if [[ "$p" == "$n" ]]; then
        VALIDATE_ERROR="panel and node subdomains must be different (both are '$p')"
        return 1
    fi
    validate_full_domain "${p}.${BASE_DOMAIN}" || return 1
    validate_full_domain "${n}.${BASE_DOMAIN}" || return 1
    return 0
}

# Ask for a subdomain unless it was supplied via CLI/env/config.
domain_ask_subdomain() {
    local kind="$1" var_name="$2" other="${3:-}" prompt input current
    current="${!var_name:-}"
    if [[ -n "$current" ]]; then
        if ! validate_subdomain "$current"; then
            die "Invalid ${kind} subdomain '$current' from configuration: $VALIDATE_ERROR" 2
        fi
        if [[ -n "$other" && "$current" == "$other" ]]; then
            die "Panel and node subdomains must be different (both are '$current')." 2
        fi
        config_set "$var_name" "$current"
        log_info "Using ${kind} subdomain from configuration: $current"
        return 0
    fi

    while true; do
        prompt="Enter ${kind} subdomain (result: <value>.${BASE_DOMAIN})"
        ask_input "$prompt" "" || true
        input=$(normalize_subdomain "${PROMPT_ANSWER:-}")
        if ! validate_subdomain "$input"; then
            err "Invalid ${kind} subdomain: $VALIDATE_ERROR"
            continue
        fi
        if [[ -n "$other" && "$input" == "$other" ]]; then
            err "Invalid ${kind} subdomain: already used by the other service. Choose a different label."
            continue
        fi
        printf -v "$var_name" '%s' "$input"
        config_set "$var_name" "$input"
        break
    done
    domain_full_name "$input" >/dev/null
}

domain_ask_panel() {
    domain_ask_subdomain "PANEL" PANEL_SUBDOMAIN "${NODE_SUBDOMAIN:-}"
    PANEL_DOMAIN="$(domain_full_name "$PANEL_SUBDOMAIN")"
    config_set PANEL_DOMAIN "$PANEL_DOMAIN"
    ok "Panel domain: ${C_BOLD}${PANEL_DOMAIN}${C_RESET}"
}

domain_ask_node() {
    domain_ask_subdomain "NODE" NODE_SUBDOMAIN "${PANEL_SUBDOMAIN:-}"
    NODE_DOMAIN="$(domain_full_name "$NODE_SUBDOMAIN")"
    config_set NODE_DOMAIN "$NODE_DOMAIN"
    ok "Node domain:  ${C_BOLD}${NODE_DOMAIN}${C_RESET}"
}

domain_validate_current() {
    domain_validate_pair "${PANEL_SUBDOMAIN:-}" "${NODE_SUBDOMAIN:-}" || {
        die "Domain configuration invalid: $VALIDATE_ERROR" 2
    }
    PANEL_DOMAIN="${PANEL_SUBDOMAIN}.${BASE_DOMAIN}"
    NODE_DOMAIN="${NODE_SUBDOMAIN}.${BASE_DOMAIN}"
}

# Configuration preview shown before anything is modified.
domain_show_preview() {
    local line
    local mem_display="${NODE_MEMORY_MB:-auto}" disk_display="${NODE_DISK_MB:-auto}"
    printf '\n%s╭─ Installation plan ──────────────────────────────────────────╮%s\n' "${C_BOLD}${C_CYAN}" "$C_RESET"
    printf '  %-18s %s\n' "Panel URL" "https://${PANEL_DOMAIN}"
    printf '  %-18s %s\n' "Node FQDN" "https://${NODE_DOMAIN}:${DAEMON_PORT}"
    printf '  %-18s %s\n' "Base domain" "${BASE_DOMAIN} (Cloudflare)"
    printf '  %-18s %s\n' "Server IPv4" "${PUBLIC_IPV4:-not detected}"
    if [[ -n "${PUBLIC_IPV6:-}" ]]; then
        printf '  %-18s %s\n' "Server IPv6" "${PUBLIC_IPV6} (detected; AAAA not configured automatically)"
    fi
    printf '  %-18s %s\n' "Administrator" "${ADMIN_USERNAME:-?} <${ADMIN_EMAIL:-?}>"
    printf '  %-18s %s\n' "Pterodactyl" "Panel v${PANEL_VERSION} / Wings v${WINGS_VERSION} / PHP ${PHP_VERSION}"
    printf '  %-18s %s\n' "Node resources" "RAM ${mem_display} MiB, disk ${disk_display} MiB, overallocate ${NODE_MEMORY_OVERALLOCATE}% / ${NODE_DISK_OVERALLOCATE}%"
    printf '  %-18s %s\n' "Ports" "daemon ${DAEMON_PORT}/tcp, SFTP ${WINGS_SFTP_PORT}/tcp, allocations ${NODE_ALLOC_RANGE_START}-${NODE_ALLOC_RANGE_END} (TCP+UDP)"
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
        printf '  %-18s %s\n' "Ingress" "Cloudflare Tunnel (outbound cloudflared; Panel origin https://127.0.0.1:443, Wings origin https://127.0.0.1:${DAEMON_PORT})"
        printf '  %-18s %s\n' "Firewall" "inbound 80/443/${DAEMON_PORT} stay closed; SSH, SFTP ${WINGS_SFTP_PORT} and allocations ${NODE_ALLOC_RANGE_START}-${NODE_ALLOC_RANGE_END} only"
    else
        printf '  %-18s %s\n' "Ingress" "direct (DNS-only A records; Let's Encrypt HTTP-01)"
        printf '  %-18s %s\n' "Firewall" "SSH port(s) kept open; 80, 443, ${DAEMON_PORT}, ${WINGS_SFTP_PORT}, ${NODE_ALLOC_RANGE_START}-${NODE_ALLOC_RANGE_END} allowed via UFW/firewalld"
    fi
    if [[ -n "${THEME_COMMIT:-}" ]]; then
        printf '  %-18s %s\n' "DraHost theme" "commit ${THEME_COMMIT:0:12} — ${THEME_DEPLOY_SUMMARY:-static preview only (not a Pterodactyl Blade theme)}"
    else
        printf '  %-18s %s\n' "DraHost theme" "${THEME_DEPLOY_SUMMARY:-static preview from ${THEME_REPO_URL} (not a Pterodactyl Blade theme)}"
    fi
    if [[ -n "${EGG_INFO_NAME:-}" ]]; then
        printf '  %-18s %s\n' "Egg" "${EGG_INFO_NAME} -> nest '${EGG_NEST_NAME}' (${EGG_SOURCE_DESC:-${EGG_SOURCE_URL}})"
    else
        printf '  %-18s %s\n' "Egg" "${EGG_SOURCE_DESC:-${EGG_SOURCE_URL}} (resolved during preflight)"
    fi
    if (( ${#CF_PLAN_LINES[@]} > 0 )); then
        if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
            printf '  %sDNS changes (Cloudflare Tunnel proxied CNAMEs)%s\n' "${C_BOLD}" "$C_RESET"
        else
            printf '  %sDNS changes (Cloudflare, DNS-only)%s\n' "${C_BOLD}" "$C_RESET"
        fi
        for line in "${CF_PLAN_LINES[@]}"; do printf '    • %s\n' "$line"; done
    fi
    if (( EXISTING_PANEL == 1 )); then
        printf '  %s! Existing files detected in %s%s\n' "${C_YELLOW}" "$EXISTING_PANEL_DIR" "$C_RESET"
        if panel_is_ours 2>/dev/null; then
            printf '    This directory is managed by DraHost Installer (existing installation will be reconciled).\n'
        else
            printf '    These files are NOT managed by DraHost Installer. The installer will refuse to overwrite them.\n'
            printf '    Move or back up that directory manually before installing.\n'
        fi
    fi
    printf '%s╰───────────────────────────────────────────────────────────────╯%s\n' "${C_BOLD}${C_CYAN}" "$C_RESET"
}
