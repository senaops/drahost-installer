#!/usr/bin/env bash
# DraHost Installer - initial system detection & compatibility checks.

# ---------------------------------------------------------------------------
# Pure helpers (unit-testable)
# ---------------------------------------------------------------------------
system_parse_os_release_file() {
    local file="$1" line key value
    OS_ID=""; OS_VERSION_ID=""; OS_PRETTY_NAME=""; OS_CODENAME=""
    [[ -r "$file" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[A-Z_]+= ]] || continue
        key="${line%%=*}"
        value="${line#*=}"
        value="${value#\"}"; value="${value%\"}"
        value="${value#\'}"; value="${value%\'}"
        case "$key" in
            ID) OS_ID="$value" ;;
            VERSION_ID) OS_VERSION_ID="$value" ;;
            PRETTY_NAME) OS_PRETTY_NAME="$value" ;;
            VERSION_CODENAME) OS_CODENAME="$value" ;;
        esac
    done < "$file"
    return 0
}

system_supported_os() {
    local id="${1:-}" version="${2:-}"
    [[ "$id" == "ubuntu" && ( "$version" == "22.04" || "$version" == "24.04" ) ]]
}

system_arch_to_wings() {
    case "${1:-}" in
        x86_64|amd64)  echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *) return 1 ;;
    esac
}

# Classify virtualization into: native | container | vm | unknown
system_virt_class() {
    case "${1:-}" in
        none|kvm|qemu|amazon|google|microsoft|vmware|oracle|xen|hyperv|bochs|parallels|bhyve|uml|powerkvm|zone) echo "vm" ;;
        "") echo "unknown" ;;
        openvz|lxc|lxc-libvirt|virtuozzo|container-other|docker|podman|systemd-nspawn|wsl) echo "container" ;;
        *) echo "vm" ;;
    esac
}

system_virt_is_risky() {
    local v="${1:-}"
    case "$v" in
        openvz|lxc|lxc-libvirt|virtuozzo|container-other|docker|podman|systemd-nspawn|wsl|uml) return 0 ;;
        *) return 1 ;;
    esac
}

system_detect_public_ipv4() {
    local candidate svc
    if [[ -n "${DRAHOST_PUBLIC_IPV4:-}" ]]; then
        printf '%s' "$DRAHOST_PUBLIC_IPV4"
        return 0
    fi
    for svc in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
        candidate=$(curl -4 -fsS --connect-timeout 5 --max-time 8 "$svc" 2>/dev/null | tr -d '[:space:]' || true)
        if validate_ipv4 "$candidate" 2>/dev/null; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    candidate=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}' || true)
    if validate_ipv4 "$candidate" 2>/dev/null; then
        printf '%s' "$candidate"
        return 0
    fi
    return 1
}

system_detect_public_ipv6() {
    local candidate
    if [[ -n "${DRAHOST_PUBLIC_IPV6:-}" ]]; then
        printf '%s' "$DRAHOST_PUBLIC_IPV6"
        return 0
    fi
    candidate=$(curl -6 -fsS --connect-timeout 5 --max-time 8 https://api64.ipify.org 2>/dev/null | tr -d '[:space:]' || true)
    if validate_ipv6 "$candidate" 2>/dev/null; then
        printf '%s' "$candidate"
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# Full detection
# ---------------------------------------------------------------------------
system_detect() {
    # OS ---------------------------------------------------------------------
    system_parse_os_release_file /etc/os-release || {
        OS_ID="unknown"; OS_VERSION_ID="unknown"; OS_PRETTY_NAME="Unknown OS"; OS_CODENAME=""
    }
    OS_KERNEL=$(uname -r)
    ARCH_RAW=$(uname -m)
    ARCH_WINGS=$(system_arch_to_wings "$ARCH_RAW" 2>/dev/null || true)
    CPU_CORES=$(nproc 2>/dev/null || echo 0)
    CPU_MODEL=$(awk -F': ' '/model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null || echo "unknown")

    # Memory / disk (KiB) ----------------------------------------------------
    MEM_TOTAL_KB=$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
    MEM_AVAILABLE_KB=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
    read -r DISK_TOTAL_KB DISK_AVAIL_KB < <(df -Pk / 2>/dev/null | awk 'NR==2{print $2, $4}')
    DISK_TOTAL_KB="${DISK_TOTAL_KB:-0}"
    DISK_AVAIL_KB="${DISK_AVAIL_KB:-0}"

    # Virtualisation ---------------------------------------------------------
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        VIRT_TYPE=$(systemd-detect-virt 2>/dev/null || echo "none")
        SYSTEMD_DETECT_AVAIL=1
    else
        VIRT_TYPE="unknown"
        SYSTEMD_DETECT_AVAIL=0
    fi
    VIRT_CLASS=$(system_virt_class "$VIRT_TYPE")

    # systemd ----------------------------------------------------------------
    if [[ -d /run/systemd/system ]] && [[ "$(ps -p 1 -o comm= 2>/dev/null | tr -d ' ')" == "systemd" ]]; then
        HAS_SYSTEMD=1
    else
        HAS_SYSTEMD=0
    fi

    # Network ----------------------------------------------------------------
    NET_INTERFACES=$(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | awk -F'@' '{print $1}' | tr '\n' ' ' || true)
    DEFAULT_IFACE=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}' || true)
    PUBLIC_IPV4=$(system_detect_public_ipv4 2>/dev/null || true)
    PUBLIC_IPV6=$(system_detect_public_ipv6 2>/dev/null || true)

    # Existing software ------------------------------------------------------
    HAS_DOCKER=0; DOCKER_VERSION=""
    if command -v docker >/dev/null 2>&1; then
        HAS_DOCKER=1
        DOCKER_VERSION=$(docker --version 2>/dev/null | head -1 || true)
    fi
    EXISTING_PANEL=0; EXISTING_PANEL_DIR="${PANEL_DIR:-/var/www/pterodactyl}"
    if [[ -f "$EXISTING_PANEL_DIR/artisan" && -f "$EXISTING_PANEL_DIR/.env" ]]; then
        EXISTING_PANEL=1
    elif [[ -d "$EXISTING_PANEL_DIR" && -n "$(ls -A "$EXISTING_PANEL_DIR" 2>/dev/null)" ]]; then
        EXISTING_PANEL=1
    fi
    EXISTING_WINGS=0
    [[ -x "${WINGS_BIN:-/usr/local/bin/wings}" ]] && EXISTING_WINGS=1
    [[ -f "${WINGS_CONFIG_FILE:-/etc/pterodactyl/config.yml}" ]] && EXISTING_WINGS=1

    HAS_NGINX=0; NGINX_VERSION=""
    if command -v nginx >/dev/null 2>&1; then HAS_NGINX=1; NGINX_VERSION=$(nginx -v 2>&1 | head -1 || true); fi

    HAS_MARIADB=0; HAS_MYSQL=0; HAS_REDIS=0
    command -v mariadb >/dev/null 2>&1 && HAS_MARIADB=1
    command -v mysql >/dev/null 2>&1 && HAS_MYSQL=1
    command -v redis-server >/dev/null 2>&1 && HAS_REDIS=1

    # Firewall ---------------------------------------------------------------
    HAS_UFW=0; UFW_STATUS="not installed"
    if command -v ufw >/dev/null 2>&1; then
        HAS_UFW=1
        UFW_STATUS=$(ufw status 2>/dev/null | head -1 | sed 's/^Status: //' || echo "unknown")
    fi
    HAS_FIREWALLD=0; FIREWALLD_STATUS="not installed"
    if command -v firewall-cmd >/dev/null 2>&1 || [[ -d /run/firewalld ]]; then
        HAS_FIREWALLD=1
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
            FIREWALLD_STATUS="active"
        else
            FIREWALLD_STATUS="inactive"
        fi
    fi

    # Existing Pterodactyl config (basic version hint) -----------------------
    PANEL_VERSION_INSTALLED=""
    if [[ -f "$EXISTING_PANEL_DIR/config/app.php" ]]; then
        PANEL_VERSION_INSTALLED=$(grep -oE "'version'[[:space:]]*=>[[:space:]]*'[^']+'" "$EXISTING_PANEL_DIR/config/app.php" 2>/dev/null | head -1 | sed -E "s/.*'([^']+)'$/\1/" || true)
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Compatibility checks: sets CHECK_FAILURES / CHECK_WARNINGS
# ---------------------------------------------------------------------------
system_check_compatibility() {
    CHECK_FAILURES=()
    CHECK_WARNINGS=()
    local skip_os="${DRAHOST_SKIP_OS_CHECK:-0}"

    if system_supported_os "$OS_ID" "$OS_VERSION_ID"; then
        CHECK_OK_OS="Ubuntu ${OS_VERSION_ID} LTS"
    else
        if [[ "$skip_os" == "1" ]]; then
            CHECK_WARNINGS+=("Unsupported OS ${OS_ID} ${OS_VERSION_ID} (OS check bypassed; development/testing only)")
            CHECK_OK_OS="${OS_PRETTY_NAME} (unsupported)"
        else
            CHECK_FAILURES+=("Unsupported operating system: ${OS_PRETTY_NAME:-$OS_ID $OS_VERSION_ID}. Supported: Ubuntu 22.04 LTS and Ubuntu 24.04 LTS.")
        fi
    fi

    if [[ -n "$ARCH_WINGS" ]]; then
        CHECK_OK_ARCH="$ARCH_RAW -> wings_linux_${ARCH_WINGS}"
    else
        CHECK_FAILURES+=("Unsupported CPU architecture: ${ARCH_RAW}. Wings provides amd64 (x86_64) and arm64 (aarch64) builds only.")
    fi

    if (( HAS_SYSTEMD == 0 )); then
        CHECK_FAILURES+=("systemd is not available/running. DraHost Installer manages Nginx, PHP-FPM, MariaDB, Redis, the queue worker and Wings with systemd.")
    fi

    if (( MEM_TOTAL_KB < 1048576 )); then
        CHECK_FAILURES+=("Less than 1 GiB RAM detected ($(kb_to_human "$MEM_TOTAL_KB")). Pterodactyl Panel + Wings cannot run reliably; use at least 2 GiB.")
    elif (( MEM_TOTAL_KB < 2097152 )); then
        CHECK_WARNINGS+=("Only $(kb_to_human "$MEM_TOTAL_KB") RAM detected; 2 GiB or more is recommended for Panel + Wings.")
    fi

    if (( DISK_AVAIL_KB < 8388608 )); then
        CHECK_FAILURES+=("Less than 8 GiB free disk space ($(kb_to_human "$DISK_AVAIL_KB")). Free at least 8 GiB (20 GiB+ recommended).")
    elif (( DISK_AVAIL_KB < 20971520 )); then
        CHECK_WARNINGS+=("Only $(kb_to_human "$DISK_AVAIL_KB") free disk space; 20 GiB or more is recommended.")
    fi

    if [[ -z "$PUBLIC_IPV4" ]]; then
        CHECK_WARNINGS+=("Public IPv4 could not be detected automatically; you will be asked to enter it manually.")
    fi

    if system_virt_is_risky "$VIRT_TYPE"; then
        CHECK_WARNINGS+=("Virtualisation '$VIRT_TYPE' can restrict Docker. A Docker smoke test will run before Wings; installation stops if Docker cannot run.")
    fi
    if [[ "$VIRT_TYPE" == "unknown" && "$SYSTEMD_DETECT_AVAIL" == "0" ]]; then
        CHECK_WARNINGS+=("systemd-detect-virt is unavailable; Docker compatibility cannot be pre-checked.")
    fi

    if (( HAS_DOCKER == 1 )); then
        CHECK_WARNINGS+=("Existing Docker installation detected ($DOCKER_VERSION); it will be reused.")
    fi
    if (( EXISTING_PANEL == 1 )); then
        CHECK_WARNINGS+=("Existing files detected in $EXISTING_PANEL_DIR. DraHost-managed installations are resumed; foreign panels are never overwritten (preflight will abort if not DraHost-managed).")
    fi
    if (( HAS_NGINX == 1 )); then
        CHECK_WARNINGS+=("Existing Nginx installation detected ($NGINX_VERSION); existing sites are preserved, only DraHost site files are written.")
    fi

    (( ${#CHECK_FAILURES[@]} == 0 ))
}

system_print_report() {
    local ip6_display="${PUBLIC_IPV6:-none}"
    printf '%sSystem report%s\n' "${C_BOLD}" "$C_RESET"
    printf '  %-22s %s\n' "Operating system" "${OS_PRETTY_NAME:-unknown}"
    printf '  %-22s %s %s\n' "Kernel" "$OS_KERNEL" "($ARCH_RAW)"
    printf '  %-22s %s (%s cores)\n' "CPU" "${CPU_MODEL:-unknown}" "$CPU_CORES"
    printf '  %-22s %s total / %s available\n' "Memory" "$(kb_to_human "$MEM_TOTAL_KB")" "$(kb_to_human "$MEM_AVAILABLE_KB")"
    printf '  %-22s %s total / %s free\n' "Disk (/)" "$(kb_to_human "$DISK_TOTAL_KB")" "$(kb_to_human "$DISK_AVAIL_KB")"
    printf '  %-22s %s\n' "Public IPv4" "${PUBLIC_IPV4:-not detected}"
    printf '  %-22s %s\n' "Public IPv6" "$ip6_display"
    printf '  %-22s %s\n' "Virtualisation" "${VIRT_TYPE:-unknown} (${VIRT_CLASS:-unknown})"
    printf '  %-22s %s\n' "Default interface" "${DEFAULT_IFACE:-unknown}"
    printf '  %-22s %s\n' "Interfaces" "${NET_INTERFACES:-none}"
    printf '  %-22s %s\n' "systemd" "$( (( HAS_SYSTEMD )) && echo "available" || echo "unavailable" )"
    printf '  %-22s %s\n' "Docker" "$( (( HAS_DOCKER )) && echo "installed (${DOCKER_VERSION})" || echo "not installed" )"
    printf '  %-22s %s\n' "Nginx" "$( (( HAS_NGINX )) && echo "installed (${NGINX_VERSION})" || echo "not installed" )"
    printf '  %-22s %s\n' "MariaDB / MySQL" "mariadb=$([[ $HAS_MARIADB == 1 ]] && echo yes || echo no) mysql=$([[ $HAS_MYSQL == 1 ]] && echo yes || echo no)"
    printf '  %-22s %s\n' "Redis" "$( (( HAS_REDIS )) && echo "installed" || echo "not installed" )"
    printf '  %-22s %s\n' "UFW" "${UFW_STATUS:-unknown}"
    printf '  %-22s %s\n' "firewalld" "${FIREWALLD_STATUS:-unknown}"
    printf '  %-22s %s\n' "Pterodactyl Panel" "$( (( EXISTING_PANEL )) && echo "EXISTING installation detected at ${EXISTING_PANEL_DIR}" || echo "not detected" )"
    printf '  %-22s %s\n' "Wings" "$( (( EXISTING_WINGS )) && echo "existing installation detected" || echo "not detected" )"
    printf '\n'
    log_info "System report: os=${OS_PRETTY_NAME} arch=${ARCH_RAW} virt=${VIRT_TYPE} ram_kb=${MEM_TOTAL_KB} disk_avail_kb=${DISK_AVAIL_KB} ip4=${PUBLIC_IPV4} ip6=${PUBLIC_IPV6} existing_panel=${EXISTING_PANEL}"
}

system_print_checks() {
    local item
    if (( ${#CHECK_FAILURES[@]} == 0 )); then
        ok "Compatibility checks passed (${CHECK_OK_OS:-$OS_PRETTY_NAME}, ${CHECK_OK_ARCH:-$ARCH_RAW})"
    else
        err "Compatibility checks failed:"
        for item in "${CHECK_FAILURES[@]}"; do printf '   %s✗%s %s\n' "$C_RED" "$C_RESET" "$item" >&2; done
    fi
    for item in "${CHECK_WARNINGS[@]}"; do warn "$item"; done
}
