#!/usr/bin/env bash
# DraHost Installer - minimal test harness (no external dependencies).
# Test files source this file, then call run_test "name" test_function.
#
# Every test runs in its own subshell so failures, `die` calls and variable
# changes cannot leak into other tests. All fixture/config/temp paths live
# under a private temporary directory that is removed on exit.

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0
TEST_FAIL_FILE=""
TEST_NAME=""
TEST_TMP=""

# Resolve repository root from this file's location.
_TEST_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${_TEST_LIB_DIR}/.." && pwd)"
export REPO_ROOT

_test_cleanup() {
    if [[ -n "${TEST_TMP:-}" && -d "$TEST_TMP" ]]; then
        rm -rf -- "$TEST_TMP"
    fi
}
trap _test_cleanup EXIT

test_init() {
    local name="${1:-tests}"
    TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/drahost-test-${name}.XXXXXX")
    chmod 700 "$TEST_TMP"
    export TEST_TMP
    export DRAHOST_ROOT_DIR="$REPO_ROOT"
    export DRAHOST_TEST_MODE=1
    export DRAHOST_NO_COLOR=1
    export DRAHOST_DEBUG=0
    export DRAHOST_KEEP_TEMP=0
    export DRAHOST_DRY_RUN=0
    export DRAHOST_NONINTERACTIVE=0
    export DRAHOST_YES=0
    export DRAHOST_RESUME=0
    export TMPDIR="${TMPDIR:-/tmp}"
    if [[ -f "${REPO_ROOT}/VERSION" ]]; then
        DRAHOST_VERSION="$(tr -d '[:space:]' < "${REPO_ROOT}/VERSION")"
        export DRAHOST_VERSION
    fi
    # Colours disabled for deterministic output.
    C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""
    C_BLUE=""; C_MAGENTA=""; C_CYAN=""; C_WHITE=""; C_BG_BLUE=""; C_BG_GREEN=""; C_BG_RED=""
    printf 'DraHost Installer test suite: %s\n' "$name"
    log_info() { :; }
}

# Source the installer libraries and modules (not install.sh itself).
load_installer_libs() {
    # Modules read configuration values at source time; load defaults first.
    if [[ -z "${PANEL_VERSION:-}" ]]; then
        # shellcheck source=config/defaults.conf
        source "${REPO_ROOT}/config/defaults.conf"
    fi
    # shellcheck source=/dev/null
    source "${REPO_ROOT}/lib/core.sh"
    # shellcheck source=/dev/null
    source "${REPO_ROOT}/lib/config.sh"
    # shellcheck source=/dev/null
    source "${REPO_ROOT}/lib/validate.sh"
    # shellcheck source=/dev/null
    source "${REPO_ROOT}/lib/http.sh"
    # shellcheck source=/dev/null
    source "${REPO_ROOT}/lib/panel_api.sh"
    local m
    for m in system domain cloudflare tunnel database requirements panel theme eggs wings node ssl firewall backup verify cleanup update; do
        # shellcheck source=/dev/null
        source "${REPO_ROOT}/modules/${m}.sh"
    done
}

# Source install.sh (defines CLI/mode functions) inside a test subshell.
# install.sh enables `set -Eeuo pipefail`; errexit is disabled again so test
# assertions can capture failures.
source_installer() {
    export DRAHOST_BOOTSTRAPPED=1
    # shellcheck source=/dev/null
    source "${REPO_ROOT}/install.sh"
    set +e
}

# Create an isolated sandbox for a single test and load defaults into it.
# Sets: SANDBOX, CONFIG_DIR, DRAHOST_CONFIG_FILE/STATE/SECRETS, DRAHOST_TMP, ...
make_sandbox() {
    SANDBOX="${TEST_TMP}/sandbox-${RANDOM}-${RANDOM}"
    mkdir -p "$SANDBOX"/{config,logs,backups,panel,wings,theme,etc,tmp,www}
    chmod 700 "$SANDBOX/config" "$SANDBOX/tmp" "$SANDBOX/backups"
    export SANDBOX
    export CONFIG_DIR="${SANDBOX}/config"
    export DRAHOST_CONFIG_FILE="${SANDBOX}/config/config.env"
    export DRAHOST_STATE_FILE="${SANDBOX}/config/state.env"
    export DRAHOST_SECRETS_FILE="${SANDBOX}/config/secrets.env"
    export DRAHOST_TMP="${SANDBOX}/tmp"
    export LOG_DIR="${SANDBOX}/logs"
    export BACKUP_DIR="${SANDBOX}/backups"
    export PANEL_DIR="${SANDBOX}/panel"
    export WINGS_CONF_DIR="${SANDBOX}/wings"
    export WINGS_CONFIG_FILE="${SANDBOX}/wings/config.yml"
    export THEME_DEPLOY_DIR="${SANDBOX}/theme-deploy"
    export THEME_SRC_DIR="${SANDBOX}/theme-src"
    export THEME_NGINX_DIR="${SANDBOX}/etc/theme.d"
    export NGINX_SITES_AVAILABLE="${SANDBOX}/etc/sites-available"
    export NGINX_SITES_ENABLED="${SANDBOX}/etc/sites-enabled"
    export ACME_WEBROOT="${SANDBOX}/www/letsencrypt"
    export TUNNEL_ENV_FILE="${SANDBOX}/config/cloudflared.env"
    export CLOUDFLARED_BIN="${SANDBOX}/bin/cloudflared"
    export CLOUDFLARED_SERVICE_FILE="${SANDBOX}/etc/systemd/system/cloudflared.service"
    export LOCAL_TLS_DIR="${SANDBOX}/tls"
    export LOCAL_CA_TRUST_FILE="${SANDBOX}/trust/drahost-local-ca.crt"
    export LETSENCRYPT_LIVE_DIR="${SANDBOX}/letsencrypt/live"
    export LETSENCRYPT_RENEWAL_DIR="${SANDBOX}/letsencrypt/renewal"
    export LE_DEPLOY_HOOK="${SANDBOX}/letsencrypt/renewal-hooks/deploy/drahost-reload.sh"
    mkdir -p "$NGINX_SITES_AVAILABLE" "$NGINX_SITES_ENABLED" "$THEME_NGINX_DIR" "$ACME_WEBROOT" \
        "${SANDBOX}/bin" "${SANDBOX}/etc/systemd/system" "${LETSENCRYPT_LIVE_DIR}" "${LETSENCRYPT_RENEWAL_DIR}"
    export DRAHOST_LOG_FILE="${SANDBOX}/logs/test.log"
    : > "$DRAHOST_LOG_FILE"
    chmod 600 "$DRAHOST_LOG_FILE"
    : > "${DRAHOST_TMP}/.drahost-tmp"
    chmod 600 "${DRAHOST_TMP}/.drahost-tmp"
    unset PANEL_SUBDOMAIN NODE_SUBDOMAIN PANEL_DOMAIN NODE_DOMAIN CF_TOKEN CF_API_TOKEN \
        INGRESS_MODE CF_TUNNEL_TOKEN CF_TUNNEL_ID CF_TUNNEL_ACCOUNT_ID TLS_PROVIDER \
        DRAHOST_INGRESS_OVERRIDE TUNNEL_LAST_PUBLIC_CODE TUNNEL_ERROR \
        DRAHOST_DRY_RUN DRAHOST_NONINTERACTIVE DRAHOST_YES DRAHOST_RESUME DRAHOST_KEEP_TEMP 2>/dev/null || true
    export DRAHOST_DRY_RUN=0 DRAHOST_NONINTERACTIVE=0 DRAHOST_YES=0 DRAHOST_RESUME=0 DRAHOST_KEEP_TEMP=0
    config_init
    export DRAHOST_LOG_FILE="${SANDBOX}/logs/test.log"
}

# ---------------------------------------------------------------------------
# Assertions (record failures, never abort the test)
# ---------------------------------------------------------------------------
_fail() {
    printf '    ✗ %s\n' "$*" >> "${TEST_FAIL_FILE:-/dev/stderr}"
}

assert_eq() {
    local expected="$1" actual="$2" msg="${3:-values are equal}"
    if [[ "$expected" != "$actual" ]]; then
        _fail "${msg}: expected [${expected}], got [${actual}]"
    fi
    return 0
}

assert_ne() {
    local unexpected="$1" actual="$2" msg="${3:-values differ}"
    if [[ "$unexpected" == "$actual" ]]; then
        _fail "${msg}: did not expect [${actual}]"
    fi
    return 0
}

assert_contains() {
    local haystack="$1" needle="$2" msg="${3:-string contains substring}"
    if [[ "$haystack" != *"$needle"* ]]; then
        _fail "${msg}: [${haystack}] does not contain [${needle}]"
    fi
    return 0
}

assert_not_contains() {
    local haystack="$1" needle="$2" msg="${3:-string does not contain substring}"
    if [[ "$haystack" == *"$needle"* ]]; then
        _fail "${msg}: [${haystack}] unexpectedly contains [${needle}]"
    fi
    return 0
}

assert_match() {
    local value="$1" regex="$2" msg="${3:-string matches regex}"
    if [[ ! "$value" =~ $regex ]]; then
        _fail "${msg}: [${value}] does not match /${regex}/"
    fi
    return 0
}

assert_true() {
    local msg="$1"; shift
    if ! "$@"; then _fail "${msg} (command failed: $*)"; fi
    return 0
}

assert_false() {
    local msg="$1"; shift
    if "$@"; then _fail "${msg} (command unexpectedly succeeded: $*)"; fi
    return 0
}

assert_file_exists() {
    if [[ ! -e "$1" ]]; then _fail "${2:-file exists}: missing ${1}"; fi
    return 0
}

assert_file_absent() {
    if [[ -e "$1" ]]; then _fail "${2:-file is absent}: unexpectedly exists ${1}"; fi
    return 0
}

assert_file_mode() {
    local actual
    actual=$(stat -c '%a' "$1" 2>/dev/null || echo "missing")
    if [[ "$actual" != "$2" ]]; then _fail "${3:-file mode}: ${1} expected mode ${2}, got ${actual}"; fi
    return 0
}

# Run a command expected to fail (non-zero) and capture combined output in CMD_OUT.
assert_cmd_fails() {
    local msg="$1"; shift
    local rc=0
    CMD_OUT=$("$@" 2>&1) || rc=$?
    if (( rc == 0 )); then
        _fail "${msg}: command unexpectedly succeeded: $* (output: ${CMD_OUT})"
    fi
    return 0
}

# Run a command expected to succeed and capture combined output in CMD_OUT.
assert_cmd_ok() {
    local msg="$1"; shift
    local rc=0
    CMD_OUT=$("$@" 2>&1) || rc=$?
    if (( rc != 0 )); then
        _fail "${msg}: command failed (rc=${rc}): $* (output: ${CMD_OUT})"
    fi
    return 0
}

skip_test() {
    printf '    - skipped: %s\n' "$*" >> "${TEST_FAIL_FILE:-/dev/stderr}"
    printf 'SKIP\n' >> "${TEST_FAIL_FILE:-/dev/stderr}"
    return 0
}

# run_test <name> <function>
run_test() {
    local name="$1" fn="$2" rc=0
    TESTS_RUN=$((TESTS_RUN + 1))
    local failfile="${TEST_TMP}/fail-${TESTS_RUN}.txt"
    : > "$failfile"
    printf '  %-64s ' "$name"
    (
        set +e
        export TEST_FAIL_FILE="$failfile"
        TEST_NAME="$name"
        # Make sure mock HTTP servers started inside a test never leak.
        trap 'stop_mock_server 2>/dev/null || true' EXIT
        "$fn"
        exit 0
    ) >"${TEST_TMP}/out-${TESTS_RUN}.txt" 2>"${TEST_TMP}/err-${TESTS_RUN}.txt" || rc=$?
    if grep -qx 'SKIP' "$failfile" 2>/dev/null; then
        printf 'SKIP\n'
        sed 's/^/  /' "$failfile" | grep -v '^  SKIP$' || true
        TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
        return 0
    fi
    local fails
    fails=$(grep -c '^    ✗' "$failfile" 2>/dev/null || true)
    fails=${fails:-0}
    if (( rc == 0 && fails == 0 )); then
        printf 'ok\n'
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        printf 'FAIL\n'
        TESTS_FAILED=$((TESTS_FAILED + 1))
        sed 's/^/  /' "$failfile"
        if (( rc != 0 )); then
            printf '    ✗ test subshell exited with status %s\n' "$rc"
        fi
        if [[ -s "${TEST_TMP}/err-${TESTS_RUN}.txt" ]]; then
            printf '    --- stderr (tail) ---\n'
            tail -n 25 "${TEST_TMP}/err-${TESTS_RUN}.txt" | sed 's/^/    /'
        fi
        if [[ -s "${TEST_TMP}/out-${TESTS_RUN}.txt" ]]; then
            printf '    --- stdout (tail) ---\n'
            tail -n 15 "${TEST_TMP}/out-${TESTS_RUN}.txt" | sed 's/^/    /'
        fi
    fi
    return 0
}

test_summary() {
    printf '\n%s: %d run, %d passed, %d failed, %d skipped\n' \
        "${1:-Tests}" "$TESTS_RUN" "$TESTS_PASSED" "$TESTS_FAILED" "$TESTS_SKIPPED"
    if (( TESTS_FAILED > 0 )); then
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Mock HTTP server helpers (tests/mocks/mock_server.py)
# ---------------------------------------------------------------------------
MOCK_PID=""
MOCK_URL=""
MOCK_DIR=""

start_mock_server() {
    local config_file="$1" name="${2:-mock}"
    MOCK_DIR="${TEST_TMP}/http-${name}-${RANDOM}"
    mkdir -p "$MOCK_DIR"
    printf '%s\n' "$config_file" > "${MOCK_DIR}/config-path"
    python3 "${REPO_ROOT}/tests/mocks/mock_server.py" --config "$config_file" --state-dir "$MOCK_DIR" \
        >"${MOCK_DIR}/stdout.log" 2>"${MOCK_DIR}/stderr.log" &
    MOCK_PID=$!
    local i
    for i in $(seq 1 100); do
        if [[ -s "${MOCK_DIR}/port" ]]; then break; fi
        if ! kill -0 "$MOCK_PID" 2>/dev/null; then
            _fail "mock server exited early: $(tail -n 5 "${MOCK_DIR}/stderr.log" 2>/dev/null)"
            return 1
        fi
        sleep 0.05
    done
    if [[ ! -s "${MOCK_DIR}/port" ]]; then
        _fail "mock server did not start"
        return 1
    fi
    MOCK_URL="http://127.0.0.1:$(cat "${MOCK_DIR}/port")"
    return 0
}

stop_mock_server() {
    if [[ -n "${MOCK_PID:-}" ]]; then
        kill "$MOCK_PID" 2>/dev/null || true
        wait "$MOCK_PID" 2>/dev/null || true
        MOCK_PID=""
    fi
}

# Read a JSON value from the mock server's state file.
mock_state_get() {
    python3 "${REPO_ROOT}/lib/json_helper.py" get "${MOCK_DIR}/state.json" "$1" "${2:-}"
}

# Count requests in the mock request log matching a method and path regex.
mock_count_requests() {
    local method="$1" path_regex="${2:-.}"
    python3 - "$MOCK_DIR/requests.jsonl" "$method" "$path_regex" <<'PY'
import json, re, sys
path, method, rx = sys.argv[1], sys.argv[2], re.compile(sys.argv[3])
n = 0
try:
    with open(path, "r", encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            rec = json.loads(line)
            if rec.get("method") == method and rx.search(rec.get("path", "")):
                n += 1
except FileNotFoundError:
    pass
print(n)
PY
}
