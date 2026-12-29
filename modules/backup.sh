#!/usr/bin/env bash
# DraHost Installer - backup and restore.
# Backups live under ${BACKUP_DIR}/<UTC timestamp>-<type>/ (directory 0700,
# files 0600) and contain the Panel database, Panel files, Wings config,
# installer config/secrets/state, exported eggs and the theme preview.
# Backups are never created world-readable, never uploaded and never
# automatically deleted.

BACKUP_LAST_DIR=""
BACKUP_FORMAT="drahost-backup-v1"

_backup_db_dump() {
    local file="$1" dump err
    if command -v mariadb-dump >/dev/null 2>&1; then dump="mariadb-dump"
    elif command -v mysqldump >/dev/null 2>&1; then dump="mysqldump"
    else DRAHOST_LAST_ERROR="mariadb-dump/mysqldump not found"; return 1; fi
    err="${file}.err"
    ( umask 077; "$dump" -u root --single-transaction --quick --routines --triggers --events \
        --databases "${DB_NAME:-panel}" > "$file" ) 2>"$err"
    if [[ ! -s "$file" ]] && [[ -n "${DB_PASSWORD:-}" && -n "${DB_USER:-}" ]]; then
        # Fallback: connect as the Panel database user.
        ( umask 077; MYSQL_PWD="$DB_PASSWORD" "$dump" -h "${DB_HOST:-127.0.0.1}" -P "${DB_PORT:-3306}" \
            -u "$DB_USER" --single-transaction --quick --routines --triggers --events \
            --databases "${DB_NAME:-panel}" > "$file" ) 2>"$err"
    fi
    if [[ ! -s "$file" ]]; then
        DRAHOST_LAST_ERROR=$(cat "$err" 2>/dev/null || true)
        rm -f "$file" "$err"
        return 1
    fi
    rm -f "$err"
    chmod 600 "$file"
    return 0
}

_backup_write_manifest() {
    local dir="$1" type="$2" label="$3" manifest
    manifest="${dir}/manifest.txt"
    {
        printf 'format=%s\n' "$BACKUP_FORMAT"
        printf 'created_utc=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        printf 'type=%s\n' "$type"
        printf 'label=%s\n' "${label//$'\n'/ }"
        printf 'installer_version=%s\n' "${DRAHOST_VERSION:-unknown}"
        printf 'panel_version=%s\n' "${PANEL_VERSION:-unknown}"
        printf 'wings_version=%s\n' "${WINGS_VERSION:-unknown}"
        printf 'panel_domain=%s\n' "${PANEL_DOMAIN:-}"
        printf 'node_domain=%s\n' "${NODE_DOMAIN:-}"
        printf 'db_name=%s\n' "${DB_NAME:-}"
        printf 'files_sha256:\n'
        ( cd "$dir" && find . -type f ! -name manifest.txt -print0 2>/dev/null \
            | sort -z | xargs -0 -r sha256sum 2>/dev/null )
    } > "$manifest"
    chmod 600 "$manifest"
}

# backup_create <type> [label]
# Sets BACKUP_LAST_DIR and prints its path on stdout (last line).
backup_create() {
    local type="${1:-manual}" label="${2:-}" stamp dir
    type=$(printf '%s' "$type" | tr -cd 'a-z0-9_-')
    [[ -n "$type" ]] || type="manual"
    if dry_run_skip "create ${type} backup in ${BACKUP_DIR}"; then
        BACKUP_LAST_DIR="${BACKUP_DIR}/DRYRUN-${type}"
        return 0
    fi
    if [[ ! -d "${PANEL_DIR:-/var/www/pterodactyl}/vendor" && ! -f "${PANEL_DIR:-/var/www/pterodactyl}/artisan" && ! -f "$CONFIG_FILE" ]]; then
        warn "No DraHost-managed installation found to back up yet."
        return 1
    fi
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR" 2>/dev/null || true
    stamp=$(date -u '+%Y%m%d-%H%M%S')
    dir="${BACKUP_DIR}/${stamp}-${type}"
    local n=1
    while [[ -e "$dir" ]]; do dir="${BACKUP_DIR}/${stamp}-${type}-${n}"; n=$((n + 1)); done
    mkdir -m 700 "$dir" || return 1
    local failed=0

    # 1) Database
    if [[ -f "${PANEL_DIR:-/var/www/pterodactyl}/artisan" ]] && { command -v mariadb >/dev/null 2>&1 || command -v mysql >/dev/null 2>&1; }; then
        if ! _backup_db_dump "${dir}/database.sql"; then
            warn "Database dump failed: ${DRAHOST_LAST_ERROR:-unknown error}"
            failed=1
        fi
    fi

    # 2) Panel files (code + .env + storage symlink contents as-is)
    if [[ -d "$PANEL_DIR" ]] && [[ -n "$(ls -A "$PANEL_DIR" 2>/dev/null)" ]]; then
        if ! ( umask 077; tar -C "$PANEL_DIR" -czf "${dir}/panel-files.tar.gz" . ) 2>"${dir}/panel-files.err"; then
            warn "Panel files archive failed: $(cat "${dir}/panel-files.err" 2>/dev/null || true)"
            rm -f "${dir}/panel-files.tar.gz"
            failed=1
        fi
        rm -f "${dir}/panel-files.err"
        chmod 600 "${dir}/panel-files.tar.gz" 2>/dev/null || true
    fi

    # 3) Wings configuration
    if [[ -f "$WINGS_CONFIG_FILE" ]]; then
        cp -f "$WINGS_CONFIG_FILE" "${dir}/wings-config.yml" && chmod 600 "${dir}/wings-config.yml"
    fi

    # 4) Installer configuration, state and secrets (mode 700/600)
    mkdir -m 700 "${dir}/installer"
    local f base
    for f in "$CONFIG_FILE" "$STATE_FILE" "$SECRETS_FILE"; do
        [[ -f "$f" ]] || continue
        base=$(basename "$f")
        cp -f "$f" "${dir}/installer/${base}" && chmod 600 "${dir}/installer/${base}"
    done

    # 5) Egg exports (JSON) from the Panel nest managed by the installer
    if [[ -f "${PANEL_DIR:-/var/www/pterodactyl}/vendor/autoload.php" && -n "${EGG_NEST_NAME:-}" ]]; then
        mkdir -m 700 "${dir}/eggs"
        local egg_res="${DRAHOST_TMP:-/tmp}/backup-eggs.json"
        if panel_helper export-eggs "--nest-name=${EGG_NEST_NAME}" "--dir=${dir}/eggs" "--output=${egg_res}" >/dev/null 2>&1; then
            chmod 600 "${dir}/eggs"/*.json 2>/dev/null || true
        else
            rm -rf "${dir}/eggs" 2>/dev/null || true
            log_warn "Egg export skipped during backup (nest '${EGG_NEST_NAME}' may not exist yet)."
        fi
    fi

    # 6) Theme preview (if deployed)
    if [[ -d "${THEME_DEPLOY_DIR:-/var/www/drahost-theme}" ]] && [[ -n "$(ls -A "$THEME_DEPLOY_DIR" 2>/dev/null)" ]]; then
        if ! ( umask 077; tar -C "$THEME_DEPLOY_DIR" -czf "${dir}/theme-preview.tar.gz" . ) 2>/dev/null; then
            warn "Theme preview archive failed (continuing)."
            rm -f "${dir}/theme-preview.tar.gz"
        fi
        chmod 600 "${dir}/theme-preview.tar.gz" 2>/dev/null || true
    fi

    _backup_write_manifest "$dir" "$type" "$label"
    chmod -R go-rwx "$dir" 2>/dev/null || true
    BACKUP_LAST_DIR="$dir"
    if (( failed )); then
        warn "Backup created with errors at ${dir}. Review the log before relying on it."
        return 1
    fi
    ok "Backup created: ${dir} ($(du -sh "$dir" 2>/dev/null | awk '{print $1}'))"
    return 0
}

backup_list() {
    if [[ ! -d "$BACKUP_DIR" ]]; then
        info "No backups exist yet (${BACKUP_DIR} not found)."
        return 0
    fi
    local d found=0
    while IFS= read -r d; do
        [[ -d "$d" ]] || continue
        found=1
        local manifest="${d}/manifest.txt" typ created size
        typ=$(sed -n 's/^type=//p' "$manifest" 2>/dev/null | head -1)
        created=$(sed -n 's/^created_utc=//p' "$manifest" 2>/dev/null | head -1)
        size=$(du -sh "$d" 2>/dev/null | awk '{print $1}')
        printf '  %s  type=%-14s created=%s  size=%s\n' "$(basename "$d")" "${typ:-?}" "${created:-?}" "${size:-?}"
    done < <(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)
    (( found )) || info "No backups found in ${BACKUP_DIR}."
    return 0
}

_backup_reload_runtime_config() {
    if [[ -f "$CONFIG_FILE" ]]; then config_file_load "$CONFIG_FILE" || true; fi
    if [[ -f "$SECRETS_FILE" ]]; then secrets_load || true; fi
    if [[ -f "$STATE_FILE" ]]; then config_file_load "$STATE_FILE" || true; fi
    PANEL_DOMAIN="${PANEL_SUBDOMAIN:+${PANEL_SUBDOMAIN}.${BASE_DOMAIN}}"
    NODE_DOMAIN="${NODE_SUBDOMAIN:+${NODE_SUBDOMAIN}.${BASE_DOMAIN}}"
    if [[ -z "${CERTBOT_EMAIL:-}" && -n "${ADMIN_EMAIL:-}" ]]; then CERTBOT_EMAIL="$ADMIN_EMAIL"; fi
    if [[ -z "${PHP_BIN:-}" ]]; then
        PHP_BIN=$(command -v "php${PHP_VERSION:-8.3}" 2>/dev/null || command -v php 2>/dev/null || true)
    fi
    if [[ -s "/etc/letsencrypt/live/${PANEL_DOMAIN:-none}/fullchain.pem" ]]; then
        PANEL_SSL_ACTIVE=1; SSL_ACTIVE=1
    fi
    return 0
}

_backup_restore_installer_files() {
    local src="$1/installer" f
    mkdir -p "$CONFIG_DIR"
    chmod 700 "$CONFIG_DIR"
    for f in config.env state.env secrets.env; do
        if [[ -f "${src}/${f}" ]]; then
            install -m 600 -o root -g root "${src}/${f}" "${CONFIG_DIR}/${f}" || return 1
        fi
    done
    return 0
}

_backup_restore_panel_files() {
    local archive="$1/panel-files.tar.gz" stage="${PANEL_DIR}.restore.$$" old="${PANEL_DIR}.pre-restore.$$"
    [[ -f "$archive" ]] || return 0
    rm -rf "$stage" "$old"
    mkdir -p "$stage"
    if ! tar -xzf "$archive" -C "$stage"; then
        rm -rf "$stage"
        DRAHOST_LAST_ERROR="could not extract ${archive}"
        return 1
    fi
    if [[ ! -f "${stage}/artisan" || ! -f "${stage}/composer.json" ]]; then
        rm -rf "$stage"
        DRAHOST_LAST_ERROR="backup Panel archive is missing artisan/composer.json"
        return 1
    fi
    chown -R "${PANEL_USER:-www-data}:${PANEL_GROUP:-www-data}" "$stage" 2>/dev/null || true
    if [[ -f "${stage}/.env" ]]; then
        chown root:"${PANEL_GROUP:-www-data}" "${stage}/.env" 2>/dev/null || true
        chmod 640 "${stage}/.env"
    fi
    if [[ -d "$PANEL_DIR" ]]; then
        mv "$PANEL_DIR" "$old" || { rm -rf "$stage"; return 1; }
    fi
    if ! mv "$stage" "$PANEL_DIR"; then
        [[ -d "$old" ]] && mv "$old" "$PANEL_DIR"
        rm -rf "$stage"
        return 1
    fi
    rm -rf "$old"
    return 0
}

_backup_restore_db() {
    local dump="$1/database.sql" client
    [[ -f "$dump" ]] || return 0
    if command -v mariadb >/dev/null 2>&1; then client="mariadb"; else client="mysql"; fi
    if ! "$client" -u root < "$dump" 2>"${dump}.restore.err"; then
        DRAHOST_LAST_ERROR=$(cat "${dump}.restore.err" 2>/dev/null || true)
        rm -f "${dump}.restore.err"
        return 1
    fi
    rm -f "${dump}.restore.err"
    return 0
}

# Align the MariaDB password of the Panel user with the restored secrets file.
_backup_sync_db_password() {
    local client
    [[ -n "${DB_PASSWORD:-}" && -n "${DB_USER:-}" && -n "${DB_NAME:-}" ]] || return 0
    if command -v mariadb >/dev/null 2>&1; then client="mariadb"; else client="mysql"; fi
    "$client" -u root <<SQL >/dev/null 2>&1 || true
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '${DB_USER}'@'${DB_HOST:-127.0.0.1}' IDENTIFIED BY '${DB_PASSWORD}';
ALTER USER '${DB_USER}'@'${DB_HOST:-127.0.0.1}' IDENTIFIED BY '${DB_PASSWORD}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'${DB_HOST:-127.0.0.1}' WITH GRANT OPTION;
FLUSH PRIVILEGES;
SQL
    return 0
}

_backup_restart_services() {
    local unit
    for unit in mariadb redis-server "php${PHP_VERSION:-8.3}-fpm" nginx; do
        if systemctl list-unit-files "${unit}.service" >/dev/null 2>&1 && systemctl cat "${unit}.service" >/dev/null 2>&1; then
            run_logged "restart ${unit}" systemctl restart "$unit" >/dev/null 2>&1 || warn "Could not restart ${unit}."
        fi
    done
    if [[ -f /etc/systemd/system/pteroq.service ]]; then
        run_logged "restart pteroq" systemctl restart pteroq.service >/dev/null 2>&1 || warn "Could not restart pteroq."
    fi
    if [[ -s "$WINGS_CONFIG_FILE" ]] && systemctl list-unit-files wings.service >/dev/null 2>&1; then
        run_logged "restart wings" systemctl restart wings.service >/dev/null 2>&1 || warn "Could not restart wings."
    fi
    return 0
}

# Low-level restore from a backup directory (no prompts/backup creation).
_backup_restore_lowlevel() {
    local dir="$1"
    local client
    if command -v mariadb >/dev/null 2>&1; then client="mariadb"; else client="mysql"; fi
    # Ensure DB server is up.
    run_logged "start MariaDB for restore" systemctl start mariadb >/dev/null 2>&1 || true

    if systemctl is-active --quiet wings.service 2>/dev/null; then
        systemctl stop wings.service >/dev/null 2>&1 || true
    fi
    if [[ -f /etc/systemd/system/pteroq.service ]]; then
        systemctl stop pteroq.service >/dev/null 2>&1 || true
    fi

    if ! _backup_restore_panel_files "$dir"; then
        warn "Panel file restore failed: ${DRAHOST_LAST_ERROR:-unknown error}"
        return 1
    fi
    if ! _backup_restore_db "$dir"; then
        warn "Database restore failed: ${DRAHOST_LAST_ERROR:-unknown error}"
        return 1
    fi
    if [[ -f "$dir/wings-config.yml" ]]; then
        mkdir -p "$(dirname "$WINGS_CONFIG_FILE")"
        chmod 700 "$(dirname "$WINGS_CONFIG_FILE")" 2>/dev/null || true
        install -m 600 -o root -g root "$dir/wings-config.yml" "$WINGS_CONFIG_FILE" || return 1
    fi
    if [[ -d "$dir/installer" ]]; then
        _backup_restore_installer_files "$dir" || return 1
        _backup_reload_runtime_config
        _backup_sync_db_password || true
    fi
    if [[ -f "$dir/theme-preview.tar.gz" ]]; then
        local stage="${THEME_DEPLOY_DIR}.restore.$$"
        rm -rf "$stage"; mkdir -p "$stage"
        if tar -xzf "$dir/theme-preview.tar.gz" -C "$stage" 2>/dev/null; then
            chmod -R u=rwX,go=rX "$stage"
            rm -rf "${THEME_DEPLOY_DIR}.old.restore"
            if [[ -d "$THEME_DEPLOY_DIR" ]]; then mv "$THEME_DEPLOY_DIR" "${THEME_DEPLOY_DIR}.old.restore"; fi
            if mv "$stage" "$THEME_DEPLOY_DIR"; then rm -rf "${THEME_DEPLOY_DIR}.old.restore"; else rm -rf "$stage"; fi
        else
            rm -rf "$stage"
            warn "Theme preview archive could not be restored."
        fi
    fi
    _backup_restart_services
    return 0
}

backup_restore() {
    local src="${1:-}" confirm="${DRAHOST_RESTORE_CONFIRM:-}"
    if [[ -z "$src" ]]; then
        err "Usage: install.sh --restore <backup-directory>"
        return 2
    fi
    if [[ "$src" != /* ]]; then
        src="${BACKUP_DIR}/${src}"
    fi
    src="${src%/}"
    if [[ ! -d "$src" || ! -f "$src/manifest.txt" ]]; then
        err "Backup directory not found or missing manifest: ${src}"
        return 1
    fi
    if [[ "$(sed -n 's/^format=//p' "$src/manifest.txt" | head -1)" != "$BACKUP_FORMAT" ]]; then
        err "Unsupported or corrupt backup manifest in ${src}."
        return 1
    fi
    if dry_run_skip "restore backup ${src} (pre-restore backup + confirmation required)"; then
        return 0
    fi
    if [[ "$confirm" != "RESTORE" ]]; then
        if (( DRAHOST_NONINTERACTIVE )); then
            err "Restore in non-interactive mode requires DRAHOST_RESTORE_CONFIRM=RESTORE."
            return 2
        fi
        if ! confirm_typed "Restoring ${src} overwrites the Panel database, Panel files, Wings config and installer configuration on this server." "RESTORE"; then
            warn "Restore aborted (confirmation not given). Nothing was changed."
            return 1
        fi
    fi

    # Mandatory safety backup before any destructive step.
    info "Creating a pre-restore safety backup..."
    local pre_backup=""
    if backup_create "pre-restore" "before restoring $(basename "$src")"; then
        pre_backup="$BACKUP_LAST_DIR"
        ok "Pre-restore backup saved at ${pre_backup}."
    else
        die "Could not create a pre-restore safety backup. Refusing to restore." 10
    fi

    if ! _backup_restore_lowlevel "$src"; then
        local restore_error="${DRAHOST_LAST_ERROR:-unknown error}"
        warn "Restore from ${src} failed (${restore_error}); automatically rolling back to the pre-restore backup..."
        if _backup_restore_lowlevel "$pre_backup"; then
            die "Restore from ${src} failed and was rolled back; the server is back to its pre-restore state (backup: ${pre_backup})." 10
        fi
        die "Restore from ${src} failed and automatic rollback failed. Manually restore ${pre_backup} using --restore." 10
    fi
    # Post-restore health check; roll back automatically on failure.
    sleep 2
    local healthy=0
    if _backup_reload_runtime_config; then
        if cert_exists_for "$PANEL_DOMAIN" 2>/dev/null; then
            if panel_check_http_local https 443; then healthy=1; fi
        else
            if panel_check_http_local http 80; then healthy=1; fi
        fi
    fi
    if (( ! healthy )); then
        warn "Restored installation failed its health check (${DRAHOST_LAST_ERROR:-unknown}). Rolling back to the pre-restore backup..."
        if _backup_restore_lowlevel "$pre_backup"; then
            die "Restore from ${src} was rolled back; the server is back to its pre-restore state (backup: ${pre_backup})." 10
        fi
        die "Restore from ${src} failed and automatic rollback failed. Manually restore ${pre_backup} using --restore." 10
    fi
    ok "Restore from ${src} completed and the Panel passed its health check."
    info "A pre-restore safety backup was kept at ${pre_backup} (not deleted)."
    return 0
}
