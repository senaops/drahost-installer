#!/usr/bin/env bash
# DraHost Installer - tests for lib/validate.sh and modules/domain.sh.
set -u
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
source "${DIR}/lib.sh"
test_init "domain"
load_installer_libs

# ---------------------------------------------------------------------------
t_subdomain_valid() {
    local label
    for label in panel game-01 a 1panel cp a--b abcdefghijklmnopqrstuvwxyz0123456789 x-9; do
        if ! validate_subdomain "$label"; then _fail "expected valid subdomain '$label': $VALIDATE_ERROR"; fi
    done
    local max63
    max63=$(printf 'a%.0s' $(seq 1 63))
    assert_true "63-char label valid" validate_subdomain "$max63"
    assert_true "numeric label valid" validate_subdomain "123"
}

t_subdomain_invalid() {
    local label
    for label in "" "Panel" "panel.node" ".panel" "panel." "-panel" "panel-" "pan_el" "pan el" "www" \
        "pan!el" "pánel" "a"$'\t'"b"; do
        if validate_subdomain "$label" 2>/dev/null; then _fail "expected invalid subdomain '$label'"; fi
        assert_true "error message set for '$label'" test -n "$VALIDATE_ERROR"
    done
    local max64
    max64=$(printf 'a%.0s' $(seq 1 64))
    assert_false "64-char label rejected" validate_subdomain "$max64"
    assert_contains "$VALIDATE_ERROR" "63" "length error mentions 63"
    validate_subdomain "Bad" || true
    assert_contains "$VALIDATE_ERROR" "lowercase" "uppercase error"
    validate_subdomain "www" || true
    assert_contains "$VALIDATE_ERROR" "www" "www error"
    validate_subdomain "" || true
    assert_contains "$VALIDATE_ERROR" "empty" "empty error"
}

t_normalize_subdomain() {
    assert_eq "panel" "$(normalize_subdomain '  Panel  ')" "trim + lowercase"
    assert_eq "game-01" "$(normalize_subdomain $'Game-01\t')" "tab trim"
    assert_eq "" "$(normalize_subdomain '   ')" "blank -> empty"
}

t_full_domain() {
    assert_true "panel.svk.my.id valid" validate_full_domain "panel.svk.my.id"
    assert_true "a.b.c valid" validate_full_domain "a.b.c"
    assert_false "no dot invalid" validate_full_domain "localhost"
    assert_false "uppercase invalid" validate_full_domain "Panel.svk.my.id"
    assert_false "empty invalid" validate_full_domain ""
    assert_false "leading hyphen label" validate_full_domain "panel.-x.svk.my.id"
    assert_false "double dot" validate_full_domain "panel..svk.my.id"
    assert_false "bad chars" validate_full_domain "panel_x.svk.my.id"
    local long
    long="$(printf 'a%.0s' $(seq 1 64)).svk.my.id"
    assert_false "label > 63" validate_full_domain "$long"
}

t_email() {
    assert_true "simple email" validate_email "admin@example.com"
    assert_true "plus tag" validate_email "a.b+tag@sub.example.co.id"
    assert_false "empty email" validate_email ""
    assert_false "no @" validate_email "admin.example.com"
    assert_false "no TLD" validate_email "admin@example"
    assert_false "spaces" validate_email "ad min@example.com"
    assert_false "too long" validate_email "$(printf 'a%.0s' $(seq 1 190))@x.io"
}

t_username() {
    assert_true "admin" validate_username "admin"
    assert_true "allowed chars" validate_username "Admin_01.test-x"
    assert_true "min length 3" validate_username "abc"
    assert_false "empty" validate_username ""
    assert_false "too short" validate_username "ab"
    assert_false "too long" validate_username "$(printf 'a%.0s' $(seq 1 31))"
    assert_false "starts with dot" validate_username ".admin"
    assert_false "space" validate_username "ad min"
    assert_false "special char" validate_username "admin@host"
}

t_password() {
    assert_true "strong password" validate_password "Str0ngPass"
    assert_true "min 8" validate_password "Abcdef12"
    assert_false "too short" validate_password "Abc123"
    assert_false "no upper" validate_password "abcdef12"
    assert_false "no lower" validate_password "ABCDEF12"
    assert_false "no digit" validate_password "Abcdefgh"
    assert_false "too long" validate_password "$(printf 'A%.0s' $(seq 1 100))a1$(printf 'b%.0s' $(seq 1 90))"
    assert_false "empty" validate_password ""
}

t_ports() {
    assert_true "port 1" validate_port 1
    assert_true "port 65535" validate_port 65535
    assert_true "port 8080" validate_port 8080
    assert_false "port 0" validate_port 0
    assert_false "port 65536" validate_port 65536
    assert_false "negative" validate_port -5
    assert_false "letters" validate_port "80a"
    assert_false "empty" validate_port ""
}

t_allocation_range() {
    assert_true "25565-25614" validate_allocation_range 25565 25614
    assert_true "single 1025" validate_allocation_range 1025 1025
    assert_true "max 1000 ports (3000-3999)" validate_allocation_range 3000 3999
    assert_false "1024 start rejected" validate_allocation_range 1024 2024
    assert_contains "$VALIDATE_ERROR" "1025" "start must be >=1025"
    assert_false "end before start" validate_allocation_range 25565 25564
    assert_false "1001 ports rejected (3000-4000)" validate_allocation_range 3000 4000
    assert_contains "$VALIDATE_ERROR" "1000" "limit error"
    assert_false "overlaps daemon port 8080" validate_allocation_range 8000 8100
    assert_contains "$VALIDATE_ERROR" "8080" "reserved daemon port named"
    assert_false "overlaps SFTP 2022" validate_allocation_range 2000 2030
    assert_true "range just below 2022" validate_allocation_range 1900 2021
    assert_true "range just above daemon 8080" validate_allocation_range 8081 8180
    assert_false "end port out of range" validate_allocation_range 25565 70000
}

t_ipv4_ipv6() {
    assert_true "public IPv4" validate_ipv4 "203.0.113.10"
    assert_true "8.8.8.8" validate_ipv4 "8.8.8.8"
    assert_false "empty" validate_ipv4 ""
    assert_false "octet 256" validate_ipv4 "203.0.113.256"
    assert_false "missing octet" validate_ipv4 "203.0.113"
    assert_false "loopback" validate_ipv4 "127.0.0.1"
    assert_false "loopback other" validate_ipv4 "127.1.2.3"
    assert_false "0.0.0.0" validate_ipv4 "0.0.0.0"
    assert_false "hostname" validate_ipv4 "example.com"
    assert_true "IPv6 doc" validate_ipv6 "2001:db8::1"
    assert_true "IPv6 full" validate_ipv6 "2001:0db8:85a3:0000:0000:8a2e:0370:7334"
    assert_false "IPv6 invalid" validate_ipv6 "2001:db8:::1"
    assert_false "IPv4 not IPv6" validate_ipv6 "203.0.113.10"
}

t_ints_and_choice() {
    assert_true "int 1" validate_positive_int 1 1 10
    assert_true "int 10" validate_positive_int 10 1 10
    assert_false "int 0" validate_positive_int 0 1 10
    assert_false "int 11" validate_positive_int 11 1 10
    assert_false "int negative" validate_positive_int -1 1 10
    assert_false "int text" validate_positive_int abc 1 10
    assert_true "choice yes" validate_choice yes "yes|no"
    assert_false "choice maybe" validate_choice maybe "yes|no"
    assert_false "choice empty" validate_choice "" "yes|no"
}

t_pair_validation() {
    make_sandbox
    domain_validate_pair "game" "node-01" || _fail "valid pair rejected: $VALIDATE_ERROR"
    domain_validate_pair "panel" "node" || _fail "valid pair panel/node rejected: $VALIDATE_ERROR"
    if domain_validate_pair "same" "same"; then _fail "identical subdomains accepted"; fi
    assert_contains "$VALIDATE_ERROR" "different" "duplicate error message"
    if domain_validate_pair "" "node"; then _fail "empty panel accepted"; fi
    assert_contains "$VALIDATE_ERROR" "panel subdomain" "error names panel"
    if domain_validate_pair "panel" ""; then _fail "empty node accepted"; fi
    assert_contains "$VALIDATE_ERROR" "node subdomain" "error names node"
    if domain_validate_pair "Panel" "node"; then _fail "uppercase accepted"; fi
    if domain_validate_pair "www" "node"; then _fail "www accepted"; fi
    if domain_validate_pair "pan_el" "node"; then _fail "underscore accepted"; fi
    assert_eq "game.svk.my.id" "$(domain_full_name game)" "full name uses base domain"
}

t_base_domain_fixed() {
    make_sandbox
    assert_eq "svk.my.id" "$BASE_DOMAIN" "base domain fixed to svk.my.id"
    assert_eq "" "${PANEL_SUBDOMAIN:-}" "panel subdomain not preset"
    assert_eq "" "${NODE_SUBDOMAIN:-}" "node subdomain not preset"
    # No hardcoded panel/node defaults in shipped configuration or module code.
    if grep -Eq '^[[:space:]]*:?[[:space:]]*"?PANEL_SUBDOMAIN=' "${REPO_ROOT}/config/defaults.conf"; then
        _fail "defaults.conf must not define PANEL_SUBDOMAIN"
    fi
    if grep -Eq '^[[:space:]]*:?[[:space:]]*"?NODE_SUBDOMAIN=' "${REPO_ROOT}/config/defaults.conf"; then
        _fail "defaults.conf must not define NODE_SUBDOMAIN"
    fi
    if grep -rEq '(panel|node)\.svk\.my\.id' "${REPO_ROOT}/config" "${REPO_ROOT}/lib" "${REPO_ROOT}/modules" "${REPO_ROOT}/install.sh"; then
        _fail "hardcoded panel./node.svk.my.id domain literal found in installer code"
    fi
}

t_domain_ask_preconfigured() {
    make_sandbox
    PANEL_SUBDOMAIN="Game-Panel"
    assert_cmd_fails "uppercase preconfigured subdomain rejected" domain_ask_subdomain "PANEL" PANEL_SUBDOMAIN "${NODE_SUBDOMAIN:-}"
    assert_contains "$CMD_OUT" "Invalid PANEL subdomain" "uppercase abort message"
    PANEL_SUBDOMAIN="game-panel"
    domain_ask_subdomain "PANEL" PANEL_SUBDOMAIN "${NODE_SUBDOMAIN:-}" || _fail "valid preconfigured subdomain failed"
    assert_eq "game-panel" "$PANEL_SUBDOMAIN" "var kept"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "PANEL_SUBDOMAIN=game-panel" "persisted"
    # Conflict with the other service's label
    NODE_SUBDOMAIN="game-panel"
    assert_cmd_fails "same label as node rejected" domain_ask_subdomain "PANEL" PANEL_SUBDOMAIN "$NODE_SUBDOMAIN"
    assert_contains "$CMD_OUT" "different" "conflict message"
    # Invalid configured value aborts
    PANEL_SUBDOMAIN="bad_label"
    assert_cmd_fails "invalid configured label aborts" domain_ask_subdomain "PANEL" PANEL_SUBDOMAIN ""
    assert_contains "$CMD_OUT" "Invalid PANEL subdomain" "abort message"
    # No subdomain is never silently assumed
    PANEL_SUBDOMAIN=""
    DRAHOST_NONINTERACTIVE=1
    assert_cmd_fails "noninteractive without subdomain aborts" domain_ask_subdomain "PANEL" PANEL_SUBDOMAIN ""
    DRAHOST_NONINTERACTIVE=0
}

t_domain_ask_interactive_retry() {
    make_sandbox
    local out
    out=$( {
        printf 'Bad Label\nwww\npanel\n'
    } | (
        PANEL_SUBDOMAIN=""
        NODE_SUBDOMAIN="node"
        domain_ask_subdomain "PANEL" PANEL_SUBDOMAIN "$NODE_SUBDOMAIN"
        printf 'FINAL=%s\n' "$PANEL_SUBDOMAIN"
    ) 2>&1 )
    assert_contains "$out" "Invalid PANEL subdomain" "invalid attempts reported"
    assert_contains "$out" "FINAL=panel" "accepted third attempt"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "PANEL_SUBDOMAIN=panel" "persisted after prompt"
    # Same label as node is rejected in the prompt loop too.
    out=$( {
        printf 'node\nother\n'
    } | (
        PANEL_SUBDOMAIN=""
        NODE_SUBDOMAIN="node"
        domain_ask_subdomain "PANEL" PANEL_SUBDOMAIN "$NODE_SUBDOMAIN"
        printf 'FINAL=%s\n' "$PANEL_SUBDOMAIN"
    ) 2>&1 )
    assert_contains "$out" "already used by the other service" "duplicate rejected in prompt"
    assert_contains "$out" "FINAL=other" "retry accepted"
}

t_domain_ask_panel_and_node() {
    make_sandbox
    PANEL_SUBDOMAIN="cp" NODE_SUBDOMAIN="games"
    domain_ask_panel || _fail "domain_ask_panel failed"
    domain_ask_node || _fail "domain_ask_node failed"
    assert_eq "cp.svk.my.id" "$PANEL_DOMAIN" "panel domain derived"
    assert_eq "games.svk.my.id" "$NODE_DOMAIN" "node domain derived"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "PANEL_DOMAIN=cp.svk.my.id" "panel domain persisted"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "NODE_DOMAIN=games.svk.my.id" "node domain persisted"
    # Node asking with the same value as panel already set must retry.
    local out
    out=$( {
        printf 'games\n'
    } | (
        PANEL_SUBDOMAIN="cp"
        NODE_SUBDOMAIN=""
        domain_ask_subdomain "NODE" NODE_SUBDOMAIN "$PANEL_SUBDOMAIN" 2>/dev/null
        printf 'RESULT=%s\n' "$NODE_SUBDOMAIN"
    ) 2>&1 )
    assert_contains "$out" "RESULT=games" "node accepts non-conflicting label"
}

t_show_preview() {
    make_sandbox
    PANEL_SUBDOMAIN="cp"; NODE_SUBDOMAIN="node01"
    PANEL_DOMAIN="cp.svk.my.id"; NODE_DOMAIN="node01.svk.my.id"
    PUBLIC_IPV4="203.0.113.10"; ADMIN_USERNAME="admin"; ADMIN_EMAIL="admin@example.com"
    NODE_MEMORY_MB=4096; NODE_DISK_MB=20480
    CF_PLAN_LINES=("PANEL: create A record — cp.svk.my.id -> 203.0.113.10 (proxied=false)")
    EXISTING_PANEL=0
    local out
    out=$(domain_show_preview)
    assert_contains "$out" "https://cp.svk.my.id" "panel URL in preview"
    assert_contains "$out" "https://node01.svk.my.id:8080" "node URL in preview"
    assert_contains "$out" "svk.my.id (Cloudflare)" "base domain shown"
    assert_contains "$out" "203.0.113.10" "IP shown"
    assert_contains "$out" "proxied=false" "DNS plan shown"
    assert_contains "$out" "not a Pterodactyl Blade theme" "theme honesty in preview"
    assert_contains "$out" "RAM 4096 MiB, disk 20480 MiB" "node resources shown"

    # Foreign panel directory must be shown as a refusal, never an approval prompt.
    EXISTING_PANEL=1; EXISTING_PANEL_DIR="${PANEL_DIR}"
    echo "<?php // foreign panel" > "${PANEL_DIR}/artisan"
    out=$(domain_show_preview)
    assert_contains "$out" "will refuse to overwrite" "foreign panel refusal shown"
    assert_not_contains "$out" "Proceed with installation" "no approval prompt in preview"
}

run_test "subdomain validation accepts valid DNS labels" t_subdomain_valid
run_test "subdomain validation rejects invalid labels" t_subdomain_invalid
run_test "subdomain normalisation trims and lowercases" t_normalize_subdomain
run_test "full domain validation" t_full_domain
run_test "email validation" t_email
run_test "username validation" t_username
run_test "password policy validation" t_password
run_test "port validation" t_ports
run_test "allocation range validation (1025+, <=1000, reserved)" t_allocation_range
run_test "IPv4 and IPv6 validation" t_ipv4_ipv6
run_test "positive integer and choice validation" t_ints_and_choice
run_test "panel/node subdomain pair validation" t_pair_validation
run_test "base domain fixed to svk.my.id; no hardcoded subdomains" t_base_domain_fixed
run_test "domain_ask_subdomain preconfigured and failure paths" t_domain_ask_preconfigured
run_test "domain_ask_subdomain interactive retry loop" t_domain_ask_interactive_retry
run_test "domain_ask_panel / domain_ask_node derive and persist FQDNs" t_domain_ask_panel_and_node
run_test "installation plan preview content" t_show_preview

test_summary "test-domain.sh"
