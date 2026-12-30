#!/usr/bin/env bash
# DraHost Installer - Pterodactyl Automated Deployment System
# One-command usage:
#   bash <(curl -fsSL https://raw.githubusercontent.com/senaops/drahost-installer/main/install.sh)
#
# Supported operating systems: Ubuntu 22.04 LTS / Ubuntu 24.04 LTS.
# See README.md and docs/ for details.
set -Eeuo pipefail

# ===========================================================================
# Bootstrap: when executed through process substitution / curl there are no
# project files on disk, so fetch the release tarball, place it in
# /opt/drahost-installer and re-exec the real entry point.
# ===========================================================================
_drahost_bootstrap() {
    local src="${BASH_SOURCE[0]:-}" here=""
    if [[ -n "$src" && "$src" != /dev/fd/* && "$src" != /proc/self/fd/* ]]; then
        here=$(cd "$(dirname "$src")" 2>/dev/null && pwd || true)
    fi
    if [[ -n "$here" && -f "${here}/lib/core.sh" && -f "${here}/modules/panel.sh" && -f "${here}/lib/panel-helper.php" ]]; then
        DRAHOST_ROOT_DIR="$here"
        export DRAHOST_ROOT_DIR
        return 0
    fi

    local ref="${DRAHOST_BOOTSTRAP_REF:-main}"
    local url="${DRAHOST_BOOTSTRAP_URL:-https://github.com/${DRAHOST_BOOTSTRAP_REPO:-senaops/drahost-installer}/archive/refs/heads/${ref}.tar.gz}"

    if ! command -v curl >/dev/null 2>&1 || ! command -v tar >/dev/null 2>&1; then
        if [[ "$(id -u)" -eq 0 ]] && command -v apt-get >/dev/null 2>&1; then
            printf 'DraHost Installer: installing bootstrap prerequisites (curl, tar, ca-certificates)...\n' >&2
            DEBIAN_FRONTEND=noninteractive apt-get update -qq >&2 || true
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends curl tar ca-certificates >&2 || true
        fi
    fi
    if ! command -v curl >/dev/null 2>&1 || ! command -v tar >/dev/null 2>&1; then
        printf 'DraHost Installer: curl and tar are required to bootstrap. Install them and retry.\n' >&2
        exit 1
    fi

    local work archive extract_root root target="${DRAHOST_INSTALLER_DIR:-/opt/drahost-installer}"
    work=$(mktemp -d "${TMPDIR:-/tmp}/drahost-bootstrap.XXXXXX") || exit 1
    chmod 700 "$work"
    archive="${work}/installer.tar.gz"
    printf 'DraHost Installer: fetching installer from %s\n' "$url" >&2
    if [[ -n "${DRAHOST_BOOTSTRAP_TARBALL:-}" && -f "${DRAHOST_BOOTSTRAP_TARBALL}" ]]; then
        cp -f "$DRAHOST_BOOTSTRAP_TARBALL" "$archive" || exit 1
    elif ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 180 -o "$archive" "$url"; then
        printf 'DraHost Installer: could not download %s. Check your network connection.\n' "$url" >&2
        rm -rf "$work" 2>/dev/null || true
        exit 1
    fi
    extract_root="${work}/extract"
    mkdir -p "$extract_root"
    if ! tar -xzf "$archive" -C "$extract_root"; then
        printf 'DraHost Installer: downloaded archive is corrupt or unreadable.\n' >&2
        rm -rf "$work" 2>/dev/null || true
        exit 1
    fi
    root=$(find "$extract_root" -mindepth 1 -maxdepth 1 -type d | head -n 1)
    if [[ -z "$root" || ! -f "${root}/install.sh" || ! -f "${root}/VERSION" ]]; then
        printf 'DraHost Installer: downloaded archive does not look like the installer.\n' >&2
        rm -rf "$work" 2>/dev/null || true
        exit 1
    fi

    local use_target=1
    if ! mkdir -p "$(dirname "$target")" 2>/dev/null; then use_target=0; fi
    if (( use_target )); then
        if [[ -e "$target" && ! -w "$target" ]] || [[ ! -e "$target" && ! -w "$(dirname "$target")" ]]; then
            use_target=0
        fi
    fi
    if (( use_target )); then
        local prev="${target}.prev"
        rm -rf "$prev" 2>/dev/null || true
        if [[ -d "$target" ]]; then mv "$target" "$prev" || { rm -rf "$work"; exit 1; }; fi
        if ! mv "$root" "$target"; then
            [[ -d "$prev" && ! -d "$target" ]] && mv "$prev" "$target" 2>/dev/null || true
            printf 'DraHost Installer: could not install files into %s\n' "$target" >&2
            rm -rf "$work" 2>/dev/null || true
            exit 1
        fi
        rm -rf "$work" 2>/dev/null || true
    else
        target="${work}/installer"
        mkdir -p "$target"
        cp -a "${root}/." "${target}/"
    fi
    chmod 755 "${target}/install.sh"
    DRAHOST_ROOT_DIR="$target"
    export DRAHOST_ROOT_DIR
    export DRAHOST_BOOTSTRAPPED=1
    exec bash "${target}/install.sh" "$@"
}

if [[ -z "${DRAHOST_BOOTSTRAPPED:-}" ]]; then
    _drahost_bootstrap "$@"
fi

# ===========================================================================
# Real entry point
# ===========================================================================
# Fallback when re-executed with DRAHOST_BOOTSTRAPPED=1 but without an
# exported DRAHOST_ROOT_DIR (for example a manual exec of the copied tree).
if [[ -z "${DRAHOST_ROOT_DIR:-}" ]]; then
    _drahost_self_dir=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || true)
    if [[ -n "$_drahost_self_dir" && -f "${_drahost_self_dir}/VERSION" ]]; then
        DRAHOST_ROOT_DIR="$_drahost_self_dir"
        export DRAHOST_ROOT_DIR
    fi
    unset _drahost_self_dir
fi

DRAHOST_VERSION_RAW=$(tr -d '[:space:]' < "${DRAHOST_ROOT_DIR:-.}/VERSION" 2>/dev/null || echo "0.0.0-dev")
DRAHOST_VERSION="${DRAHOST_VERSION_RAW:-0.0.0-dev}"
export DRAHOST_VERSION

# shellcheck source=lib/core.sh
source "${DRAHOST_ROOT_DIR}/lib/core.sh"
# shellcheck source=lib/config.sh
source "${DRAHOST_ROOT_DIR}/lib/config.sh"
# shellcheck source=lib/validate.sh
source "${DRAHOST_ROOT_DIR}/lib/validate.sh"
# shellcheck source=lib/http.sh
source "${DRAHOST_ROOT_DIR}/lib/http.sh"
# shellcheck source=lib/panel_api.sh
source "${DRAHOST_ROOT_DIR}/lib/panel_api.sh"
# Defaults must be known before modules are sourced (some compute values from
# them at load time). config_init re-applies them with environment overrides.
# shellcheck source=config/defaults.conf
source "${DRAHOST_ROOT_DIR}/config/defaults.conf"
for _module in system domain cloudflare tunnel database requirements panel theme eggs wings node ssl firewall backup verify cleanup update; do
    # shellcheck source=/dev/null
    source "${DRAHOST_ROOT_DIR}/modules/${_module}.sh"
done
unset _module

MODE="install"
UPDATE_ARGS=()
RESTORE_DIR=""
BACKUP_LABEL="manual"

usage() {
    cat <<'EOF'
DraHost Installer - Pterodactyl Automated Deployment System

USAGE
  bash <(curl -fsSL https://raw.githubusercontent.com/senaops/drahost-installer/main/install.sh)
  sudo bash install.sh [options]

INSTALL OPTIONS
  --dry-run                 Validate inputs and show every action without changing the system
  --resume                  Continue an interrupted installation (completed stages are skipped)
  --tunnel                  Use Cloudflare Tunnel ingress instead of direct ports 80/443/8080
  --ingress=MODE            Ingress mode: direct (default) or tunnel
  --noninteractive          Never prompt; values must come from environment/config (requires --yes)
  -y, --yes                 Assume "yes" for the plan confirmation prompt
  --panel-subdomain=NAME    Panel subdomain label (default: prompt; empty is never assumed)
  --node-subdomain=NAME     Node subdomain label (default: prompt; empty is never assumed)
  --egg-file=PATH           Import egg JSON from a local file instead of the remote source
  --egg-url=URL             Override the remote egg source URL for this run
  --keep-temp               Keep the private temp directory (contains secrets; mode 700)
  --debug                   Verbose debug logging
  --no-color                Disable ANSI colours

MODES
  --verify                  Run all health checks and write a verification report
  --backup                  Create a backup under /var/backups/drahost and print its path
      --label=TEXT          Optional label for --backup
  --restore <dir>           Restore a backup (typed RESTORE confirmation; safety backup first)
  --update [options]        Update components; options are passed to the updater:
                              --check  --self  --theme  --eggs  --panel[=1.x.y]  --all
  --config                  Show configuration (and edit safe fields before installation)
  --version                 Print installer version
  -h, --help                Show this help

KEY ENVIRONMENT VARIABLES
  CF_API_TOKEN              Cloudflare API token (Zone:Read + DNS:Edit); never persisted
  CF_TUNNEL_TOKEN           Cloudflare Tunnel token (tunnel mode; persisted only as a
                            mode-0600 secret for cloudflared)
  INGRESS_MODE=direct|tunnel
  PANEL_SUBDOMAIN, NODE_SUBDOMAIN
  ADMIN_EMAIL, ADMIN_USERNAME, ADMIN_PASSWORD
  EGG_FILE / DRAHOST_EGG_URL, THEME_MODE=auto|preview|skip, ENABLE_UFW=ask|yes|no
  DRAHOST_NONINTERACTIVE=1, DRAHOST_YES=1, DRAHOST_DRY_RUN=1
  DRAHOST_RESTORE_CONFIRM=RESTORE, DRAHOST_UPDATE_CONFIRM=UPDATE
  ENABLE_UFW=yes|no|ask

NOTES
  * Base domain is fixed to svk.my.id; only the PANEL and NODE subdomain labels are asked.
  * Existing Pterodactyl Panel installations are never overwritten automatically.
  * Direct mode (default) creates DNS-only A records and requires inbound ports
    80/443/8080 (plus SFTP/allocations).
  * Tunnel mode (--tunnel) creates proxied CNAMEs to <tunnel-id>.cfargotunnel.com and runs
    cloudflared outbound; no inbound web/daemon ports are needed. You must add the public
    hostnames (panel -> https://127.0.0.1:443, node -> https://127.0.0.1:<daemon port>)
    in the Cloudflare Zero Trust dashboard before resuming. SFTP and game allocation ports
    still require direct inbound reachability if you want to use them.
EOF
}

parse_cli() {
    while (( $# > 0 )); do
        case "$1" in
            --dry-run) DRAHOST_DRY_RUN=1; export DRAHOST_DRY_RUN ;;
            --resume) DRAHOST_RESUME=1; export DRAHOST_RESUME ;;
            --tunnel) INGRESS_MODE="tunnel"; export INGRESS_MODE ;;
            --ingress) [[ $# -ge 2 ]] || die "--ingress requires a value (direct|tunnel)" 2; INGRESS_MODE="$2"; export INGRESS_MODE; shift ;;
            --ingress=*) INGRESS_MODE="${1#*=}"; export INGRESS_MODE ;;
            --noninteractive) DRAHOST_NONINTERACTIVE=1; export DRAHOST_NONINTERACTIVE ;;
            -y|--yes) DRAHOST_YES=1; export DRAHOST_YES ;;
            --debug) DRAHOST_DEBUG=1; export DRAHOST_DEBUG ;;
            --keep-temp) DRAHOST_KEEP_TEMP=1; export DRAHOST_KEEP_TEMP ;;
            --no-color) DRAHOST_NO_COLOR=1; export DRAHOST_NO_COLOR ;;
            --panel-subdomain) [[ $# -ge 2 ]] || die "--panel-subdomain requires a value" 2; PANEL_SUBDOMAIN="$2"; shift ;;
            --panel-subdomain=*) PANEL_SUBDOMAIN="${1#*=}" ;;
            --node-subdomain) [[ $# -ge 2 ]] || die "--node-subdomain requires a value" 2; NODE_SUBDOMAIN="$2"; shift ;;
            --node-subdomain=*) NODE_SUBDOMAIN="${1#*=}" ;;
            --egg-file) [[ $# -ge 2 ]] || die "--egg-file requires a path" 2; EGG_FILE="$2"; shift ;;
            --egg-file=*) EGG_FILE="${1#*=}" ;;
            --egg-url) [[ $# -ge 2 ]] || die "--egg-url requires a URL" 2; DRAHOST_EGG_URL="$2"; shift ;;
            --egg-url=*) DRAHOST_EGG_URL="${1#*=}" ;;
            --label) [[ $# -ge 2 ]] || die "--label requires a value" 2; BACKUP_LABEL="$2"; shift ;;
            --label=*) BACKUP_LABEL="${1#*=}" ;;
            --verify) MODE="verify" ;;
            --backup) MODE="backup" ;;
            --restore) [[ $# -ge 2 ]] || die "--restore requires a backup directory" 2; MODE="restore"; RESTORE_DIR="$2"; shift ;;
            --restore=*) MODE="restore"; RESTORE_DIR="${1#*=}" ;;
            --update) MODE="update"; shift; UPDATE_ARGS=("$@"); break ;;
            --config) MODE="config" ;;
            --version|-V) printf 'DraHost Installer v%s\n' "$DRAHOST_VERSION"; exit 0 ;;
            --help|-h) usage; exit 0 ;;
            --) shift; break ;;
            *) printf 'DraHost Installer: unknown option: %s\nRun with --help for usage.\n' "$1" >&2; exit 2 ;;
        esac
        shift
    done
    export PANEL_SUBDOMAIN NODE_SUBDOMAIN EGG_FILE DRAHOST_EGG_URL 2>/dev/null || true
    if [[ -n "${PANEL_SUBDOMAIN:-}" ]]; then export PANEL_SUBDOMAIN; fi
    if [[ -n "${NODE_SUBDOMAIN:-}" ]]; then export NODE_SUBDOMAIN; fi
    if [[ -n "${EGG_FILE:-}" ]]; then export EGG_FILE; fi
    if [[ -n "${DRAHOST_EGG_URL:-}" ]]; then export DRAHOST_EGG_URL; fi
}

setup_logging() {
    local dir base
    if (( DRAHOST_DRY_RUN )); then
        dir="${TMPDIR:-/tmp}/drahost-installer-dryrun-logs"
    else
        dir="${LOG_DIR:-/var/log/drahost-installer}"
    fi
    if ! mkdir -p "$dir" 2>/dev/null; then
        dir="${TMPDIR:-/tmp}/drahost-installer-logs"
        mkdir -p "$dir" 2>/dev/null || die "Cannot create a log directory." 1
    fi
    chmod 750 "$dir" 2>/dev/null || true
    base="install-$(date -u '+%Y%m%d-%H%M%S')-$$.log"
    DRAHOST_LOG_FILE="${dir}/${base}"
    ( umask 027; : > "$DRAHOST_LOG_FILE" ) || die "Cannot create log file ${DRAHOST_LOG_FILE}." 1
    chmod 640 "$DRAHOST_LOG_FILE" 2>/dev/null || true
    ln -sfn "$base" "${dir}/latest.log" 2>/dev/null || true
    export DRAHOST_LOG_FILE
}

acquire_lock() {
    if (( DRAHOST_DRY_RUN )); then return 0; fi
    local lock="/run/drahost-installer.lock"
    exec 9>"$lock" || die "Cannot open installer lock file ${lock}." 9
    if ! flock -n 9; then
        die "Another DraHost Installer instance is already running (lock: ${lock}). Wait for it to finish and retry." 9
    fi
    log_info "Acquired installer lock ${lock}"
}

on_err() {
    local rc=$? line="${1:-?}" cmd="${2:-?}"
    # `set -E` makes the ERR trap fire inside command-substitution and other
    # subshells as well. Exit those children quietly with their status; only
    # the main shell should print the [FAIL] report and terminate.
    if [[ "${BASHPID:-$$}" != "$$" ]]; then
        trap - ERR
        exit "$(( rc == 0 ? 1 : rc ))"
    fi
    trap - ERR
    die "Stage '${DRAHOST_STAGE_TITLE:-${DRAHOST_STAGE:-install}}' stopped at line ${line} (${cmd}; exit ${rc})." "${rc:-1}"
}

on_exit() {
    local rc=$?
    trap - EXIT INT TERM ERR
    if [[ -n "${DRAHOST_TMP:-}" ]]; then
        cleanup_runtime >/dev/null 2>&1 || true
    fi
    exit "$rc"
}

# ---------------------------------------------------------------------------
# Install pipeline stages
# ---------------------------------------------------------------------------
STAGE_INCOMPLETE=0
TOTAL_STAGES=13

run_stage() {
    local id="$1" num="$2" title="$3" func="$4"
    if (( DRAHOST_RESUME )) && state_is_done "$id"; then
        stage_skip "$title"
        return 0
    fi
    stage_begin "$num" "$TOTAL_STAGES" "$title" "$id"
    DRAHOST_STAGE_TITLE="$title"
    STAGE_INCOMPLETE=0
    # Call the stage function directly (not through `||` or `if`) so that
    # `set -e` and the ERR trap remain active inside the whole call chain.
    # Stages report failures either by calling die themselves or by returning
    # non-zero, which triggers on_err with the stage name and last error.
    "$func"
    if [[ "${STAGE_INCOMPLETE:-0}" == "1" ]]; then
        warn "Stage '${title}' finished with an incomplete step; it is NOT marked done so '--resume' can retry it."
    else
        state_mark_done "$id"
        if [[ "$id" != "verify" && -f "$STATE_FILE" ]]; then
            # A later stage changed the system; force verification to run again on resume.
            state_unmark_done verify
        fi
        stage_ok "${title} completed."
    fi
}

pipeline_preflight() {
    system_print_report
    if ! system_check_compatibility; then
        system_print_checks
        die "This server does not meet the requirements. Nothing has been changed." 3
    fi
    system_print_checks

    panel_ensure_not_foreign

    if (( EXISTING_WINGS == 1 )) && ! wings_is_managed; then
        if [[ "${DRAHOST_REPLACE_WINGS:-0}" == "1" ]]; then
            info "Existing Wings installation detected; replacement approved via DRAHOST_REPLACE_WINGS=1."
        elif (( DRAHOST_NONINTERACTIVE )); then
            die "Existing Wings binary/config/unit detected and not managed by DraHost. Set DRAHOST_REPLACE_WINGS=1 to approve replacing Wings files." 3
        elif confirm_typed "An existing Wings installation was detected (${WINGS_BIN}, ${WINGS_CONFIG_FILE} or wings.service). Continuing will replace the Wings binary/unit and regenerate config.yml." "REPLACE-WINGS"; then
            WINGS_REPLACE_APPROVED=1
            export WINGS_REPLACE_APPROVED
            config_set WINGS_REPLACE_APPROVED 1
        else
            die "Aborted: existing Wings installation left untouched." 3
        fi
    fi
    if [[ -n "${OS_ID:-}" ]]; then config_set OS_ID "$OS_ID"; fi
    if [[ -n "${ARCH_WINGS:-}" ]]; then config_set ARCH_WINGS "$ARCH_WINGS"; fi
    return 0
}

_config_prompt_password() {
    if (( DRAHOST_NONINTERACTIVE )); then
        die "ADMIN_PASSWORD must be supplied via environment/config in non-interactive mode." 2
    fi
    local attempt=1 p1 p2
    while (( attempt <= 3 )); do
        ask_secret "Enter Panel administrator password (min 8 chars, upper+lower+number)" || true
        p1="${PROMPT_ANSWER:-}"
        if ! validate_password "$p1"; then
            err "Invalid password: $VALIDATE_ERROR"
            attempt=$((attempt + 1))
            continue
        fi
        ask_secret "Confirm Panel administrator password" || true
        p2="${PROMPT_ANSWER:-}"
        if [[ "$p1" != "$p2" ]]; then
            err "Passwords do not match."
            attempt=$((attempt + 1))
            continue
        fi
        ADMIN_PASSWORD="$p1"
        register_secret "$ADMIN_PASSWORD"
        return 0
    done
    die "Could not set a valid administrator password after 3 attempts." 2
}

pipeline_config() {
    domain_ask_panel
    domain_ask_node
    domain_validate_current

    # Administrator account -------------------------------------------------
    if [[ -z "${ADMIN_EMAIL:-}" ]]; then
        while true; do
            ask_input "Administrator email address" "" || true
            ADMIN_EMAIL="${PROMPT_ANSWER:-}"
            if validate_email "$ADMIN_EMAIL"; then break; fi
            err "Invalid email: $VALIDATE_ERROR"
        done
    else
        validate_email "$ADMIN_EMAIL" || die "Invalid ADMIN_EMAIL '$ADMIN_EMAIL': $VALIDATE_ERROR" 2
    fi
    config_set ADMIN_EMAIL "$ADMIN_EMAIL"

    if [[ -z "${ADMIN_USERNAME:-}" ]]; then
        while true; do
            ask_input "Administrator username" "admin" || true
            ADMIN_USERNAME="${PROMPT_ANSWER:-}"
            if validate_username "$ADMIN_USERNAME"; then break; fi
            err "Invalid username: $VALIDATE_ERROR"
        done
    else
        validate_username "$ADMIN_USERNAME" || die "Invalid ADMIN_USERNAME '$ADMIN_USERNAME': $VALIDATE_ERROR" 2
    fi
    config_set ADMIN_USERNAME "$ADMIN_USERNAME"
    ADMIN_FIRSTNAME="${ADMIN_FIRSTNAME:-DraHost}"
    ADMIN_LASTNAME="${ADMIN_LASTNAME:-Admin}"
    config_set ADMIN_FIRSTNAME "$ADMIN_FIRSTNAME"
    config_set ADMIN_LASTNAME "$ADMIN_LASTNAME"

    if [[ -n "${ADMIN_PASSWORD:-}" ]]; then
        validate_password "$ADMIN_PASSWORD" || die "ADMIN_PASSWORD is not acceptable: $VALIDATE_ERROR" 2
        register_secret "$ADMIN_PASSWORD"
    else
        _config_prompt_password
    fi

    # Server IPv4 (needed for DNS + allocations) ----------------------------
    if [[ -z "${PUBLIC_IPV4:-}" ]]; then
        while true; do
            ask_input "Public IPv4 address of this server" "" || true
            PUBLIC_IPV4="${PROMPT_ANSWER:-}"
            if validate_ipv4 "$PUBLIC_IPV4"; then break; fi
            err "Invalid IPv4 address: $VALIDATE_ERROR"
        done
    else
        validate_ipv4 "$PUBLIC_IPV4" || die "Detected/configured public IPv4 '${PUBLIC_IPV4}' is invalid: $VALIDATE_ERROR" 2
    fi
    config_set PUBLIC_IPV4 "$PUBLIC_IPV4"
    config_set BASE_DOMAIN "$BASE_DOMAIN"
    if [[ -n "${PUBLIC_IPV6:-}" ]]; then config_set PUBLIC_IPV6 "$PUBLIC_IPV6"; fi

    # Node resources --------------------------------------------------------
    if [[ -z "${NODE_MEMORY_MB:-}" ]]; then
        local default_mem=$(( (MEM_TOTAL_KB / 1024) * 80 / 100 ))
        (( default_mem >= 512 )) || default_mem=512
        while true; do
            ask_input "Memory to allocate to game servers (MiB)" "$default_mem" || true
            NODE_MEMORY_MB="${PROMPT_ANSWER:-}"
            if validate_positive_int "$NODE_MEMORY_MB" 256 16777216; then break; fi
            err "Invalid memory value: $VALIDATE_ERROR"
        done
    else
        validate_positive_int "$NODE_MEMORY_MB" 256 16777216 || die "Invalid NODE_MEMORY_MB: $VALIDATE_ERROR" 2
    fi
    config_set NODE_MEMORY_MB "$NODE_MEMORY_MB"

    if [[ -z "${NODE_DISK_MB:-}" ]]; then
        local default_disk=$(( (DISK_AVAIL_KB / 1024) * 80 / 100 ))
        (( default_disk >= 1024 )) || default_disk=1024
        while true; do
            ask_input "Disk space to allocate to game servers (MiB)" "$default_disk" || true
            NODE_DISK_MB="${PROMPT_ANSWER:-}"
            if validate_positive_int "$NODE_DISK_MB" 512 16777216; then break; fi
            err "Invalid disk value: $VALIDATE_ERROR"
        done
    else
        validate_positive_int "$NODE_DISK_MB" 512 16777216 || die "Invalid NODE_DISK_MB: $VALIDATE_ERROR" 2
    fi
    config_set NODE_DISK_MB "$NODE_DISK_MB"
    config_set NODE_NAME "$NODE_NAME"
    config_set LOCATION_SHORT "$LOCATION_SHORT"
    config_set LOCATION_LONG "$LOCATION_LONG"
    config_set DAEMON_PORT "$DAEMON_PORT"
    config_set INGRESS_MODE "${INGRESS_MODE:-direct}"
    config_set WINGS_SFTP_PORT "$WINGS_SFTP_PORT"
    config_set NODE_ALLOC_RANGE_START "$NODE_ALLOC_RANGE_START"
    config_set NODE_ALLOC_RANGE_END "$NODE_ALLOC_RANGE_END"
    node_validate_settings || return 1

    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
        tunnel_ensure_token || return 1
    fi

    # Cloudflare token validation, zone lookup and DNS plan -----------------
    cloudflare_init
    if [[ -z "${CF_TOKEN:-}" ]]; then
        if (( DRAHOST_NONINTERACTIVE )); then
            die "CF_API_TOKEN must be provided in non-interactive mode (Cloudflare token with Zone:Read + DNS:Edit for ${BASE_DOMAIN})." 5
        fi
        cloudflare_prompt_token
    fi
    cloudflare_validate_token || die "Cloudflare token validation failed: ${CF_API_ERROR:-see log}" 5
    cloudflare_find_zone || die "Cloudflare zone '${BASE_DOMAIN}' could not be found/accessed: ${CF_API_ERROR:-see log}" 5
    cloudflare_plan_all || die "Could not plan Cloudflare DNS changes: ${CF_API_ERROR:-see log}" 5

    domain_show_preview

    if (( DRAHOST_DRY_RUN )); then
        info "Dry-run: configuration validated. No DNS, package or system changes were made."
        return 0
    fi
    if (( DRAHOST_YES )); then
        log_info "Proceeding without plan confirmation prompt (--yes)."
        return 0
    fi
    if (( DRAHOST_NONINTERACTIVE )); then
        die "Non-interactive installation requires --yes to confirm the plan before making changes." 2
    fi
    if ! ask_yes_no "Proceed with installation using this plan?" "yes"; then
        die "Installation cancelled by user. Nothing was changed." 130
    fi
    return 0
}

pipeline_dns() {
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
        tunnel_ensure_token || return 1
    fi
    cloudflare_init
    if [[ -z "${CF_TOKEN:-}" ]]; then
        if (( DRAHOST_NONINTERACTIVE )); then
            die "Cloudflare API token is required to apply DNS (set CF_API_TOKEN). It was not stored on disk." 5
        fi
        warn "The Cloudflare token is never persisted; please enter it again to apply DNS records for this resumed run."
        cloudflare_prompt_token
    fi
    cloudflare_validate_token || return 1
    cloudflare_find_zone || return 1
    cloudflare_plan_all || return 1
    local line
    for line in "${CF_PLAN_LINES[@]}"; do info "DNS plan: ${line}"; done
    if (( CF_PLAN_HAS_CONFLICTS )); then
        warn "One or more DNS conflicts need explicit confirmation during apply (conflicting existing records are only removed after you approve)."
    fi
    cloudflare_apply_all || return 1
    if ! cloudflare_verify_dns; then
        DRAHOST_LAST_ERROR="${CF_API_ERROR:-DNS propagation check failed}"
        return 1
    fi
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
        ok "DNS is live: ${PANEL_DOMAIN} and ${NODE_DOMAIN} -> ${CF_TUNNEL_ID}.cfargotunnel.com (proxied Cloudflare Tunnel CNAMEs)."
    else
        ok "DNS is live: ${PANEL_DOMAIN} and ${NODE_DOMAIN} -> ${PUBLIC_IPV4} (node is DNS-only)."
    fi
    return 0
}

pipeline_requirements() {
    requirements_install_all || return 1
    requirements_install_docker || return 1
    if ! requirements_docker_smoke_test; then
        die "Docker installed but cannot run containers on this host (smoke test failed). Wings requires working Docker; this is typical on restricted OpenVZ/LXC VPS or incompatible kernels. Output: $(printf '%s' "${DRAHOST_LAST_ERROR:-}" | tail -c 500)" 4
    fi
    PHP_BIN=$(command -v "php${PHP_VERSION}" 2>/dev/null || true)
    if [[ -z "$PHP_BIN" ]]; then
        die "PHP ${PHP_VERSION} binary was not found after installation." 4
    fi
    export PHP_BIN
    local missing
    missing=$(requirements_php_missing_extensions "$PHP_BIN" | tr '\n' ' ')
    missing="${missing% }"
    if [[ -n "$missing" ]]; then
        die "PHP ${PHP_VERSION} is missing required extension(s): ${missing}." 4
    fi
    local svc
    for svc in "php${PHP_VERSION}-fpm" nginx mariadb redis-server cron docker; do
        if ! run_logged "enable and start ${svc}" systemctl enable --now "${svc}.service"; then
            die "Service ${svc} could not be enabled/started: $(printf '%s' "${DRAHOST_LAST_ERROR:-}" | tail -c 400)" 4
        fi
    done
    if ! "$PHP_BIN" -v 2>/dev/null | grep -q "PHP ${PHP_VERSION}"; then
        warn "Active PHP binary $("$PHP_BIN" -r 'echo PHP_VERSION;' 2>/dev/null || echo unknown) differs from pinned ${PHP_VERSION}."
    fi
    ok "PHP $("$PHP_BIN" -r 'echo PHP_VERSION;' 2>/dev/null), MariaDB, Redis, Nginx, Composer, Certbot and Docker are installed and running."
    return 0
}

pipeline_database() {
    if [[ -z "${DB_PASSWORD:-}" ]]; then
        DB_PASSWORD=$(random_hex 24)
        register_secret "$DB_PASSWORD"
    fi
    database_setup || die "Database provisioning failed." 4
    database_verify || die "Database verification failed after provisioning." 4
    if ! database_public_exposure_check; then
        warn "MariaDB or Redis appears to be listening on a non-loopback interface; restrict it in verify."
    fi
    return 0
}

pipeline_panel() {
    if [[ -z "${DB_PASSWORD:-}" ]]; then
        die "Database password is not available (expected in ${SECRETS_FILE} or environment)." 4
    fi
    if [[ -z "${ADMIN_PASSWORD:-}" ]]; then
        if (( DRAHOST_NONINTERACTIVE )); then
            die "ADMIN_PASSWORD is required to create the Panel administrator (the installer never stores this password on disk)." 4
        fi
        info "The administrator password is not stored on disk; enter it again to continue."
        _config_prompt_password
    fi
    panel_setup || return 1
    return 0
}

pipeline_theme() {
    theme_stage || return 1
    return 0
}

pipeline_eggs() {
    eggs_stage || return 1
    if (( EGG_STAGE_INCOMPLETE )); then
        STAGE_INCOMPLETE=1
    fi
    return 0
}

pipeline_wings() {
    wings_stage || return 1
    return 0
}

pipeline_node() {
    node_stage || return 1
    return 0
}

pipeline_ssl() {
    ssl_stage || return 1
    return 0
}

pipeline_firewall() {
    firewall_stage || return 1
    return 0
}

pipeline_verify() {
    if ! verify_run; then
        die "Post-installation verification failed. Review the report/log, fix the issue, then run 'install.sh --verify' or 'install.sh --resume'." 11
    fi
    return 0
}

guard_existing_state() {
    local completed=0
    if [[ -f "$STATE_FILE" ]] && grep -Eq '^STATE_[A-Z0-9_]+=done$' "$STATE_FILE" 2>/dev/null; then
        completed=1
    fi
    if (( completed )) && (( ! DRAHOST_RESUME )); then
        die "A previous DraHost installation or resume state exists (${STATE_FILE}). Re-run with --resume to continue it, or use --verify / --backup / --update. Nothing was changed." 2
    fi
    if (( DRAHOST_RESUME )) && (( ! completed )); then
        info "--resume: no partial state found; all stages will run."
    fi
    if (( DRAHOST_RESUME )) && (( completed )) && state_is_done verify; then
        info "All stages (including verification) are already marked done. Use --verify to re-check or --update to update."
    fi
    return 0
}

pipeline_run() {
    require_commands curl tar python3 awk sed grep openssl sha256sum flock find sort
    local configured_ip4="${PUBLIC_IPV4:-}" configured_ip6="${PUBLIC_IPV6:-}"
    system_detect
    # Respect values chosen/configured earlier (e.g. NAT or resumed runs).
    if [[ -n "$configured_ip4" ]]; then PUBLIC_IPV4="$configured_ip4"; fi
    if [[ -n "$configured_ip6" ]]; then PUBLIC_IPV6="$configured_ip6"; fi
    if [[ -z "${PUBLIC_IPV4:-}" ]]; then PUBLIC_IPV4=$(config_get PUBLIC_IPV4 2>/dev/null || true); fi
    PANEL_SSL_ACTIVE="${PANEL_SSL_ACTIVE:-${SSL_ACTIVE:-0}}"
    if [[ -z "${ADMIN_USER_ID:-}" ]]; then ADMIN_USER_ID=$(config_get ADMIN_USER_ID 2>/dev/null || true); fi
    if [[ -z "${NODE_ID:-}" ]]; then NODE_ID=$(config_get NODE_ID 2>/dev/null || true); fi
    if [[ -z "${LOCATION_ID:-}" ]]; then LOCATION_ID=$(config_get LOCATION_ID 2>/dev/null || true); fi
    if [[ -z "${THEME_STATUS:-}" ]]; then THEME_STATUS=$(config_get THEME_STATUS 2>/dev/null || true); fi
    if [[ -z "${EGG_STATUS:-}" ]]; then EGG_STATUS=$(config_get EGG_STATUS 2>/dev/null || true); fi

    run_stage preflight 1 "Preflight checks" pipeline_preflight
    run_stage config 2 "Configuration and Cloudflare validation" pipeline_config
    run_stage dns 3 "Cloudflare DNS records and propagation" pipeline_dns
    run_stage requirements 4 "Dependencies and Docker setup" pipeline_requirements
    run_stage database 5 "MariaDB database provisioning" pipeline_database
    run_stage panel 6 "Pterodactyl Panel installation" pipeline_panel
    run_stage theme 7 "DraHost theme inspection and preview" pipeline_theme
    run_stage eggs 8 "Egg download, validation and import" pipeline_eggs
    run_stage wings 9 "Wings daemon installation" pipeline_wings
    run_stage node 10 "Panel node, allocations and Wings configuration" pipeline_node
    run_stage ssl 11 "TLS certificates, HTTPS and Wings startup" pipeline_ssl
    run_stage firewall 12 "Firewall configuration" pipeline_firewall
    run_stage verify 13 "Final verification" pipeline_verify

    cleanup_finalize
    return 0
}

# ---------------------------------------------------------------------------
# Other modes
# ---------------------------------------------------------------------------
mode_config() {
    ensure_root
    local detected_ip=""
    detected_ip="${PUBLIC_IPV4:-$(system_detect_public_ipv4 2>/dev/null || true)}"
    if [[ -n "$detected_ip" ]]; then PUBLIC_IPV4="$detected_ip"; fi
    banner
    printf '%sCurrent DraHost Installer configuration%s\n' "${C_BOLD}" "$C_RESET"
    printf '  %-22s %s\n' "Installer version" "${DRAHOST_VERSION}"
    printf '  %-22s %s\n' "Config file" "${CONFIG_FILE}"
    printf '  %-22s %s\n' "Base domain" "${BASE_DOMAIN}"
    printf '  %-22s %s\n' "Panel subdomain" "${PANEL_SUBDOMAIN:-<not set>}"
    printf '  %-22s %s\n' "Node subdomain" "${NODE_SUBDOMAIN:-<not set>}"
    printf '  %-22s %s\n' "Admin email" "${ADMIN_EMAIL:-<not set>}"
    printf '  %-22s %s\n' "Admin username" "${ADMIN_USERNAME:-<not set>}"
    printf '  %-22s %s\n' "Public IPv4" "${PUBLIC_IPV4:-<not detected>}"
    printf '  %-22s %s\n' "Node RAM / disk (MiB)" "${NODE_MEMORY_MB:-auto} / ${NODE_DISK_MB:-auto}"
    printf '  %-22s %s\n' "Theme mode" "${THEME_MODE:-auto}"
    printf '  %-22s %s\n' "Egg source" "${EGG_FILE:-${DRAHOST_EGG_URL:-${EGG_SOURCE_URL}}}"
    printf '  %-22s %s\n' "UFW enable policy" "${ENABLE_UFW:-ask}"
    printf '  %-22s %s\n' "Ingress mode" "${INGRESS_MODE:-direct}"
    if panel_is_ours; then
        printf '\n  %sPanel installed at %s (managed by DraHost Installer).%s\n' "$C_GREEN" "$PANEL_DIR" "$C_RESET"
        printf '  Domain settings are locked after installation. Use --resume, --verify or --update.\n'
        return 0
    fi
    if (( DRAHOST_NONINTERACTIVE )); then
        info "Non-interactive mode: configuration shown only; nothing changed."
        return 0
    fi
    if [[ -n "${PANEL_DIR:-}" && -d "$PANEL_DIR" && -n "$(ls -A "$PANEL_DIR" 2>/dev/null)" ]] && ! panel_is_ours; then
        warn "Existing files detected in ${PANEL_DIR}; the installer will not overwrite them. Configuration editing is read-only."
        return 0
    fi
    printf '\n%sEdit configuration (press Enter to keep current values)%s\n' "${C_BOLD}" "$C_RESET"
    local current answer p n
    p="${PANEL_SUBDOMAIN:-}"
    while true; do
        ask_input "Panel subdomain (${BASE_DOMAIN})" "$p" || true
        answer=$(normalize_subdomain "${PROMPT_ANSWER:-}")
        if validate_subdomain "$answer"; then p="$answer"; break; fi
        err "Invalid panel subdomain: $VALIDATE_ERROR"
    done
    n="${NODE_SUBDOMAIN:-}"
    while true; do
        ask_input "Node subdomain (${BASE_DOMAIN})" "$n" || true
        answer=$(normalize_subdomain "${PROMPT_ANSWER:-}")
        if ! validate_subdomain "$answer"; then err "Invalid node subdomain: $VALIDATE_ERROR"; continue; fi
        if [[ "$answer" == "$p" ]]; then err "Panel and node subdomains must differ."; continue; fi
        n="$answer"; break
    done
    current="${ADMIN_EMAIL:-}"
    while true; do
        ask_input "Administrator email" "$current" || true
        answer="${PROMPT_ANSWER:-}"
        if validate_email "$answer"; then current="$answer"; break; fi
        err "Invalid email: $VALIDATE_ERROR"
    done
    local current_user="${ADMIN_USERNAME:-admin}" new_user
    while true; do
        ask_input "Administrator username" "$current_user" || true
        answer="${PROMPT_ANSWER:-}"
        if validate_username "$answer"; then new_user="$answer"; break; fi
        err "Invalid username: $VALIDATE_ERROR"
    done
    config_set PANEL_SUBDOMAIN "$p"
    config_set NODE_SUBDOMAIN "$n"
    config_set ADMIN_EMAIL "$current"
    config_set ADMIN_USERNAME "$new_user"
    ok "Configuration saved to ${CONFIG_FILE}. Run install.sh (or install.sh --resume) to apply."
    return 0
}

mode_verify() {
    ensure_root
    verify_prepare_runtime
    banner
    info "Running verification checks..."
    if ! verify_run; then
        exit 11
    fi
    ok "All required checks passed (${VERIFY_PASS} passed, ${VERIFY_WARN} warning(s))."
    return 0
}

mode_backup() {
    ensure_root
    banner
    info "Creating ${BACKUP_LABEL} backup..."
    if ! backup_create manual "${BACKUP_LABEL:-manual}"; then
        die "Backup failed. See the log for details." 10
    fi
    if [[ -n "${BACKUP_LAST_DIR:-}" && -d "$BACKUP_LAST_DIR" ]]; then
        printf 'Backup path: %s\n' "$BACKUP_LAST_DIR"
    fi
    return 0
}

mode_restore() {
    ensure_root
    banner
    backup_restore "$RESTORE_DIR" || exit 10
    return 0
}

mode_update() {
    ensure_root
    verify_prepare_runtime
    banner
    if ! update_run "${UPDATE_ARGS[@]}"; then
        exit 1
    fi
    return 0
}

main() {
    parse_cli "$@"
    ui_init
    config_init || die "Failed to load installer configuration." 1
    DRAHOST_INTERACTIVE=1
    if (( DRAHOST_NONINTERACTIVE )); then DRAHOST_INTERACTIVE=0; fi
    export DRAHOST_INTERACTIVE

    setup_logging
    DRAHOST_NO_COLOR="${DRAHOST_NO_COLOR:-0}"
    export DRAHOST_NO_COLOR

    # Logging secrets: load persisted secrets after logging is ready.
    secrets_load || true

    trap 'on_exit' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'on_err "$LINENO" "$BASH_COMMAND"' ERR

    ensure_root
    acquire_lock
    runtime_init
    log_info "DraHost Installer ${DRAHOST_VERSION} starting (mode=${MODE}, dry_run=${DRAHOST_DRY_RUN}, resume=${DRAHOST_RESUME:-0}, noninteractive=${DRAHOST_NONINTERACTIVE}, yes=${DRAHOST_YES})"

    # PHP_BIN fallback for modes that call the Panel helper.
    if [[ -z "${PHP_BIN:-}" ]]; then
        PHP_BIN=$(command -v "php${PHP_VERSION:-8.3}" 2>/dev/null || command -v php 2>/dev/null || true)
        export PHP_BIN
    fi

    case "$MODE" in
        install)
            banner
            guard_existing_state
            ingress_prepare
            pipeline_run
            ;;
        config)   mode_config ;;
        verify)   mode_verify ;;
        backup)   mode_backup ;;
        restore)  mode_restore ;;
        update)   mode_update ;;
        *)        die "Unknown mode: ${MODE}" 2 ;;
    esac
}

# Run only when executed, not when sourced by the test suite.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
