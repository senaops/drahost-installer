#!/usr/bin/env bash
# DraHost Installer - MariaDB database provisioning for the Panel.

DB_NAME="${DB_NAME:-panel}"
DB_USER="${DB_USER:-pterodactyl}"
DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-3306}"
DB_PASSWORD="${DB_PASSWORD:-}"

database_client() {
    if command -v mariadb >/dev/null 2>&1; then printf 'mariadb'; else printf 'mysql'; fi
}

database_ensure_service() {
    if dry_run_skip "enable and start MariaDB"; then return 0; fi
    run_logged "enable and start MariaDB" systemctl enable --now mariadb || return 1
    return 0
}

# Generate/reuse credentials and create the database + user.
database_setup() {
    local client
    client=$(database_client)
    DB_PASSWORD="${DB_PASSWORD:-${DB_PASSWORD_SECRET:-}}"
    if [[ -z "$DB_PASSWORD" ]]; then
        DB_PASSWORD=$(random_hex 24)
    fi
    register_secret "$DB_PASSWORD"
    secret_set DB_PASSWORD "$DB_PASSWORD"
    config_set DB_NAME "$DB_NAME"
    config_set DB_USER "$DB_USER"
    config_set DB_HOST "$DB_HOST"
    config_set DB_PORT "$DB_PORT"

    if dry_run_skip "create MariaDB database '${DB_NAME}' and user '${DB_USER}'@'${DB_HOST}'"; then
        return 0
    fi

    local output rc=0
    output=$("$client" -u root <<SQL 2>&1
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '${DB_USER}'@'${DB_HOST}' IDENTIFIED BY '${DB_PASSWORD}';
ALTER USER '${DB_USER}'@'${DB_HOST}' IDENTIFIED BY '${DB_PASSWORD}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'${DB_HOST}' WITH GRANT OPTION;
FLUSH PRIVILEGES;
SQL
) || rc=$?
    if (( rc != 0 )); then
        DRAHOST_LAST_ERROR="$output"
        log_error "Database provisioning failed: $(redact_string "$output")"
        return 1
    fi
    ok "MariaDB database '${DB_NAME}' and user '${DB_USER}'@'${DB_HOST}' are ready."
    return 0
}

database_verify() {
    local client
    client=$(database_client)
    if ! MYSQL_PWD="$DB_PASSWORD" "$client" -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" "$DB_NAME" -e 'SELECT 1' >/dev/null 2>&1; then
        log_error "Database verification failed: cannot connect as ${DB_USER}@${DB_HOST}/${DB_NAME}"
        return 1
    fi
    # Ensure MariaDB is not publicly exposed (127.0.0.1 / ::1 only).
    if command -v ss >/dev/null 2>&1; then
        local listeners
        listeners=$(ss -ltnH 2>/dev/null | awk '$4 ~ /:3306$/ {print $4}')
        while IFS= read -r addr; do
            [[ -z "$addr" ]] && continue
            case "$addr" in
                127.0.0.1:3306|\[::1\]:3306|*127.0.0.1:3306) ;;
                *) log_warn "MariaDB is listening on ${addr}; verify it is not publicly exposed." ;;
            esac
        done <<< "$listeners"
    fi
    return 0
}

# Write MariaDB/Redis bind configuration safety checks used by verify.
database_public_exposure_check() {
    local bad=0
    if command -v ss >/dev/null 2>&1; then
        local line
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            if [[ "$line" =~ (^|:)(3306|6379)$ && ! "$line" =~ (127\.0\.0\.1|::1|\[::1\]):(3306|6379)$ ]]; then
                bad=1
                log_warn "Database/cache port listening publicly: $line"
            fi
        done < <(ss -ltnH 2>/dev/null | awk '{print $4}' | grep -E ':(3306|6379)$' || true)
    fi
    return $bad
}
