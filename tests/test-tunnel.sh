#!/usr/bin/env bash
# DraHost Installer - Cloudflare Tunnel mode tests (token handling, ingress
# migration, local origin CA/certificates, firewall port set, summary).
# Simulated unit tests: no real tunnel, network, firewall or service is used.
set -u
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
source "${DIR}/lib.sh"
test_init "tunnel"
load_installer_libs

make_tunnel_token() {
    python3 - <<'PY'
import base64, json
payload = {
    "a": "a" * 32,
    "t": "11111111-2222-3333-4444-555555555555",
    "s": "s" * 64,
}
print(base64.b64encode(json.dumps(payload, separators=(",", ":")).encode()).decode())
PY
}

t_token_parse_and_ensure() {
    make_sandbox
    local token account tid out rc
    token=$(make_tunnel_token)
    account="$(printf 'a%.0s' $(seq 1 32))"
    tid="11111111-2222-3333-4444-555555555555"

    assert_true "valid tunnel token parses" tunnel_parse_token "$token"
    assert_eq "$account" "$TUNNEL_TOKEN_ACCOUNT" "account id parsed"
    assert_eq "$tid" "$TUNNEL_TOKEN_ID" "tunnel id parsed"

    assert_false "empty token rejected" tunnel_parse_token ""
    assert_eq "token is empty" "$TUNNEL_ERROR" "empty error message"
    assert_false "short/garbage token rejected" tunnel_parse_token "not-a-token"
    assert_contains "$TUNNEL_ERROR" "invalid" "garbage error message"
    local bad_json
    bad_json=$(printf '{"a":"%s"}' "$account" | base64 -w0)
    assert_false "token missing fields rejected" tunnel_parse_token "$bad_json"
    assert_contains "$TUNNEL_ERROR" "missing" "missing field error message"

    # Non-interactive with env token: validated, persisted safely, never logged.
    local outfile="${TEST_TMP}/token-out.txt"
    DRAHOST_NONINTERACTIVE=1 CF_TUNNEL_TOKEN="$token" tunnel_ensure_token >"$outfile" 2>&1 \
        || _fail "tunnel_ensure_token failed: $(cat "$outfile")"
    out=$(cat "$outfile")
    assert_contains "$out" "Cloudflare Tunnel token valid" "token accepted message"
    assert_eq "$tid" "$CF_TUNNEL_ID" "CF_TUNNEL_ID set in memory"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "CF_TUNNEL_ID=${tid}" "tunnel id persisted (non-secret)"
    assert_not_contains "$(cat "$DRAHOST_CONFIG_FILE")" "$token" "tunnel token absent from config.env"
    assert_file_mode "$SECRETS_FILE" "600" "secrets.env mode 600"
    assert_contains "$(cat "$SECRETS_FILE")" "CF_TUNNEL_TOKEN='${token}'" "tunnel token persisted in secrets.env"
    log_info "debug tunnel token: ${token}"
    assert_not_contains "$(cat "$DRAHOST_LOG_FILE")" "$token" "tunnel token redacted from log"

    # Invalid env token dies with status 2 and no secret is persisted.
    rc=0
    out=$( ( DRAHOST_NONINTERACTIVE=1 CF_TUNNEL_TOKEN="bad-token" tunnel_ensure_token ) 2>&1 ) || rc=$?
    assert_eq "2" "$rc" "invalid env token exit code"
    assert_contains "$out" "Invalid CF_TUNNEL_TOKEN" "invalid env token message"
    assert_not_contains "$out" "bad-token" "invalid token value not echoed"

    # An explicitly exported token wins over the persisted one after resume.
    make_sandbox
    DRAHOST_NONINTERACTIVE=1 CF_TUNNEL_TOKEN="$token" tunnel_ensure_token >/dev/null 2>&1
    local new_tid="22222222-3333-4444-5555-666666666666" new_token
    new_token=$(python3 -c 'import base64, json, sys; t=sys.argv[1]; print(base64.b64encode(json.dumps({"a":"b"*32,"t":t,"s":"n"*64}, separators=(",", ":")).encode()).decode())' "$new_tid")
    export CF_TUNNEL_TOKEN="$new_token"
    config_init
    secrets_load
    assert_eq "$new_token" "$CF_TUNNEL_TOKEN" "explicit env tunnel token overrides secrets.env"
    unset CF_TUNNEL_TOKEN
    config_init

    # Interactive retry: bad token then valid token on stdin.
    make_sandbox
    out=$(printf 'nope\n%s\n' "$token" | ( CF_TUNNEL_TOKEN="" tunnel_ensure_token ) 2>&1) \
        || _fail "interactive tunnel_ensure_token failed: $out"
    assert_contains "$out" "Invalid Cloudflare Tunnel token" "interactive invalid token reported"
    assert_contains "$out" "Cloudflare Tunnel token valid" "interactive retry accepted"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "CF_TUNNEL_ID=${tid}" "interactive tunnel id persisted"
    assert_contains "$(cat "$SECRETS_FILE")" "CF_TUNNEL_TOKEN='${token}'" "interactive token persisted"
}

t_ingress_prepare_fresh_and_ports() {
    make_sandbox
    local out rc
    assert_eq "direct" "$INGRESS_MODE" "default ingress direct"
    assert_true "tunnel allowed port 8443" tunnel_daemon_port_allowed 8443
    assert_true "tunnel allowed port 2053" tunnel_daemon_port_allowed 2053
    assert_true "tunnel allowed port 2083" tunnel_daemon_port_allowed 2083
    assert_true "tunnel allowed port 2087" tunnel_daemon_port_allowed 2087
    assert_true "tunnel allowed port 2096" tunnel_daemon_port_allowed 2096
    assert_false "8080 not HTTPS-supported by Cloudflare" tunnel_daemon_port_allowed 8080
    assert_false "443 reserved for panel vhost" tunnel_daemon_port_allowed 443
    assert_false "80 not allowed" tunnel_daemon_port_allowed 80

    local outfile="${TEST_TMP}/ingress-out.txt"
    INGRESS_MODE="tunnel"
    ingress_prepare >"$outfile" 2>&1 || _fail "ingress_prepare fresh tunnel failed: $(cat "$outfile")"
    out=$(cat "$outfile")
    assert_eq "tunnel" "$INGRESS_MODE" "INGRESS_MODE set to tunnel"
    assert_eq "8443" "$DAEMON_PORT" "daemon port migrated 8080 -> 8443"
    assert_contains "$out" "changed from 8080 to 8443" "port migration explained"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "INGRESS_MODE=tunnel" "ingress mode persisted"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "DAEMON_PORT=8443" "daemon port persisted"

    # An already-supported custom tunnel port is preserved.
    make_sandbox
    INGRESS_MODE="tunnel"; DAEMON_PORT="2053"
    ingress_prepare >"$outfile" 2>&1 || _fail "ingress_prepare custom port failed: $(cat "$outfile")"
    assert_eq "2053" "$DAEMON_PORT" "custom tunnel port preserved"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "DAEMON_PORT=2053" "custom port persisted"

    # An unsupported custom port is refused when switching to tunnel.
    make_sandbox
    rc=0
    out=$( ( INGRESS_MODE=tunnel DAEMON_PORT=8081 ingress_prepare ) 2>&1 ) || rc=$?
    assert_eq "2" "$rc" "unsupported tunnel port exit code"
    assert_contains "$out" "Cloudflare-supported HTTPS port" "unsupported port explained"

    # Invalid ingress mode is refused.
    rc=0
    out=$( ( INGRESS_MODE=bogus ingress_prepare ) 2>&1 ) || rc=$?
    assert_eq "2" "$rc" "invalid ingress mode exit code"
    assert_contains "$out" "INGRESS_MODE must be" "invalid ingress mode explained"
}

t_ingress_prepare_resume_migration() {
    make_sandbox
    local out
    config_set INGRESS_MODE direct
    config_set DAEMON_PORT 8080
    local s
    for s in config dns node ssl firewall verify; do
        state_mark_done "$s"
    done
    INGRESS_MODE="direct"; DAEMON_PORT="8080"
    local outfile="${TEST_TMP}/migration-out.txt"

    INGRESS_MODE="tunnel"
    ingress_prepare >"$outfile" 2>&1 || _fail "direct -> tunnel migration failed: $(cat "$outfile")"
    out=$(cat "$outfile")
    assert_eq "tunnel" "$INGRESS_MODE" "mode switched to tunnel"
    assert_eq "8443" "$DAEMON_PORT" "port switched to 8443"
    assert_contains "$out" "Ingress mode selected: tunnel" "migration logged"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "INGRESS_MODE=tunnel" "tunnel mode persisted"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "DAEMON_PORT=8443" "8443 persisted"
    assert_true "config stage stays done" state_is_done config
    for s in dns node ssl firewall verify; do
        assert_false "stage ${s} unmarked for rerun" state_is_done "$s"
    done

    # Reverse migration tunnel -> direct restores port 8080 and unmarks stages.
    for s in dns node ssl firewall verify; do
        state_mark_done "$s"
    done
    INGRESS_MODE="direct"
    ingress_prepare >"$outfile" 2>&1 || _fail "tunnel -> direct migration failed: $(cat "$outfile")"
    out=$(cat "$outfile")
    assert_eq "direct" "$INGRESS_MODE" "mode switched to direct"
    assert_eq "8080" "$DAEMON_PORT" "port switched back to 8080"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "INGRESS_MODE=direct" "direct mode persisted"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "DAEMON_PORT=8080" "8080 persisted"
    for s in dns node ssl firewall verify; do
        assert_false "stage ${s} unmarked after reverse switch" state_is_done "$s"
    done

    # Same mode with unchanged port leaves completed stages alone.
    for s in dns node ssl firewall verify; do
        state_mark_done "$s"
    done
    ingress_prepare >"$outfile" 2>&1 || _fail "no-op ingress_prepare failed: $(cat "$outfile")"
    assert_true "completed stages remain done on no-op" state_is_done dns
    assert_true "ssl remains done on no-op" state_is_done ssl
}

t_local_ca_and_origin_certificates() {
    make_sandbox
    local update_marker="${SANDBOX}/update-ca.called"
    cat > "${SANDBOX}/update-ca" <<'EOF'
#!/usr/bin/env bash
printf 'called\n' >> "$UPDATE_CA_MARKER"
EOF
    chmod +x "${SANDBOX}/update-ca"
    export UPDATE_CA_BIN="${SANDBOX}/update-ca"
    export UPDATE_CA_MARKER="$update_marker"

    local out
    out=$( tunnel_setup_local_ca 2>&1 ) || _fail "tunnel_setup_local_ca failed: $out"
    assert_file_exists "${LOCAL_TLS_DIR}/ca.key" "local CA key created"
    assert_file_exists "${LOCAL_TLS_DIR}/ca.crt" "local CA cert created"
    assert_file_mode "${LOCAL_TLS_DIR}/ca.key" "600" "local CA key mode 600"
    assert_file_mode "${LOCAL_TLS_DIR}/ca.crt" "644" "local CA cert mode 644"
    assert_file_exists "$LOCAL_CA_TRUST_FILE" "local CA installed as trust file"
    assert_true "trust file matches CA cert" cmp -s "${LOCAL_TLS_DIR}/ca.crt" "$LOCAL_CA_TRUST_FILE"
    assert_eq "1" "$(wc -l < "$update_marker" | tr -d ' ')" "update-ca-certificates called once"
    # Second call is idempotent (CA kept, trust update not called again).
    out=$( tunnel_setup_local_ca 2>&1 ) || _fail "second tunnel_setup_local_ca failed: $out"
    assert_contains "$out" "already present" "existing CA reported"
    assert_eq "1" "$(wc -l < "$update_marker" | tr -d ' ')" "trust update not repeated"

    local domain="cp.svk.my.id"
    out=$( tunnel_issue_origin_cert "$domain" 2>&1 ) || _fail "tunnel_issue_origin_cert failed: $out"
    assert_file_exists "${LETSENCRYPT_LIVE_DIR}/${domain}/fullchain.pem" "origin fullchain created"
    assert_file_exists "${LETSENCRYPT_LIVE_DIR}/${domain}/privkey.pem" "origin key created"
    assert_file_mode "${LETSENCRYPT_LIVE_DIR}/${domain}/privkey.pem" "600" "origin key mode 600"
    assert_true "origin cert valid" tunnel_origin_cert_valid "$domain"
    assert_true "cert_exists_for sees origin cert" cert_exists_for "$domain"
    assert_false "other domain cert missing" tunnel_origin_cert_valid "node01.svk.my.id"
    assert_cmd_ok "origin chain verifies against local CA" \
        openssl verify -CAfile "${LOCAL_TLS_DIR}/ca.crt" "${LETSENCRYPT_LIVE_DIR}/${domain}/fullchain.pem"
    local san
    san=$(openssl x509 -in "${LETSENCRYPT_LIVE_DIR}/${domain}/fullchain.pem" -noout -ext subjectAltName 2>/dev/null)
    assert_contains "$san" "DNS:${domain}" "SAN covers domain"
    assert_contains "$san" "DNS:localhost" "SAN covers localhost"
    assert_contains "$san" "IP Address:127.0.0.1" "SAN covers 127.0.0.1"
    assert_eq "2" "$(grep -c 'BEGIN CERTIFICATE' "${LETSENCRYPT_LIVE_DIR}/${domain}/fullchain.pem")" "fullchain contains leaf + CA"

    local before after
    before=$(file_sha256 "${LETSENCRYPT_LIVE_DIR}/${domain}/fullchain.pem")
    out=$( tunnel_issue_origin_cert "$domain" 2>&1 ) || _fail "idempotent cert issue failed: $out"
    after=$(file_sha256 "${LETSENCRYPT_LIVE_DIR}/${domain}/fullchain.pem")
    assert_eq "$before" "$after" "valid origin cert is not reissued"
    assert_contains "$out" "already present" "existing origin cert reported"

    # A pre-existing non-local-CA (e.g. Let's Encrypt) lineage is archived
    # aside before a local-CA origin certificate is written, and its Certbot
    # renewal config is moved out of the way.
    local other="legacy.svk.my.id"
    mkdir -p "${LETSENCRYPT_LIVE_DIR}/${other}"
    printf 'legacy-cert\n' > "${LETSENCRYPT_LIVE_DIR}/${other}/fullchain.pem"
    printf 'legacy-key\n' > "${LETSENCRYPT_LIVE_DIR}/${other}/privkey.pem"
    mkdir -p "${LETSENCRYPT_RENEWAL_DIR}"
    printf 'legacy-renewal\n' > "${LETSENCRYPT_RENEWAL_DIR}/${other}.conf"
    out=$( tunnel_issue_origin_cert "$other" 2>&1 ) || _fail "issuing over legacy lineage failed: $out"
    assert_contains "$out" "Archived existing certificate" "legacy cert lineage archived"
    assert_eq "1" "$(find "${LETSENCRYPT_LIVE_DIR}" -maxdepth 1 -name "${other}.pre-tunnel.*" -type d | wc -l | tr -d ' ')" "legacy live dir archived aside"
    assert_true "new origin cert valid after archiving" tunnel_origin_cert_valid "$other"
    assert_eq "1" "$(find "${LETSENCRYPT_RENEWAL_DIR}" -maxdepth 1 -name "${other}.conf.pre-tunnel.*.bak" -type f | wc -l | tr -d ' ')" "legacy renewal conf archived aside"
}

t_tunnel_env_service_template() {
    make_sandbox
    local token out
    token=$(make_tunnel_token)
    CF_TUNNEL_TOKEN="$token"
    out=$( tunnel_write_env_file 2>&1 ) || _fail "tunnel_write_env_file failed: $out"
    assert_file_exists "$TUNNEL_ENV_FILE" "cloudflared env file written"
    assert_file_mode "$TUNNEL_ENV_FILE" "600" "cloudflared env file mode 600"
    assert_eq "TUNNEL_TOKEN=${token}" "$(cat "$TUNNEL_ENV_FILE")" "env file contains TUNNEL_TOKEN only"
    assert_not_contains "$out" "$token" "token not printed"

    TPL_CLOUDFLARED_BIN="/usr/local/bin/cloudflared" \
        TPL_TUNNEL_ENV_FILE="/etc/drahost/cloudflared.env" \
        render_template "${REPO_ROOT}/assets/templates/cloudflared.service.tpl" > "${TEST_TMP}/cloudflared.service"
    local unit
    unit=$(cat "${TEST_TMP}/cloudflared.service")
    assert_contains "$unit" "Type=simple" "cloudflared unit is Type=simple"
    assert_contains "$unit" "ExecStart=/usr/local/bin/cloudflared --no-autoupdate tunnel run" "cloudflared exec line"
    assert_contains "$unit" "EnvironmentFile=/etc/drahost/cloudflared.env" "cloudflared env file wired"
    assert_contains "$unit" "Restart=on-failure" "cloudflared restarts on failure"
    assert_contains "$unit" "WantedBy=multi-user.target" "cloudflared enabled at boot"
    assert_not_contains "$unit" "__" "no unrendered placeholders"
}

t_firewall_ports_node_validation_and_summary() {
    make_sandbox
    local ports expected out
    INGRESS_MODE="tunnel"; DAEMON_PORT="8443"; WINGS_SFTP_PORT="2022"
    NODE_ALLOC_RANGE_START="25565"; NODE_ALLOC_RANGE_END="25614"
    ports=$(firewall_required_ports)
    expected=$'2022/tcp\n25565:25614/tcp\n25565:25614/udp'
    assert_eq "$expected" "$ports" "tunnel firewall ports exclude 80/443/daemon"
    assert_not_contains "$ports" "80/tcp" "80/tcp not required in tunnel mode"
    assert_not_contains "$ports" "443/tcp" "443/tcp not required in tunnel mode"
    assert_not_contains "$ports" "8443/tcp" "daemon port not required in tunnel mode"

    INGRESS_MODE="direct"; DAEMON_PORT="8080"
    ports=$(firewall_required_ports)
    assert_contains "$ports" "80/tcp" "direct mode requires 80/tcp"
    assert_contains "$ports" "443/tcp" "direct mode requires 443/tcp"
    assert_contains "$ports" "8080/tcp" "direct mode requires daemon port"

    # pre-SSL opening is skipped in tunnel mode (no ufw/firewall-cmd call).
    local bin="${SANDBOX}/bin"
    cat > "${bin}/ufw" <<EOF
#!/usr/bin/env bash
printf 'ufw %s\\n' "\$*" >> "${SANDBOX}/fw-calls.log"
exit 0
EOF
    cat > "${bin}/firewall-cmd" <<EOF
#!/usr/bin/env bash
printf 'firewall-cmd %s\\n' "\$*" >> "${SANDBOX}/fw-calls.log"
exit 0
EOF
    chmod +x "${bin}/ufw" "${bin}/firewall-cmd"
    local old_path="$PATH"
    PATH="${bin}:${PATH}"
    INGRESS_MODE="tunnel"
    firewall_pre_ssl_allow >/dev/null 2>&1 || _fail "firewall_pre_ssl_allow tunnel failed"
    assert_file_absent "${SANDBOX}/fw-calls.log" "no firewall calls for tunnel pre-SSL"
    PATH="$old_path"

    # Node validation enforces Cloudflare-supported daemon port in tunnel mode.
    NODE_NAME="DraHost Node 01"; LOCATION_SHORT="drahost"; LOCATION_LONG="DraHost Location"
    NODE_MEMORY_MB="1024"; NODE_DISK_MB="10240"; NODE_MEMORY_OVERALLOCATE="0"
    NODE_DISK_OVERALLOCATE="0"; NODE_UPLOAD_SIZE="100"
    WINGS_DATA_DIR="/var/lib/pterodactyl/volumes"
    INGRESS_MODE="tunnel"; DAEMON_PORT="8443"; WINGS_SFTP_PORT="2022"
    NODE_ALLOC_RANGE_START="25565"; NODE_ALLOC_RANGE_END="25614"
    assert_true "node validation accepts daemon port 8443 in tunnel mode" node_validate_settings
    local rc=0
    out=$( ( DAEMON_PORT=8080 node_validate_settings ) 2>&1 ) || rc=$?
    assert_eq "7" "$rc" "daemon port 8080 rejected in tunnel mode"
    assert_contains "$out" "Cloudflare-supported HTTPS port" "tunnel daemon port error shown"

    # Summary reflects tunnel mode and does not advise DNS-only records.
    INGRESS_MODE="tunnel"; DAEMON_PORT="8443"
    PANEL_DOMAIN="cp.svk.my.id"; NODE_DOMAIN="node01.svk.my.id"
    ADMIN_USERNAME="admin"; ADMIN_EMAIL="admin@example.com"; NODE_ID="20"
    NODE_ALLOC_RANGE_START="25565"; NODE_ALLOC_RANGE_END="25614"
    PUBLIC_IPV4="203.0.113.10"; WINGS_SFTP_PORT="2022"
    THEME_STATUS="skipped"; EGG_STATUS="imported"; EGG_IMPORTED_COUNT="1"; EGG_NEST_NAME="DraHost"
    out=$( cleanup_summary )
    assert_contains "$out" "cloudflare tunnel" "summary names Cloudflare Tunnel ingress"
    assert_contains "$out" "https://127.0.0.1:443" "summary shows panel origin"
    assert_contains "$out" "https://127.0.0.1:8443" "summary shows Wings origin"
    assert_not_contains "$out" "DNS-only (grey cloud)" "tunnel summary omits DNS-only advice"
    assert_contains "$out" "SFTP/allocation ports still require direct reachability" "tunnel summary warns about non-HTTP ports"

    # Verification config check reports tunnel ingress and rejects bad port.
    PANEL_SUBDOMAIN="cp"; NODE_SUBDOMAIN="node01"
    VERIFY_PASS=0; VERIFY_WARN=0; VERIFY_FAIL=0; VERIFY_LINES=()
    verify_check_config >/dev/null 2>&1
    assert_contains "${VERIFY_LINES[*]}" "Ingress: Cloudflare Tunnel" "verify reports tunnel ingress"
    assert_eq "0" "$VERIFY_FAIL" "verify config passes for tunnel port 8443"
    VERIFY_PASS=0; VERIFY_WARN=0; VERIFY_FAIL=0; VERIFY_LINES=()
    DAEMON_PORT="8080"
    verify_check_config >/dev/null 2>&1
    assert_eq "1" "$VERIFY_FAIL" "verify config fails for unsupported tunnel port"
    assert_contains "${VERIFY_LINES[*]}" "Cloudflare-supported HTTPS port" "verify explains tunnel port requirement"
}

t_tunnel_dns_wait_and_preview() {
    make_sandbox
    local tid="11111111-2222-3333-4444-555555555555"
    local target="${tid}.cfargotunnel.com"
    PANEL_DOMAIN="cp.svk.my.id"; NODE_DOMAIN="node01.svk.my.id"
    INGRESS_MODE="tunnel"; CF_TUNNEL_ID="$tid"; PUBLIC_IPV4="203.0.113.10"

    assert_true "104.16.1.1 is a Cloudflare edge IP" cloudflare_ipv4_is_edge 104.16.1.1
    assert_true "172.64.0.1 is a Cloudflare edge IP" cloudflare_ipv4_is_edge 172.64.0.1
    assert_false "origin IP is not a Cloudflare edge IP" cloudflare_ipv4_is_edge 203.0.113.10
    assert_false "invalid IPv4 is not an edge IP" cloudflare_ipv4_is_edge 999.1.1.1
    assert_false "octal-looking IPv4 is not treated as valid edge" cloudflare_ipv4_is_edge 0104.16.1.1
    assert_false "empty answer list rejected" cloudflare_answers_are_edge ""
    assert_true "all edge answers accepted" cloudflare_answers_are_edge "104.16.1.1 172.64.0.1"
    assert_false "mixed origin answer rejected" cloudflare_answers_are_edge "104.16.1.1 203.0.113.10"

    # Proxied CNAMEs are flattened: public resolvers return Cloudflare edge A
    # records and NO CNAME answer. The dig stub reproduces that.
    local bindir="${SANDBOX}/fakebin"
    mkdir -p "$bindir"
    cat > "${bindir}/dig" <<'EOF'
#!/usr/bin/env bash
# Minimal dig stub for a proxied CNAME flattened to Cloudflare edge A records.
args="$*"
if [[ "$args" == *" CNAME"* ]]; then
    exit 0
fi
if [[ "${FAKE_DIG_STALE:-0}" == "1" ]]; then
    printf '203.0.113.10\n'
    exit 0
fi
if [[ "$args" == *"@1.1.1.1"* || "$args" == *"@8.8.8.8"* ]]; then
    case "$args" in
        *cp.svk.my.id*) printf '104.16.1.1\n104.16.2.2\n' ;;
        *node01.svk.my.id*) printf '172.64.1.1\n172.64.2.2\n' ;;
        *) : ;;
    esac
fi
EOF
    chmod +x "${bindir}/dig"
    local old_path="$PATH"
    PATH="${bindir}:${PATH}"
    TUNNEL_DNS_PROPAGATION_TIMEOUT=2; DNS_PROPAGATION_INTERVAL=1
    local out
    out=$(cloudflare_verify_dns 2>&1) || _fail "tunnel edge DNS propagation verify failed: $out"
    assert_contains "$out" "resolves to Cloudflare edge IPs" "tunnel edge DNS propagation reported"
    assert_contains "$out" "proxied CNAME -> ${target}" "tunnel target reported"
    assert_eq "104.16.1.1
104.16.2.2" "$(dns_lookup_a "$PANEL_DOMAIN" 1.1.1.1)" "fake dig edge A answers"

    # An origin IP answer (e.g. stale cached DNS-only A record) must fail fast.
    local stale_rc=0 stale_out
    export FAKE_DIG_STALE=1
    TUNNEL_DNS_PROPAGATION_TIMEOUT=0; DNS_PROPAGATION_INTERVAL=1
    cloudflare_verify_dns >/dev/null 2>&1 || stale_rc=$?
    stale_out="${CF_API_ERROR:-}"
    assert_eq "1" "$stale_rc" "stale origin A answer rejected"
    assert_contains "$stale_out" "did not resolve to Cloudflare edge IPs" "stale answer failure explains edge requirement"
    assert_contains "$stale_out" "TTL expires" "stale answer failure mentions cached TTL"
    unset FAKE_DIG_STALE

    INGRESS_MODE="tunnel"; CF_TUNNEL_ID="$tid"; PANEL_DOMAIN="cp.svk.my.id"; NODE_DOMAIN="node01.svk.my.id"
    PANEL_SUBDOMAIN="cp"; NODE_SUBDOMAIN="node01"
    PUBLIC_IPV4="203.0.113.10"; ADMIN_USERNAME="admin"; ADMIN_EMAIL="admin@example.com"
    NODE_MEMORY_MB=4096; NODE_DISK_MB=20480; DAEMON_PORT=8443
    CF_PLAN_LINES=("PANEL: convert A record to CNAME — cp.svk.my.id: 203.0.113.10 -> ${target} (proxied=true)")
    EXISTING_PANEL=0
    PATH="$old_path"
    out=$(domain_show_preview)
    assert_contains "$out" "Cloudflare Tunnel (outbound cloudflared" "preview shows tunnel ingress"
    assert_contains "$out" "https://node01.svk.my.id:8443" "preview shows tunnel node URL"
    assert_contains "$out" "DNS changes (Cloudflare Tunnel proxied CNAMEs)" "preview labels tunnel DNS plan"
    assert_contains "$out" "inbound 80/443/8443 stay closed" "preview tunnel firewall note"
    assert_not_contains "$out" "80, 443, 8443, 2022" "preview does not claim web ports open in tunnel mode"
}

run_test "tunnel token parsing and secure persistence" t_token_parse_and_ensure
run_test "ingress prepare: fresh tunnel mode, port rules" t_ingress_prepare_fresh_and_ports
run_test "ingress prepare: resume migration direct <-> tunnel" t_ingress_prepare_resume_migration
run_test "local origin CA and per-domain origin certificates" t_local_ca_and_origin_certificates
run_test "cloudflared environment file and service template" t_tunnel_env_service_template
run_test "tunnel firewall ports, node validation, summary and verify config" t_firewall_ports_node_validation_and_summary
run_test "tunnel DNS propagation and installation plan preview" t_tunnel_dns_wait_and_preview

test_summary "test-tunnel.sh"
