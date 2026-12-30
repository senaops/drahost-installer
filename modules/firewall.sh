#!/usr/bin/env bash
# DraHost Installer - non-destructive firewall configuration (UFW / firewalld).
# Rules are only added; existing rules, SSH access and Docker iptables are
# never reset or removed. MariaDB (3306) and Redis (6379) are never opened.

FIREWALL_KIND=""
FIREWALL_PORTS_APPLIED=()

# TCP ports sshd is configured to listen on (always at least one port).
firewall_sshd_ports() {
    local ports=""
    if command -v sshd >/dev/null 2>&1; then
        ports=$(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}' | sort -un || true)
        if [[ -z "$ports" && -r /etc/ssh/sshd_config ]]; then
            ports=$(awk 'tolower($1) == "port" {print $2}' /etc/ssh/sshd_config 2>/dev/null | sort -un || true)
        fi
    elif [[ -r /etc/ssh/sshd_config ]]; then
        ports=$(awk 'tolower($1) == "port" {print $2}' /etc/ssh/sshd_config 2>/dev/null | sort -un || true)
    fi
    if [[ -z "$ports" ]]; then
        ports="22"
    fi
    # Keep only numeric ports.
    local p out=""
    for p in $ports; do
        if [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )); then
            out+="${p}"$'\n'
        fi
    done
    [[ -n "$out" ]] || out="22"$'\n'
    printf '%s' "$out" | grep -v '^$'
}

# All ports the installer requires. Prints "port/proto" or "start:end/proto".
# Tunnel mode needs no inbound web/daemon ports: cloudflared connects outbound
# and reaches Nginx/Wings on loopback. Only SFTP and game allocations remain
# (they are optional if the provider does not forward them).
firewall_required_ports() {
    local port
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
        printf '%s/tcp\n' "${WINGS_SFTP_PORT:-2022}"
        printf '%s:%s/tcp\n' "${NODE_ALLOC_RANGE_START:-25565}" "${NODE_ALLOC_RANGE_END:-25614}"
        printf '%s:%s/udp\n' "${NODE_ALLOC_RANGE_START:-25565}" "${NODE_ALLOC_RANGE_END:-25614}"
        return 0
    fi
    for port in 80 443; do printf '%s/tcp\n' "$port"; done
    printf '%s/tcp\n' "${DAEMON_PORT:-8080}"
    printf '%s/tcp\n' "${WINGS_SFTP_PORT:-2022}"
    printf '%s:%s/tcp\n' "${NODE_ALLOC_RANGE_START:-25565}" "${NODE_ALLOC_RANGE_END:-25614}"
    printf '%s:%s/udp\n' "${NODE_ALLOC_RANGE_START:-25565}" "${NODE_ALLOC_RANGE_END:-25614}"
}

_firewall_ufw_allow() {
    local spec="$1" proto range start end
    proto="${spec##*/}"
    range="${spec%/*}"
    if [[ "$range" == *:* ]]; then
        start="${range%%:*}"; end="${range##*:}"
        if dry_run_skip "ufw allow ${start}:${end}/${proto}"; then return 0; fi
        run_logged "ufw allow ${start}:${end}/${proto}" ufw allow "${start}:${end}/${proto}" >/dev/null || return 1
    else
        if dry_run_skip "ufw allow ${spec}"; then return 0; fi
        run_logged "ufw allow ${spec}" ufw allow "$spec" >/dev/null || return 1
    fi
    FIREWALL_PORTS_APPLIED+=("$spec")
    return 0
}

_firewall_firewalld_allow() {
    local spec="$1" proto range fw_range
    proto="${spec##*/}"
    range="${spec%/*}"
    if [[ "$range" == *:* ]]; then
        fw_range="${range/:/-}"
        range="${fw_range}"
    fi
    local fwspec="${range}/${proto}"
    if dry_run_skip "firewall-cmd --permanent --add-port=${fwspec}"; then return 0; fi
    if ! run_logged "firewalld add ${fwspec}" firewall-cmd --permanent --add-port="$fwspec" >/dev/null; then
        return 1
    fi
    FIREWALL_PORTS_APPLIED+=("$spec")
    return 0
}

# Pure check: does `ufw status` text contain an ALLOW rule covering spec?
# usage: firewall_ufw_status_has_port <status_file> <start:end/proto|port/proto>
firewall_ufw_status_has_port() {
    local file="$1" spec="$2" proto range lo="" hi=""
    proto="${spec##*/}"
    range="${spec%/*}"
    [[ -r "$file" ]] || return 1
    if [[ "$range" == *:* ]]; then lo="${range%%:*}"; hi="${range##*:}"; else lo="$range"; hi="$range"; fi
    awk -v proto="$proto" -v lo="$lo" -v hi="$hi" '
        $1 ~ /^[0-9]/ && $1 ~ ("/" proto "$") && $2 == "ALLOW" {
            range = $1; sub("/" proto "$", "", range)
            if (index(range, ":") > 0) { split(range, a, ":"); s = a[1] + 0; e = a[2] + 0 }
            else { s = range + 0; e = range + 0 }
            if (s <= lo && e >= hi) found = 1
        }
        END { exit(found ? 0 : 1) }
    ' "$file"
}

_firewall_show_plan() {
    local p ssh
    info "Firewall plan (${FIREWALL_KIND:-none active}, ingress ${INGRESS_MODE:-direct}):"
    printf '    SSH (kept reachable): '
    while IFS= read -r ssh; do [[ -n "$ssh" ]] && printf '%s/tcp ' "$ssh"; done < <(firewall_sshd_ports) >&2
    printf '\n' >&2
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
        printf '    Cloudflare Tunnel ..: outbound only; 80/tcp, 443/tcp and daemon %s/tcp stay CLOSED in the firewall\n' "${DAEMON_PORT:-8443}" >&2
        printf '    SFTP (optional) ....: %s/tcp\n' "${WINGS_SFTP_PORT:-2022}" >&2
        printf '    Game allocations ...: %s-%s TCP+UDP (optional)\n' "${NODE_ALLOC_RANGE_START:-25565}" "${NODE_ALLOC_RANGE_END:-25614}" >&2
    else
        printf '    Web/TLS ............: 80/tcp, 443/tcp\n' >&2
        printf '    Wings daemon / SFTP : %s/tcp, %s/tcp\n' "${DAEMON_PORT:-8080}" "${WINGS_SFTP_PORT:-2022}" >&2
        printf '    Game allocations ...: %s-%s TCP+UDP\n' "${NODE_ALLOC_RANGE_START:-25565}" "${NODE_ALLOC_RANGE_END:-25614}" >&2
    fi
    printf '    Never opened .......: 3306 (MariaDB), 6379 (Redis)\n' >&2
    log_info "Firewall plan: kind=${FIREWALL_KIND:-none} ingress=${INGRESS_MODE:-direct} ssh=$(firewall_sshd_ports | tr '\n' ' ') ports=$(firewall_required_ports | tr '\n' ' ')"
}

_firewall_apply_port_rules() {
    local spec ssh
    if [[ "$FIREWALL_KIND" == "ufw" ]]; then
        # SSH first, always, before anything else can change.
        while IFS= read -r ssh; do
            [[ -n "$ssh" ]] || continue
            _firewall_ufw_allow "${ssh}/tcp" || return 1
        done < <(firewall_sshd_ports)
        while IFS= read -r spec; do
            [[ -n "$spec" ]] || continue
            _firewall_ufw_allow "$spec" || return 1
        done < <(firewall_required_ports)
    elif [[ "$FIREWALL_KIND" == "firewalld" ]]; then
        while IFS= read -r ssh; do
            [[ -n "$ssh" ]] || continue
            _firewall_firewalld_allow "${ssh}/tcp" || return 1
        done < <(firewall_sshd_ports)
        while IFS= read -r spec; do
            [[ -n "$spec" ]] || continue
            _firewall_firewalld_allow "$spec" || return 1
        done < <(firewall_required_ports)
        if ! dry_run_skip "firewall-cmd --reload"; then
            run_logged "firewall-cmd --reload" firewall-cmd --reload >/dev/null || return 1
        fi
    fi
    return 0
}

# Called at the start of the SSL stage so Let's Encrypt HTTP-01 can succeed on
# hosts that already run an active firewall. Never enables an inactive firewall.
firewall_pre_ssl_allow() {
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
        log_info "Tunnel mode: skipping pre-SSL opening of 80/tcp and 443/tcp."
        return 0
    fi
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
        FIREWALL_KIND="ufw"
        _firewall_ufw_allow 80/tcp || return 1
        _firewall_ufw_allow 443/tcp || return 1
        log_info "Pre-SSL: ensured 80/tcp and 443/tcp are allowed in active UFW."
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        FIREWALL_KIND="firewalld"
        if [[ "$(firewall-cmd --query-port=80/tcp 2>/dev/null || true)" != "yes" ]]; then
            _firewall_firewalld_allow 80/tcp || return 1
        fi
        if [[ "$(firewall-cmd --query-port=443/tcp 2>/dev/null || true)" != "yes" ]]; then
            _firewall_firewalld_allow 443/tcp || return 1
        fi
        if ! dry_run_skip "firewall-cmd --reload (pre-SSL)"; then
            run_logged "firewall-cmd --reload (pre-SSL)" firewall-cmd --reload >/dev/null || return 1
        fi
        log_info "Pre-SSL: ensured 80/tcp and 443/tcp are allowed in active firewalld."
    fi
    return 0
}

firewall_enable_ufw() {
    if dry_run_skip "enable UFW with default deny incoming / allow outgoing (SSH already allowed)"; then
        return 0
    fi
    run_logged "ufw default deny incoming" ufw default deny incoming >/dev/null || return 1
    run_logged "ufw default allow outgoing" ufw default allow outgoing >/dev/null || return 1
    run_logged "ufw --force enable" ufw --force enable >/dev/null || return 1
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
        ok "UFW enabled (incoming denied by default; only SSH, SFTP and allocation ports allowed; web/daemon ports stay closed for Cloudflare Tunnel)."
    else
        ok "UFW enabled (incoming denied by default; SSH, web, Wings and allocation ports allowed)."
    fi
    return 0
}

firewall_stage() {
    local ufw_active=0 firewalld_active=0 enable_choice="${ENABLE_UFW:-ask}"
    validate_choice "$enable_choice" "ask|yes|no" || die "ENABLE_UFW must be ask, yes or no: $VALIDATE_ERROR" 9
    FIREWALL_PORTS_APPLIED=()

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
        ufw_active=1
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        if (( ufw_active )); then
            warn "Both UFW and firewalld appear active; configuring UFW only. Review your firewall setup."
        else
            firewalld_active=1
        fi
    fi

    if (( ufw_active )); then
        FIREWALL_KIND="ufw"
        _firewall_show_plan
        _firewall_apply_port_rules || die "Failed to add required UFW rules; existing rules were not modified destructively." 9
        if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
            ok "UFW active: allowed SSH, ${WINGS_SFTP_PORT}/tcp and ${NODE_ALLOC_RANGE_START}-${NODE_ALLOC_RANGE_END} TCP+UDP; 80/443/${DAEMON_PORT} stay closed (Cloudflare Tunnel is outbound; existing rules preserved)."
        else
            ok "UFW active: allowed SSH, 80/443, ${DAEMON_PORT}/tcp, ${WINGS_SFTP_PORT}/tcp and ${NODE_ALLOC_RANGE_START}-${NODE_ALLOC_RANGE_END} TCP+UDP (existing rules preserved)."
        fi
        warn "Docker publishes container ports through iptables and can bypass UFW; only Pterodactyl/Wings containers should run here. MariaDB/Redis are bound to localhost."
    elif (( firewalld_active )); then
        FIREWALL_KIND="firewalld"
        _firewall_show_plan
        _firewall_apply_port_rules || die "Failed to add required firewalld rules; existing rules were not modified destructively." 9
        if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
            ok "firewalld active: allowed SSH, ${WINGS_SFTP_PORT}/tcp and ${NODE_ALLOC_RANGE_START}-${NODE_ALLOC_RANGE_END} TCP+UDP; 80/443/${DAEMON_PORT} stay closed (Cloudflare Tunnel is outbound; existing rules preserved)."
        else
            ok "firewalld active: allowed SSH, 80/443, ${DAEMON_PORT}/tcp, ${WINGS_SFTP_PORT}/tcp and ${NODE_ALLOC_RANGE_START}-${NODE_ALLOC_RANGE_END} TCP+UDP (existing rules preserved)."
        fi
    else
        # No active firewall detected.
        local do_enable=0
        case "$enable_choice" in
            yes) do_enable=1 ;;
            no) do_enable=0 ;;
            ask)
                if (( DRAHOST_NONINTERACTIVE )); then
                    do_enable=0
                    warn "No active firewall detected and DRAHOST_NONINTERACTIVE=1; leaving firewall unchanged. Set ENABLE_UFW=yes to configure UFW."
                elif ask_yes_no "No active firewall detected. Configure and enable UFW now? (SSH stays reachable, existing rules are never removed)" "yes"; then
                    do_enable=1
                fi
                ;;
        esac
        if (( ! do_enable )); then
            FIREWALL_KIND="none"
            warn "No firewall is active and UFW was not enabled. The firewall stage did not change anything."
        else
            if ! command -v ufw >/dev/null 2>&1; then
                if dry_run_skip "install ufw"; then
                    :
                else
                    DEBIAN_FRONTEND=noninteractive run_logged "install ufw" apt-get -o DPKG::Lock::Timeout=180 install -y -qq ufw || die "Could not install UFW." 9
                fi
            fi
            FIREWALL_KIND="ufw"
            _firewall_show_plan
            if dry_run_skip "enable UFW"; then
                FIREWALL_KIND="ufw"
            else
                _firewall_apply_port_rules || die "Failed to add required UFW rules; UFW was NOT enabled." 9
                firewall_enable_ufw || die "Failed to enable UFW." 9
            fi
        fi
    fi
    config_set FIREWALL_KIND "$FIREWALL_KIND"
    return 0
}

# Verify active firewall allows the required rules (used by verify.sh).
firewall_verify_rules() {
    local kind="$1" spec portproto
    local failures=0
    if [[ "$kind" == "ufw" ]]; then
        local tmp="${DRAHOST_TMP:-/tmp}/ufw-verify.txt"
        if ! ufw status 2>/dev/null > "$tmp"; then
            warn "Could not read UFW status."
            return 1
        fi
        for spec in $(firewall_required_ports); do
            if ! firewall_ufw_status_has_port "$tmp" "$spec"; then
                warn "UFW rule missing or narrower than required: ${spec}"
                failures=$((failures + 1))
            fi
        done
    elif [[ "$kind" == "firewalld" ]]; then
        for spec in $(firewall_required_ports); do
            portproto="${spec%/*}/${spec##*/}"
            if [[ "$portproto" == *:*/* ]]; then
                local r="${portproto%%:*}" proto="${portproto##*/}" rest="${portproto#*:}"
                portproto="${r}-${rest%%/*}/${proto}"
            fi
            if [[ "$(firewall-cmd --query-port="$portproto" 2>/dev/null || true)" != "yes" ]]; then
                warn "firewalld port not open: ${portproto}"
                failures=$((failures + 1))
            fi
        done
    fi
    (( failures == 0 ))
}
