#!/usr/bin/env bash
# DraHost Installer - Wings binary and systemd unit installation.
# Wings is installed and enabled here but intentionally NOT started until the
# node configuration and TLS certificates exist (see modules/ssl.sh).

WINGS_DOWNLOAD_URL=""
WINGS_EXPECTED_SHA256=""

wings_marker_file() { printf '%s/wings.managed' "$CONFIG_DIR"; }

wings_is_managed() {
    local marker
    marker=$(wings_marker_file)
    [[ -f "$marker" ]] || return 1
    [[ "$(cat "$marker" 2>/dev/null)" == "$WINGS_CONFIG_FILE" ]]
}

wings_mark_managed() {
    if dry_run_skip "mark Wings installation as DraHost-managed"; then return 0; fi
    mkdir -p "$CONFIG_DIR"
    chmod 700 "$CONFIG_DIR"
    printf '%s\n' "$WINGS_CONFIG_FILE" > "$(wings_marker_file)"
    chmod 600 "$(wings_marker_file)"
}

wings_arch() {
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

wings_expected_sha256() {
    case "$(wings_arch)" in
        amd64) printf '%s' "${WINGS_SHA256_AMD64:-}" ;;
        arm64) printf '%s' "${WINGS_SHA256_ARM64:-}" ;;
        *) return 1 ;;
    esac
}

wings_download_url() {
    printf 'https://github.com/%s/releases/download/v%s/wings_linux_%s' \
        "${WINGS_REPO:-pterodactyl/wings}" "${WINGS_VERSION}" "$(wings_arch)"
}

wings_install_binary() {
    local arch url expected tmp actual
    arch=$(wings_arch) || die "Unsupported architecture for Wings: $(uname -m)" 7
    url=$(wings_download_url)
    expected=$(wings_expected_sha256)
    if [[ -z "$expected" ]]; then
        die "No pinned SHA256 configured for Wings ${WINGS_VERSION} (${arch})." 7
    fi
    if [[ -x "$WINGS_BIN" ]] && [[ "$(file_sha256 "$WINGS_BIN" 2>/dev/null || true)" == "${expected,,}" ]]; then
        ok "Wings v${WINGS_VERSION} (${arch}) is already installed at ${WINGS_BIN} (checksum verified)."
        return 0
    fi
    if dry_run_skip "download Wings v${WINGS_VERSION} (${arch}) from ${url}, verify SHA256, install to ${WINGS_BIN}"; then
        return 0
    fi
    tmp="${DRAHOST_TMP}/wings_linux_${arch}"
    download_verified "$url" "$tmp" "$expected" "Wings v${WINGS_VERSION} (${arch})" || {
        die "Failed to download or verify Wings v${WINGS_VERSION}: ${DRAHOST_LAST_ERROR:-unknown error}" 7
    }
    actual=$(file_sha256 "$tmp")
    if [[ "${actual,,}" != "${expected,,}" ]]; then
        die "Wings binary checksum mismatch (expected ${expected}, got ${actual})." 7
    fi
    install -m 0755 -o root -g root "$tmp" "$WINGS_BIN" || die "Could not install Wings binary to ${WINGS_BIN}." 7
    rm -f "$tmp"
    if ! "$WINGS_BIN" --version >/dev/null 2>&1; then
        # Some builds print version to stdout/stderr with a non-zero exit when no config exists;
        # only warn if the binary cannot be executed at all.
        if ! "$WINGS_BIN" version >/dev/null 2>&1 && [[ ! -x "$WINGS_BIN" ]]; then
            die "Installed Wings binary is not executable." 7
        fi
    fi
    ok "Wings v${WINGS_VERSION} (${arch}) installed to ${WINGS_BIN} (SHA256 verified)."
    return 0
}

wings_install_unit() {
    if dry_run_skip "create ${WINGS_CONF_DIR}, data directories and wings.service (enabled, not yet started)"; then
        return 0
    fi
    mkdir -p "$WINGS_CONF_DIR" "$WINGS_DATA_DIR"
    chmod 700 "$WINGS_CONF_DIR"
    chmod 755 "$WINGS_DATA_DIR"
    # Ensure the runtime directory for the unit's PID file exists on boot.
    mkdir -p /run/wings
    chmod 755 /run/wings

    render_template "${DRAHOST_ROOT_DIR}/assets/templates/wings.service.tpl" > "${DRAHOST_TMP}/wings.service"
    write_file_mode /etc/systemd/system/wings.service 644 root:root < "${DRAHOST_TMP}/wings.service" || return 1
    run_logged "reload systemd units (wings)" systemctl daemon-reload || return 1
    run_logged "enable wings.service (start deferred until TLS + config exist)" systemctl enable wings.service || {
        warn "Could not enable wings.service."
        return 1
    }
    ok "wings.service installed and enabled (not started yet: waiting for node config and TLS certificates)."
    return 0
}

wings_stage() {
    # Guard against taking over an existing Wings setup without approval.
    local existing=0
    [[ -x "$WINGS_BIN" || -s "$WINGS_CONFIG_FILE" || -f /etc/systemd/system/wings.service ]] && existing=1
    if (( existing )) && ! wings_is_managed; then
        if [[ "${WINGS_REPLACE_APPROVED:-0}" != "1" && "${DRAHOST_REPLACE_WINGS:-0}" != "1" ]]; then
            if (( DRAHOST_NONINTERACTIVE )); then
                die "An existing Wings binary/config/unit was found and is not DraHost-managed. Re-run with DRAHOST_REPLACE_WINGS=1 only if you accept that Wings config/binary will be replaced (a backup is created later on restore/update)." 7
            fi
            confirm_typed "Existing Wings files were found (${WINGS_BIN}, ${WINGS_CONFIG_FILE} or wings.service). Continuing will replace the Wings binary/unit and regenerate config.yml." "REPLACE-WINGS" || die "Aborted: existing Wings installation left untouched." 7
        fi
        wings_mark_managed
    fi
    wings_mark_managed
    wings_install_binary || return 1
    wings_install_unit || return 1
    return 0
}
