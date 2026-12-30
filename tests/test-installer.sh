#!/usr/bin/env bash
# DraHost Installer - core library, configuration, security, update refusal and
# CLI tests. Simulated unit tests: nothing here installs packages, talks to the
# network, edits the host firewall or touches services. Any `curl` used is a
# shell function stub.
set -u
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
source "${DIR}/lib.sh"
test_init "installer"
load_installer_libs
FIXTURES="${REPO_ROOT}/tests/fixtures"
HAVE_PHP=0
if command -v php >/dev/null 2>&1; then HAVE_PHP=1; fi

# ---------------------------------------------------------------------------
# Static analysis / syntax
# ---------------------------------------------------------------------------
t_syntax_and_static_checks() {
    local f
    for f in "${REPO_ROOT}/install.sh" "${REPO_ROOT}"/lib/*.sh "${REPO_ROOT}"/modules/*.sh \
             "${REPO_ROOT}"/tests/lib.sh "${REPO_ROOT}"/tests/test-*.sh; do
        bash -n "$f" || _fail "bash -n failed for ${f}"
    done
    if command -v shellcheck >/dev/null 2>&1; then
        local out
        out=$(shellcheck -x -S error "${REPO_ROOT}/install.sh" "${REPO_ROOT}"/lib/*.sh \
            "${REPO_ROOT}"/modules/*.sh "${REPO_ROOT}"/tests/lib.sh "${REPO_ROOT}"/tests/test-*.sh 2>&1) \
            || _fail "shellcheck error-level findings:\n${out}"
    fi
    if (( HAVE_PHP )); then
        local phpout
        phpout=$(php -l "${REPO_ROOT}/lib/panel-helper.php" 2>&1) || _fail "php -l failed: ${phpout}"
    fi
    python3 - "${REPO_ROOT}" <<'PY' || _fail "python syntax check failed"
import pathlib, sys
root = pathlib.Path(sys.argv[1])
for f in list((root / "lib").glob("*.py")) + list((root / "tests" / "mocks").glob("*.py")):
    compile(f.read_text(encoding="utf-8"), str(f), "exec")
PY
}

t_required_tree_and_pinned_versions() {
    local f
    for f in install.sh README.md LICENSE CHANGELOG.md .gitignore VERSION \
             modules/system.sh modules/requirements.sh modules/cloudflare.sh modules/domain.sh \
             modules/panel.sh modules/theme.sh modules/eggs.sh modules/database.sh modules/wings.sh \
             modules/node.sh modules/ssl.sh modules/firewall.sh modules/backup.sh modules/verify.sh \
             modules/cleanup.sh modules/update.sh modules/tunnel.sh \
             config/defaults.conf assets/banner.txt assets/templates/cloudflared.service.tpl \
             tests/test-system.sh tests/test-domain.sh tests/test-cloudflare.sh \
             tests/test-eggs.sh tests/test-installer.sh tests/test-tunnel.sh \
             docs/installation.md docs/requirements.md docs/troubleshooting.md \
             docs/cloudflare.md docs/development.md; do
        assert_file_exists "${REPO_ROOT}/${f}" "required project file"
    done
    assert_true "install.sh executable" test -x "${REPO_ROOT}/install.sh"
    assert_eq "svk.my.id" "$BASE_DOMAIN" "fixed base domain"
    assert_eq "1.15.3" "$PANEL_VERSION" "pinned Panel version"
    assert_eq "0d15913f352ff66c050a81487c2c4cf9790a23dba12fd64cc9d3fec4ded68935" "$PANEL_SHA256" "pinned Panel sha256"
    assert_eq "1.13.6" "$WINGS_VERSION" "pinned Wings version"
    assert_eq "ce89437f232227cb7a5939e37babbdf4ec320f4b78a096ba1805840579a27ef3" "$WINGS_SHA256_AMD64" "Wings amd64 sha256"
    assert_eq "49f0c89345b4f4e5197e25f6e5a36e4564feae5a0b7859118c25d401de40432a" "$WINGS_SHA256_ARM64" "Wings arm64 sha256"
    assert_eq "8.3" "$PHP_VERSION" "PHP version"
    assert_eq "https://github.com/senaops/drahost-panel.git" "$THEME_REPO_URL" "theme repository"
    assert_eq "https://autoresbot.com/download/egg-pterodactyl-panel" "$EGG_SOURCE_URL" "egg source"
    assert_eq "false" "$CF_PROXIED_PANEL" "panel DNS-only default"
    assert_eq "false" "$CF_PROXIED_NODE" "node DNS-only default"
    assert_eq "auto" "$THEME_MODE" "theme mode default"
    # One-command URL documented in install.sh header and README.
    assert_contains "$(head -n 6 "${REPO_ROOT}/install.sh")" \
        "bash <(curl -fsSL https://raw.githubusercontent.com/senaops/drahost-installer/main/install.sh)" \
        "one-command usage in header"
    assert_contains "$(cat "${REPO_ROOT}/README.md")" \
        "bash <(curl -fsSL https://raw.githubusercontent.com/senaops/drahost-installer/main/install.sh)" \
        "one-command usage in README"
    assert_contains "$(cat "${REPO_ROOT}/.gitignore")" ".env" "gitignore excludes env files"
    assert_contains "$(cat "${REPO_ROOT}/.gitignore")" "backups/" "gitignore excludes backups"
    assert_contains "$(cat "${REPO_ROOT}/.gitignore")" "*.log" "gitignore excludes logs"
    assert_contains "$(cat "${REPO_ROOT}/.gitignore")" "secrets/" "gitignore excludes secrets"
}

# ---------------------------------------------------------------------------
# CLI parsing
# ---------------------------------------------------------------------------
t_cli_direct_modes() {
    local out rc
    out=$(bash "${REPO_ROOT}/install.sh" --version 2>&1) || rc=$?
    assert_eq "0" "${rc:-0}" "--version exit code"
    assert_eq "DraHost Installer v${DRAHOST_VERSION}" "$out" "--version output"
    out=$(bash "${REPO_ROOT}/install.sh" --help 2>&1) || rc=$?
    assert_eq "0" "${rc:-0}" "--help exit code"
    assert_contains "$out" "DraHost Installer - Pterodactyl Automated Deployment System" "help title"
    assert_contains "$out" "--resume" "help lists resume"
    assert_contains "$out" "--update" "help lists update"
    assert_contains "$out" "--restore" "help lists restore"
    assert_contains "$out" "--egg-file" "help lists egg override"
    assert_contains "$out" "--tunnel" "help lists tunnel mode"
    assert_contains "$out" "--ingress" "help lists ingress option"
    assert_contains "$out" "CF_TUNNEL_TOKEN" "help documents tunnel token"
    assert_contains "$out" "svk.my.id" "help states fixed base domain"

    rc=0; out=$(bash "${REPO_ROOT}/install.sh" --definitely-unknown 2>&1) || rc=$?
    assert_eq "2" "$rc" "unknown option exit code"
    assert_contains "$out" "unknown option: --definitely-unknown" "unknown option message"
    rc=0; out=$(bash "${REPO_ROOT}/install.sh" --panel-subdomain 2>&1) || rc=$?
    assert_eq "2" "$rc" "missing --panel-subdomain value exit code"
    assert_contains "$out" "requires a value" "missing value message"
    rc=0; out=$(bash "${REPO_ROOT}/install.sh" --restore 2>&1) || rc=$?
    assert_eq "2" "$rc" "missing --restore value exit code"
}

t_parse_cli_flags() {
    make_sandbox
    local out
    out=$( (
        source_installer
        parse_cli --dry-run --panel-subdomain=cp --node-subdomain node01 \
            --egg-file=/tmp/egg.json --egg-url=https://example.test/egg \
            --yes --noninteractive --debug --no-color --keep-temp
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$DRAHOST_DRY_RUN" "$PANEL_SUBDOMAIN" "$NODE_SUBDOMAIN" "$EGG_FILE" \
            "$DRAHOST_EGG_URL" "$DRAHOST_YES" "$DRAHOST_NONINTERACTIVE" "$DRAHOST_DEBUG" "$DRAHOST_NO_COLOR"
    ) 2>&1 ) || _fail "parse_cli flags failed: $out"
    assert_eq "1|cp|node01|/tmp/egg.json|https://example.test/egg|1|1|1|1" "$out" "parsed flags"

    out=$( ( source_installer; parse_cli --verify; printf '%s\n' "$MODE" ) 2>&1 ) || _fail "--verify mode failed"
    assert_eq "verify" "$out" "--verify mode"
    out=$( ( source_installer; parse_cli --backup --label nightly; printf '%s|%s\n' "$MODE" "$BACKUP_LABEL" ) 2>&1 ) || _fail "--backup mode failed"
    assert_eq "backup|nightly" "$out" "--backup with label"
    out=$( ( source_installer; parse_cli --restore /tmp/some-backup; printf '%s|%s\n' "$MODE" "$RESTORE_DIR" ) 2>&1 ) || _fail "--restore mode failed"
    assert_eq "restore|/tmp/some-backup" "$out" "--restore mode"
    out=$( ( source_installer; parse_cli --config; printf '%s\n' "$MODE" ) 2>&1 ) || _fail "--config mode failed"
    assert_eq "config" "$out" "--config mode"
    out=$( ( source_installer; parse_cli --update --check --panel=1.16.0; printf '%s|%s\n' "$MODE" "${UPDATE_ARGS[*]}" ) 2>&1 ) || _fail "--update mode failed"
    assert_eq "update|--check --panel=1.16.0" "$out" "--update passes through updater args"
    out=$( ( source_installer; parse_cli --egg-file /tmp/a.json --egg-url https://x.test/b.json --panel-subdomain p2; printf '%s|%s|%s\n' "$EGG_FILE" "$DRAHOST_EGG_URL" "$PANEL_SUBDOMAIN" ) 2>&1 ) || _fail "space-separated option values failed"
    assert_eq "/tmp/a.json|https://x.test/b.json|p2" "$out" "space-separated option forms"
    out=$( ( source_installer; parse_cli --tunnel; printf '%s\n' "$INGRESS_MODE" ) 2>&1 ) || _fail "--tunnel flag failed"
    assert_eq "tunnel" "$out" "--tunnel sets ingress mode"
    out=$( ( source_installer; INGRESS_MODE=tunnel; parse_cli --ingress=direct; printf '%s\n' "$INGRESS_MODE" ) 2>&1 ) || _fail "--ingress=direct flag failed"
    assert_eq "direct" "$out" "--ingress=direct sets ingress mode"
    out=$( ( source_installer; parse_cli --ingress tunnel; printf '%s\n' "$INGRESS_MODE" ) 2>&1 ) || _fail "--ingress tunnel flag failed"
    assert_eq "tunnel" "$out" "--ingress space form sets ingress mode"

    local rc=0
    ( source_installer; parse_cli --node-subdomain ) >/dev/null 2>&1 || rc=$?
    assert_eq "2" "$rc" "missing --node-subdomain value exits 2"
    rc=0
    ( source_installer; parse_cli --ingress ) >/dev/null 2>&1 || rc=$?
    assert_eq "2" "$rc" "missing --ingress value exits 2"
    rc=0
    out=$( ( source_installer; parse_cli --bogus ) 2>&1 ) || rc=$?
    assert_eq "2" "$rc" "parse_cli unknown flag exits 2"
    assert_contains "$out" "unknown option: --bogus" "parse_cli unknown flag message"
}

# ---------------------------------------------------------------------------
# Configuration loading / writing safety
# ---------------------------------------------------------------------------
t_config_file_no_eval_and_protected_keys() {
    make_sandbox
    local pwn="${TEST_TMP}/pwned-marker"
    local orig_path="$PATH" orig_ifs="$IFS"
    cat > "$DRAHOST_CONFIG_FILE" <<'EOF'
# comment line
PANEL_SUBDOMAIN=game-01
QUOTED='hello world'
EVIL=$(touch @PWN@)
BACKTICK=`touch @PWN@`
TRICK='abc'$(touch @PWN@)'
PATH=/evil/bin
BASH_ENV=@PWN@
IFS=,
LD_PRELOAD=/evil/lib.so
DRAHOST_SECRETS=hacked
9BAD=value
MALFORMED_LINE_WITHOUT_EQUALS
SEMI=value; touch @PWN@
EOF
    sed -i "s|@PWN@|${pwn}|g" "$DRAHOST_CONFIG_FILE"
    chmod 600 "$DRAHOST_CONFIG_FILE"
    unset EVIL BACKTICK TRICK SEMI BASH_ENV LD_PRELOAD 9BAD 2>/dev/null || true
    config_init || _fail "config_init failed"
    assert_file_absent "$pwn" "no command execution from config file"
    assert_eq "$orig_path" "$PATH" "PATH protected from config"
    assert_eq "$orig_ifs" "$IFS" "IFS protected from config"
    assert_eq "" "${BASH_ENV:-}" "BASH_ENV not loaded"
    assert_eq "" "${LD_PRELOAD:-}" "LD_PRELOAD not loaded"
    assert_eq "game-01" "$PANEL_SUBDOMAIN" "safe key loaded"
    assert_eq "hello world" "$QUOTED" "single-quoted value loaded"
    assert_eq "\$(touch ${pwn})" "$EVIL" "command substitution kept literal"
    assert_eq "\`touch ${pwn}\`" "$BACKTICK" "backticks kept literal"
    assert_eq "value; touch ${pwn}" "$SEMI" "semicolon value kept literal"
    assert_eq "game-01.svk.my.id" "$PANEL_DOMAIN" "domain derived after load"
    assert_contains "$(declare -p DRAHOST_SECRETS 2>/dev/null || true)" "declare -a" "DRAHOST_SECRETS array not overwritten by scalar"
    assert_false "invalid key ignored" declare -p 9BAD
    # TRICK value (starts and ends with quote, contains inner quote) is rejected.
    assert_eq "" "${TRICK:-}" "malformed quoting rejected without eval"
    assert_file_absent "$pwn" "still no execution after checks"
}

t_config_env_override_precedence() {
    make_sandbox
    printf 'PANEL_SUBDOMAIN=fromfile\nADMIN_EMAIL=file@example.com\nNODE_SUBDOMAIN=nfromfile\n' > "$DRAHOST_CONFIG_FILE"
    chmod 600 "$DRAHOST_CONFIG_FILE"
    unset ADMIN_EMAIL 2>/dev/null || true
    export PANEL_SUBDOMAIN=fromenv
    config_init || _fail "config_init failed"
    assert_eq "fromenv" "$PANEL_SUBDOMAIN" "exported env beats config file"
    assert_eq "nfromfile" "$NODE_SUBDOMAIN" "config file used when env absent"
    assert_eq "file@example.com" "$ADMIN_EMAIL" "admin email from file"
    assert_eq "fromenv.svk.my.id" "$PANEL_DOMAIN" "derived domain uses effective value"
    assert_eq "file@example.com" "$CERTBOT_EMAIL" "certbot email derived from admin email"
    unset PANEL_SUBDOMAIN
}

t_encode_value_helper() {
    assert_eq "" "$(_config_encode_value "")" "empty value"
    assert_eq "simple_Value-1.2/x:y@z,3+4" "$(_config_encode_value "simple_Value-1.2/x:y@z,3+4")" "safe characters unquoted"
    assert_eq "'hello world'" "$(_config_encode_value "hello world")" "space value quoted"
    assert_eq "'a\$b'" "$(_config_encode_value 'a$b')" "dollar quoted"
    assert_eq "'x;y&z'" "$(_config_encode_value 'x;y&z')" "shell metacharacters quoted"
    assert_false "single quote rejected" _config_encode_value "it's"
    assert_false "newline rejected" _config_encode_value $'a\nb'
}

t_config_set_and_remove() {
    make_sandbox
    config_set PANEL_SUBDOMAIN cp
    config_set TEST_SPACE "hello world"
    config_set TEST_SPECIAL '$(id) `id`; & | "q" \back'
    config_set TEST_SIMPLE "simple/value:1@2,3+4-5_6.7"
    config_set TEST_SPACE "hello world again"
    assert_file_mode "$DRAHOST_CONFIG_FILE" "600" "config file mode 600"
    assert_file_mode "$CONFIG_DIR" "700" "config dir mode 700"
    local content
    content=$(cat "$DRAHOST_CONFIG_FILE")
    assert_eq "1" "$(grep -c '^TEST_SPACE=' "$DRAHOST_CONFIG_FILE")" "overwrite leaves single entry"
    assert_contains "$content" "TEST_SPACE='hello world again'" "space value quoted on disk"
    assert_contains "$content" "TEST_SIMPLE=simple/value:1@2,3+4-5_6.7" "simple value unquoted"
    # Values loaded in a fresh shell round-trip exactly.
    local loaded
    loaded=$( (
        unset TEST_SPECIAL TEST_SPACE TEST_SIMPLE PANEL_SUBDOMAIN 2>/dev/null || true
        config_file_load "$DRAHOST_CONFIG_FILE"
        printf '%s|%s|%s|%s' "$TEST_SPACE" "$TEST_SPECIAL" "$TEST_SIMPLE" "$PANEL_SUBDOMAIN"
    ) )
    assert_eq "hello world again|\$(id) \`id\`; & | \"q\" \\back|simple/value:1@2,3+4-5_6.7|cp" "$loaded" "values round-trip literally"
    # Single quote: kept in memory only, warning, file untouched.
    local errout="${TEST_TMP}/config-set.err"
    config_set TEST_QUOTE "it's" 2>"$errout"
    assert_eq "it's" "$TEST_QUOTE" "in-memory value updated"
    assert_contains "$(cat "$errout")" "kept in memory only" "warning about unsupported value"
    assert_eq "0" "$(grep -c '^TEST_QUOTE=' "$DRAHOST_CONFIG_FILE" || true)" "single-quote value not written"
    # Invalid key dies.
    local rc=0
    ( config_set 'BAD-KEY' x ) >/dev/null 2>&1 || rc=$?
    assert_eq "2" "$rc" "invalid config key exits 2"
    # Removal
    config_remove_key TEST_SIMPLE
    assert_eq "0" "$(grep -c '^TEST_SIMPLE=' "$DRAHOST_CONFIG_FILE" || true)" "key removed"
    assert_file_mode "$DRAHOST_CONFIG_FILE" "600" "mode still 600 after removal"
}

t_secrets_storage_and_redaction() {
    make_sandbox
    local secret="S3cr3t-Pass-98765"
    secret_set DB_PASSWORD "$secret"
    assert_file_exists "$SECRETS_FILE" "secrets file created"
    assert_file_mode "$SECRETS_FILE" "600" "secrets file mode 600"
    assert_contains "$(cat "$SECRETS_FILE")" "DB_PASSWORD='${secret}'" "secret stored quoted"
    assert_not_contains "$(cat "$DRAHOST_CONFIG_FILE" 2>/dev/null || true)" "$secret" "secret not in config file"
    local found=0 s
    for s in "${DRAHOST_SECRETS[@]:-}"; do [[ "$s" == "$secret" ]] && found=1; done
    assert_eq "1" "$found" "secret registered for redaction"
    log_info "DB password is ${secret} and must be hidden"
    assert_not_contains "$(cat "$DRAHOST_LOG_FILE")" "$secret" "secret never logged"
    assert_contains "$(cat "$DRAHOST_LOG_FILE")" "[REDACTED]" "logged as redacted"

    # secrets_load registers persisted secrets and fixes loose permissions.
    make_sandbox
    printf "DB_PASSWORD='loaded-secret-value'\nEMPTY_SECRET=\n" > "$SECRETS_FILE"
    chmod 644 "$SECRETS_FILE"
    secrets_load
    assert_eq "loaded-secret-value" "$DB_PASSWORD" "secret loaded"
    assert_file_mode "$SECRETS_FILE" "600" "secrets_load tightens permissions"
    assert_not_contains "$(redact_string "x loaded-secret-value y")" "loaded-secret-value" "loaded secret redacted"
    assert_eq "[REDACTED]" "$(redact_string 'loaded-secret-value')" "exact secret replaced"
}

t_redaction_rules() {
    DRAHOST_SECRETS=()
    register_secret "abcd"
    register_secret "abcd"
    register_secret "abc"
    register_secret ""
    assert_eq "1" "${#DRAHOST_SECRETS[@]}" "duplicates and short values ignored"
    register_secret "anotherSecret99"
    assert_eq "2" "${#DRAHOST_SECRETS[@]}" "second distinct secret registered"
    assert_eq "value [REDACTED] ok [REDACTED]" "$(redact_string "value abcd ok anotherSecret99")" "all registered secrets replaced"
    assert_eq "Authorization: Bearer [REDACTED]" "$(redact_string "Authorization: Bearer opaque.token-123")" "Bearer token redacted"
    assert_eq "authorization: basic [REDACTED]" "$(redact_string "authorization: basic dXNlcjpwYXNz")" "basic auth redacted"
    assert_eq "x-auth-token: [REDACTED]" "$(redact_string "x-auth-token: zzz-token")" "x-auth-token header redacted"
    assert_eq "login password=[REDACTED]&user=bob" "$(redact_string "login password=hunter2&user=bob")" "password parameter redacted"
    assert_eq "plain text without secrets" "$(redact_string "plain text without secrets")" "ordinary text unchanged"
    local out
    out=$(printf 'line abcd\nplain anotherSecret99\n' | redact_stream)
    assert_eq $'line [REDACTED]\nplain [REDACTED]' "$out" "redact_stream line by line"
    assert_not_contains "$out" "abcd" "redact_stream strips first secret"
    assert_not_contains "$out" "anotherSecret99" "redact_stream strips second secret"
}

t_die_output_and_recovery_hints() {
    make_sandbox
    register_secret "supersecretvalue"
    local out rc=0
    out=$( ( DRAHOST_STAGE=ssl; DRAHOST_OPERATION="testing die"; die "failed with supersecretvalue" 7 ) 2>&1 ) || rc=$?
    assert_eq "7" "$rc" "die preserves exit code"
    assert_contains "$out" "Installation failed" "die banner"
    assert_contains "$out" "failed with [REDACTED]" "die message redacted"
    assert_not_contains "$out" "supersecretvalue" "secret absent from die output"
    assert_contains "$out" "Stage.......: ssl" "stage shown"
    assert_contains "$out" "Operation...: testing die" "operation shown"
    assert_contains "$out" "Recovery....:" "recovery hint shown"
    assert_contains "$out" "ports 80/443/8080" "ssl recovery hint"
    out=$( ( DRAHOST_STAGE=dns; die "boom" 5 ) 2>&1 ) || true
    assert_contains "$out" "Cloudflare token permissions" "dns recovery hint"
    # Long last-error is truncated in terminal output.
    local big
    big=$(printf 'x%.0s' $(seq 1 900))
    out=$( ( DRAHOST_STAGE=panel; DRAHOST_LAST_ERROR="$big"; die "boom" 4 ) 2>&1 ) || true
    assert_contains "$out" "Last error..:" "last error shown"
    assert_true "last error truncated to 600 chars" test "$(printf '%s' "$out" | wc -c)" -lt 1200
}

t_prompt_guards_and_noninteractive() {
    make_sandbox
    assert_cmd_fails "ask_input noninteractive dies" bash -c '
        source "$1/tests/lib.sh"; test_init t; load_installer_libs
        DRAHOST_NONINTERACTIVE=1
        ask_input "value"' _ "${REPO_ROOT}"
    assert_contains "$CMD_OUT" "Interactive input required" "ask_input guard message"
    assert_contains "$CMD_OUT" "DRAHOST_NONINTERACTIVE" "guard names variable"
    local rc=0
    ( DRAHOST_NONINTERACTIVE=1 ask_secret "token" ) >/dev/null 2>&1 || rc=$?
    assert_eq "2" "$rc" "ask_secret noninteractive exit 2"
    rc=0
    ( DRAHOST_NONINTERACTIVE=1 confirm_typed "prompt" "YES" ) >/dev/null 2>&1 || rc=$?
    assert_eq "2" "$rc" "confirm_typed noninteractive exit 2"
    rc=0
    ( DRAHOST_NONINTERACTIVE=1 DRAHOST_YES=1 ask_yes_no "prompt" "yes" ) >/dev/null 2>&1 || rc=$?
    assert_eq "2" "$rc" "ask_yes_no noninteractive never auto-confirms"

    # --yes only auto-confirms questions whose default is yes.
    DRAHOST_YES=1
    assert_true "--yes + default yes returns true" ask_yes_no "proceed?" "yes" </dev/null
    rc=0; printf 'n\n' | ask_yes_no "proceed?" "no" || rc=$?
    assert_eq "1" "$rc" "--yes + default no still asks and honours n"
    rc=0; printf 'y\n' | ask_yes_no "proceed?" "no" || rc=$?
    assert_eq "0" "$rc" "--yes + default no honours y"
    DRAHOST_YES=0
    rc=0; printf '\n' | ask_yes_no "proceed?" "yes" || rc=$?
    assert_eq "0" "$rc" "empty answer accepts default yes"
    rc=0; printf '\n' | ask_yes_no "proceed?" "no" || rc=$?
    assert_eq "1" "$rc" "empty answer rejects default no"
    rc=0; printf 'YES\n' | confirm_typed "p" "YES" || rc=$?
    assert_eq "0" "$rc" "typed confirmation exact match"
    rc=0; printf 'yes\n' | confirm_typed "p" "YES" || rc=$?
    assert_eq "1" "$rc" "typed confirmation is case-sensitive"
}

t_prompt_functions_stdin() {
    make_sandbox
    local out
    out=$(printf 'bob\n' | ( ask_input "Name" "admin" >/dev/null 2>&1; printf '%s' "$PROMPT_ANSWER" ))
    assert_eq "bob" "$out" "ask_input uses entered value"
    out=$(printf '\n' | ( ask_input "Name" "admin" >/dev/null 2>&1; printf '%s' "$PROMPT_ANSWER" ))
    assert_eq "admin" "$out" "ask_input uses default on empty input"
    out=$(printf 'MySecret123\n' | ( ask_secret "API token" 2>"${TEST_TMP}/secret-prompt.err"; printf '%s|%s' "$PROMPT_ANSWER" "${DRAHOST_SECRETS[*]:-}" ))
    assert_eq "MySecret123|MySecret123" "$out" "ask_secret returns value and registers secret"
    assert_not_contains "$(cat "${TEST_TMP}/secret-prompt.err")" "MySecret123" "ask_secret prompt does not echo input on non-tty"
    assert_contains "$(cat "${TEST_TMP}/secret-prompt.err")" "API token" "ask_secret shows prompt"
}

# ---------------------------------------------------------------------------
# State / resume guard
# ---------------------------------------------------------------------------
t_state_helpers() {
    make_sandbox
    assert_false "fresh state not done" state_is_done panel
    state_mark_done panel
    assert_true "state marked done" state_is_done panel
    assert_file_mode "$STATE_FILE" "600" "state file mode 600"
    assert_contains "$(cat "$STATE_FILE")" "STATE_PANEL=done" "state key persisted"
    state_mark_done "pre-update"
    assert_true "dashed stage name normalised" state_is_done "pre-update"
    assert_contains "$(cat "$STATE_FILE")" "STATE_PRE_UPDATE=done" "dash converted to underscore"
    state_unmark_done panel
    assert_false "unmarked stage not done" state_is_done panel
    assert_not_contains "$(cat "$STATE_FILE")" "STATE_PANEL=" "unmarked key removed from file"
    assert_true "other stage remains" state_is_done "pre-update"
    state_clear
    assert_file_absent "$STATE_FILE" "state_clear removes state file"
    assert_false "state variable cleared" state_is_done "pre-update"
}

t_guard_existing_state() {
    make_sandbox
    local out rc
    rc=0; out=$( ( source_installer; guard_existing_state ) 2>&1 ) || rc=$?
    assert_eq "0" "$rc" "guard passes with no state file"
    # Unfinished state (no '=done' entries) must not block a normal run.
    printf 'STATE_PANEL=incomplete\nSTATE_EGGS=incomplete\n' > "$STATE_FILE"
    chmod 600 "$STATE_FILE"
    rc=0; out=$( ( source_installer; guard_existing_state ) 2>&1 ) || rc=$?
    assert_eq "0" "$rc" "guard passes without completed stages"
    # Completed install refuses unless --resume.
    state_mark_done panel
    rc=0; out=$( ( source_installer; guard_existing_state ) 2>&1 ) || rc=$?
    assert_eq "2" "$rc" "guard refuses completed state without --resume"
    assert_contains "$out" "Re-run with --resume" "guard suggests --resume"
    assert_contains "$out" "Nothing was changed" "guard promises no changes"
    rc=0; out=$( ( source_installer; DRAHOST_RESUME=1; guard_existing_state ) 2>&1 ) || rc=$?
    assert_eq "0" "$rc" "guard allows --resume"
    # All stages done including verify -> informational message with --resume.
    state_mark_done verify
    rc=0; out=$( ( source_installer; state_load; DRAHOST_RESUME=1; guard_existing_state ) 2>&1 ) || rc=$?
    assert_eq "0" "$rc" "guard allows --resume on complete state"
    assert_contains "$out" "All stages (including verification) are already marked done" "complete-state hint"
    # --resume without any state file is allowed and informative.
    make_sandbox
    rc=0; out=$( ( source_installer; DRAHOST_RESUME=1; guard_existing_state ) 2>&1 ) || rc=$?
    assert_eq "0" "$rc" "guard allows --resume with no state"
    assert_contains "$out" "no partial state found" "no-state resume info"
}

# ---------------------------------------------------------------------------
# Core helpers
# ---------------------------------------------------------------------------
t_run_logged_helpers() {
    make_sandbox
    register_secret "log-secret-value"
    _t_ok() { printf 'hello %s\nsecond line\n' "$1"; }
    _t_fail() { printf 'failure detail log-secret-value\n'; return 3; }
    _t_pwd() { pwd; }
    assert_true "run_logged succeeds" run_logged "ok operation" _t_ok world
    assert_contains "$DRAHOST_LAST_OUTPUT" "hello world" "output captured"
    local rc=0
    run_logged "failing operation" _t_fail || rc=$?
    assert_eq "3" "$rc" "run_logged propagates exit code"
    assert_contains "$DRAHOST_LAST_ERROR" "failure detail" "error captured"
    assert_contains "$DRAHOST_OPERATION" "failing operation" "operation tracked"
    local log; log=$(cat "$DRAHOST_LOG_FILE")
    assert_contains "$log" "RUN: ok operation" "command logged"
    assert_contains "$log" "Command failed (rc=3)" "failure logged"
    assert_not_contains "$log" "log-secret-value" "logged output redacted"
    assert_contains "$log" "[REDACTED]" "redaction marker in log"
    local want
    want=$( cd "$SANDBOX" && pwd )
    run_in_dir_logged "pwd op" "$SANDBOX" _t_pwd || _fail "run_in_dir_logged failed"
    assert_eq "$want" "$(printf '%s' "$DRAHOST_LAST_OUTPUT" | tail -1)" "run_in_dir_logged changes cwd"
    assert_contains "$(cat "$DRAHOST_LOG_FILE")" "RUN(cwd=" "cwd logged"
}

t_dry_run_and_files() {
    make_sandbox
    local out
    DRAHOST_DRY_RUN=1
    out=$(dry_run_skip "install package foo" 2>&1) || _fail "dry_run_skip should return 0 in dry-run"
    assert_contains "$out" "DRY-RUN: would install package foo" "dry-run message"
    local f="${TEST_TMP}/dry/file.txt"
    printf 'content\n' | write_file_mode "$f" 600 - >/dev/null
    assert_file_absent "$f" "write_file_mode writes nothing in dry-run"
    DRAHOST_DRY_RUN=0
    assert_false "dry_run_skip returns 1 outside dry-run" dry_run_skip "do something"

    local f2="${TEST_TMP}/nested/dir/file.txt"
    printf 'line1\nline2\n' | write_file_mode "$f2" 640 -
    assert_file_exists "$f2" "write_file_mode creates file and parents"
    assert_file_mode "$f2" "640" "write_file_mode sets mode"
    assert_eq "line1 line2" "$(tr '\n' ' ' < "$f2" | sed 's/ $//')" "write_file_mode writes content"
}

t_render_template() {
    make_sandbox
    local tpl="${TEST_TMP}/tpl.conf" out
    cat > "$tpl" <<'EOF'
# comment without placeholders

server {
    server_name __DOMAIN__;
    listen __PORT__;
    missing=__MISSING__;
    not-a-token=__NOT-A-TOKEN__;
    duplicate __DOMAIN__ __PORT__;
    nested __NESTED__;
}
EOF
    out=$(TPL_DOMAIN="cp.svk.my.id" TPL_PORT="443" TPL_NESTED="__DOMAIN__" render_template "$tpl")
    assert_contains "$out" "server_name cp.svk.my.id;" "domain substituted"
    assert_contains "$out" "listen 443;" "port substituted"
    assert_contains "$out" "missing=;" "missing placeholder becomes empty"
    assert_contains "$out" "not-a-token=__NOT-A-TOKEN__;" "non-placeholder kept"
    assert_contains "$out" "# comment without placeholders" "comment-only line kept"
    assert_contains "$out" "duplicate cp.svk.my.id 443;" "all placeholders on a line substituted"
    assert_contains "$out" "nested __DOMAIN__;" "replacement value is not re-expanded"
    assert_contains "$out" "}" "closing-brace line kept"
}

# Regression: template lines without placeholders must not trigger the ERR
# trap inside command substitutions (bogus repeated [FAIL] reports), while real
# failures in the main shell must still produce the failure report.
t_err_trap_subshell_is_quiet() {
    make_sandbox
    local tpl="${TEST_TMP}/tpl.conf" script="${TEST_TMP}/trap.sh" outfile="${TEST_TMP}/out.conf"
    cat > "$tpl" <<'EOF'
# comment without placeholders

server {
    server_name __DOMAIN__;
}
EOF
    cat > "$script" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
export DRAHOST_ROOT_DIR="$1" DRAHOST_BOOTSTRAPPED=1 DRAHOST_NO_COLOR=1
source "$1/install.sh"
trap 'on_err "$LINENO" "$BASH_COMMAND"' ERR
if [[ "${4:-}" == "main-fail" ]]; then
    false
    exit 0
fi
TPL_DOMAIN="panel.example.test" render_template "$2" > "$3"
x=$(false) || x="fallback"
printf 'X=%s\n' "$x"
EOF
    local out rc=0
    out=$(bash "$script" "$REPO_ROOT" "$tpl" "$outfile" 2>"${TEST_TMP}/err.log") || rc=$?
    assert_eq "0" "$rc" "subshell ERR trap must not abort the parent shell"
    assert_contains "$out" "X=fallback" "parent continues after a handled subshell failure"
    assert_eq "" "$(cat "${TEST_TMP}/err.log")" "no bogus [FAIL] report from subshell ERR trap"
    assert_contains "$(cat "$outfile")" "server_name panel.example.test;" "template rendered without ERR trap"

    rc=0
    out=$(bash "$script" "$REPO_ROOT" "$tpl" "$outfile" main-fail 2>&1) || rc=$?
    assert_ne "0" "$rc" "real main-shell failure still exits non-zero"
    assert_contains "$out" "[FAIL] Installation failed" "real main-shell failure still prints the report"
    assert_contains "$out" "stopped at line" "failure report names the failing line"
}

t_random_and_crypto_helpers() {
    local a b
    a=$(random_hex 16); b=$(random_hex 16)
    assert_eq "32" "${#a}" "random_hex length"
    assert_match "$a" '^[0-9a-f]+$' "random_hex is hex"
    assert_ne "$a" "$b" "random_hex differs between calls"
    local pw
    pw=$(random_password 24)
    assert_eq "24" "${#pw}" "random_password length"
    assert_match "$pw" '[a-z]' "password has lowercase"
    assert_match "$pw" '[A-Z]' "password has uppercase"
    assert_match "$pw" '[0-9]' "password has digit"
    printf 'hello world\n' > "${TEST_TMP}/hash.txt"
    assert_eq "a948904f2f0f479b8f8197694b30184b0d2ed1c1cd2a1ec0fb85d299a192a447" \
        "$(file_sha256 "${TEST_TMP}/hash.txt")" "file_sha256 matches known digest"
    assert_eq '"a\"b"' "$(json_escape 'a"b')" "json_escape quotes"
    assert_eq "a%20b%2Fc" "$(urlencode 'a b/c')" "urlencode"
    assert_eq "abc" "$(utf8_lower 'AbC')" "utf8_lower"
}

t_banner_and_stage_output() {
    make_sandbox
    local out
    out=$(banner)
    assert_contains "$out" "Pterodactyl Automated Deployment System" "banner title"
    assert_contains "$out" "DraHost Installer" "banner name"
    out=$(stage_begin 2 13 "Configuration" config)
    assert_contains "$out" "[2/13] Configuration" "stage heading"
    stage_begin 2 13 "Configuration" config >/dev/null
    assert_eq "config" "$DRAHOST_STAGE" "stage id tracked"
    out=$(stage_skip "Preflight checks")
    assert_contains "$out" "[SKIP]" "stage skip marker"
    assert_contains "$out" "already completed" "stage skip message"
    out=$(stage_ok "Done")
    assert_contains "$out" "[ OK ]" "stage ok marker"
}

t_require_commands() {
    assert_true "existing commands pass" require_commands bash python3
    assert_cmd_fails "missing command dies" require_commands definitely-not-a-real-command-xyz
    assert_contains "$CMD_OUT" "Missing required command" "missing command message"
    assert_contains "$CMD_OUT" "definitely-not-a-real-command-xyz" "names missing command"
}

# ---------------------------------------------------------------------------
# PHP extension verification (php -m prints PDO in upper case)
# ---------------------------------------------------------------------------
t_php_extension_check_case_insensitive() {
    local fake="${TEST_TMP}/fake-php"
    cat > "$fake" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-m" ]]; then
cat <<'MODS'
PHP Modules
[PHP]
Core
bcmath
ctype
curl
dom
fileinfo
filter
gd
hash
iconv
json
libxml
mbstring
mysqlnd
openssl
pdo_mysql
PDO
posix
readline
tokenizer
xml
zip
MODS
fi
EOF
    chmod +x "$fake"
    local missing
    missing=$(requirements_php_missing_extensions "$fake")
    assert_eq "" "$missing" "PDO (upper case in php -m) satisfies required PDO extension"

    cat > "$fake" <<'EOF'
#!/usr/bin/env bash
printf 'PHP Modules\n[PHP]\njson\nmbstring\n'
EOF
    chmod +x "$fake"
    missing=$(requirements_php_missing_extensions "$fake" | tr '\n' ' ')
    assert_contains "$missing" "PDO" "missing PDO is reported"
    assert_contains "$missing" "pdo_mysql" "missing pdo_mysql is reported"
    assert_contains "$missing" "zip" "missing zip is reported"
}

# ---------------------------------------------------------------------------
# JSON helper
# ---------------------------------------------------------------------------
t_json_helper() {
    local f="${TEST_TMP}/sample.json"
    cat > "$f" <<'EOF'
{"str":"hi","num":42,"bool":true,"no":false,"nil":null,
 "obj":{"a":1,"b":[10,20,{"c":"deep"}]},
 "arr":[{"name":"x"},{"name":"y"}],"empty":""}
EOF
    assert_true "valid JSON accepted" json_validate "$f"
    printf '{broken' > "${TEST_TMP}/bad.json"
    assert_false "invalid JSON rejected" json_validate "${TEST_TMP}/bad.json"
    assert_eq "hi" "$(json_get "$f" str "")" "string get"
    assert_eq "42" "$(json_get "$f" num "")" "number get"
    assert_eq "true" "$(json_get "$f" bool "")" "true bool"
    assert_eq "false" "$(json_get "$f" no "")" "false bool"
    assert_eq "fallback" "$(json_get "$f" nil fallback)" "null uses default"
    assert_eq "deep" "$(json_get "$f" obj.b.2.c "")" "nested get"
    assert_eq "y" "$(json_get "$f" arr.1.name "")" "array index get"
    assert_eq "fallback" "$(json_get "$f" missing.path fallback)" "missing path uses default"
    assert_false "missing path without default fails" json_get "$f" missing.path
    assert_eq "2" "$(json_len "$f" arr)" "array length"
    assert_eq "2" "$(json_len "$f" obj)" "object length"
    assert_eq "2" "$(json_len "$f" str)" "string length"
    assert_false "len on scalar fails" json_len "$f" num
    assert_eq $'a\nb' "$(json_keys "$f" obj)" "object keys"
    assert_false "keys on array fails" json_keys "$f" arr
    assert_eq "object" "$(python3 "${REPO_ROOT}/lib/json_helper.py" type "$f" "")" "root type"
    assert_eq "array" "$(python3 "${REPO_ROOT}/lib/json_helper.py" type "$f" arr)" "array type"
    assert_eq "number" "$(python3 "${REPO_ROOT}/lib/json_helper.py" type "$f" num)" "number type"
    assert_eq "boolean" "$(python3 "${REPO_ROOT}/lib/json_helper.py" type "$f" bool)" "boolean type"
    assert_eq "null" "$(python3 "${REPO_ROOT}/lib/json_helper.py" type "$f" nil)" "null type"
    assert_contains "$(json_get "$f" obj "")" '"a":1' "object get compact JSON"
}

# ---------------------------------------------------------------------------
# env_writer.py
# ---------------------------------------------------------------------------
t_env_writer() {
    local dir="${TEST_TMP}/envtest"
    mkdir -p "$dir"
    cat > "${dir}/base.env" <<'EOF'
# Application settings
APP_NAME=Pterodactyl
APP_ENV=production
APP_KEY=
APP_KEY=duplicate-old
# Database (comment kept)
DB_PASSWORD=old-password
EOF
    env APP_KEY_ENV='base64:newkey==' DB_PASSWORD_ENV='p@ss-w0rd' NEW_SETTING_ENV='hello world' \
        python3 "${REPO_ROOT}/lib/env_writer.py" "${dir}/base.env" "${dir}/out.env" \
        APP_KEY=APP_KEY_ENV DB_PASSWORD=DB_PASSWORD_ENV NEW_SETTING=NEW_SETTING_ENV \
        || _fail "env_writer failed"
    assert_file_exists "${dir}/out.env" "env written"
    assert_file_mode "${dir}/out.env" "600" "env file mode 600"
    local out; out=$(cat "${dir}/out.env")
    assert_contains "$out" "# Application settings" "leading comment preserved"
    assert_contains "$out" "# Database (comment kept)" "inline comment preserved"
    assert_contains "$out" "APP_NAME=Pterodactyl" "untouched key preserved"
    assert_contains "$out" "APP_KEY=base64:newkey==" "existing key replaced"
    assert_contains "$out" "DB_PASSWORD=p@ss-w0rd" "password replaced"
    assert_contains "$out" "NEW_SETTING=hello world" "new key appended"
    assert_not_contains "$out" "duplicate-old" "duplicate definition dropped"
    assert_not_contains "$out" "old-password" "old value gone"
    assert_eq "1" "$(grep -c '^APP_KEY=' "${dir}/out.env")" "single APP_KEY entry"
    assert_eq "1" "$(grep -c '^DB_PASSWORD=' "${dir}/out.env")" "single DB_PASSWORD entry"
    assert_eq "NEW_SETTING=hello world" "$(tail -n 1 "${dir}/out.env")" "new key appended at end"
    assert_eq "" "$(find "$dir" -maxdepth 1 -name '.env.*' -print -quit)" "no temp files left behind"

    # Missing env variable -> refuses (exit 2), output not created.
    local rc=0
    env -u MISSING_ENV_VAR python3 "${REPO_ROOT}/lib/env_writer.py" "${dir}/base.env" "${dir}/missing.env" APP_KEY=MISSING_ENV_VAR >"${dir}/err1" 2>&1 || rc=$?
    assert_eq "2" "$rc" "missing env var exit 2"
    assert_contains "$(cat "${dir}/err1")" "environment variable not set" "missing env var message"
    assert_file_absent "${dir}/missing.env" "no output for missing env var"

    # Newline in value -> refuses.
    rc=0
    NL_VALUE=$'line1\nline2' python3 "${REPO_ROOT}/lib/env_writer.py" "${dir}/base.env" "${dir}/nl.env" APP_KEY=NL_VALUE >"${dir}/err2" 2>&1 || rc=$?
    assert_eq "2" "$rc" "newline value exit 2"
    assert_contains "$(cat "${dir}/err2")" "newline" "newline refusal message"
    assert_file_absent "${dir}/nl.env" "no output for newline value"

    # Missing base file -> creates a fresh file from mapping only.
    env ONLY_KEY_ENV=value123 python3 "${REPO_ROOT}/lib/env_writer.py" "${dir}/does-not-exist.env" "${dir}/fresh.env" ONLY_KEY=ONLY_KEY_ENV \
        || _fail "missing base should still create output"
    assert_eq "ONLY_KEY=value123" "$(cat "${dir}/fresh.env")" "fresh env content"
    assert_file_mode "${dir}/fresh.env" "600" "fresh env mode 600"

    # Malformed mapping argument -> exit 2.
    rc=0
    python3 "${REPO_ROOT}/lib/env_writer.py" "${dir}/base.env" "${dir}/bad.env" NO_EQUALS >/dev/null 2>&1 || rc=$?
    assert_eq "2" "$rc" "malformed mapping exit 2"
}

# ---------------------------------------------------------------------------
# Update helpers and refusal paths (no network, no backups touched)
# ---------------------------------------------------------------------------
t_update_semver_gt() {
    assert_true "1.15.4 > 1.15.3" update_semver_gt 1.15.4 1.15.3
    assert_false "1.15.3 not > 1.15.3" update_semver_gt 1.15.3 1.15.3
    assert_false "1.9.0 not > 1.10.0" update_semver_gt 1.9.0 1.10.0
    assert_true "1.10.0 > 1.9.0" update_semver_gt 1.10.0 1.9.0
    assert_true "1.2.10 > 1.2.9" update_semver_gt 1.2.10 1.2.9
    assert_true "2.0.0 > 1.99.99" update_semver_gt 2.0.0 1.99.99
    assert_true "1.16.0 > 1.15.3" update_semver_gt 1.16.0 1.15.3
    assert_false "1.15.3 not > 1.16.0" update_semver_gt 1.15.3 1.16.0
}

t_update_panel_refusals() {
    make_sandbox
    # No managed Panel: refuse before any network/backup work.
    assert_cmd_fails "update_panel without panel refuses" update_panel
    assert_contains "$CMD_OUT" "No DraHost-managed Panel installation found" "refusal message"
    assert_eq "" "$(find "$BACKUP_DIR" -mindepth 1 -print -quit 2>/dev/null || true)" "no backup created on refusal"

    # Managed Panel (marker + artisan) but foreign-looking files are checked separately.
    panel_mark_ours
    printf '#!/usr/bin/env php\n' > "${PANEL_DIR}/artisan"
    chmod 600 "${PANEL_DIR}/artisan"
    local v
    for v in 2.0.0 v2.0.0 1.16 1 1.15.3-beta "1.x.y" garbage; do
        assert_cmd_fails "update_panel refuses target '${v}'" update_panel "$v"
    done
    assert_cmd_fails "2.x target refused" update_panel 2.0.0
    assert_contains "$CMD_OUT" "different major release (2.x)" "2.x refusal explains major release"
    assert_contains "$CMD_OUT" "silently migrate" "2.x refusal promises no silent migration"
    assert_cmd_fails "malformed target refused" update_panel 1.16
    assert_contains "$CMD_OUT" "Unsupported Panel target version" "format refusal message"
    assert_eq "" "$(find "$BACKUP_DIR" -mindepth 1 -print -quit 2>/dev/null || true)" "refusals never create backups"
}

t_panel_foreign_detection() {
    make_sandbox
    # Empty panel dir is fine.
    panel_ensure_not_foreign || _fail "empty panel dir should pass"
    # Non-empty foreign dir is refused with a clear message.
    printf '<?php // existing panel\n' > "${PANEL_DIR}/artisan"
    assert_cmd_fails "foreign panel dir refused" panel_ensure_not_foreign
    assert_contains "$CMD_OUT" "Refusing to overwrite an existing Pterodactyl Panel" "foreign refusal text"
    assert_contains "$CMD_OUT" "Move or back it up manually" "foreign refusal guidance"
    assert_false "foreign dir not considered ours" panel_is_ours
    # Marker for a different directory does not claim ownership.
    printf '%s\n' "/some/other/panel" > "${CONFIG_DIR}/panel.managed"
    chmod 600 "${CONFIG_DIR}/panel.managed"
    assert_false "marker for another path is not ours" panel_is_ours
    # Marker matching PANEL_DIR marks it ours and allows management.
    panel_mark_ours
    assert_true "matching marker is ours" panel_is_ours
    panel_ensure_not_foreign || _fail "managed panel dir should pass"
    assert_file_mode "${CONFIG_DIR}/panel.managed" "600" "marker mode 600"
}

t_update_panel_latest_info_selection() {
    local releases
    releases=$(cat <<'EOF'
[
 {"tag_name":"v1.9.0","draft":false,"prerelease":false,"assets":[{"name":"panel.tar.gz","digest":"sha256:old","browser_download_url":"https://example.test/1.9.0.tar.gz"}]},
 {"tag_name":"v1.16.0","draft":false,"prerelease":false,"assets":[{"name":"panel.tar.gz","digest":"sha256:aaaa","browser_download_url":"https://example.test/1.16.0.tar.gz"}]},
 {"tag_name":"v2.0.0","draft":false,"prerelease":false,"assets":[{"name":"panel.tar.gz","digest":"sha256:bbbb","browser_download_url":"https://example.test/2.0.0.tar.gz"}]},
 {"tag_name":"v1.17.0-rc.1","draft":false,"prerelease":true,"assets":[{"name":"panel.tar.gz","digest":"sha256:cccc","browser_download_url":"https://example.test/rc.tar.gz"}]},
 {"tag_name":"v1.18.0","draft":true,"prerelease":false,"assets":[{"name":"panel.tar.gz","digest":"sha256:dddd","browser_download_url":"https://example.test/draft.tar.gz"}]}
]
EOF
)
    curl() {
        local arg
        for arg in "$@"; do
            case "$arg" in
                *pterodactyl/panel/releases*) printf '%s' "$releases"; return 0 ;;
            esac
        done
        return 1
    }
    local info; info=$(update_panel_latest_info) || _fail "latest info failed"
    assert_eq "1.16.0|https://example.test/1.16.0.tar.gz|aaaa" "$info" "picks newest stable 1.x, ignores 2.x/prerelease/draft"

    # Latest installer + Panel version check with stubbed API.
    curl() {
        local arg
        for arg in "$@"; do
            case "$arg" in
                *drahost-installer/releases/latest*) printf '{"tag_name":"v1.1.1"}'; return 0 ;;
                *pterodactyl/panel/releases*) printf '%s' "$releases"; return 0 ;;
            esac
        done
        return 1
    }
    PANEL_INSTALLED_VERSION="1.15.3"
    local out
    out=$(update_check_versions 2>&1) || _fail "version check failed"
    assert_contains "$out" "Installed installer : ${DRAHOST_VERSION}" "installed installer version shown"
    assert_contains "$out" "Latest installer    : 1.1.1 (update available: install.sh --update --self)" "installer update offered"
    assert_contains "$out" "Panel installed     : v1.15.3" "installed panel version shown"
    assert_contains "$out" "Latest Panel 1.x    : v1.16.0 (opt-in update: install.sh --update --panel)" "panel update offered with opt-in"
    assert_not_contains "$out" "2.0.0" "2.x never offered"
    assert_cmd_ok "update_run --check succeeds" update_run --check
    assert_contains "$CMD_OUT" "Version check" "update --check prints version check"
    assert_cmd_ok "update_run --help succeeds" update_run --help
    assert_contains "$CMD_OUT" "Usage: install.sh --update" "update help usage"
    assert_cmd_fails "update_run rejects unknown option" update_run --bogus
    assert_contains "$CMD_OUT" "Unknown update option: --bogus" "unknown update option message"
}

t_update_panel_digest_and_uptodate_paths() {
    make_sandbox
    panel_mark_ours
    printf '#!/usr/bin/env php\n' > "${PANEL_DIR}/artisan"
    PANEL_INSTALLED_VERSION="1.15.3"
    PANEL_VERSION="1.15.3"

    # Missing digest for a requested 1.x target must refuse before any changes.
    curl() { printf '{"assets":[{"name":"panel.tar.gz","digest":null,"browser_download_url":"https://example.test/panel.tar.gz"}]}'; }
    assert_cmd_fails "missing digest refuses update" update_panel 1.15.4
    assert_contains "$CMD_OUT" "No SHA256 digest is available" "digest refusal message"
    assert_contains "$CMD_OUT" "Refusing to install an unverified release" "digest refusal promise"
    assert_eq "" "$(find "$BACKUP_DIR" -mindepth 1 -print -quit 2>/dev/null || true)" "no backup before digest check"

    # A target that is not newer than installed is a no-op (even with a digest).
    curl() {
        local arg
        for arg in "$@"; do
            case "$arg" in
                *releases/tags/*) printf '{"assets":[{"name":"panel.tar.gz","digest":"sha256:feedface","browser_download_url":"https://example.test/panel.tar.gz"}]}'; return 0 ;;
                *releases*) printf '[]'; return 0 ;;
            esac
        done
        return 1
    }
    assert_cmd_ok "older/non-newer target is a no-op" update_panel 1.15.2
    assert_contains "$CMD_OUT" "already up to date" "up-to-date message"
    assert_cmd_ok "same target is a no-op" update_panel 1.15.3
    assert_contains "$CMD_OUT" "already up to date" "same-version message"
    assert_eq "" "$(find "$BACKUP_DIR" -mindepth 1 -print -quit 2>/dev/null || true)" "no backup for no-op update"

    # Dry-run update plans the update without downloading or modifying anything.
    curl() {
        local arg
        for arg in "$@"; do
            case "$arg" in
                *releases/tags/*) printf '{"assets":[{"name":"panel.tar.gz","digest":"sha256:feedface","browser_download_url":"https://example.test/panel.tar.gz"}]}'; return 0 ;;
            esac
        done
        return 1
    }
    DRAHOST_DRY_RUN=1
    assert_cmd_ok "update target newer passes dry-run" update_panel 1.15.4
    assert_contains "$CMD_OUT" "DRY-RUN: would update Panel v1.15.3 -> v1.15.4" "dry-run update plan"
    assert_eq "" "$(find "$BACKUP_DIR" -mindepth 1 -print -quit 2>/dev/null || true)" "dry-run creates no backup"
    DRAHOST_DRY_RUN=0
}

t_update_panel_noninteractive_confirmation() {
    make_sandbox
    panel_mark_ours
    printf '#!/usr/bin/env php\n' > "${PANEL_DIR}/artisan"
    PANEL_INSTALLED_VERSION="1.15.3"
    PANEL_VERSION="1.15.3"
    curl() {
        local arg
        for arg in "$@"; do
            case "$arg" in
                *releases/tags/*) printf '{"assets":[{"name":"panel.tar.gz","digest":"sha256:feedface","browser_download_url":"https://example.test/panel.tar.gz"}]}'; return 0 ;;
            esac
        done
        return 1
    }
    # Without confirmation token non-interactive mode refuses; no backup/download.
    DRAHOST_NONINTERACTIVE=1
    DRAHOST_UPDATE_CONFIRM=""
    UPDATE_CONFIRM=""
    assert_cmd_fails "panel update needs typed confirmation" update_panel 1.15.4
    assert_contains "$CMD_OUT" "DRAHOST_UPDATE_CONFIRM=UPDATE" "confirmation env var named"
    assert_eq "" "$(find "$BACKUP_DIR" -mindepth 1 -print -quit 2>/dev/null || true)" "no backup without confirmation"
    DRAHOST_NONINTERACTIVE=0
}

# ---------------------------------------------------------------------------
# Cleanup / summary
# ---------------------------------------------------------------------------
t_cleanup_runtime_and_permissions() {
    make_sandbox
    DRAHOST_KEEP_TEMP=1
    cleanup_runtime
    assert_true "keep-temp preserves directory" test -d "$DRAHOST_TMP"
    DRAHOST_KEEP_TEMP=0
    local tmp="$DRAHOST_TMP"
    cleanup_runtime
    assert_file_absent "$tmp" "cleanup_runtime removes temp dir with marker"
    assert_eq "" "$DRAHOST_TMP" "DRAHOST_TMP cleared"
    # Directory without marker is never removed.
    local foreign="${TEST_TMP}/not-drahost-tmp"
    mkdir -p "$foreign"; printf 'keep\n' > "${foreign}/file.txt"
    DRAHOST_TMP="$foreign"
    cleanup_runtime
    assert_file_exists "${foreign}/file.txt" "unmarked directory left untouched"
    # Permissions and secret-like keys in config.env
    make_sandbox
    config_set PANEL_SUBDOMAIN cp
    printf 'DB_PASSWORD=leaked-in-config\nCF_TOKEN=also-leaked\nPANEL_SUBDOMAIN=cp\n' >> "$DRAHOST_CONFIG_FILE"
    chmod 644 "$DRAHOST_CONFIG_FILE"
    chmod 755 "$CONFIG_DIR" "$BACKUP_DIR" "$LOG_DIR"
    chmod 644 "$DRAHOST_LOG_FILE"
    cleanup_harden_permissions
    assert_file_mode "$CONFIG_DIR" "700" "config dir tightened to 700"
    assert_file_mode "$DRAHOST_CONFIG_FILE" "600" "config file tightened to 600"
    assert_file_mode "$BACKUP_DIR" "700" "backup dir tightened to 700"
    assert_file_mode "$LOG_DIR" "750" "log dir tightened to 750"
    assert_file_mode "$DRAHOST_LOG_FILE" "640" "log file tightened to 640"
    printf 'CF_TUNNEL_TOKEN=should-not-live-here\nTUNNEL_TOKEN=also-not-here\n' >> "$DRAHOST_CONFIG_FILE"
    cleanup_harden_permissions
    local cfg; cfg=$(cat "$DRAHOST_CONFIG_FILE")
    assert_not_contains "$cfg" "DB_PASSWORD=" "secret-like key removed from config"
    assert_not_contains "$cfg" "CF_TOKEN=" "token-like key removed from config"
    assert_not_contains "$cfg" "CF_TUNNEL_TOKEN=" "tunnel token removed from config"
    assert_not_contains "$cfg" "TUNNEL_TOKEN=" "TUNNEL_TOKEN removed from config"
    assert_contains "$cfg" "PANEL_SUBDOMAIN=cp" "normal config key kept"
}

t_cleanup_summary_honesty() {
    make_sandbox
    PANEL_DOMAIN="cp.svk.my.id"; NODE_DOMAIN="node01.svk.my.id"
    ADMIN_USERNAME="admin"; ADMIN_EMAIL="admin@example.com"; NODE_ID="20"
    NODE_ALLOC_RANGE_START="25565"; NODE_ALLOC_RANGE_END="25614"
    PUBLIC_IPV4="203.0.113.10"; WINGS_SFTP_PORT="2022"; DAEMON_PORT="8080"
    THEME_STATUS="preview"; THEME_PREVIEW_PATH="/drahost-preview/"
    EGG_STATUS="imported"; EGG_IMPORTED_COUNT="2"; EGG_NEST_NAME="DraHost"
    local out; out=$(cleanup_summary)
    assert_contains "$out" "https://cp.svk.my.id" "panel URL"
    assert_contains "$out" "https://cp.svk.my.id/drahost-preview/" "theme preview URL"
    assert_contains "$out" "static HTML demo" "theme preview honesty"
    assert_contains "$out" "2 egg(s) in nest \"DraHost\"" "egg summary"
    assert_contains "$out" "admin <admin@example.com>" "admin summary"
    assert_contains "$out" "not stored by the installer" "password storage honesty"
    assert_contains "$out" "DNS-only" "DNS-only reminder"
    # Incomplete eggs are reported as incomplete, never as success.
    EGG_STATUS="source-unavailable"
    out=$(cleanup_summary)
    assert_contains "$out" "INCOMPLETE" "incomplete egg status surfaced"
    assert_contains "$out" "--resume --egg-file=" "egg retry guidance"
    # Unsupported static theme is reported honestly.
    THEME_STATUS="unsupported"; EGG_STATUS="imported"
    out=$(cleanup_summary)
    assert_contains "$out" "repository contents unsupported" "unsupported theme status surfaced"
}

# ---------------------------------------------------------------------------
# Backup restore confirmation gate (simulated; no services touched)
# ---------------------------------------------------------------------------
t_restore_requires_confirmation_and_rolls_back() {
    make_sandbox
    # A nonexistent backup dir fails fast regardless of confirmation.
    assert_cmd_fails "restore rejects missing backup dir" backup_restore "${TEST_TMP}/no-such-backup"
    # Create a fake backup directory structure that backup_restore validates.
    local bdir="${TEST_TMP}/fake-backup"
    mkdir -p "$bdir"
    printf 'format=%s\ntype=manual\n' "$BACKUP_FORMAT" > "${bdir}/manifest.txt"
    assert_cmd_fails "restore without confirmation is refused" backup_restore "$bdir" </dev/null
    assert_contains "$CMD_OUT" "RESTORE" "restore confirmation prompt/requirement mentions RESTORE"
    assert_contains "$CMD_OUT" "Restore aborted" "restore aborted message"
    DRAHOST_NONINTERACTIVE=1
    assert_cmd_fails "restore noninteractive requires env token" backup_restore "$bdir"
    assert_contains "$CMD_OUT" "DRAHOST_RESTORE_CONFIRM=RESTORE" "noninteractive restore names env var"
    DRAHOST_NONINTERACTIVE=0
}

# ---------------------------------------------------------------------------
# Bootstrap / re-exec path (no network: uses DRAHOST_BOOTSTRAP_TARBALL)
# ---------------------------------------------------------------------------
t_bootstrap_reexec_sets_root_dir() {
    local copy="${TEST_TMP}/installer-copy" out rc
    mkdir -p "$copy"
    cp -a "${REPO_ROOT}/install.sh" "${REPO_ROOT}/VERSION" "${REPO_ROOT}/config" \
          "${REPO_ROOT}/lib" "${REPO_ROOT}/modules" "${REPO_ROOT}/assets" "$copy/"
    rc=0
    out=$(env -u DRAHOST_ROOT_DIR -u DRAHOST_BOOTSTRAPPED DRAHOST_BOOTSTRAPPED=1 \
        bash "${copy}/install.sh" --version 2>&1) || rc=$?
    assert_eq "0" "$rc" "bootstrapped re-exec exits 0 without DRAHOST_ROOT_DIR"
    assert_eq "DraHost Installer v${DRAHOST_VERSION}" "$out" "bootstrapped re-exec finds its root dir"

    # Full bootstrap from process substitution with a local tarball fixture,
    # matching the public one-command invocation (no network needed).
    local stage="${TEST_TMP}/stage" tarfile="${TEST_TMP}/bootstrap.tar.gz"
    local target="${TEST_TMP}/opt/installer"
    mkdir -p "${stage}/drahost-installer"
    cp -a "${REPO_ROOT}/install.sh" "${REPO_ROOT}/VERSION" "${REPO_ROOT}/config" \
          "${REPO_ROOT}/lib" "${REPO_ROOT}/modules" "${REPO_ROOT}/assets" \
          "${stage}/drahost-installer/"
    tar -czf "$tarfile" -C "$stage" drahost-installer
    rc=0
    out=$(env -u DRAHOST_ROOT_DIR -u DRAHOST_BOOTSTRAPPED \
        DRAHOST_BOOTSTRAP_TARBALL="$tarfile" DRAHOST_INSTALLER_DIR="$target" \
        bash <(cat "${REPO_ROOT}/install.sh") --version 2>&1) || rc=$?
    assert_eq "0" "$rc" "process-substitution bootstrap exits 0"
    assert_contains "$out" "DraHost Installer v${DRAHOST_VERSION}" "bootstrap re-exec prints installer version"
    assert_file_exists "${target}/install.sh" "bootstrap installed install.sh into target dir"
    assert_file_exists "${target}/VERSION" "bootstrap installed VERSION into target dir"

    # A second bootstrap keeps the previous copy at <target>.prev.
    rc=0
    out=$(env -u DRAHOST_ROOT_DIR -u DRAHOST_BOOTSTRAPPED \
        DRAHOST_BOOTSTRAP_TARBALL="$tarfile" DRAHOST_INSTALLER_DIR="$target" \
        bash <(cat "${REPO_ROOT}/install.sh") --version 2>&1) || rc=$?
    assert_eq "0" "$rc" "second bootstrap exits 0"
    assert_file_exists "${target}.prev/install.sh" "previous installer copy kept at .prev"
}

# ---------------------------------------------------------------------------
# Panel .env writer: APP_KEY generated before .env sets ENVIRONMENT_ONLY=false
# ---------------------------------------------------------------------------
t_panel_env_key_generation() {
    make_sandbox
    cat > "${PANEL_DIR}/.env.example" <<'EOF'
APP_ENV=production
APP_KEY=
APP_URL=http://panel.example.com
APP_ENVIRONMENT_ONLY=true
DB_PASSWORD=
HASHIDS_SALT=
EOF
    PANEL_DOMAIN="panel.example.test"
    ADMIN_EMAIL="admin@example.test"
    DB_PASSWORD="db-secret-value"
    DB_NAME="panel"
    DB_USER="pterodactyl"
    PANEL_GROUP="$(id -gn 2>/dev/null || echo root)"
    # panel_write_env must not invoke artisan/PHP while APP_KEY is empty:
    # Pterodactyl boots SettingsServiceProvider (Encrypter) when
    # APP_ENVIRONMENT_ONLY=false, which fails without an existing key.
    PHP_BIN="/nonexistent/php-should-not-be-called"
    local envf="${PANEL_DIR}/.env" key key2
    panel_write_env || _fail "panel_write_env failed on a fresh Panel .env"
    assert_file_exists "$envf" ".env written"
    key=$(grep '^APP_KEY=' "$envf" | cut -d= -f2-)
    if [[ ! "$key" =~ ^base64:[A-Za-z0-9+/]{43}=$ ]]; then
        _fail "generated APP_KEY has unexpected format: ${key}"
    fi
    assert_eq "1" "$(grep -c '^APP_KEY=' "$envf")" "single APP_KEY entry"
    assert_contains "$(cat "$envf")" "APP_ENVIRONMENT_ONLY=false" "settings UI enabled"
    assert_contains "$(cat "$envf")" "APP_URL=https://panel.example.test" "APP_URL uses panel domain"
    assert_contains "$(cat "$envf")" "DB_PASSWORD=db-secret-value" "DB password preserved"
    assert_eq "640" "$(stat -c '%a' "$envf" 2>/dev/null || echo '?')" ".env mode is 640"

    # A resumed run keeps the existing key instead of rotating it.
    panel_write_env >/dev/null 2>&1 || _fail "panel_write_env failed on resume"
    key2=$(grep '^APP_KEY=' "$envf" | cut -d= -f2-)
    assert_eq "$key" "$key2" "existing APP_KEY preserved on resume"

    # Repairs the broken intermediate state from v1.0.1: .env exists with an
    # empty APP_KEY and APP_ENVIRONMENT_ONLY=false.
    printf 'APP_ENV=production\nAPP_KEY=\nAPP_ENVIRONMENT_ONLY=false\n' > "$envf"
    panel_write_env >/dev/null 2>&1 || _fail "panel_write_env did not repair an empty APP_KEY"
    key2=$(grep '^APP_KEY=' "$envf" | cut -d= -f2-)
    if [[ ! "$key2" =~ ^base64:[A-Za-z0-9+/]{43}=$ ]]; then
        _fail "repaired APP_KEY has unexpected format: ${key2}"
    fi

    # Unexpected existing key formats are never silently overwritten.
    printf 'APP_KEY=plain-invalid-key\n' > "$envf"
    assert_cmd_fails "non-base64 existing APP_KEY is refused" panel_write_env
    assert_contains "$CMD_OUT" "not in base64 format" "refusal names the APP_KEY format"
}

# ---------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------
run_test "bash -n, ShellCheck errors, PHP/Python syntax checks" t_syntax_and_static_checks
run_test "required project tree and pinned versions" t_required_tree_and_pinned_versions
run_test "install.sh --version / --help / unknown option / missing values" t_cli_direct_modes
run_test "process-substitution bootstrap and re-exec find the installer root" t_bootstrap_reexec_sets_root_dir
run_test "parse_cli flags and modes" t_parse_cli_flags
run_test "config file loader never evals and ignores protected keys" t_config_file_no_eval_and_protected_keys
run_test "config_init env overrides beat file values" t_config_env_override_precedence
run_test "_config_encode_value quoting rules" t_encode_value_helper
run_test "config_set / config_remove_key permissions, quoting, round-trip" t_config_set_and_remove
run_test "secret_set storage, secrets_load and log redaction" t_secrets_storage_and_redaction
run_test "redaction rules (registered secrets + generic headers)" t_redaction_rules
run_test "die output, redaction and recovery hints" t_die_output_and_recovery_hints
run_test "prompt guards and non-interactive behaviour" t_prompt_guards_and_noninteractive
run_test "prompt helpers read stdin and defaults" t_prompt_functions_stdin
run_test "state mark / unmark / clear" t_state_helpers
run_test "guard_existing_state refuses without --resume" t_guard_existing_state
run_test "run_logged / run_in_dir_logged capture and redact" t_run_logged_helpers
run_test "dry_run_skip and write_file_mode" t_dry_run_and_files
run_test "render_template placeholders" t_render_template
run_test "ERR trap inside subshells is quiet; main failures reported" t_err_trap_subshell_is_quiet
run_test "random_hex, random_password, file_sha256, json_escape, urlencode" t_random_and_crypto_helpers
run_test "banner, stage output helpers" t_banner_and_stage_output
run_test "require_commands" t_require_commands
run_test "PHP extension check is case-insensitive (PDO)" t_php_extension_check_case_insensitive
run_test "json_helper.py get/len/keys/type/validate" t_json_helper
run_test "env_writer.py permissions, replacements, refusals" t_env_writer
run_test "update_semver_gt comparisons" t_update_semver_gt
run_test "update_panel argument refusals (no network, no backups)" t_update_panel_refusals
run_test "foreign Panel detection and ownership marker" t_panel_foreign_detection
run_test "update version check picks 1.x and never offers 2.x" t_update_panel_latest_info_selection
run_test "update_panel digest/up-to-date/dry-run paths" t_update_panel_digest_and_uptodate_paths
run_test "update_panel requires explicit confirmation" t_update_panel_noninteractive_confirmation
run_test "cleanup_runtime and cleanup_harden_permissions" t_cleanup_runtime_and_permissions
run_test "cleanup_summary reports honest status" t_cleanup_summary_honesty
run_test "restore requires typed confirmation" t_restore_requires_confirmation_and_rolls_back
run_test "panel .env generates APP_KEY before APP_ENVIRONMENT_ONLY=false" t_panel_env_key_generation

test_summary "test-installer.sh"
