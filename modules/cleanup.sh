#!/usr/bin/env bash
# DraHost Installer - temporary secret cleanup, final permissions and summary.

# Shred and remove the installer's private temporary directory.
cleanup_runtime() {
    local tmp="${DRAHOST_TMP:-}"
    [[ -n "$tmp" && -d "$tmp" ]] || return 0
    # Safety: only ever remove a directory created by this installer.
    if [[ ! -f "${tmp}/.drahost-tmp" ]]; then
        log_warn "Refusing to remove ${tmp}: missing DraHost temp marker."
        return 0
    fi
    # Never remove the test fixture temp directories.
    if (( ${DRAHOST_KEEP_TEMP:-0} )); then
        log_info "DRAHOST_KEEP_TEMP set; keeping temporary directory ${tmp} (contains secrets, mode 700)."
        return 0
    fi
    find "$tmp" -type f -exec shred -u -n 1 -- {} + 2>/dev/null || true
    rm -rf -- "$tmp"
    DRAHOST_TMP=""
    return 0
}

cleanup_harden_permissions() {
    # Installer state directory and files
    if [[ -d "${CONFIG_DIR:-}" ]]; then
        chmod 700 "$CONFIG_DIR" 2>/dev/null || true
        local f
        for f in "$CONFIG_FILE" "$STATE_FILE" "$SECRETS_FILE"; do
            [[ -f "$f" ]] && chmod 600 "$f" 2>/dev/null || true
        done
    fi
    # Defensive: secrets must never live in config.env.
    if [[ -f "${CONFIG_FILE:-}" ]] && grep -Eq '^(DB_PASSWORD|ADMIN_PASSWORD|CF_TOKEN|CF_API_TOKEN|CF_TUNNEL_TOKEN|TUNNEL_TOKEN|PANEL_API_KEY|EMAIL_PASSWORD)=' "$CONFIG_FILE"; then
        local tmp
        tmp=$(mktemp "${CONFIG_FILE}.XXXXXX")
        chmod 600 "$tmp"
        grep -Ev '^(DB_PASSWORD|ADMIN_PASSWORD|CF_TOKEN|CF_API_TOKEN|CF_TUNNEL_TOKEN|TUNNEL_TOKEN|PANEL_API_KEY|EMAIL_PASSWORD)=' "$CONFIG_FILE" > "$tmp" || true
        mv -f "$tmp" "$CONFIG_FILE"
        chmod 600 "$CONFIG_FILE"
        log_warn "Removed unexpected secret-like keys from ${CONFIG_FILE} (they belong only in secrets.env)."
    fi
    local tunnel_env="${TUNNEL_ENV_FILE:-}"
    if [[ -n "$tunnel_env" && -f "$tunnel_env" ]]; then
        chmod 600 "$tunnel_env" 2>/dev/null || true
    fi
    # Logs: keep readable for root only (and adm group if present)
    if [[ -d "${LOG_DIR:-}" ]]; then
        chmod 750 "$LOG_DIR" 2>/dev/null || true
        find "$LOG_DIR" -maxdepth 1 -type f -name '*.log' -exec chmod 640 {} + 2>/dev/null || true
        find "$LOG_DIR" -maxdepth 1 -type f -name '*.txt' -exec chmod 640 {} + 2>/dev/null || true
    fi
    if [[ -d "${BACKUP_DIR:-}" ]]; then
        chmod 700 "$BACKUP_DIR" 2>/dev/null || true
    fi
    if [[ -d "${DRAHOST_INSTALLER_DIR:-}" ]]; then
        chmod -R go-w "$DRAHOST_INSTALLER_DIR" 2>/dev/null || true
    fi
}

cleanup_summary() {
    local ingress="${INGRESS_MODE:-direct}"
    local panel_url="https://${PANEL_DOMAIN:-<panel-domain>}"
    local node_url="${NODE_DOMAIN:-<node-domain>}:${DAEMON_PORT:-8080}"
    local theme_status="${THEME_STATUS:-$(config_get THEME_STATUS 2>/dev/null || true)}"
    local egg_status="${EGG_STATUS:-$(config_get EGG_STATUS 2>/dev/null || true)}"
    local preview_path="${THEME_PREVIEW_PATH:-/drahost-preview/}"
    printf '\n%s╭──────────────────────────────────────────────────────────────╮%s\n' "${C_BOLD}${C_GREEN}" "$C_RESET"
    printf '%s│            DraHost Installer completed successfully           │%s\n' "${C_BOLD}${C_GREEN}" "$C_RESET"
    printf '%s╰──────────────────────────────────────────────────────────────╯%s\n\n' "${C_BOLD}${C_GREEN}" "$C_RESET"
    printf '  %sPterodactyl Panel%s  %s\n' "$C_BOLD" "$C_RESET" "$panel_url"
    printf '  %sAdmin user%s          %s <%s>\n' "$C_BOLD" "$C_RESET" "${ADMIN_USERNAME:-?}" "${ADMIN_EMAIL:-?}"
    printf '  %sPassword%s            not stored by the installer (you entered it during setup)\n' "$C_BOLD" "$C_RESET"
    printf '  %sWings node%s          %s (Panel node #%s, TLS enabled, behind_proxy=false)\n' "$C_BOLD" "$C_RESET" "$node_url" "${NODE_ID:-?}"
    if [[ "$ingress" == "tunnel" ]]; then
        printf '  %sIngress%s             cloudflare tunnel (outbound cloudflared; Panel origin https://127.0.0.1:443, Wings origin https://127.0.0.1:%s)\n' "$C_BOLD" "$C_RESET" "${DAEMON_PORT:-8443}"
    else
        printf '  %sIngress%s             direct (DNS-only A records; inbound 80/443/%s)\n' "$C_BOLD" "$C_RESET" "${DAEMON_PORT:-8080}"
    fi
    printf '  %sGame allocations%s    %s-%s on %s (TCP+UDP), SFTP %s/tcp\n' "$C_BOLD" "$C_RESET" "$NODE_ALLOC_RANGE_START" "$NODE_ALLOC_RANGE_END" "$PUBLIC_IPV4" "$WINGS_SFTP_PORT"
    case "$theme_status" in
        preview)
            printf '  %sDraHost UI preview%s   https://%s%s\n' "$C_BOLD" "$C_RESET" "$PANEL_DOMAIN" "$preview_path"
            printf '                         NOTE: the theme repository is a static HTML demo, served as a\n'
            printf '                         labelled preview. The real Pterodactyl Panel remains at /.\n'
            ;;
        skipped)     printf '  %sDraHost UI preview%s   skipped (THEME_MODE=skip)\n' "$C_BOLD" "$C_RESET" ;;
        failed)      printf '  %sDraHost UI preview%s   deployment failed (Panel unaffected; see log and --update --theme)\n' "$C_BOLD" "$C_RESET" ;;
        unsupported) printf '  %sDraHost UI preview%s   not deployed: repository contents unsupported (source kept at %s)\n' "$C_BOLD" "$C_RESET" "${THEME_SRC_DIR:-/opt/drahost-theme}" ;;
        *)           printf '  %sDraHost UI preview%s   status: %s\n' "$C_BOLD" "$C_RESET" "${theme_status:-unknown}" ;;
    esac
    case "$egg_status" in
        imported) printf '  %sEggs%s                %s egg(s) in nest "%s" (confirmed through the Panel API)\n' "$C_BOLD" "$C_RESET" "${EGG_IMPORTED_COUNT:-?}" "${EGG_NEST_NAME:-DraHost}" ;;
        skipped)  printf '  %sEggs%s                skipped by configuration\n' "$C_BOLD" "$C_RESET" ;;
        *)
            printf '  %sEggs%s                %sINCOMPLETE%s — source could not be resolved/validated. No egg was invented.\n' "$C_BOLD" "$C_RESET" "$C_YELLOW" "$C_RESET"
            printf '                         Retry later with a valid file: %sinstall.sh --resume --egg-file=/path/to/egg.json%s\n' "$C_DIM" "$C_RESET"
            ;;
    esac
    printf '  %sConfiguration%s       %s (mode 700; secrets in secrets.env mode 600)\n' "$C_BOLD" "$C_RESET" "$CONFIG_DIR"
    printf '  %sLog file%s            %s\n' "$C_BOLD" "$C_RESET" "${DRAHOST_LOG_FILE:-$LOG_DIR}"
    printf '  %sBackups%s             %s (create with: install.sh --backup)\n' "$C_BOLD" "$C_RESET" "$BACKUP_DIR"
    printf '  %sVerify again%s        install.sh --verify\n' "$C_BOLD" "$C_RESET"
    printf '\n  Next steps:\n'
    printf '    1. Sign in at %s and create your first server using the seeded nest(s).\n' "$panel_url"
    if [[ "$ingress" == "tunnel" ]]; then
        printf '    2. Cloudflare Tunnel handles Panel/Wings HTTPS outbound. In Zero Trust, keep the public\n'
        printf '       hostnames %s -> https://127.0.0.1:443 and %s -> https://127.0.0.1:%s.\n' "${PANEL_DOMAIN:-panel}" "${NODE_DOMAIN:-node}" "${DAEMON_PORT:-8443}"
        printf '       Inbound ports 80/443/%s are not needed; SFTP/allocation ports still require direct reachability.\n' "${DAEMON_PORT:-8443}"
    else
        printf '    2. Keep Cloudflare records for %s and %s DNS-only (grey cloud) so Wings is reachable.\n' "${PANEL_DOMAIN:-panel}" "${NODE_DOMAIN:-node}"
    fi
    printf '    3. Schedule regular backups: install.sh --backup (backups are local under %s).\n' "$BACKUP_DIR"
    printf '    4. Review docs/troubleshooting.md if a browser check or game connection fails.\n\n'
}

cleanup_finalize() {
    cleanup_harden_permissions
    cleanup_runtime
    cleanup_summary
    return 0
}
