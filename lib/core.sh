#!/usr/bin/env bash
# DraHost Installer - core helpers (logging, UI, prompts, redaction, runtime)
# This file is sourced by install.sh and by the test suite.
# It must stay compatible with Bash 5.x (Ubuntu 22.04 / 24.04).

# ---------------------------------------------------------------------------
# Globals
# ---------------------------------------------------------------------------
: "${DRAHOST_VERSION:=0.0.0-dev}"
: "${DRAHOST_STAGE:=-}"
: "${DRAHOST_OPERATION:=-}"
: "${DRAHOST_LOG_FILE:=}"
: "${DRAHOST_TMP:=}"
: "${DRAHOST_DRY_RUN:=0}"
: "${DRAHOST_TEST_MODE:=0}"
: "${DRAHOST_DEBUG:=0}"
: "${DRAHOST_KEEP_TEMP:=0}"
DRAHOST_SECRETS=()
DRAHOST_LAST_OUTPUT=""
DRAHOST_LAST_ERROR=""
DRAHOST_INTERACTIVE=1
# Neutral defaults so helpers like die() are safe before ui_init runs.
: "${C_RESET:=}" "${C_BOLD:=}" "${C_DIM:=}" "${C_RED:=}" "${C_GREEN:=}" "${C_YELLOW:=}"
: "${C_BLUE:=}" "${C_MAGENTA:=}" "${C_CYAN:=}" "${C_WHITE:=}" "${C_BG_BLUE:=}" "${C_BG_GREEN:=}" "${C_BG_RED:=}"

# ---------------------------------------------------------------------------
# Colour / terminal capability
# ---------------------------------------------------------------------------
ui_init() {
    if [[ -t 1 && "${NO_COLOR:-}" == "" && "${TERM:-dumb}" != "dumb" && "${DRAHOST_NO_COLOR:-0}" != "1" ]]; then
        C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
        C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
        C_BLUE=$'\033[34m'; C_MAGENTA=$'\033[35m'; C_CYAN=$'\033[36m'; C_WHITE=$'\033[97m'
        C_BG_BLUE=$'\033[44m'; C_BG_GREEN=$'\033[42m'; C_BG_RED=$'\033[41m'
    else
        C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""
        C_BLUE=""; C_MAGENTA=""; C_CYAN=""; C_WHITE=""; C_BG_BLUE=""; C_BG_GREEN=""; C_BG_RED=""
    fi
}

# ---------------------------------------------------------------------------
# Redaction / secret registry
# ---------------------------------------------------------------------------
register_secret() {
    local s="${1:-}"
    [[ ${#s} -lt 4 ]] && return 0
    local existing
    for existing in "${DRAHOST_SECRETS[@]:-}"; do
        [[ "$existing" == "$s" ]] && return 0
    done
    DRAHOST_SECRETS+=("$s")
}

redact_string() {
    local text="${1:-}" secret
    if [[ ${#DRAHOST_SECRETS[@]} -gt 0 ]]; then
        for secret in "${DRAHOST_SECRETS[@]}"; do
            [[ -z "$secret" ]] && continue
            text="${text//"$secret"/[REDACTED]}"
        done
    fi
    # Generic safety net for credentials that were never registered.
    # (e.g. an Authorization header echoed by curl in an error message)
    local lower="${text,,}"
    if [[ "$lower" == *"authorization:"* || "$lower" == *"bearer "* || "$lower" == *"basic "* \
          || "$lower" == *"x-auth-token:"* || "$lower" == *"password="* || "$lower" == *"password:"* ]]; then
        text=$(printf '%s' "$text" | sed -E \
            -e 's/(Authorization:[[:space:]]*(Bearer|Basic)[[:space:]]+)[^[:space:]"'"'"']+/\1[REDACTED]/gI' \
            -e 's/(x-auth-token:[[:space:]]*)[^[:space:]"'"'"']+/\1[REDACTED]/gI' \
            -e 's/(password[=:][[:space:]]*)[^[:space:]&"'"'"',;]+/\1[REDACTED]/gI')
    fi
    printf '%s' "$text"
}

redact_stream() {
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        redact_string "$line"
        printf '\n'
    done
}

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
_log_write() {
    local level="$1" message="$2"
    [[ -z "${DRAHOST_LOG_FILE:-}" ]] && return 0
    local safe
    safe=$(redact_string "$message")
    printf '[%s] [%-5s] [%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$level" "${DRAHOST_STAGE:-init}" "$safe" >> "$DRAHOST_LOG_FILE" 2>/dev/null || true
}

log_info()  { _log_write "INFO"  "$*"; }
log_warn()  { _log_write "WARN"  "$*"; }
log_error() { _log_write "ERROR" "$*"; }
log_debug() { (( DRAHOST_DEBUG )) && _log_write "DEBUG" "$*" || true; }

# ---------------------------------------------------------------------------
# UI output
# ---------------------------------------------------------------------------
banner() {
    local banner_file="${DRAHOST_ROOT_DIR:-$(dirname "${BASH_SOURCE[0]}")/..}/assets/banner.txt"
    if [[ -f "$banner_file" ]]; then
        printf '%s%s%s\n' "${C_CYAN}${C_BOLD}" "$(cat "$banner_file")" "$C_RESET"
    else
        printf '%sDraHost Installer%s\n' "${C_CYAN}${C_BOLD}" "$C_RESET"
    fi
    printf '%sDraHost Installer%s  •  %s\n\n' "$C_DIM" "${C_RESET}" "${DRAHOST_VERSION}"
    log_info "DraHost Installer ${DRAHOST_VERSION} started"
}

info() { printf '%s[INFO]%s %s\n' "$C_CYAN" "$C_RESET" "$*"; log_info "$*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; log_info "OK: $*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; log_warn "$*"; }
err()  { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; log_error "$*"; }
dim()  { printf '%s%s%s\n' "$C_DIM" "$*" "$C_RESET"; }

die() {
    local message="${1:-Unexpected error}"
    local code="${2:-1}"
    local stage="${DRAHOST_STAGE:-init}"
    local op="${DRAHOST_OPERATION:-unknown}"
    printf '\n%s[FAIL] Installation failed%s\n' "${C_RED}${C_BOLD}" "$C_RESET" >&2
    printf '  %s\n' "$(redact_string "$message")" >&2
    printf '  Stage.......: %s\n' "$stage" >&2
    printf '  Operation...: %s\n' "$op" >&2
    [[ -n "${DRAHOST_LOG_FILE:-}" ]] && printf '  Log file....: %s\n' "$DRAHOST_LOG_FILE" >&2
    log_error "FATAL [$stage/$op] $message"
    if [[ -n "${DRAHOST_LAST_ERROR:-}" ]]; then
        printf '  Last error..: %s\n' "$(redact_string "$(printf '%s' "$DRAHOST_LAST_ERROR" | tail -c 600)")" >&2
    fi
    case "$stage" in
        dns|domain)       printf '  Recovery....: check Cloudflare token permissions (Zone:Read, DNS:Edit) and existing DNS records, then re-run with --resume.\n' >&2 ;;
        panel|requirements) printf '  Recovery....: inspect the log, fix the package/service error, then re-run with --resume. No data is deleted automatically.\n' >&2 ;;
        node|wings|ssl)
            if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
                printf '  Recovery....: check the log; cloudflared must be active and the Cloudflare Zero Trust public hostnames must point to https://127.0.0.1:443 (Panel) and https://127.0.0.1:%s (Wings). Re-run with --resume.\n' "${DAEMON_PORT:-8443}" >&2
            else
                printf '  Recovery....: check the log; DNS must resolve to this server and ports 80/443/8080 must be reachable. Re-run with --resume.\n' >&2
            fi
            ;;
        *)                printf '  Recovery....: review the log, correct the problem, then re-run with --resume.\n' >&2 ;;
    esac
    exit "$code"
}

stage_begin() {
    local number="$1" total="$2" title="$3" id="${4:-$3}"
    DRAHOST_STAGE="$id"
    printf '\n%s━━━ [%s/%s] %s ━━━%s\n' "${C_BOLD}${C_BLUE}" "$number" "$total" "$title" "$C_RESET"
    log_info "===== STAGE [$number/$total] $title ====="
}

stage_ok() { ok "$*"; }
stage_skip() { printf '%s[SKIP]%s %s (already completed; use a fresh install or restore to redo)\n' "$C_MAGENTA" "$C_RESET" "$*"; log_info "SKIP: $*"; }

# Human-readable byte/megabyte helpers -------------------------------------------------
kb_to_human() {
    local kb="${1:-0}"
    if (( kb >= 1048576 )); then printf '%.1f GiB' "$(awk -v k="$kb" 'BEGIN{print k/1048576}')"
    elif (( kb >= 1024 )); then printf '%.1f MiB' "$(awk -v k="$kb" 'BEGIN{print k/1024}')"
    else printf '%s KiB' "$kb"; fi
}

# ---------------------------------------------------------------------------
# Runtime / temp files
# ---------------------------------------------------------------------------
runtime_init() {
    if [[ -z "${DRAHOST_TMP:-}" ]]; then
        DRAHOST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/drahost.XXXXXX")
        chmod 700 "$DRAHOST_TMP"
        : > "${DRAHOST_TMP}/.drahost-tmp"
        chmod 600 "${DRAHOST_TMP}/.drahost-tmp"
    fi
    export DRAHOST_TMP
}

ensure_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        if (( DRAHOST_DRY_RUN )); then
            warn "Running without root in dry-run mode: system details may be incomplete."
            return 0
        fi
        die "DraHost Installer must be run as root (use: sudo bash install.sh)." 2
    fi
}

require_commands() {
    local missing=() cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if (( ${#missing[@]} > 0 )); then
        die "Missing required command(s): ${missing[*]}. Install them and retry." 2
    fi
}

# ---------------------------------------------------------------------------
# Prompting
# ---------------------------------------------------------------------------
# In non-interactive mode (DRAHOST_NONINTERACTIVE=1) prompts fail loudly
# instead of hanging. Values must be provided through CLI/env/config.
_prompt_guard() {
    if (( DRAHOST_NONINTERACTIVE )); then
        die "Interactive input required but DRAHOST_NONINTERACTIVE=1. Provide the value via CLI/env/config." 2
    fi
}

# Prompt helpers store the answer in PROMPT_ANSWER instead of printing it.
# They MUST be called directly (never inside $(...)) so that _prompt_guard's
# die() terminates the installer instead of looping in a subshell.
PROMPT_ANSWER=""

ask_input() {
    local prompt="$1" default="${2:-}" answer=""
    PROMPT_ANSWER=""
    _prompt_guard
    if [[ -n "$default" ]]; then
        printf '%s%s%s %s[%s]%s: ' "$C_BOLD" "$prompt" "$C_RESET" "$C_DIM" "$default" "$C_RESET" >&2
    else
        printf '%s%s%s: ' "$C_BOLD" "$prompt" "$C_RESET" >&2
    fi
    IFS= read -r answer || answer=""
    if [[ -z "$answer" ]]; then answer="$default"; fi
    PROMPT_ANSWER="$answer"
    return 0
}

ask_secret() {
    local prompt="$1" answer=""
    PROMPT_ANSWER=""
    _prompt_guard
    printf '%s%s%s: ' "$C_BOLD" "$prompt" "$C_RESET" >&2
    if [[ -t 0 ]]; then
        IFS= read -rs answer || answer=""
        printf '\n' >&2
    else
        IFS= read -r answer || answer=""
    fi
    register_secret "$answer"
    PROMPT_ANSWER="$answer"
    return 0
}

ask_yes_no() {
    local prompt="$1" default="${2:-no}" answer suffix
    _prompt_guard
    if (( DRAHOST_YES )) && [[ "$default" == "yes" ]]; then
        log_info "Auto-confirmed (--yes): $prompt"
        return 0
    fi
    if [[ "$default" == "yes" ]]; then suffix="[Y/n]"; else suffix="[y/N]"; fi
    printf '%s%s%s %s: ' "$C_BOLD" "$prompt" "$C_RESET" "$suffix" >&2
    IFS= read -r answer || answer=""
    answer="${answer,,}"
    [[ -z "$answer" ]] && answer="$default"
    [[ "$answer" == "y" || "$answer" == "yes" ]]
}

confirm_typed() {
    local prompt="$1" expected="$2" answer
    _prompt_guard
    printf '%s%s%s\n' "${C_YELLOW}${C_BOLD}" "$prompt" "$C_RESET" >&2
    printf 'Type %s%s%s exactly to continue (anything else aborts): ' "$C_BOLD" "$expected" "$C_RESET" >&2
    IFS= read -r answer || answer=""
    [[ "$answer" == "$expected" ]]
}

# ---------------------------------------------------------------------------
# Command execution helpers
# ---------------------------------------------------------------------------
# run_logged <description> <command> [args...]
# Captures combined output, redacts and logs it; keeps last output/error for
# diagnostics. Returns the command's exit code.
run_logged() {
    local description="$1"; shift
    DRAHOST_OPERATION="$description"
    local output rc=0
    log_info "RUN: $description :: $*"
    output=$("$@" 2>&1) || rc=$?
    if [[ -n "$output" ]]; then
        DRAHOST_LAST_OUTPUT="$output"
        printf '%s\n' "$(redact_string "$output")" >> "${DRAHOST_LOG_FILE:-/dev/null}" 2>/dev/null || true
    fi
    if (( rc != 0 )); then
        DRAHOST_LAST_ERROR="$output"
        log_error "Command failed (rc=$rc): $description"
    fi
    return "$rc"
}

# Run a command inside a directory with output captured, redacted and logged.
run_in_dir_logged() {
    local description="$1" dir="$2"; shift 2
    DRAHOST_OPERATION="$description"
    local output rc=0
    log_info "RUN(cwd=$dir): $description :: $*"
    output=$(cd "$dir" && "$@" 2>&1) || rc=$?
    if [[ -n "$output" ]]; then
        DRAHOST_LAST_OUTPUT="$output"
        printf '%s\n' "$(redact_string "$output")" >> "${DRAHOST_LOG_FILE:-/dev/null}" 2>/dev/null || true
    fi
    if (( rc != 0 )); then
        DRAHOST_LAST_ERROR="$output"
        log_error "Command failed (rc=$rc): $description"
    fi
    return "$rc"
}

# Securely remove a file that may contain a secret.
shred_secret_file() {
    local file="${1:-}"
    [[ -z "$file" || ! -e "$file" ]] && return 0
    if command -v shred >/dev/null 2>&1; then
        shred -u -n 1 -- "$file" 2>/dev/null || rm -f -- "$file"
    else
        : > "$file" 2>/dev/null || true
        rm -f -- "$file"
    fi
}

# Run a shell snippet with output captured and logged (for pipelines/redirections).
run_shell_logged() {
    local description="$1" snippet="$2"
    bash -c "$snippet" >"${DRAHOST_TMP:-/tmp}/run.out" 2>&1
    local rc=$?
    DRAHOST_OPERATION="$description"
    local output=""
    [[ -f "${DRAHOST_TMP:-/tmp}/run.out" ]] && output=$(cat "${DRAHOST_TMP:-/tmp}/run.out")
    if [[ -n "$output" ]]; then
        DRAHOST_LAST_OUTPUT="$output"
        printf '%s\n' "$(redact_string "$output")" >> "${DRAHOST_LOG_FILE:-/dev/null}" 2>/dev/null || true
    fi
    if (( rc != 0 )); then
        DRAHOST_LAST_ERROR="$output"
        log_error "Shell operation failed (rc=$rc): $description"
    fi
    return "$rc"
}

# Points where a real mutation would happen check this first (dry-run safety).
dry_run_skip() {
    if (( DRAHOST_DRY_RUN )); then
        info "DRY-RUN: would $*"
        log_info "DRY-RUN: $*"
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# Template rendering
# __KEY__ placeholders are replaced with variables named TPL_KEY.
# ---------------------------------------------------------------------------
render_template() {
    local template="$1" line key value rest out varname
    while IFS= read -r line || [[ -n "$line" ]]; do
        # Pure-bash substitution: avoid a grep pipeline here. Under `set -o
        # pipefail` grep exits 1 for lines without placeholders, and with
        # `set -E` that used to trigger the ERR trap inside the command
        # substitution subshell (spamming bogus [FAIL] reports).
        if [[ "$line" == *"__"* ]]; then
            out=""
            rest="$line"
            while [[ "$rest" =~ __([A-Z0-9_]+)__ ]]; do
                key="${BASH_REMATCH[0]}"
                varname="TPL_${BASH_REMATCH[1]}"
                value="${!varname:-}"
                out+="${rest%%"$key"*}${value}"
                rest="${rest#*"$key"}"
            done
            line="${out}${rest}"
        fi
        printf '%s\n' "$line"
    done < "$template"
}

# ---------------------------------------------------------------------------
# Filesystem helpers
# ---------------------------------------------------------------------------
write_file_mode() { # <path> <mode> <owner:group|-> ; content on stdin
    local path="$1" mode="$2" owner="${3:--}" dir content
    if dry_run_skip "write file $path (mode $mode)"; then cat >/dev/null; return 0; fi
    dir=$(dirname "$path")
    mkdir -p "$dir"
    content=$(cat)
    printf '%s\n' "$content" > "$path"
    chmod "$mode" "$path"
    if [[ "$owner" != "-" ]]; then chown "$owner" "$path" 2>/dev/null || warn "Could not chown $path to $owner"; fi
}

file_sha256() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        python3 - "$file" <<'PY'
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], 'rb') as f:
    for chunk in iter(lambda: f.read(1024 * 1024), b''):
        h.update(chunk)
print(h.hexdigest())
PY
    fi
}

random_hex() {
    local bytes="${1:-24}"
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex "$bytes"
    else
        od -An -N "$bytes" -tx1 /dev/urandom | tr -d ' \n'
    fi
}

random_password() {
    local length="${1:-24}"
    python3 - "$length" <<'PY'
import secrets, string, sys
want = int(sys.argv[1])
lower = string.ascii_lowercase
upper = string.ascii_uppercase
digits = string.digits
symbols = "@#%+=_-"
alphabet = lower + upper + digits + symbols
while True:
    pw = ''.join(secrets.choice(alphabet) for _ in range(want))
    if (any(c.islower() for c in pw) and any(c.isupper() for c in pw)
            and any(c.isdigit() for c in pw)):
        print(pw)
        break
PY
}

utf8_lower() { printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]'; }

json_escape() {
    python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"
}
