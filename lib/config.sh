#!/usr/bin/env bash
# DraHost Installer - configuration & persistent state helpers.
# Config files are parsed without eval(); every file is written with mode 0600
# inside a 0700 directory.

CONFIG_FILE="${DRAHOST_CONFIG_FILE:-${CONFIG_DIR:-/etc/drahost}/config.env}"
STATE_FILE="${DRAHOST_STATE_FILE:-${CONFIG_DIR:-/etc/drahost}/state.env}"
SECRETS_FILE="${DRAHOST_SECRETS_FILE:-${CONFIG_DIR:-/etc/drahost}/secrets.env}"

# Keys that may be overridden from the environment even when a config file exists.
_ENV_SNAPSHOT_KEYS=()

config_init() {
    local lib_dir cfg_dir
    lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    cfg_dir="$(cd "$lib_dir/.." && pwd)"
    _ENV_SNAPSHOT_KEYS=()

    # Snapshot environment overrides before defaults/config file are applied.
    local name
    while IFS= read -r name; do
        [[ "$name" =~ ^(DRAHOST_|CF_|EGG_|THEME_|PANEL_|WINGS_|NODE_|DNS_|LOCATION_|DAEMON_|CERTBOT_|ENABLE_|ADMIN_|ACME_|NGINX_|BACKUP_|CONFIG_|LOG_|INGRESS_|TUNNEL_|CLOUDFLARED_|LETSENCRYPT_|LOCAL_|LE_|BASE_DOMAIN$|PHP_VERSION$|DOCKER_|HTTP_|UPDATE_CA_BIN$) ]] || continue
        # Internal paths are re-derived from DRAHOST_* / CONFIG_DIR on every init.
        case "$name" in CONFIG_FILE|STATE_FILE|SECRETS_FILE) continue ;; esac
        _ENV_SNAPSHOT_KEYS+=("$name")
    done < <(compgen -e)

    declare -A _env_saved=()
    for name in "${_ENV_SNAPSHOT_KEYS[@]}"; do
        _env_saved["$name"]="${!name}"
    done

    # shellcheck source=../config/defaults.conf
    source "$cfg_dir/config/defaults.conf"

    CONFIG_FILE="${DRAHOST_CONFIG_FILE:-$CONFIG_DIR/config.env}"
    STATE_FILE="${DRAHOST_STATE_FILE:-$CONFIG_DIR/state.env}"
    SECRETS_FILE="${DRAHOST_SECRETS_FILE:-$CONFIG_DIR/secrets.env}"

    if [[ -f "$CONFIG_FILE" ]]; then
        config_file_load "$CONFIG_FILE" || return 1
    fi

    # Re-apply explicit environment overrides (they win over the config file).
    for name in "${!_env_saved[@]}"; do
        printf -v "$name" '%s' "${_env_saved[$name]}"
    done
    unset _env_saved

    if [[ -f "$STATE_FILE" ]]; then
        state_load || true
    fi

    # Derived defaults
    PANEL_DOMAIN="${PANEL_SUBDOMAIN:+${PANEL_SUBDOMAIN}.${BASE_DOMAIN}}"
    NODE_DOMAIN="${NODE_SUBDOMAIN:+${NODE_SUBDOMAIN}.${BASE_DOMAIN}}"
    if [[ -z "${CERTBOT_EMAIL:-}" && -n "${ADMIN_EMAIL:-}" ]]; then
        CERTBOT_EMAIL="$ADMIN_EMAIL"
    fi
    export CONFIG_FILE STATE_FILE SECRETS_FILE
}

# Parse KEY=VALUE lines without eval. Supports simple single-quoted values
# (no embedded single quotes; config_set never produces them).
config_file_load() {
    local file="$1" line key value lineno=0
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line="${line%$'\r'}"
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        if [[ "$line" != *=* ]]; then
            log_warn "Ignoring malformed line $lineno in $file"
            continue
        fi
        key="${line%%=*}"
        value="${line#*=}"
        if [[ ! "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]]; then
            log_warn "Ignoring invalid key '$key' on line $lineno of $file"
            continue
        fi
        # Never let a config file redefine shell/runtime behaviour variables.
        if [[ "$key" =~ ^(PATH|IFS|ENV|BASH_ENV|BASHOPTS|SHELLOPTS|BASH_XTRACEFD|LD_PRELOAD|LD_LIBRARY_PATH|PS4|PROMPT_COMMAND|HOME|USER|PWD|OLDPWD|TMPDIR|GLOBIGNORE|CDPATH|FPATH|HISTFILE|PERL5OPT|PYTHONPATH|PYTHONSTARTUP|NODE_OPTIONS|RUBYOPT|GIT_SSH_COMMAND|EDITOR|VISUAL|PAGER|LESSOPEN|LESSCLOSE|SSH_AUTH_SOCK|XAUTHORITY|DRAHOST_SECRETS|DRAHOST_ROOT_DIR|DRAHOST_TMP|DRAHOST_LOG_FILE|DRAHOST_STAGE|DRAHOST_OPERATION|DRAHOST_LAST_OUTPUT|DRAHOST_LAST_ERROR|DRAHOST_VERSION|DRAHOST_BOOTSTRAPPED|CONFIG_FILE|STATE_FILE|SECRETS_FILE|BASH|FUNCNAME|GROUPS|SHELL|UID|EUID|PPID|RANDOM|SECONDS|LINENO)$ ]]; then
            log_warn "Ignoring protected key '$key' on line $lineno of $file"
            continue
        fi
        if [[ "$value" == \'*\' ]]; then
            value="${value#\'}"
            value="${value%\'}"
            if [[ "$value" == *"'"* ]]; then
                log_warn "Ignoring unsupported quote in value for $key in $file"
                continue
            fi
        fi
        printf -v "$key" '%s' "$value"
    done < "$file"
    return 0
}

_config_encode_value() {
    local value="${1:-}"
    if [[ "$value" =~ ^[A-Za-z0-9_./:@,+-]*$ ]]; then
        printf '%s' "$value"
    elif [[ "$value" == *"'"* || "$value" == *$'\n'* ]]; then
        return 1
    else
        printf "'%s'" "$value"
    fi
}

_config_write_key() {
    local file="$1" key="$2" encoded="$3" tmp
    if dry_run_skip "update $file ($key)"; then return 0; fi
    mkdir -p "$(dirname "$file")"
    chmod 700 "$(dirname "$file")" 2>/dev/null || true
    tmp=$(mktemp "${file}.XXXXXX")
    chmod 600 "$tmp"
    if [[ -f "$file" ]]; then
        grep -v "^${key}=" "$file" > "$tmp" || true
    fi
    printf '%s=%s\n' "$key" "$encoded" >> "$tmp"
    LC_ALL=C sort -o "$tmp" "$tmp"
    mv "$tmp" "$file"
    chmod 600 "$file"
}

# config_set KEY VALUE - persist to config.env and update the shell variable.
config_set() {
    local key="$1" value="${2:-}" encoded
    if [[ ! "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]]; then
        die "config_set: invalid key '$key'" 2
    fi
    printf -v "$key" '%s' "$value"
    encoded=$(_config_encode_value "$value") || {
        warn "Value for $key contains unsupported characters for config.env; kept in memory only."
        return 0
    }
    _config_write_key "$CONFIG_FILE" "$key" "$encoded"
}

config_get() {
    local key="$1"
    printf '%s' "${!key:-}"
}

# config_file_peek KEY [FILE] - read a value from a config file without
# mutating shell variables. Prints nothing when the file/key is absent.
config_file_peek() {
    local key="$1" file="${2:-$CONFIG_FILE}" line value
    [[ -f "$file" ]] || return 0
    line=$(grep -E "^${key}=" "$file" 2>/dev/null | tail -n 1 || true)
    [[ -n "$line" ]] || return 0
    value="${line#*=}"
    if [[ "$value" == \'*\' ]]; then
        value="${value#\'}"
        value="${value%\'}"
    fi
    printf '%s' "$value"
}

# Remove a key from a config/state file (default: config.env).
config_remove_key() {
    local key="$1" file="${2:-$CONFIG_FILE}" tmp
    if [[ ! -f "$file" ]]; then return 0; fi
    if dry_run_skip "remove $key from $file"; then return 0; fi
    tmp=$(mktemp "${file}.XXXXXX")
    chmod 600 "$tmp"
    grep -v "^${key}=" "$file" > "$tmp" || true
    mv "$tmp" "$file"
    chmod 600 "$file"
}

# ---------------------------------------------------------------------------
# Secrets (mode 0600, never logged)
# ---------------------------------------------------------------------------
secrets_load() {
    [[ -f "$SECRETS_FILE" ]] || return 0
    # An explicitly exported tunnel token (e.g. after recreating the tunnel)
    # must win over the previously persisted value.
    local env_tunnel_token="${CF_TUNNEL_TOKEN:-}"
    local perms
    perms=$(stat -c '%a' "$SECRETS_FILE" 2>/dev/null || true)
    if [[ -n "$perms" && "$perms" != "600" && "$perms" != "400" ]]; then
        warn "Secrets file $SECRETS_FILE has permissions $perms (expected 600). Fixing."
        chmod 600 "$SECRETS_FILE" 2>/dev/null || true
    fi
    config_file_load "$SECRETS_FILE"
    if [[ -n "$env_tunnel_token" ]]; then
        CF_TUNNEL_TOKEN="$env_tunnel_token"
        register_secret "$CF_TUNNEL_TOKEN"
    fi
    local key value
    while IFS='=' read -r key value; do
        [[ "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
        value="${value#\'}"
        value="${value%\'}"
        register_secret "$value"
    done < <(grep -E '^[A-Z_][A-Z0-9_]*=' "$SECRETS_FILE" 2>/dev/null || true)
    return 0
}

# secret_set KEY VALUE - persist secret (mode 600) + register for redaction.
secret_set() {
    local key="$1" value="${2:-}" encoded
    if [[ ! "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]]; then
        die "secret_set: invalid key '$key'" 2
    fi
    printf -v "$key" '%s' "$value"
    register_secret "$value"
    [[ -z "$value" ]] && return 0
    # Validate (single quotes/newlines are unsupported) and always write secrets
    # single-quoted so they are easy to recognise in secrets.env.
    _config_encode_value "$value" >/dev/null || die "Secret for $key contains unsupported characters." 2
    _config_write_key "$SECRETS_FILE" "$key" "'${value}'"
}

# ---------------------------------------------------------------------------
# State (resume support)
# ---------------------------------------------------------------------------
state_load() {
    [[ -f "$STATE_FILE" ]] || return 0
    config_file_load "$STATE_FILE"
    return 0
}

state_mark_done() {
    local stage="$1" key
    key="STATE_$(printf '%s' "$stage" | tr '[:lower:]-' '[:upper:]_')"
    printf -v "$key" '%s' "done"
    _config_write_key "$STATE_FILE" "$key" "done"
    log_info "STATE: stage '$stage' marked done"
}

state_is_done() {
    local stage="$1" key
    key="STATE_$(printf '%s' "$stage" | tr '[:lower:]-' '[:upper:]_')"
    [[ "${!key:-}" == "done" ]]
}

state_unmark_done() {
    local stage="$1" key
    key="STATE_$(printf '%s' "$stage" | tr '[:lower:]-' '[:upper:]_')"
    unset "$key" 2>/dev/null || true
    if [[ -f "$STATE_FILE" ]]; then
        if dry_run_skip "clear state marker ${key} in ${STATE_FILE}"; then return 0; fi
        local tmp
        tmp=$(mktemp "${STATE_FILE}.XXXXXX")
        chmod 600 "$tmp"
        grep -v "^${key}=" "$STATE_FILE" > "$tmp" || true
        mv -f "$tmp" "$STATE_FILE"
        chmod 600 "$STATE_FILE"
    fi
    return 0
}

state_clear() {
    if [[ -f "$STATE_FILE" ]]; then
        rm -f "$STATE_FILE"
    fi
    local key
    for key in $(compgen -v STATE_ 2>/dev/null || true); do
        [[ "$key" == "STATE_FILE" ]] && continue
        unset "$key" 2>/dev/null || true
    done
}
