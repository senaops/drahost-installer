#!/usr/bin/env bash
# DraHost Installer - input validation helpers.
# Pure functions: they return 0 on success, 1 on failure and set VALIDATE_ERROR.

VALIDATE_ERROR=""

_validate_fail() { VALIDATE_ERROR="$1"; return 1; }

# Lowercase DNS label (one subdomain label, no dots).
validate_subdomain() {
    local s="${1:-}"
    VALIDATE_ERROR=""
    [[ -z "$s" ]] && { _validate_fail "subdomain cannot be empty"; return 1; }
    if (( ${#s} > 63 )); then
        _validate_fail "subdomain is longer than 63 characters"
        return 1
    fi
    if [[ "$s" =~ [A-Z] ]]; then
        _validate_fail "subdomain must be lowercase (use lowercase letters)"
        return 1
    fi
    if [[ "$s" == .* || "$s" == *. ]]; then
        _validate_fail "subdomain must be a single label without dots"
        return 1
    fi
    if [[ ! "$s" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
        _validate_fail "invalid characters: use only a-z, 0-9 and hyphens, and do not start or end with a hyphen"
        return 1
    fi
    if [[ "$s" == "www" ]]; then
        _validate_fail "'www' is reserved for normal web traffic; choose another label"
        return 1
    fi
    return 0
}

# Normalise user input (trim, lowercase). Prints nothing on invalid chars we
# can safely lowercase; full validation is still done by validate_subdomain.
normalize_subdomain() {
    local s="${1:-}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s" | tr '[:upper:]' '[:lower:]'
}

validate_full_domain() {
    local fqdn="${1:-}" label
    VALIDATE_ERROR=""
    [[ -z "$fqdn" ]] && { _validate_fail "domain cannot be empty"; return 1; }
    if (( ${#fqdn} > 253 )); then
        _validate_fail "domain is longer than 253 characters"
        return 1
    fi
    if [[ ! "$fqdn" =~ ^[a-z0-9.-]+$ ]]; then
        _validate_fail "domain contains invalid characters"
        return 1
    fi
    IFS='.' read -r -a _labels <<< "$fqdn"
    if (( ${#_labels[@]} < 2 )); then
        _validate_fail "domain must contain at least one dot"
        return 1
    fi
    for label in "${_labels[@]}"; do
        if (( ${#label} > 63 )) || [[ ! "$label" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
            _validate_fail "domain contains an invalid DNS label ('$label')"
            return 1
        fi
    done
    return 0
}

validate_email() {
    local e="${1:-}"
    VALIDATE_ERROR=""
    if [[ -z "$e" ]]; then _validate_fail "email cannot be empty"; return 1; fi
    if (( ${#e} > 191 )); then _validate_fail "email is too long"; return 1; fi
    if [[ ! "$e" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
        _validate_fail "invalid email address"
        return 1
    fi
    return 0
}

validate_username() {
    local u="${1:-}"
    VALIDATE_ERROR=""
    if [[ -z "$u" ]]; then _validate_fail "username cannot be empty"; return 1; fi
    if (( ${#u} < 3 || ${#u} > 30 )); then
        _validate_fail "username must be 3-30 characters"
        return 1
    fi
    if [[ ! "$u" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
        _validate_fail "username may only contain letters, numbers, dot, underscore and hyphen"
        return 1
    fi
    return 0
}

# Pterodactyl documentation: at least 8 characters, mixed case, one number.
validate_password() {
    local p="${1:-}"
    VALIDATE_ERROR=""
    if (( ${#p} < 8 )); then _validate_fail "password must be at least 8 characters"; return 1; fi
    if (( ${#p} > 191 )); then _validate_fail "password is too long"; return 1; fi
    if [[ ! "$p" =~ [a-z] ]]; then _validate_fail "password must contain a lowercase letter"; return 1; fi
    if [[ ! "$p" =~ [A-Z] ]]; then _validate_fail "password must contain an uppercase letter"; return 1; fi
    if [[ ! "$p" =~ [0-9] ]]; then _validate_fail "password must contain a number"; return 1; fi
    return 0
}

validate_port() {
    local p="${1:-}"
    VALIDATE_ERROR=""
    if [[ ! "$p" =~ ^[0-9]+$ ]] || (( p < 1 || p > 65535 )); then
        _validate_fail "port must be a number between 1 and 65535"
        return 1
    fi
    return 0
}

# Pterodactyl allocation ports must be 1024-65535 and ranges max 1000 ports.
validate_allocation_range() {
    local start="${1:-}" end="${2:-}"
    VALIDATE_ERROR=""
    validate_port "$start" || return 1
    validate_port "$end" || return 1
    if (( start < 1025 )); then
        _validate_fail "allocation start port must be >= 1025 (Pterodactyl's allocation service rejects ports <= 1024)"
        return 1
    fi
    if (( end < start )); then
        _validate_fail "allocation end port must be >= start port"
        return 1
    fi
    if (( end - start + 1 > 1000 )); then
        _validate_fail "allocation range may contain at most 1000 ports (Pterodactyl restriction)"
        return 1
    fi
    # Avoid allocating the ports used by the panel/daemon/SFTP/SSH.
    local reserved=("22" "80" "443" "$DAEMON_PORT" "$WINGS_SFTP_PORT")
    local r
    for r in "${reserved[@]}"; do
        if (( r >= start && r <= end )); then
            _validate_fail "allocation range overlaps reserved service port $r"
            return 1
        fi
    done
    return 0
}

validate_ipv4() {
    local ip="${1:-}" octet
    VALIDATE_ERROR=""
    if [[ ! "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        _validate_fail "invalid IPv4 address"
        return 1
    fi
    IFS='.' read -r -a _octets <<< "$ip"
    for octet in "${_octets[@]}"; do
        if (( 10#$octet > 255 )); then _validate_fail "invalid IPv4 address"; return 1; fi
    done
    if [[ "$ip" == "0.0.0.0" || "$ip" == 127.* ]]; then
        _validate_fail "IPv4 address is not a public address"
        return 1
    fi
    return 0
}

validate_ipv6() {
    local ip="${1:-}"
    VALIDATE_ERROR=""
    if ! python3 -c 'import ipaddress,sys; ipaddress.IPv6Address(sys.argv[1])' "$ip" 2>/dev/null; then
        _validate_fail "invalid IPv6 address"
        return 1
    fi
    return 0
}

validate_positive_int() {
    local v="${1:-}" min="${2:-1}" max="${3:-2147483647}"
    VALIDATE_ERROR=""
    if [[ ! "$v" =~ ^[0-9]+$ ]] || (( v < min || v > max )); then
        _validate_fail "value must be an integer between $min and $max"
        return 1
    fi
    return 0
}

validate_choice() {
    local value="${1:-}" allowed="${2:-}" item
    VALIDATE_ERROR=""
    IFS='|' read -r -a _allowed <<< "$allowed"
    for item in "${_allowed[@]}"; do
        [[ "$value" == "$item" ]] && return 0
    done
    _validate_fail "invalid value '$value' (allowed: $allowed)"
    return 1
}
