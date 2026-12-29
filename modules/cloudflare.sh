#!/usr/bin/env bash
# DraHost Installer - Cloudflare DNS integration.
# API reference: https://developers.cloudflare.com/api/
# Required token permissions: Zone:Read, DNS:Edit (scoped to svk.my.id).
# The API token is kept in memory (CF_TOKEN) and a mode-0600 curl config file
# inside DRAHOST_TMP; it is never persisted to config.env or written to logs.

CF_TOKEN=""
CF_ZONE_ID=""
CF_ZONE_NAME=""
CF_API_ERROR=""
CF_LAST_RECORD_ID=""
CF_PLAN_LINES=()
CF_PLAN_HAS_CONFLICTS=0
CF_CURL_CFG=""
CF_HTTP_DIR=""

cloudflare_api_base() {
    printf '%s' "${CF_API_BASE:-https://api.cloudflare.com/client/v4}"
}

# Prepare the credentials file + API request directory.
cloudflare_init() {
    [[ -n "${DRAHOST_TMP:-}" ]] || runtime_init
    CF_HTTP_DIR="${DRAHOST_TMP}/cloudflare"
    mkdir -p "$CF_HTTP_DIR"
    chmod 700 "$CF_HTTP_DIR"
    if [[ -z "$CF_TOKEN" && -n "${CF_API_TOKEN:-}" ]]; then
        CF_TOKEN="$CF_API_TOKEN"
    fi
    if [[ -n "$CF_TOKEN" ]]; then
        register_secret "$CF_TOKEN"
        CF_CURL_CFG="${CF_HTTP_DIR}/cloudflare.curl"
        http_curl_config "$CF_CURL_CFG" "$CF_TOKEN"
    fi
}

cloudflare_prompt_token() {
    cloudflare_init
    if [[ -n "$CF_TOKEN" ]]; then
        log_info "Cloudflare API token provided via environment/configuration."
        return 0
    fi
    while true; do
        local token
        ask_secret "Enter Cloudflare API Token (Zone:Read + DNS:Edit, input hidden)" || true
        token="${PROMPT_ANSWER:-}"
        token="${token//$'\r'/}"
        token="${token//$'\n'/}"
        if [[ -z "$token" ]]; then
            err "Cloudflare API token cannot be empty."
            continue
        fi
        if [[ ! "$token" =~ ^[A-Za-z0-9_.-]{20,512}$ ]]; then
            err "That does not look like a valid Cloudflare API token (unexpected characters or too short)."
            continue
        fi
        CF_TOKEN="$token"
        register_secret "$CF_TOKEN"
        CF_CURL_CFG="${CF_HTTP_DIR}/cloudflare.curl"
        http_curl_config "$CF_CURL_CFG" "$CF_TOKEN"
        break
    done
}

# cloudflare_api <METHOD> <path+query> <out_file> [data_file]
cloudflare_api() {
    local method="$1" path="$2" out="$3" data="${4:-}"
    if [[ -z "$CF_CURL_CFG" || ! -f "$CF_CURL_CFG" ]]; then
        CF_API_ERROR="Cloudflare credentials are not initialised"
        return 1
    fi
    local url
    url="$(cloudflare_api_base)${path}"
    if ! http_call "$CF_CURL_CFG" "$method" "$url" "$out" "$data" "application/json"; then
        CF_API_ERROR="Cannot reach Cloudflare API: ${HTTP_ERROR}"
        return 1
    fi
    if ! json_validate "$out" 2>/dev/null; then
        CF_API_ERROR="Cloudflare returned a non-JSON response (HTTP ${HTTP_STATUS})"
        return 1
    fi
    return 0
}

cloudflare_response_error() {
    local file="$1" msg code
    msg=$(json_get "$file" "errors.0.message" "" 2>/dev/null || true)
    code=$(json_get "$file" "errors.0.code" "" 2>/dev/null || true)
    if [[ -n "$msg" ]]; then
        printf '%s (code %s)' "$msg" "${code:-?}"
    else
        printf 'no error detail returned'
    fi
}

# Verify token, locate the svk.my.id zone, and verify it is usable.
cloudflare_validate_token() {
    local out="${CF_HTTP_DIR}/verify.json"
    if ! cloudflare_api GET "/user/tokens/verify" "$out"; then
        err "Cloudflare token validation failed: $CF_API_ERROR"
        return 1
    fi
    if [[ "$HTTP_STATUS" == "401" || "$HTTP_STATUS" == "403" ]]; then
        err "Cloudflare rejected the API token (HTTP ${HTTP_STATUS}). Check that the token is active and has Zone:Read + DNS:Edit."
        log_error "Cloudflare verify HTTP ${HTTP_STATUS}: $(redact_string "$(cat "$out")")"
        return 1
    fi
    if [[ "$(json_get "$out" success "")" != "true" ]]; then
        CF_API_ERROR=$(cloudflare_response_error "$out")
        err "Cloudflare token validation failed: $CF_API_ERROR"
        return 1
    fi
    local status
    status=$(json_get "$out" "result.status" "")
    if [[ "$status" != "active" ]]; then
        err "Cloudflare API token is not active (status: ${status:-unknown})."
        return 1
    fi
    ok "Cloudflare API token is valid and active."
    return 0
}

cloudflare_find_zone() {
    local out="${CF_HTTP_DIR}/zones.json" q=""
    q=$(urlencode "$BASE_DOMAIN")
    if ! cloudflare_api GET "/zones?name=${q}&per_page=50" "$out"; then
        err "Could not list Cloudflare zones: $CF_API_ERROR"
        return 1
    fi
    if [[ "$HTTP_STATUS" == "403" ]]; then
        err "Cloudflare token lacks Zone:Read permission for ${BASE_DOMAIN} (HTTP 403)."
        return 1
    fi
    if [[ "$(json_get "$out" success "")" != "true" ]]; then
        CF_API_ERROR=$(cloudflare_response_error "$out")
        err "Cloudflare zone lookup failed: $CF_API_ERROR"
        return 1
    fi
    local count i name id status
    count=$(json_len "$out" "result")
    for ((i = 0; i < count; i++)); do
        name=$(json_get "$out" "result.${i}.name" "")
        if [[ "$name" == "$BASE_DOMAIN" ]]; then
            id=$(json_get "$out" "result.${i}.id" "")
            status=$(json_get "$out" "result.${i}.status" "")
            CF_ZONE_ID="$id"
            CF_ZONE_NAME="$name"
            if [[ -n "$status" && "$status" != "active" ]]; then
                warn "Cloudflare zone ${BASE_DOMAIN} status is '${status}' (not active)."
            fi
            config_set CF_ZONE_ID "$CF_ZONE_ID"
            config_set CF_ZONE_NAME "$CF_ZONE_NAME"
            ok "Cloudflare zone ${CF_ZONE_NAME} found (${CF_ZONE_ID})."
            return 0
        fi
    done
    err "Zone ${BASE_DOMAIN} was not found in this Cloudflare account (or the token cannot access it)."
    return 1
}

# List all DNS records for a name -> file; echoes count.
cloudflare_fetch_records() {
    local fqdn="$1" out="$2" q
    q=$(urlencode "$fqdn")
    if ! cloudflare_api GET "/zones/${CF_ZONE_ID}/dns_records?name=${q}&per_page=100" "$out"; then
        err "Could not list DNS records for ${fqdn}: $CF_API_ERROR"
        return 1
    fi
    if [[ "$(json_get "$out" success "")" != "true" ]]; then
        CF_API_ERROR=$(cloudflare_response_error "$out")
        err "Cloudflare DNS list failed for ${fqdn}: $CF_API_ERROR"
        return 1
    fi
    json_len "$out" "result"
}

# Plan one A record. Prints human-readable action lines into CF_PLAN_LINES.
# Sets CF_PLAN_HAS_CONFLICTS=1 when non-A records must be removed.
cloudflare_plan_record() {
    local fqdn="$1" ip="$2" proxied="$3" label="$4"
    local out="${CF_HTTP_DIR}/plan-${label}.json" count i type name content pr id
    count=$(cloudflare_fetch_records "$fqdn" "$out") || return 1
    local a_count=0 a_content="" a_proxied=""
    local -a conflicts=()
    for ((i = 0; i < count; i++)); do
        type=$(json_get "$out" "result.${i}.type" "")
        content=$(json_get "$out" "result.${i}.content" "")
        pr=$(json_get "$out" "result.${i}.proxied" "")
        [[ "$type" == "A" ]] && { a_count=$((a_count + 1)); a_content="$content"; a_proxied="$pr"; }
        if [[ "$type" == "CNAME" || "$type" == "AAAA" ]]; then
            conflicts+=("${type} ${content}")
        fi
    done

    if (( ${#conflicts[@]} > 0 )); then
        CF_PLAN_HAS_CONFLICTS=1
        CF_PLAN_LINES+=("${label}: CONFLICT — remove existing ${conflicts[*]} for ${fqdn} (explicit confirmation required)")
    fi
    if (( a_count > 1 )); then
        CF_PLAN_LINES+=("${label}: CONFLICT — multiple A records exist for ${fqdn}; resolve manually before installation")
        CF_PLAN_HAS_CONFLICTS=1
        return 0
    fi
    if (( a_count == 1 )); then
        if [[ "$a_content" == "$ip" && ( "$a_proxied" == "$proxied" || "$a_proxied" == "true" && "$proxied" == "true" || "$a_proxied" == "false" && "$proxied" == "false" ) ]]; then
            CF_PLAN_LINES+=("${label}: no change — A ${fqdn} -> ${ip} (proxied=${proxied})")
        elif [[ "$a_content" == "$ip" ]]; then
            CF_PLAN_LINES+=("${label}: update proxy mode — A ${fqdn} -> ${ip}, proxied ${a_proxied} -> ${proxied}")
        else
            CF_PLAN_LINES+=("${label}: update existing A record — ${fqdn}: ${a_content} -> ${ip} (proxied=${proxied})")
        fi
    else
        CF_PLAN_LINES+=("${label}: create A record — ${fqdn} -> ${ip} (proxied=${proxied})")
    fi
    return 0
}

cloudflare_plan_all() {
    CF_PLAN_LINES=()
    CF_PLAN_HAS_CONFLICTS=0
    local panel_proxied="${CF_PROXIED_PANEL:-false}"
    validate_choice "$panel_proxied" "true|false" || die "CF_PROXIED_PANEL must be true or false" 2
    cloudflare_plan_record "$PANEL_DOMAIN" "$PUBLIC_IPV4" "$panel_proxied" "PANEL" || return 1
    cloudflare_plan_record "$NODE_DOMAIN" "$PUBLIC_IPV4" "false" "NODE" || return 1
    return 0
}

# Internal: write an A record JSON payload.
_cloudflare_write_payload() {
    local file="$1" fqdn="$2" ip="$3" proxied="$4"
    python3 - "$file" "$fqdn" "$ip" "$proxied" "${CF_TTL:-1}" <<'PY'
import json, sys
path, fqdn, ip, proxied, ttl = sys.argv[1:6]
data = {
    "type": "A",
    "name": fqdn,
    "content": ip,
    "ttl": int(ttl),
    "proxied": proxied == "true",
    "comment": "Managed by DraHost Installer",
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(data, fh)
PY
    chmod 600 "$file"
}

# cloudflare_apply_record <fqdn> <ip> <proxied> <label>
cloudflare_apply_record() {
    local fqdn="$1" ip="$2" proxied="$3" label="$4"
    local out="${CF_HTTP_DIR}/apply-${label}.json" payload="${CF_HTTP_DIR}/payload-${label}.json"
    local count i type content pr id a_count=0 a_id="" a_content="" a_proxied=""

    count=$(cloudflare_fetch_records "$fqdn" "$out") || return 1
    local -a conflict_idx=() conflict_desc=()
    for ((i = 0; i < count; i++)); do
        type=$(json_get "$out" "result.${i}.type" "")
        content=$(json_get "$out" "result.${i}.content" "")
        id=$(json_get "$out" "result.${i}.id" "")
        pr=$(json_get "$out" "result.${i}.proxied" "")
        if [[ "$type" == "A" ]]; then
            a_count=$((a_count + 1)); a_id="$id"; a_content="$content"; a_proxied="$pr"
        elif [[ "$type" == "CNAME" || "$type" == "AAAA" ]]; then
            conflict_idx+=("$id"); conflict_desc+=("${type} ${fqdn} -> ${content}")
        fi
    done

    if (( ${#conflict_idx[@]} > 0 )); then
        local desc
        for desc in "${conflict_desc[@]}"; do
            warn "Conflicting record found: ${desc}"
            if ! ask_yes_no "Delete conflicting DNS record '${desc}' so ${fqdn} can point to ${ip}? [y/N]" "no"; then
                CF_API_ERROR="conflicting DNS record left in place: ${desc}"
                return 1
            fi
            if dry_run_skip "delete Cloudflare record ${desc}"; then continue; fi
            if ! cloudflare_api DELETE "/zones/${CF_ZONE_ID}/dns_records/${conflict_idx[0]}" "${CF_HTTP_DIR}/delete-${label}.json"; then
                err "Failed to delete conflicting record: $CF_API_ERROR"
                return 1
            fi
            if [[ "$(json_get "${CF_HTTP_DIR}/delete-${label}.json" success "")" != "true" ]]; then
                CF_API_ERROR=$(cloudflare_response_error "${CF_HTTP_DIR}/delete-${label}.json")
                err "Cloudflare refused to delete conflicting record: $CF_API_ERROR"
                return 1
            fi
            conflict_idx=("${conflict_idx[@]:1}")
            conflict_desc=("${conflict_desc[@]:1}")
        done
        # Refresh after removals
        count=$(cloudflare_fetch_records "$fqdn" "$out") || return 1
        a_count=0; a_id=""; a_content=""; a_proxied=""
        for ((i = 0; i < count; i++)); do
            type=$(json_get "$out" "result.${i}.type" "")
            if [[ "$type" == "A" ]]; then
                a_count=$((a_count + 1))
                a_id=$(json_get "$out" "result.${i}.id" "")
                a_content=$(json_get "$out" "result.${i}.content" "")
                a_proxied=$(json_get "$out" "result.${i}.proxied" "")
            fi
        done
    fi

    if (( a_count > 1 )); then
        CF_API_ERROR="multiple A records exist for ${fqdn}; refusing to guess which one to modify"
        return 1
    fi

    if (( a_count == 1 )) && [[ "$a_content" == "$ip" && "$a_proxied" == "$proxied" ]]; then
        CF_LAST_RECORD_ID="$a_id"
        ok "Cloudflare: ${fqdn} already points to ${ip} (proxied=${proxied}); no change."
        return 0
    fi

    if dry_run_skip "write Cloudflare A record ${fqdn} -> ${ip} (proxied=${proxied})"; then
        CF_LAST_RECORD_ID="dry-run-record"
        return 0
    fi

    _cloudflare_write_payload "$payload" "$fqdn" "$ip" "$proxied"
    if (( a_count == 1 )); then
        if ! cloudflare_api PUT "/zones/${CF_ZONE_ID}/dns_records/${a_id}" "${CF_HTTP_DIR}/result-${label}.json" "$payload"; then
            err "Failed to update DNS record for ${fqdn}: $CF_API_ERROR"
            return 1
        fi
        local res="${CF_HTTP_DIR}/result-${label}.json"
        if [[ "$(json_get "$res" success "")" != "true" ]]; then
            CF_API_ERROR=$(cloudflare_response_error "$res")
            err "Cloudflare refused to update ${fqdn}: $CF_API_ERROR"
            return 1
        fi
        CF_LAST_RECORD_ID=$(json_get "$res" "result.id" "$a_id")
        ok "Cloudflare: updated A record ${fqdn} -> ${ip} (proxied=${proxied})."
    else
        if ! cloudflare_api POST "/zones/${CF_ZONE_ID}/dns_records" "${CF_HTTP_DIR}/result-${label}.json" "$payload"; then
            err "Failed to create DNS record for ${fqdn}: $CF_API_ERROR"
            return 1
        fi
        local res="${CF_HTTP_DIR}/result-${label}.json"
        if [[ "$(json_get "$res" success "")" != "true" ]]; then
            CF_API_ERROR=$(cloudflare_response_error "$res")
            err "Cloudflare refused to create ${fqdn}: $CF_API_ERROR"
            return 1
        fi
        CF_LAST_RECORD_ID=$(json_get "$res" "result.id" "")
        ok "Cloudflare: created A record ${fqdn} -> ${ip} (proxied=${proxied})."
    fi
    return 0
}

cloudflare_apply_all() {
    local panel_proxied="${CF_PROXIED_PANEL:-false}"
    cloudflare_apply_record "$PANEL_DOMAIN" "$PUBLIC_IPV4" "$panel_proxied" "PANEL" || return 1
    PANEL_RECORD_ID="$CF_LAST_RECORD_ID"
    config_set PANEL_RECORD_ID "$PANEL_RECORD_ID"
    cloudflare_apply_record "$NODE_DOMAIN" "$PUBLIC_IPV4" "false" "NODE" || return 1
    NODE_RECORD_ID="$CF_LAST_RECORD_ID"
    config_set NODE_RECORD_ID "$NODE_RECORD_ID"
    return 0
}

# Wait until public resolvers return the expected IPv4 for a hostname.
cloudflare_wait_dns() {
    local fqdn="$1" expected="$2"
    local timeout="${DNS_PROPAGATION_TIMEOUT:-180}" interval="${DNS_PROPAGATION_INTERVAL:-5}"
    local deadline=$(( $(date +%s) + timeout ))
    local -a resolvers=()
    read -r -a resolvers <<< "${DNS_RESOLVERS:-1.1.1.1 8.8.8.8}"
    if (( ${#resolvers[@]} == 0 )); then resolvers=("1.1.1.1"); fi

    while true; do
        local all_ok=1 resolver answers
        for resolver in "${resolvers[@]}"; do
            answers=$(dns_lookup_a "$fqdn" "$resolver" | sort -u | tr '\n' ' ')
            answers="${answers% }"
            if [[ "$answers" != "$expected" ]]; then
                all_ok=0
                log_info "DNS propagation: ${fqdn} @${resolver} -> '${answers:-<none>}' (waiting for ${expected})"
            fi
        done
        if (( all_ok )); then
            ok "DNS propagated: ${fqdn} -> ${expected}"
            return 0
        fi
        if (( $(date +%s) >= deadline )); then
            CF_API_ERROR="DNS for ${fqdn} did not propagate to ${expected} within ${timeout}s"
            return 1
        fi
        sleep "$interval"
    done
}

cloudflare_verify_dns() {
    cloudflare_wait_dns "$PANEL_DOMAIN" "$PUBLIC_IPV4" || return 1
    cloudflare_wait_dns "$NODE_DOMAIN" "$PUBLIC_IPV4" || return 1
    return 0
}
