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

# cloudflare_tunnel_target - the CNAME target for the configured tunnel id.
cloudflare_tunnel_target() {
    [[ -n "${CF_TUNNEL_ID:-}" ]] || return 1
    printf '%s.cfargotunnel.com' "$CF_TUNNEL_ID"
}

# Plan one proxied CNAME record for Cloudflare Tunnel mode.
# Prints human-readable action lines into CF_PLAN_LINES.
cloudflare_plan_cname_record() {
    local fqdn="$1" target="$2" label="$3"
    local out="${CF_HTTP_DIR}/plan-${label}.json" count i type content pr id
    count=$(cloudflare_fetch_records "$fqdn" "$out") || return 1
    local -a cnames=() cname_proxied=() a_contents=() conflicts=()
    for ((i = 0; i < count; i++)); do
        type=$(json_get "$out" "result.${i}.type" "")
        content=$(json_get "$out" "result.${i}.content" "")
        pr=$(json_get "$out" "result.${i}.proxied" "")
        id=$(json_get "$out" "result.${i}.id" "")
        case "$type" in
            CNAME)
                cnames+=("$content")
                cname_proxied+=("$pr")
                ;;
            A)
                a_contents+=("$content")
                ;;
            AAAA)
                conflicts+=("AAAA ${content}")
                ;;
            *)
                : ;;
        esac
        : "$id"
    done

    if (( ${#conflicts[@]} > 0 )); then
        CF_PLAN_HAS_CONFLICTS=1
        CF_PLAN_LINES+=("${label}: CONFLICT — remove existing ${conflicts[*]} for ${fqdn} (explicit confirmation required)")
    fi
    if (( ${#cnames[@]} > 1 )); then
        CF_PLAN_HAS_CONFLICTS=1
        CF_PLAN_LINES+=("${label}: CONFLICT — multiple CNAME records exist for ${fqdn}; resolve manually before installation")
        return 0
    fi
    if (( ${#a_contents[@]} > 1 )); then
        CF_PLAN_HAS_CONFLICTS=1
        CF_PLAN_LINES+=("${label}: CONFLICT — multiple A records exist for ${fqdn}; resolve manually before installation")
        return 0
    fi
    if (( ${#cnames[@]} == 1 && ${#a_contents[@]} > 0 )); then
        CF_PLAN_HAS_CONFLICTS=1
        CF_PLAN_LINES+=("${label}: CONFLICT — both CNAME and A records exist for ${fqdn}; resolve manually before installation")
        return 0
    fi

    if (( ${#cnames[@]} == 1 )); then
        local c_content="${cnames[0]}" c_pr="${cname_proxied[0]}"
        if [[ "${c_content,,}" == "${target,,}" ]]; then
            if [[ "$c_pr" == "true" ]]; then
                CF_PLAN_LINES+=("${label}: no change — CNAME ${fqdn} -> ${target} (proxied=true)")
            else
                CF_PLAN_LINES+=("${label}: update proxy mode — CNAME ${fqdn} -> ${target}, proxied ${c_pr:-false} -> true")
            fi
        elif [[ "${c_content,,}" == *.cfargotunnel.com ]]; then
            CF_PLAN_LINES+=("${label}: update existing CNAME — ${fqdn}: ${c_content} -> ${target} (proxied=true)")
        else
            CF_PLAN_HAS_CONFLICTS=1
            CF_PLAN_LINES+=("${label}: CONFLICT — replace existing CNAME ${fqdn} -> ${c_content} with tunnel target ${target} (explicit confirmation required)")
        fi
    elif (( ${#a_contents[@]} == 1 )); then
        CF_PLAN_LINES+=("${label}: convert A record to CNAME — ${fqdn}: ${a_contents[0]} -> ${target} (delete old A, create proxied CNAME)")
    elif (( ${#conflicts[@]} == 0 )); then
        CF_PLAN_LINES+=("${label}: create CNAME record — ${fqdn} -> ${target} (proxied=true)")
    fi
    return 0
}

cloudflare_plan_all() {
    CF_PLAN_LINES=()
    CF_PLAN_HAS_CONFLICTS=0
    local mode="${INGRESS_MODE:-direct}" target
    validate_choice "$mode" "direct|tunnel" || die "INGRESS_MODE must be direct or tunnel" 2
    if [[ "$mode" == "tunnel" ]]; then
        if ! target=$(cloudflare_tunnel_target); then
            CF_API_ERROR="CF_TUNNEL_ID is not set; provide CF_TUNNEL_TOKEN for tunnel mode"
            return 1
        fi
        cloudflare_plan_cname_record "$PANEL_DOMAIN" "$target" "PANEL" || return 1
        cloudflare_plan_cname_record "$NODE_DOMAIN" "$target" "NODE" || return 1
        return 0
    fi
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

# Internal: write a CNAME record JSON payload.
_cloudflare_cname_payload() {
    local file="$1" fqdn="$2" target="$3" proxied="${4:-true}"
    python3 - "$file" "$fqdn" "$target" "$proxied" "${CF_TTL:-1}" <<'PY'
import json, sys
path, fqdn, target, proxied, ttl = sys.argv[1:6]
data = {
    "type": "CNAME",
    "name": fqdn,
    "content": target,
    "ttl": int(ttl),
    "proxied": proxied == "true",
    "comment": "Managed by DraHost Installer (Cloudflare Tunnel)",
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(data, fh)
PY
    chmod 600 "$file"
}

# cloudflare_apply_cname_record <fqdn> <target> <label>
cloudflare_apply_cname_record() {
    local fqdn="$1" target="$2" label="$3"
    local out="${CF_HTTP_DIR}/apply-${label}.json" payload="${CF_HTTP_DIR}/payload-${label}.json"
    local count i type content pr id
    local cname_count=0 cname_id="" cname_content="" cname_proxied=""
    local a_count=0 a_id="" a_content="" a_proxied=""

    count=$(cloudflare_fetch_records "$fqdn" "$out") || return 1
    local -a del_ids=() del_desc=()
    for ((i = 0; i < count; i++)); do
        type=$(json_get "$out" "result.${i}.type" "")
        content=$(json_get "$out" "result.${i}.content" "")
        pr=$(json_get "$out" "result.${i}.proxied" "")
        id=$(json_get "$out" "result.${i}.id" "")
        case "$type" in
            CNAME)
                cname_count=$((cname_count + 1)); cname_id="$id"; cname_content="$content"; cname_proxied="$pr"
                ;;
            A)
                a_count=$((a_count + 1)); a_id="$id"; a_content="$content"; a_proxied="$pr"
                ;;
            AAAA)
                del_ids+=("$id"); del_desc+=("AAAA ${fqdn} -> ${content}")
                ;;
            *)
                : ;;
        esac
        : "$a_proxied"
    done
    if (( cname_count > 1 )); then
        CF_API_ERROR="multiple CNAME records exist for ${fqdn}; refusing to guess which one to modify"
        return 1
    fi
    if (( cname_count == 1 && a_count > 0 )); then
        CF_API_ERROR="both CNAME and A records exist for ${fqdn}; resolve this conflict manually"
        return 1
    fi
    if (( a_count > 1 )); then
        CF_API_ERROR="multiple A records exist for ${fqdn}; refusing to guess which one to modify"
        return 1
    fi
    if (( cname_count == 1 )) && [[ "${cname_content,,}" != "${target,,}" && "${cname_content,,}" != *.cfargotunnel.com ]]; then
        # Existing CNAME points somewhere unrelated; require explicit approval
        # before replacing it, same policy as direct-mode conflicts.
        del_ids+=("$cname_id")
        del_desc+=("CNAME ${fqdn} -> ${cname_content}")
    fi

    if (( ${#del_ids[@]} > 0 )); then
        local idx desc
        for ((idx = 0; idx < ${#del_ids[@]}; idx++)); do
            desc="${del_desc[$idx]}"
            warn "Conflicting record found: ${desc}"
            if ! ask_yes_no "Delete conflicting DNS record '${desc}' so ${fqdn} can point to ${target}? [y/N]" "no"; then
                CF_API_ERROR="conflicting DNS record left in place: ${desc}"
                return 1
            fi
            if dry_run_skip "delete Cloudflare record ${desc}"; then
                continue
            fi
            if ! cloudflare_api DELETE "/zones/${CF_ZONE_ID}/dns_records/${del_ids[$idx]}" "${CF_HTTP_DIR}/delete-${label}.json"; then
                err "Failed to delete conflicting record: $CF_API_ERROR"
                return 1
            fi
            if [[ "$(json_get "${CF_HTTP_DIR}/delete-${label}.json" success "")" != "true" ]]; then
                CF_API_ERROR=$(cloudflare_response_error "${CF_HTTP_DIR}/delete-${label}.json")
                err "Cloudflare refused to delete conflicting record: $CF_API_ERROR"
                return 1
            fi
        done
        count=$(cloudflare_fetch_records "$fqdn" "$out") || return 1
        cname_count=0; cname_id=""; cname_content=""; cname_proxied=""
        a_count=0; a_id=""; a_content=""
        for ((i = 0; i < count; i++)); do
            type=$(json_get "$out" "result.${i}.type" "")
            content=$(json_get "$out" "result.${i}.content" "")
            pr=$(json_get "$out" "result.${i}.proxied" "")
            id=$(json_get "$out" "result.${i}.id" "")
            if [[ "$type" == "CNAME" ]]; then
                cname_count=$((cname_count + 1)); cname_id="$id"; cname_content="$content"; cname_proxied="$pr"
            elif [[ "$type" == "A" ]]; then
                a_count=$((a_count + 1)); a_id="$id"; a_content="$content"
            fi
        done
    fi

    if (( cname_count > 1 )); then
        CF_API_ERROR="multiple CNAME records exist for ${fqdn}; refusing to guess which one to modify"
        return 1
    fi
    if (( cname_count == 1 && a_count > 0 )); then
        CF_API_ERROR="both CNAME and A records exist for ${fqdn}; resolve this conflict manually"
        return 1
    fi
    if (( a_count > 1 )); then
        CF_API_ERROR="multiple A records exist for ${fqdn}; refusing to guess which one to modify"
        return 1
    fi

    if (( cname_count == 1 )) && [[ "${cname_content,,}" == "${target,,}" && "$cname_proxied" == "true" ]]; then
        CF_LAST_RECORD_ID="$cname_id"
        ok "Cloudflare: ${fqdn} already points to ${target} (proxied=true); no change."
        return 0
    fi

    if (( cname_count == 1 )); then
        if dry_run_skip "update Cloudflare CNAME record ${fqdn} -> ${target} (proxied=true)"; then
            CF_LAST_RECORD_ID="dry-run-record"
            return 0
        fi
        _cloudflare_cname_payload "$payload" "$fqdn" "$target" "true"
        if ! cloudflare_api PUT "/zones/${CF_ZONE_ID}/dns_records/${cname_id}" "${CF_HTTP_DIR}/result-${label}.json" "$payload"; then
            err "Failed to update DNS record for ${fqdn}: $CF_API_ERROR"
            return 1
        fi
        local res="${CF_HTTP_DIR}/result-${label}.json"
        if [[ "$(json_get "$res" success "")" != "true" ]]; then
            CF_API_ERROR=$(cloudflare_response_error "$res")
            err "Cloudflare refused to update ${fqdn}: $CF_API_ERROR"
            return 1
        fi
        CF_LAST_RECORD_ID=$(json_get "$res" "result.id" "$cname_id")
        ok "Cloudflare: updated CNAME record ${fqdn} -> ${target} (proxied=true)."
        return 0
    fi

    if (( a_count == 1 )); then
        # Cloudflare removed in-place DNS record type changes from the API on
        # 2026-06-30: an A record cannot be PUT-updated into a CNAME. Replace
        # it by deleting the A record and creating the proxied CNAME.
        if dry_run_skip "convert Cloudflare A record ${fqdn} (${a_content}) to CNAME ${target} (delete old A, create proxied CNAME)"; then
            CF_LAST_RECORD_ID="dry-run-record"
            return 0
        fi
        _cloudflare_cname_payload "$payload" "$fqdn" "$target" "true"
        local del_file="${CF_HTTP_DIR}/delete-a-${label}.json"
        if ! cloudflare_api DELETE "/zones/${CF_ZONE_ID}/dns_records/${a_id}" "$del_file"; then
            err "Failed to remove A record for ${fqdn} before creating CNAME: $CF_API_ERROR"
            return 1
        fi
        if [[ "$(json_get "$del_file" success "")" != "true" ]]; then
            CF_API_ERROR=$(cloudflare_response_error "$del_file")
            err "Cloudflare refused to remove A record for ${fqdn}: $CF_API_ERROR"
            return 1
        fi
        local res="${CF_HTTP_DIR}/result-${label}.json"
        if ! cloudflare_api POST "/zones/${CF_ZONE_ID}/dns_records" "$res" "$payload"; then
            err "Removed A record for ${fqdn} but failed to create CNAME ${target}: $CF_API_ERROR. Re-run with --resume to create it."
            return 1
        fi
        if [[ "$(json_get "$res" success "")" != "true" ]]; then
            CF_API_ERROR=$(cloudflare_response_error "$res")
            err "Removed A record for ${fqdn} but Cloudflare refused to create CNAME ${target}: $CF_API_ERROR. Re-run with --resume to retry."
            return 1
        fi
        CF_LAST_RECORD_ID=$(json_get "$res" "result.id" "")
        ok "Cloudflare: replaced A record ${fqdn} (${a_content}) with CNAME -> ${target} (proxied=true)."
        return 0
    fi

    if dry_run_skip "write Cloudflare CNAME record ${fqdn} -> ${target} (proxied=true)"; then
        CF_LAST_RECORD_ID="dry-run-record"
        return 0
    fi
    _cloudflare_cname_payload "$payload" "$fqdn" "$target" "true"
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
    ok "Cloudflare: created CNAME record ${fqdn} -> ${target} (proxied=true)."
    return 0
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
    local mode="${INGRESS_MODE:-direct}" target
    if [[ "$mode" == "tunnel" ]]; then
        if ! target=$(cloudflare_tunnel_target); then
            CF_API_ERROR="CF_TUNNEL_ID is not set; provide CF_TUNNEL_TOKEN for tunnel mode"
            return 1
        fi
        cloudflare_apply_cname_record "$PANEL_DOMAIN" "$target" "PANEL" || return 1
        PANEL_RECORD_ID="$CF_LAST_RECORD_ID"
        config_set PANEL_RECORD_ID "$PANEL_RECORD_ID"
        cloudflare_apply_cname_record "$NODE_DOMAIN" "$target" "NODE" || return 1
        NODE_RECORD_ID="$CF_LAST_RECORD_ID"
        config_set NODE_RECORD_ID "$NODE_RECORD_ID"
        return 0
    fi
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

# cloudflare_ipv4_is_edge <ip> - true when the IPv4 address is inside one of
# Cloudflare's published edge ranges (CF_EDGE_IPV4_CIDRS).
cloudflare_ipv4_is_edge() {
    local ip="$1" cidr net bits o1 o2 o3 o4 n1 n2 n3 n4 ipnum netnum mask
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    o1="${BASH_REMATCH[1]}"; o2="${BASH_REMATCH[2]}"; o3="${BASH_REMATCH[3]}"; o4="${BASH_REMATCH[4]}"
    (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 )) || return 1
    ipnum=$(( (10#$o1 << 24) | (10#$o2 << 16) | (10#$o3 << 8) | 10#$o4 ))
    local -a cidrs
    read -r -a cidrs <<< "${CF_EDGE_IPV4_CIDRS:-}"
    for cidr in "${cidrs[@]}"; do
        net="${cidr%/*}"; bits="${cidr#*/}"
        [[ "$cidr" == */* && "$bits" =~ ^[0-9]{1,2}$ ]] || continue
        (( 10#$bits <= 32 )) || continue
        [[ "$net" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || continue
        n1="${BASH_REMATCH[1]}"; n2="${BASH_REMATCH[2]}"; n3="${BASH_REMATCH[3]}"; n4="${BASH_REMATCH[4]}"
        netnum=$(( (10#$n1 << 24) | (10#$n2 << 16) | (10#$n3 << 8) | 10#$n4 ))
        if (( 10#$bits == 0 )); then
            mask=0
        else
            mask=$(( (0xFFFFFFFF << (32 - 10#$bits)) & 0xFFFFFFFF ))
        fi
        if (( (ipnum & mask) == (netnum & mask) )); then
            return 0
        fi
    done
    return 1
}

# cloudflare_answers_are_edge <space-separated IPv4 answers> - true when the
# list is non-empty and every address is a Cloudflare edge IP.
cloudflare_answers_are_edge() {
    local answers="$1" ip seen=0
    for ip in $answers; do
        seen=1
        cloudflare_ipv4_is_edge "$ip" || return 1
    done
    (( seen == 1 ))
}

# cloudflare_host_resolves_to_edge <fqdn> [resolver] - public A answers exist
# and all are Cloudflare edge IPs (proxied CNAMEs are flattened by Cloudflare,
# so public resolvers return A records rather than the CNAME target).
cloudflare_host_resolves_to_edge() {
    local fqdn="$1" resolver="${2:-}" answers
    answers=$(dns_lookup_a "$fqdn" "$resolver" 2>/dev/null | sort -u | tr '\n' ' ')
    cloudflare_answers_are_edge "${answers% }"
}

# Wait until public resolvers return Cloudflare edge IPs for the hostname.
# Proxied CNAMEs are flattened, so a CNAME lookup cannot be used publicly.
cloudflare_wait_dns_edge() {
    local fqdn="$1"
    local timeout="${TUNNEL_DNS_PROPAGATION_TIMEOUT:-420}" interval="${DNS_PROPAGATION_INTERVAL:-5}"
    local deadline=$(( $(date +%s) + timeout ))
    local -a resolvers=()
    read -r -a resolvers <<< "${DNS_RESOLVERS:-1.1.1.1 8.8.8.8}"
    if (( ${#resolvers[@]} == 0 )); then resolvers=("1.1.1.1"); fi

    while true; do
        local all_ok=1 resolver answers
        for resolver in "${resolvers[@]}"; do
            answers=$(dns_lookup_a "$fqdn" "$resolver" 2>/dev/null | sort -u | tr '\n' ' ')
            answers="${answers% }"
            if [[ -n "$answers" ]] && cloudflare_answers_are_edge "$answers"; then
                continue
            fi
            all_ok=0
            log_info "DNS propagation: ${fqdn} A @${resolver} -> '${answers:-<none>}' (waiting for Cloudflare edge IPs; proxied CNAME -> ${CF_TUNNEL_ID}.cfargotunnel.com)"
        done
        if (( all_ok )); then
            ok "DNS propagated: ${fqdn} resolves to Cloudflare edge IPs (proxied CNAME -> ${CF_TUNNEL_ID}.cfargotunnel.com)"
            return 0
        fi
        if (( $(date +%s) >= deadline )); then
            CF_API_ERROR="DNS for ${fqdn} did not resolve to Cloudflare edge IPs within ${timeout}s (proxied CNAME -> ${CF_TUNNEL_ID}.cfargotunnel.com). Resolvers may still cache an older DNS-only A record until its TTL expires (up to 300s); wait a few minutes and run --resume."
            return 1
        fi
        sleep "$interval"
    done
}

cloudflare_verify_dns() {
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
        if ! cloudflare_tunnel_target >/dev/null; then
            CF_API_ERROR="CF_TUNNEL_ID is not set; cannot verify Cloudflare Tunnel DNS"
            return 1
        fi
        cloudflare_wait_dns_edge "$PANEL_DOMAIN" || return 1
        cloudflare_wait_dns_edge "$NODE_DOMAIN" || return 1
        return 0
    fi
    cloudflare_wait_dns "$PANEL_DOMAIN" "$PUBLIC_IPV4" || return 1
    cloudflare_wait_dns "$NODE_DOMAIN" "$PUBLIC_IPV4" || return 1
    return 0
}
