#!/usr/bin/env bash
# DraHost Installer - Pterodactyl Panel installation (official v1.x flow).

PANEL_DOWNLOAD_URL="https://github.com/${PANEL_REPO:-pterodactyl/panel}/releases/download/v${PANEL_VERSION}/panel.tar.gz"
PANEL_NGINX_SITE="drahost-panel"
PANEL_WWW_URL=""
PANEL_HELPER_PHP=""

panel_marker_file() { printf '%s/panel.managed' "$CONFIG_DIR"; }

# True only when this installer created/owns the Panel directory.
panel_is_ours() {
    local marker
    marker=$(panel_marker_file)
    [[ -f "$marker" ]] || return 1
    [[ "$(cat "$marker" 2>/dev/null)" == "$PANEL_DIR" ]]
}

panel_mark_ours() {
    if dry_run_skip "mark Panel directory $PANEL_DIR as DraHost-managed"; then return 0; fi
    mkdir -p "$CONFIG_DIR"
    chmod 700 "$CONFIG_DIR"
    printf '%s\n' "$PANEL_DIR" > "$(panel_marker_file)"
    chmod 600 "$(panel_marker_file)"
}

# Run lib/panel-helper.php with the configured PHP binary.
panel_helper() {
    local php="${PHP_BIN:-}"
    if [[ -z "$php" ]]; then
        php=$(command -v "php${PHP_VERSION}" 2>/dev/null || command -v php 2>/dev/null || true)
    fi
    if [[ -z "$php" ]]; then
        echo '{"ok":false,"error":"PHP binary not found"}' >&2
        return 127
    fi
    local rc=0
    "$php" "${DRAHOST_ROOT_DIR}/lib/panel-helper.php" "$@" "--panel-dir=${PANEL_DIR}" || rc=$?
    # The helper runs as root and bootstraps Laravel, which may create log/cache
    # files in storage or bootstrap/cache. Never leave those root-owned, or the
    # www-data FPM worker loses write access.
    if [[ -n "${PANEL_DIR:-}" && -d "${PANEL_DIR}/storage" ]]; then
        local d
        for d in "${PANEL_DIR}/storage" "${PANEL_DIR}/bootstrap/cache"; do
            [[ -d "$d" ]] || continue
            find "$d" -user root -exec chown "${PANEL_USER:-www-data}:${PANEL_GROUP:-www-data}" {} + 2>/dev/null || true
        done
    fi
    return "$rc"
}

# Helper call that writes its JSON result to a 0600 file and reports errors.
# usage: panel_helper_call <result_file> <description> <helper args...>
panel_helper_call() {
    local result_file="$1" description="$2"; shift 2
    local rc=0 err_file="${result_file}.stderr"
    rm -f "$result_file" "$err_file"
    panel_helper "$@" --output="$result_file" > /dev/null 2> "$err_file" || rc=$?
    if (( rc != 0 )); then
        DRAHOST_OPERATION="$description"
        local msg=""
        if [[ -s "$result_file" ]]; then
            msg=$(json_get "$result_file" error "" 2>/dev/null || true)
        fi
        if [[ -z "$msg" && -s "$err_file" ]]; then
            msg=$(head -c 800 "$err_file")
        fi
        DRAHOST_LAST_ERROR="${msg:-panel helper exited with code $rc}"
        log_error "$description failed (rc=$rc): $(redact_string "$DRAHOST_LAST_ERROR")"
    fi
    rm -f "$err_file"
    return "$rc"
}

panel_ensure_not_foreign() {
    if [[ -d "$PANEL_DIR" ]] && [[ -n "$(ls -A "$PANEL_DIR" 2>/dev/null)" ]] && ! panel_is_ours; then
        die "Existing files found in ${PANEL_DIR} that were not created by DraHost Installer. Refusing to overwrite an existing Pterodactyl Panel installation. Move or back it up manually, then re-run." 3
    fi
}

panel_download() {
    local archive="${DRAHOST_TMP}/panel-${PANEL_VERSION}.tar.gz"
    if [[ -f "$archive" && -n "${PANEL_SHA256:-}" && "$(file_sha256 "$archive")" == "${PANEL_SHA256,,}" ]]; then
        log_info "Using already-downloaded Panel archive ${archive} (checksum verified)."
        return 0
    fi
    if dry_run_skip "download Pterodactyl Panel v${PANEL_VERSION} from ${PANEL_DOWNLOAD_URL} and verify SHA256"; then
        return 0
    fi
    download_verified "$PANEL_DOWNLOAD_URL" "$archive" "${PANEL_SHA256:-}" "Pterodactyl Panel v${PANEL_VERSION}" || {
        die "Failed to download or verify Pterodactyl Panel v${PANEL_VERSION}: ${DRAHOST_LAST_ERROR:-unknown error}" 4
    }
    ok "Downloaded Pterodactyl Panel v${PANEL_VERSION} (SHA256 verified)."
    return 0
}

panel_extract() {
    local archive="${DRAHOST_TMP}/panel-${PANEL_VERSION}.tar.gz"
    if dry_run_skip "extract Pterodactyl Panel into ${PANEL_DIR}"; then return 0; fi
    panel_mark_ours
    mkdir -p "$PANEL_DIR"
    run_logged "extract Panel archive" tar -xzf "$archive" -C "$PANEL_DIR" || {
        die "Failed to extract the Panel archive: ${DRAHOST_LAST_ERROR:-unknown error}" 4
    }
    if [[ ! -f "$PANEL_DIR/artisan" || ! -f "$PANEL_DIR/composer.json" ]]; then
        die "Extracted Panel archive does not look like a Pterodactyl Panel release (missing artisan/composer.json)." 4
    fi
    if [[ ! -f "$PANEL_DIR/.env.example" ]]; then
        die "Extracted Panel archive is missing .env.example." 4
    fi
    return 0
}

panel_composer_install() {
    if dry_run_skip "run composer install for the Panel"; then return 0; fi
    local composer_bin
    composer_bin=$(command -v composer 2>/dev/null || true)
    if [[ -z "$composer_bin" ]]; then
        die "Composer is not installed; cannot install Panel dependencies." 4
    fi
    if ! run_in_dir_logged "composer install (no-dev, optimized autoloader)" "$PANEL_DIR" \
        env COMPOSER_ALLOW_SUPERUSER=1 COMPOSER_HOME="${DRAHOST_TMP}/composer" COMPOSER_CACHE_DIR="${DRAHOST_TMP}/composer-cache" \
        "$PHP_BIN" "$composer_bin" install --no-dev --optimize-autoloader --no-interaction --no-progress --prefer-dist; then
        die "composer install failed for the Panel. Last output: $(printf '%s' "${DRAHOST_LAST_ERROR:-}" | tail -c 500)" 4
    fi
    ok "Panel PHP dependencies installed."
    return 0
}

# Read a scalar value from a .env-style file without executing it.
_panel_env_read() {
    local file="$1" key="$2"
    [[ -f "$file" ]] || return 0
    awk -v k="$key" '
        index($0, k "=") == 1 { value = substr($0, length(k) + 2) }
        END {
            if (value ~ /^".*"$/ || value ~ /^\x27.*\x27$/) value = substr(value, 2, length(value) - 2)
            printf "%s", value
        }
    ' "$file"
}

# Generate a Laravel application key without booting the application.
# Equivalent to `php artisan key:generate` for the AES-256-CBC cipher:
# "base64:" followed by 32 cryptographically random bytes.
_panel_generate_app_key() {
    python3 -c 'import base64,secrets; print("base64:" + base64.b64encode(secrets.token_bytes(32)).decode())'
}

panel_write_env() {
    if dry_run_skip "write Panel .env and generate application key"; then return 0; fi
    local env_file="${PANEL_DIR}/.env" example="${PANEL_DIR}/.env.example"
    local app_key hashids_salt
    app_key=$(_panel_env_read "$env_file" APP_KEY)
    hashids_salt=$(_panel_env_read "$env_file" HASHIDS_SALT)

    # `php artisan key:generate` cannot be used here: panel .env sets
    # APP_ENVIRONMENT_ONLY=false, so Pterodactyl's SettingsServiceProvider
    # resolves the Encrypter during boot and fails with "No application
    # encryption key has been specified" while APP_KEY is still empty.
    # Generate a valid key up front, keep an existing one on resume, and write
    # it atomically with the rest of .env before any artisan command runs.
    if [[ -z "$app_key" ]]; then
        app_key=$(_panel_generate_app_key) || { die "Failed to generate a Laravel APP_KEY." 4; }
        if [[ ! "$app_key" =~ ^base64:[A-Za-z0-9+/]{43}=$ ]]; then
            die "Generated Laravel APP_KEY has an unexpected format." 4
        fi
    elif [[ "$app_key" != base64:* ]]; then
        die "Existing Panel APP_KEY in ${env_file} is not in base64 format; refusing to overwrite it." 4
    fi

    if [[ -z "$hashids_salt" || ${#hashids_salt} -lt 16 ]]; then
        hashids_salt=$(python3 -c 'import secrets,string; a=string.ascii_letters+string.digits; print("".join(secrets.choice(a) for _ in range(32)))')
    fi

    # Values are passed via environment variables, never on the command line.
    export DRAHOST_ENV_APP_KEY="$app_key"
    export DRAHOST_ENV_HASHIDS_SALT="$hashids_salt"
    export DRAHOST_ENV_APP_URL="https://${PANEL_DOMAIN}"
    export DRAHOST_ENV_APP_TIMEZONE="${PANEL_TIMEZONE:-UTC}"
    export DRAHOST_ENV_APP_LOCALE="${PANEL_LOCALE:-en}"
    export DRAHOST_ENV_APP_SERVICE_AUTHOR="${ADMIN_EMAIL}"
    export DRAHOST_ENV_DB_PASSWORD="${DB_PASSWORD}"
    export DRAHOST_ENV_MAIL_FROM_ADDRESS="noreply@${PANEL_DOMAIN}"
    export DRAHOST_DB_DATABASE="${DB_NAME}" DRAHOST_DB_USERNAME="${DB_USER}"
    export DRAHOST_TELEMETRY="${PANEL_TELEMETRY:-false}"

    local python_script="${DRAHOST_ROOT_DIR}/lib/env_writer.py"
    run_logged "write Panel environment file" python3 "$python_script" "$example" "$env_file" \
        APP_ENV=DRAHOST_APP_ENV \
        APP_DEBUG=DRAHOST_APP_DEBUG \
        APP_KEY=DRAHOST_ENV_APP_KEY \
        APP_URL=DRAHOST_ENV_APP_URL \
        APP_TIMEZONE=DRAHOST_ENV_APP_TIMEZONE \
        APP_LOCALE=DRAHOST_ENV_APP_LOCALE \
        APP_ENVIRONMENT_ONLY=DRAHOST_APP_ENVIRONMENT_ONLY \
        APP_SERVICE_AUTHOR=DRAHOST_ENV_APP_SERVICE_AUTHOR \
        LOG_CHANNEL=DRAHOST_LOG_CHANNEL \
        LOG_LEVEL=DRAHOST_LOG_LEVEL \
        DB_CONNECTION=DRAHOST_DB_CONNECTION \
        DB_HOST=DRAHOST_DB_HOST \
        DB_PORT=DRAHOST_DB_PORT \
        DB_DATABASE=DRAHOST_DB_DATABASE \
        DB_USERNAME=DRAHOST_DB_USERNAME \
        DB_PASSWORD=DRAHOST_ENV_DB_PASSWORD \
        REDIS_HOST=DRAHOST_REDIS_HOST \
        REDIS_PASSWORD=DRAHOST_REDIS_PASSWORD \
        REDIS_PORT=DRAHOST_REDIS_PORT \
        CACHE_DRIVER=DRAHOST_CACHE_DRIVER \
        QUEUE_CONNECTION=DRAHOST_QUEUE_CONNECTION \
        SESSION_DRIVER=DRAHOST_SESSION_DRIVER \
        SESSION_SECURE_COOKIE=DRAHOST_SESSION_SECURE_COOKIE \
        HASHIDS_SALT=DRAHOST_ENV_HASHIDS_SALT \
        HASHIDS_LENGTH=DRAHOST_HASHIDS_LENGTH \
        MAIL_MAILER=DRAHOST_MAIL_MAILER \
        MAIL_FROM_ADDRESS=DRAHOST_ENV_MAIL_FROM_ADDRESS \
        MAIL_FROM_NAME=DRAHOST_MAIL_FROM_NAME \
        PTERODACTYL_TELEMETRY_ENABLED=DRAHOST_TELEMETRY \
        || die "Failed to write Panel .env: ${DRAHOST_LAST_ERROR:-unknown error}" 4

    # Remove the helper variables from the environment; secrets stay in memory only.
    unset DRAHOST_ENV_APP_KEY DRAHOST_ENV_HASHIDS_SALT DRAHOST_ENV_DB_PASSWORD DRAHOST_ENV_APP_SERVICE_AUTHOR DRAHOST_ENV_MAIL_FROM_ADDRESS
    unset DRAHOST_DB_DATABASE DRAHOST_DB_USERNAME DRAHOST_TELEMETRY

    local written_key
    written_key=$(_panel_env_read "$env_file" APP_KEY)
    if [[ -z "$written_key" || "$written_key" != base64:* ]]; then
        die "Panel APP_KEY was not written correctly." 4
    fi
    if [[ "$written_key" != "$app_key" ]]; then
        die "Panel APP_KEY in ${env_file} does not match the value that was written." 4
    fi
    chown root:"${PANEL_GROUP}" "$env_file" 2>/dev/null || true
    chmod 640 "$env_file"
    ok "Panel .env written (secure permissions, APP_KEY generated)."
    return 0
}

# Environment values for env_writer.py (declared separately for readability).
DRAHOST_APP_ENV="production"
DRAHOST_APP_DEBUG="false"
DRAHOST_APP_ENVIRONMENT_ONLY="false"
DRAHOST_LOG_CHANNEL="daily"
DRAHOST_LOG_LEVEL="info"
DRAHOST_DB_CONNECTION="mysql"
DRAHOST_DB_HOST="127.0.0.1"
DRAHOST_DB_PORT="3306"
DRAHOST_REDIS_HOST="127.0.0.1"
DRAHOST_REDIS_PASSWORD="null"
DRAHOST_REDIS_PORT="6379"
DRAHOST_CACHE_DRIVER="file"
DRAHOST_QUEUE_CONNECTION="redis"
DRAHOST_SESSION_DRIVER="file"
DRAHOST_SESSION_SECURE_COOKIE="true"
DRAHOST_HASHIDS_LENGTH="8"
DRAHOST_MAIL_MAILER="log"
DRAHOST_MAIL_FROM_NAME="DraHost"
export DRAHOST_APP_ENV DRAHOST_APP_DEBUG DRAHOST_APP_ENVIRONMENT_ONLY DRAHOST_LOG_CHANNEL DRAHOST_LOG_LEVEL \
    DRAHOST_DB_CONNECTION DRAHOST_DB_HOST DRAHOST_DB_PORT DRAHOST_REDIS_HOST DRAHOST_REDIS_PASSWORD DRAHOST_REDIS_PORT \
    DRAHOST_CACHE_DRIVER DRAHOST_QUEUE_CONNECTION DRAHOST_SESSION_DRIVER DRAHOST_SESSION_SECURE_COOKIE \
    DRAHOST_HASHIDS_LENGTH DRAHOST_MAIL_MAILER DRAHOST_MAIL_FROM_NAME

panel_migrate() {
    if dry_run_skip "run Panel database migrations and seeders"; then return 0; fi
    if ! run_in_dir_logged "php artisan migrate --seed --force" "$PANEL_DIR" \
        "$PHP_BIN" artisan migrate --seed --force --no-interaction; then
        die "Panel database migration failed: $(printf '%s' "${DRAHOST_LAST_ERROR:-}" | tail -c 600)" 4
    fi
    ok "Panel database schema and default nests/eggs seeded."
    return 0
}

panel_set_permissions() {
    if dry_run_skip "set Panel file ownership and permissions"; then return 0; fi
    chown -R "${PANEL_USER}:${PANEL_GROUP}" "$PANEL_DIR" || return 1
    if [[ -d "${PANEL_DIR}/storage" ]]; then
        find "${PANEL_DIR}/storage" -type d -exec chmod 755 {} + 2>/dev/null || true
        find "${PANEL_DIR}/storage" -type f -exec chmod 644 {} + 2>/dev/null || true
    fi
    if [[ -d "${PANEL_DIR}/bootstrap/cache" ]]; then
        chmod -R 755 "${PANEL_DIR}/bootstrap/cache" || true
    fi
    if [[ -f "${PANEL_DIR}/.env" ]]; then
        chown root:"${PANEL_GROUP}" "${PANEL_DIR}/.env" 2>/dev/null || true
        chmod 640 "${PANEL_DIR}/.env"
    fi
    return 0
}

panel_ensure_admin() {
    if dry_run_skip "create the Panel administrator account"; then return 0; fi
    local pw_file="${DRAHOST_TMP}/admin-password.txt"
    local result="${DRAHOST_TMP}/helper-admin.json"
    umask 077
    printf '%s' "$ADMIN_PASSWORD" > "$pw_file"
    chmod 600 "$pw_file"
    local rc=0
    panel_helper_call "$result" "create Panel administrator" \
        ensure-admin \
        "--email=${ADMIN_EMAIL}" \
        "--username=${ADMIN_USERNAME}" \
        "--first-name=${ADMIN_FIRSTNAME:-DraHost}" \
        "--last-name=${ADMIN_LASTNAME:-Admin}" \
        "--password-file=${pw_file}" \
        "--admin=1" || rc=$?
    shred_secret_file "$pw_file"
    if (( rc != 0 )); then
        local msg
        msg=$(json_get "$result" error "" 2>/dev/null || true)
        shred_secret_file "$result"
        die "Could not create the Panel administrator: ${msg:-unknown error}" 4
    fi
    ADMIN_USER_ID=$(json_get "$result" id "")
    local created
    created=$(json_get "$result" created "")
    shred_secret_file "$result"
    if [[ -z "$ADMIN_USER_ID" ]]; then
        die "Panel administrator helper returned no user id." 4
    fi
    config_set ADMIN_USER_ID "$ADMIN_USER_ID"
    if [[ "$created" == "true" ]]; then
        ok "Panel administrator '${ADMIN_USERNAME}' <${ADMIN_EMAIL}> created (id ${ADMIN_USER_ID})."
    else
        ok "Panel administrator '${ADMIN_USERNAME}' already exists (id ${ADMIN_USER_ID}); password left unchanged."
    fi
    return 0
}

# Creates (or re-reads) the least-privilege Application API key. The key is
# kept in the PANEL_API_KEY shell variable (registered for redaction) and is
# never written to config.env, logs, or argv.
panel_ensure_api_key() {
    if dry_run_skip "create least-privilege Panel Application API key"; then
        PANEL_API_KEY="dry-run-api-key"
        return 0
    fi
    local result="${DRAHOST_TMP}/helper-apikey.json"
    local rc=0
    panel_helper_call "$result" "create Panel application API key" \
        ensure-api-key "--user-id=${ADMIN_USER_ID}" "--memo=DraHost Installer" || rc=$?
    if (( rc != 0 )); then
        local msg
        msg=$(json_get "$result" error "" 2>/dev/null || true)
        shred_secret_file "$result"
        die "Could not create the Panel API key: ${msg:-unknown error}" 4
    fi
    PANEL_API_KEY=$(json_get "$result" key "")
    PANEL_API_KEY_ID=$(json_get "$result" identifier "")
    local created
    created=$(json_get "$result" created "")
    shred_secret_file "$result"
    if [[ -z "$PANEL_API_KEY" || "$PANEL_API_KEY" != ptla_* ]]; then
        die "Panel API key helper returned an unexpected key format." 4
    fi
    register_secret "$PANEL_API_KEY"
    config_set PANEL_API_KEY_ID "$PANEL_API_KEY_ID"
    log_info "Panel Application API key ready (identifier ${PANEL_API_KEY_ID}, created=${created:-false})."
    return 0
}

panel_install_queue_and_cron() {
    if dry_run_skip "install pteroq systemd service and scheduler cron"; then return 0; fi
    local php_bin="${PHP_BIN:-/usr/bin/php${PHP_VERSION}}"
    TPL_PHP_BIN="$php_bin" render_template "${DRAHOST_ROOT_DIR}/assets/templates/pteroq.service.tpl" > "${DRAHOST_TMP}/pteroq.service"
    write_file_mode /etc/systemd/system/pteroq.service 644 root:root < "${DRAHOST_TMP}/pteroq.service" || return 1

    TPL_PHP_BIN="$php_bin" render_template "${DRAHOST_ROOT_DIR}/assets/templates/pterodactyl-cron.tpl" > "${DRAHOST_TMP}/pterodactyl.cron"
    write_file_mode /etc/cron.d/pterodactyl 644 root:root < "${DRAHOST_TMP}/pterodactyl.cron" || return 1

    run_logged "reload systemd units" systemctl daemon-reload || return 1
    run_logged "enable and start pteroq" systemctl enable --now pteroq.service || {
        warn "pteroq.service failed to start: $(systemctl status pteroq --no-pager -l 2>&1 | tail -n 8)"
        return 1
    }
    sleep 1
    if ! systemctl is-active --quiet pteroq.service; then
        DRAHOST_LAST_ERROR=$(journalctl -u pteroq.service -n 20 --no-pager 2>&1 || true)
        warn "pteroq.service is not active after start."
        return 1
    fi
    ok "Queue worker (pteroq.service) is running; scheduler cron installed."
    return 0
}

panel_write_nginx_http() {
    if dry_run_skip "write temporary HTTP Panel Nginx vhost"; then return 0; fi
    mkdir -p "${THEME_NGINX_DIR}" "${ACME_WEBROOT}"
    chmod 755 "${THEME_NGINX_DIR}" "${ACME_WEBROOT}"
    if [[ ! -f "${THEME_NGINX_DIR}/00-placeholder.conf" ]]; then
        printf '# DraHost theme snippet directory (populated when the static preview is enabled)\n' > "${THEME_NGINX_DIR}/00-placeholder.conf"
        chmod 644 "${THEME_NGINX_DIR}/00-placeholder.conf"
    fi
    local target="${NGINX_SITES_AVAILABLE}/${PANEL_NGINX_SITE}.conf"
    TPL_PANEL_DOMAIN="$PANEL_DOMAIN" TPL_ACME_WEBROOT="$ACME_WEBROOT" TPL_PHP_VERSION="$PHP_VERSION" \
        TPL_THEME_NGINX_DIR="$THEME_NGINX_DIR" \
        render_template "${DRAHOST_ROOT_DIR}/assets/templates/nginx-panel-http.conf.tpl" > "${DRAHOST_TMP}/panel-http.conf"
    write_file_mode "$target" 644 root:root < "${DRAHOST_TMP}/panel-http.conf" || return 1
    ln -sfn "$target" "${NGINX_SITES_ENABLED}/${PANEL_NGINX_SITE}.conf"
    if ! run_logged "nginx config test" nginx -t; then
        die "Nginx configuration test failed after writing the Panel vhost: $(printf '%s' "${DRAHOST_LAST_ERROR:-}" | tail -c 500)" 4
    fi
    run_logged "reload nginx" systemctl reload nginx || run_logged "restart nginx" systemctl restart nginx || {
        die "Could not reload Nginx." 4
    }
    ok "Panel HTTP vhost active for ${PANEL_DOMAIN} (ACME-ready)."
    return 0
}

panel_check_http_local() {
    # Follows redirects to the login page using Host resolution to 127.0.0.1.
    local scheme="${1:-http}" port="${2:-80}" body="${DRAHOST_TMP}/panel-health.html"
    local code
    code=$(curl -sS -L -o "$body" -w '%{http_code}' --connect-timeout 5 --max-time 25 \
        --resolve "${PANEL_DOMAIN}:${port}:127.0.0.1" "${scheme}://${PANEL_DOMAIN}/" 2>"${body}.err" || true)
    if [[ "$code" != "200" ]]; then
        DRAHOST_LAST_ERROR="Panel health check returned HTTP ${code:-none} ($(cat "${body}.err" 2>/dev/null || true))"
        log_error "$DRAHOST_LAST_ERROR"
        return 1
    fi
    if ! grep -qi 'pterodactyl\|<title' "$body"; then
        DRAHOST_LAST_ERROR="Panel health check returned HTTP 200 but the page did not look like Pterodactyl."
        log_error "$DRAHOST_LAST_ERROR"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Stage entry point
# ---------------------------------------------------------------------------
panel_setup() {
    panel_ensure_not_foreign

    if [[ -f "${PANEL_DIR}/artisan" ]] && [[ -f "${PANEL_DIR}/.env" ]] && panel_is_ours; then
        info "Resuming a DraHost-managed Panel installation at ${PANEL_DIR} (files are not re-downloaded)."
    else
        info "Installing Pterodactyl Panel v${PANEL_VERSION} into ${PANEL_DIR}..."
        panel_download || return 1
        panel_extract || return 1
    fi

    if [[ ! -d "${PANEL_DIR}/vendor" || ! -f "${PANEL_DIR}/vendor/autoload.php" ]]; then
        panel_composer_install || return 1
    else
        log_info "Panel vendor directory already present; verifying dependencies with composer install."
        panel_composer_install || return 1
    fi

    DB_PASSWORD="${DB_PASSWORD:-${DB_PASSWORD_SECRET:-}}"
    [[ -n "$DB_PASSWORD" ]] || die "Database password is missing; cannot write Panel .env." 4

    panel_write_env || return 1
    panel_migrate || return 1
    panel_set_permissions || return 1
    panel_ensure_admin || return 1
    panel_ensure_api_key || return 1
    panel_install_queue_and_cron || return 1
    panel_set_permissions || return 1
    panel_write_nginx_http || return 1

    if ! dry_run_skip "verify Panel health over HTTP"; then
        if ! panel_check_http_local http 80; then
            die "Panel is installed but the health check failed: ${DRAHOST_LAST_ERROR}" 4
        fi
        ok "Panel responds with HTTP 200 on http://${PANEL_DOMAIN} (login page)."
    fi
    config_set PANEL_MANAGED 1
    config_set PANEL_INSTALLED_VERSION "$PANEL_VERSION"
    return 0
}
