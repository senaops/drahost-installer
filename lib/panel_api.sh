#!/usr/bin/env bash
# DraHost Installer - Pterodactyl Application API client.
# The API key is kept in PANEL_API_KEY (registered secret) and passed to curl
# through a mode-0600 config file, never on the command line.

PANEL_API_ERROR=""
PANEL_API_CFG=""
PANEL_API_BASE=""
PANEL_API_HTTP_DIR=""

# panel_api_init - prepare the authenticated curl config.
# Before SSL is active (PANEL_SSL_ACTIVE != 1) requests go to 127.0.0.1 with a
# Host header; afterwards they go to https://<domain> resolved to 127.0.0.1 so
# the real certificate is still verified even if hairpin NAT is unavailable.
panel_api_init() {
    [[ -n "${DRAHOST_TMP:-}" ]] || runtime_init
    if [[ -z "${PANEL_API_KEY:-}" ]]; then
        PANEL_API_ERROR="Panel API key is not available"
        return 1
    fi
    PANEL_API_HTTP_DIR="${DRAHOST_TMP}/panel-api"
    mkdir -p "$PANEL_API_HTTP_DIR"
    chmod 700 "$PANEL_API_HTTP_DIR"
    PANEL_API_CFG="${PANEL_API_HTTP_DIR}/panel-api.curl"
    local extra="" resolve_line=""
    if [[ -n "${PANEL_API_URL_OVERRIDE:-}" ]]; then
        PANEL_API_BASE="${PANEL_API_URL_OVERRIDE%/}"
    elif [[ "${PANEL_SSL_ACTIVE:-0}" == "1" ]]; then
        PANEL_API_BASE="https://${PANEL_DOMAIN}"
        resolve_line="resolve = \"${PANEL_DOMAIN}:443:127.0.0.1\""
    else
        PANEL_API_BASE="http://127.0.0.1"
        extra="Host: ${PANEL_DOMAIN}"
    fi
    http_curl_config "$PANEL_API_CFG" "$PANEL_API_KEY" "$extra"
    if [[ -n "$resolve_line" ]]; then
        printf '%s\n' "$resolve_line" >> "$PANEL_API_CFG"
        chmod 600 "$PANEL_API_CFG"
    fi
    return 0
}

panel_api_error_detail() {
    local file="$1" detail code
    detail=$(json_get "$file" "errors.0.detail" "" 2>/dev/null || true)
    code=$(json_get "$file" "errors.0.code" "" 2>/dev/null || true)
    if [[ -z "$detail" ]]; then
        detail=$(json_get "$file" "errors.0.message" "" 2>/dev/null || true)
    fi
    if [[ -z "$detail" ]]; then
        detail=$(json_get "$file" "message" "" 2>/dev/null || true)
    fi
    if [[ -z "$detail" ]]; then
        detail=$(head -c 300 "$file" 2>/dev/null | tr '\n' ' ' || true)
    fi
    printf '%s%s' "${detail:-no error detail returned}" "${code:+ (code $code)}"
}

# panel_api_call <METHOD> <path> <out_file> [data_file]
# Returns 0 when HTTP 2xx was received and the body is JSON.
panel_api_call() {
    local method="$1" path="$2" out="$3" data="${4:-}"
    if [[ -z "$PANEL_API_CFG" || ! -f "$PANEL_API_CFG" ]]; then
        if ! panel_api_init; then return 1; fi
    fi
    local url="${PANEL_API_BASE}${path}"
    if ! http_call "$PANEL_API_CFG" "$method" "$url" "$out" "$data" "application/json"; then
        PANEL_API_ERROR="Cannot reach the Panel API (${method} ${path}): ${HTTP_ERROR}"
        return 1
    fi
    if ! json_validate "$out" 2>/dev/null; then
        PANEL_API_ERROR="Panel API returned non-JSON (HTTP ${HTTP_STATUS}) for ${method} ${path}"
        return 1
    fi
    if [[ ! "$HTTP_STATUS" =~ ^2[0-9][0-9]$ ]]; then
        PANEL_API_ERROR="Panel API HTTP ${HTTP_STATUS} for ${method} ${path}: $(panel_api_error_detail "$out")"
        return 1
    fi
    return 0
}

# panel_api_call_no_content <METHOD> <path> [data_file]
# For endpoints that return 204 No Content (e.g. creating allocations).
panel_api_call_no_content() {
    local method="$1" path="$2" data="${3:-}"
    if [[ -z "$PANEL_API_CFG" || ! -f "$PANEL_API_CFG" ]]; then
        if ! panel_api_init; then return 1; fi
    fi
    local url="${PANEL_API_BASE}${path}" out="${PANEL_API_HTTP_DIR}/no-content.out"
    if ! http_call "$PANEL_API_CFG" "$method" "$url" "$out" "$data" "application/json"; then
        PANEL_API_ERROR="Cannot reach the Panel API (${method} ${path}): ${HTTP_ERROR}"
        return 1
    fi
    if [[ "$HTTP_STATUS" =~ ^2[0-9][0-9]$ ]]; then
        return 0
    fi
    if json_validate "$out" 2>/dev/null; then
        PANEL_API_ERROR="Panel API HTTP ${HTTP_STATUS} for ${method} ${path}: $(panel_api_error_detail "$out")"
    else
        PANEL_API_ERROR="Panel API HTTP ${HTTP_STATUS} for ${method} ${path}"
    fi
    return 1
}

# panel_api_list_all <path> <out_file> - fetch every page and merge "data".
# The merged file has the same shape: {"object":"list","data":[...]}.
panel_api_list_all() {
    local base="$1" out="$2" page=1 total=1 sep="?" tmp
    [[ "$base" == *\?* ]] && sep="&"
    local -a parts=()
    while (( page <= total && page <= 50 )); do
        tmp="${out}.page${page}"
        if ! panel_api_call GET "${base}${sep}per_page=100&page=${page}" "$tmp"; then
            rm -f "${parts[@]}" 2>/dev/null || true
            return 1
        fi
        parts+=("$tmp")
        total=$(json_get "$tmp" "meta.pagination.total_pages" "1" 2>/dev/null || echo 1)
        [[ "$total" =~ ^[0-9]+$ ]] || total=1
        page=$((page + 1))
    done
    if ! python3 - "${out}" "${parts[@]}" <<'PY'
import json, sys
out = sys.argv[1]
data = []
for path in sys.argv[2:]:
    with open(path, "r", encoding="utf-8") as fh:
        payload = json.load(fh)
    data.extend(payload.get("data", []))
with open(out, "w", encoding="utf-8") as fh:
    json.dump({"object": "list", "data": data}, fh)
PY
    then
        rm -f "${parts[@]}" 2>/dev/null || true
        PANEL_API_ERROR="Could not merge paginated Panel API responses for ${base}"
        return 1
    fi
    rm -f "${parts[@]}" 2>/dev/null || true
    return 0
}

# Search a list response for an object whose <field> equals <value>.
# Prints the index (0-based) or nothing. Usage: panel_api_find <file> <data|result> <field> <value>
panel_api_find() {
    local file="$1" root="$2" field="$3" value="$4" len i current
    len=$(json_len "$file" "$root" 2>/dev/null || echo 0)
    for ((i = 0; i < len; i++)); do
        current=$(json_get "$file" "${root}.${i}.${field}" "" 2>/dev/null || true)
        if [[ "$current" == "$value" ]]; then
            printf '%s' "$i"
            return 0
        fi
    done
    return 1
}
