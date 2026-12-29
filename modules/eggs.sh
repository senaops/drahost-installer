#!/usr/bin/env bash
# DraHost Installer - egg resolution, validation and import.
#
# Source: https://autoresbot.com/download/egg-pterodactyl-panel
# Investigation (recorded in docs/troubleshooting.md): the download page is
# HTML whose tokenized "process-download" link has been observed redirecting
# to unrelated blog articles instead of returning an egg JSON. This module
# therefore resolves downloads defensively, validates every egg strictly, and
# fails loudly instead of guessing or importing HTML. `--egg-file=<path>` and
# `DRAHOST_EGG_URL=<url>` provide explicit overrides.

EGG_RESOLVED_FILE=""
EGG_RESOLVE_ERROR=""
EGG_STATUS=""
EGG_STAGE_INCOMPLETE=0

# Check whether a file is a Pterodactyl egg JSON (object or array of objects).
eggs_file_is_egg_json() {
    local file="$1"
    [[ -f "$file" && -s "$file" ]] || return 1
    python3 - "$file" <<'PY' >/dev/null 2>&1
import json, sys

def is_egg(obj):
    return (isinstance(obj, dict) and isinstance(obj.get("meta"), dict)
            and obj["meta"].get("version") in ("PTDL_v1", "PTDL_v2")
            and isinstance(obj.get("name"), str) and obj["name"].strip() != "")

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
if is_egg(data):
    sys.exit(0)
if isinstance(data, list) and data and all(is_egg(x) for x in data):
    sys.exit(0)
sys.exit(1)
PY
}

# Fetch a URL into a file using curl with browser-like headers and cookies.
# Sets EGG_FETCH_STATUS, EGG_FETCH_TYPE, EGG_FETCH_FINAL_URL, EGG_FETCH_ERROR.
eggs_curl_fetch() {
    local url="$1" out="$2" referer="${3:-}" cookie_jar="$4"
    local meta="${out}.meta" rc=0
    local -a args=(-sS -L --compressed --connect-timeout "${HTTP_CONNECT_TIMEOUT:-15}" --max-time "${EGG_HTTP_TIMEOUT:-45}"
        --max-redirs "${EGG_MAX_REDIRECTS:-8}" --max-filesize 5242880
        -A "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"
        -H "Accept: text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8"
        -H "Accept-Language: en-US,en;q=0.9,id;q=0.8"
        -c "$cookie_jar" -b "$cookie_jar" -o "$out" -w '%{http_code}\n%{content_type}\n%{url_effective}\n' "$url")
    if [[ -n "$referer" ]]; then
        args+=(-e "$referer")
    fi
    curl "${args[@]}" > "$meta" 2> "${out}.err" || rc=$?
    EGG_FETCH_STATUS=$(sed -n '1p' "$meta" 2>/dev/null || true)
    EGG_FETCH_TYPE=$(sed -n '2p' "$meta" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)
    EGG_FETCH_FINAL_URL=$(sed -n '3p' "$meta" 2>/dev/null || true)
    EGG_FETCH_ERROR=""
    if (( rc != 0 )); then
        EGG_FETCH_ERROR=$(head -c 300 "${out}.err" 2>/dev/null || true)
        [[ -n "$EGG_FETCH_ERROR" ]] || EGG_FETCH_ERROR="curl exited with code $rc"
        return 1
    fi
    return 0
}

# Summarize a URL for diagnostics without query strings (tokens).
eggs_safe_url() {
    python3 - "$1" <<'PY'
import sys
from urllib.parse import urlsplit, urlunsplit
p = urlsplit(sys.argv[1])
print(urlunsplit((p.scheme, p.netloc, p.path, "", "")))
PY
}

# Resolve a remote page/URL to an egg JSON file. Prints nothing; sets
# EGG_RESOLVE_ERROR on failure.
eggs_resolve_remote() {
    local url="$1" out="$2"
    EGG_RESOLVE_ERROR=""
    local page="${DRAHOST_TMP}/egg-page.html"
    local cookie_jar="${DRAHOST_TMP}/egg-cookies.txt"
    : > "$cookie_jar"
    chmod 600 "$cookie_jar"

    if dry_run_skip "download egg source from ${url}"; then
        : > "$out"
        return 0
    fi
    log_info "Resolving egg source: $url"
    if ! eggs_curl_fetch "$url" "$page" "" "$cookie_jar"; then
        EGG_RESOLVE_ERROR="Could not download ${url}: ${EGG_FETCH_ERROR}"
        return 1
    fi
    if [[ ! "$EGG_FETCH_STATUS" =~ ^2[0-9][0-9]$ ]]; then
        EGG_RESOLVE_ERROR="Egg source ${url} returned HTTP ${EGG_FETCH_STATUS}."
        return 1
    fi

    # 1) Direct JSON response
    if eggs_file_is_egg_json "$page"; then
        cp -f "$page" "$out"
        chmod 600 "$out"
        ok "Egg source returned a Pterodactyl egg JSON directly."
        return 0
    fi

    # 2) HTML/JS page: look for embedded eggs or download links
    local extract="${DRAHOST_TMP}/egg-extract.json"
    if ! python3 "${DRAHOST_ROOT_DIR}/lib/egg_extract.py" "$page" "${EGG_FETCH_FINAL_URL:-$url}" "$extract"; then
        EGG_RESOLVE_ERROR="Could not parse the download page HTML from ${url}."
        return 1
    fi
    local embedded links i candidate last_detail=""
    embedded=$(json_len "$extract" embedded 2>/dev/null || echo 0)
    if (( embedded > 0 )); then
        python3 - "$extract" "$out" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
eggs = data.get("embedded", [])
payload = eggs[0] if len(eggs) == 1 else eggs
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump(payload, fh, ensure_ascii=False, indent=2)
PY
        chmod 600 "$out"
        if eggs_file_is_egg_json "$out"; then
            ok "Found an embedded Pterodactyl egg JSON in the download page."
            return 0
        fi
    fi

    links=$(json_len "$extract" links 2>/dev/null || echo 0)
    if (( links == 0 )); then
        EGG_RESOLVE_ERROR="The download page (${url}) did not contain an egg JSON or any candidate download link (content-type: ${EGG_FETCH_TYPE:-unknown})."
        return 1
    fi

    local max_candidates="${EGG_MAX_CANDIDATES:-6}"
    local tried=0 resp_html="${DRAHOST_TMP}/egg-candidate.bin"
    for ((i = 0; i < links && tried < max_candidates; i++)); do
        candidate=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("links",[])[int(sys.argv[2])])' "$extract" "$i" 2>/dev/null || true)
        [[ -z "$candidate" ]] && continue
        tried=$((tried + 1))
        log_info "Trying egg download candidate: $(eggs_safe_url "$candidate")"
        if ! eggs_curl_fetch "$candidate" "$resp_html" "${EGG_FETCH_FINAL_URL:-$url}" "$cookie_jar"; then
            last_detail="candidate request failed: ${EGG_FETCH_ERROR}"
            continue
        fi
        if eggs_file_is_egg_json "$resp_html"; then
            cp -f "$resp_html" "$out"
            chmod 600 "$out"
            ok "Downloaded Pterodactyl egg JSON from $(eggs_safe_url "$EGG_FETCH_FINAL_URL")."
            return 0
        fi
        local final_safe
        final_safe=$(eggs_safe_url "${EGG_FETCH_FINAL_URL:-$candidate}")
        # Keep this free of single quotes: error text is persisted to config.env.
        last_detail="HTTP ${EGG_FETCH_STATUS} content-type \"${EGG_FETCH_TYPE:-unknown}\" at ${final_safe}"
        log_info "Candidate did not return egg JSON (${last_detail})"
    done

    EGG_RESOLVE_ERROR="No Pterodactyl egg JSON could be obtained from ${url}. The page exposed ${links} candidate download link(s); ${tried} were tried, none returned an egg JSON (last result: ${last_detail:-none}). The source appears to be login-gated/anti-bot or temporarily redirecting to unrelated pages. Provide a real egg JSON with --egg-file=<path> or DRAHOST_EGG_URL=<url>."
    return 1
}

eggs_validate_file() {
    local file="$1" result="${DRAHOST_TMP}/egg-validate.json" rc=0
    if (( DRAHOST_DRY_RUN )); then
        # Dry-run never imports; a stubbed resolver may produce an empty file,
        # so do not invoke the Panel-backed validator in dry-run mode.
        EGG_VALIDATE_SUMMARY='[]'
        log_info "DRY-RUN: would validate egg JSON with the Panel parser."
        return 0
    fi
    panel_helper_call "$result" "validate egg JSON" validate-egg "--file=${file}" || rc=$?
    if (( rc != 0 )); then
        EGG_VALIDATE_ERROR=$(json_get "$result" error "" 2>/dev/null || true)
        [[ -n "$EGG_VALIDATE_ERROR" ]] || EGG_VALIDATE_ERROR="egg validation failed"
        return 1
    fi
    EGG_VALIDATE_SUMMARY=$(json_get "$result" eggs "" 2>/dev/null || true)
    return 0
}

# Base64-encode the JSON list of egg names (safe for config.env, no secrets).
_eggs_encode_names() {
    local file="$1"
    python3 - "$file" "$2" <<'PY'
import base64, json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
names = [e["name"] for e in data.get("eggs", []) if e.get("status") in ("imported", "exists")]
payload = json.dumps(names, ensure_ascii=False).encode("utf-8")
open(sys.argv[2], "w", encoding="utf-8").write(base64.b64encode(payload).decode("ascii"))
PY
}

eggs_stage() {
    EGG_STAGE_INCOMPLETE=0
    if [[ "${EGG_SKIP:-0}" == "1" || "${EGG_MODE:-import}" == "skip" ]]; then
        info "Egg import skipped by configuration."
        EGG_STATUS="skipped"
        config_set EGG_STATUS "skipped"
        return 0
    fi

    local eggs_src_dir="${DRAHOST_TMP}/eggs"
    mkdir -p "$eggs_src_dir"
    chmod 700 "$eggs_src_dir"
    local resolved="${eggs_src_dir}/resolved-source.json"
    local explicit=0 source_desc="" source_url="${DRAHOST_EGG_URL:-${EGG_SOURCE_URL}}"

    if [[ -n "${EGG_FILE:-}" ]]; then
        explicit=1
        if [[ ! -f "$EGG_FILE" || ! -r "$EGG_FILE" ]]; then
            die "Egg file not found or unreadable: ${EGG_FILE}" 6
        fi
        cp -f "$EGG_FILE" "$resolved"
        chmod 600 "$resolved"
        source_desc="local file ${EGG_FILE}"
    else
        if [[ -n "${DRAHOST_EGG_URL:-}" ]]; then explicit=1; fi
        if [[ "${EGG_REQUIRED:-0}" == "1" ]]; then explicit=1; fi
        if [[ -n "${DRAHOST_EGG_URL:-}" ]]; then
            source_desc="custom URL ${DRAHOST_EGG_URL}"
        else
            source_desc="Autoresbot (${EGG_SOURCE_URL})"
        fi
        if ! eggs_resolve_remote "$source_url" "$resolved"; then
            EGG_STATUS="source-unavailable"
            if (( explicit )); then
                die "Egg import failed: ${EGG_RESOLVE_ERROR}" 6
            fi
            warn "Egg source could not be resolved: ${EGG_RESOLVE_ERROR}"
            warn "The rest of the installation will continue. The egg stage is left incomplete so '--resume' can retry it after you supply --egg-file=<path> or DRAHOST_EGG_URL=<url>."
            config_set EGG_STATUS "$EGG_STATUS"
            config_set EGG_RESOLVE_ERROR "$EGG_RESOLVE_ERROR"
            config_set EGG_SOURCE_DESC "$source_desc"
            EGG_STAGE_INCOMPLETE=1
            return 0
        fi
    fi

    # Validate before touching the Panel.
    if ! eggs_validate_file "$resolved"; then
        if (( explicit )); then
            die "Egg JSON validation failed: ${EGG_VALIDATE_ERROR:-unknown error}" 6
        fi
        EGG_STATUS="source-unavailable"
        config_set EGG_STATUS "$EGG_STATUS"
        config_set EGG_RESOLVE_ERROR "Downloaded egg JSON failed validation: ${EGG_VALIDATE_ERROR:-unknown error}"
        config_set EGG_SOURCE_DESC "$source_desc"
        EGG_STAGE_INCOMPLETE=1
        warn "Downloaded egg failed validation: ${EGG_VALIDATE_ERROR:-unknown error}"
        return 0
    fi
    local count
    count=$(json_get "${DRAHOST_TMP}/egg-validate.json" count "0")
    ok "Egg JSON validated: ${count} egg definition(s) (${EGG_VALIDATE_SUMMARY:-[]})."
    log_info "Egg validation: ${EGG_VALIDATE_SUMMARY:-}"

    if dry_run_skip "import ${count} egg(s) into nest '${EGG_NEST_NAME:-DraHost}'"; then
        EGG_STATUS="dry-run"
        return 0
    fi

    # Admin id + least-privilege API key are needed for post-import confirmation.
    if [[ -z "${ADMIN_USER_ID:-}" || ! "${ADMIN_USER_ID}" =~ ^[0-9]+$ ]]; then
        die "Panel administrator id is unknown; cannot confirm egg import through the Panel API." 6
    fi
    panel_ensure_api_key || die "Cannot create/read the Panel API key required to confirm egg import." 6

    local nest_name="${EGG_NEST_NAME:-DraHost}"
    local result="${DRAHOST_TMP}/egg-import.json"
    local rc=0
    panel_helper_call "$result" "import egg(s) into Panel nest '${nest_name}'" \
        import-egg "--file=${resolved}" "--nest=${nest_name}" "--author=${ADMIN_EMAIL}" || rc=$?
    shred_secret_file "$resolved" || true

    if [[ ! -s "$result" ]]; then
        die "Egg import failed without a result (rc=${rc})." 6
    fi
    local failed nest_id
    failed=$(json_get "$result" failed "0" 2>/dev/null || echo 1)
    nest_id=$(json_get "$result" nest.id "" 2>/dev/null || true)
    if [[ -z "$nest_id" ]]; then
        local err
        err=$(json_get "$result" error "" 2>/dev/null || true)
        die "Egg import failed: ${err:-unknown error}" 6
    fi
    if (( rc != 0 )) || [[ "$failed" != "0" ]]; then
        python3 - "$result" >&2 <<'PY' || true
import json, sys
d = json.load(open(sys.argv[1], "r", encoding="utf-8"))
for e in d.get("eggs", []):
    if e.get("status") == "failed":
        print(f"  - {e.get('name')}: {e.get('message', 'failed')}", file=sys.stderr)
PY
        die "One or more eggs failed to import (see details above)." 6
    fi

    # Confirm through the Panel Application API (never claim success without it).
    panel_api_init || die "Cannot initialise Panel API client: ${PANEL_API_ERROR}" 6
    local api_out="${DRAHOST_TMP}/eggs-api.json"
    if ! panel_api_call GET "/api/application/nests/${nest_id}/eggs?per_page=100" "$api_out"; then
        die "Could not confirm the imported egg(s) through the Panel API: ${PANEL_API_ERROR}" 6
    fi
    local confirm_msg=""
    if ! confirm_msg=$(python3 - "$result" "$api_out" <<'PY'
import json, sys
summary = json.load(open(sys.argv[1], "r", encoding="utf-8"))
api = json.load(open(sys.argv[2], "r", encoding="utf-8"))
api_names = {(e.get("attributes") or {}).get("name") for e in api.get("data", [])}
expected = [e["name"] for e in summary.get("eggs", []) if e.get("status") in ("imported", "exists")]
missing = [n for n in expected if n not in api_names]
if missing:
    print("Missing from Panel API after import: " + ", ".join(missing), file=sys.stderr)
    sys.exit(1)
print(f"confirmed {len(expected)} egg(s) via Panel API: " + ", ".join(expected))
PY
    ); then
        die "Egg import could not be confirmed through the Panel API." 6
    fi
    ok "${confirm_msg:-Egg import confirmed through the Panel API.}"

    _eggs_encode_names "$result" "${DRAHOST_TMP}/egg-names.b64"
    EGG_NAMES_B64=$(cat "${DRAHOST_TMP}/egg-names.b64")
    local imported_count exists_count
    imported_count=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(sum(1 for e in d["eggs"] if e["status"]=="imported"))' "$result")
    exists_count=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(sum(1 for e in d["eggs"] if e["status"]=="exists"))' "$result")
    local nest_created
    nest_created=$(json_get "$result" nest.created "false")

    EGG_STATUS="imported"
    config_set EGG_STATUS "$EGG_STATUS"
    config_set EGG_NEST_ID "$nest_id"
    config_set EGG_NEST_NAME "$nest_name"
    config_set EGG_NAMES_B64 "$EGG_NAMES_B64"
    config_set EGG_IMPORTED_COUNT "$((imported_count + exists_count))"
    config_set EGG_SOURCE_DESC "$source_desc"
    config_remove_key EGG_RESOLVE_ERROR 2>/dev/null || true
    if [[ "$nest_created" == "true" ]]; then
        ok "Created nest '${nest_name}' (id ${nest_id}) and imported ${imported_count} egg(s), ${exists_count} already existed."
    else
        ok "Nest '${nest_name}' (id ${nest_id}): imported ${imported_count} egg(s), ${exists_count} already existed."
    fi
    return 0
}

# Used by update.sh: resolve source with a given file/url and update existing
# eggs or import missing ones. Requires an existing Panel installation.
eggs_update() {
    local file_override="${1:-}" nest_name="${EGG_NEST_NAME:-DraHost}"
    EGG_STAGE_INCOMPLETE=0
    if [[ -n "$file_override" ]]; then
        EGG_FILE="$file_override"
    fi
    if [[ -z "${EGG_FILE:-}" && -z "${DRAHOST_EGG_URL:-}" ]]; then
        log_info "Egg update uses configured source: ${EGG_SOURCE_URL}"
    fi
    # Resolve and validate without importing
    local resolved="${DRAHOST_TMP}/egg-update-source.json" source_url="${DRAHOST_EGG_URL:-${EGG_SOURCE_URL}}"
    if [[ -n "${EGG_FILE:-}" ]]; then
        [[ -f "$EGG_FILE" && -r "$EGG_FILE" ]] || { warn "Egg file not readable: ${EGG_FILE}"; return 1; }
        cp -f "$EGG_FILE" "$resolved"
    else
        if ! eggs_resolve_remote "$source_url" "$resolved"; then
            warn "Egg update failed: ${EGG_RESOLVE_ERROR}"
            return 1
        fi
    fi
    chmod 600 "$resolved"
    if ! eggs_validate_file "$resolved"; then
        warn "Egg source validation failed: ${EGG_VALIDATE_ERROR:-unknown error}"
        shred_secret_file "$resolved"
        return 1
    fi
    panel_ensure_api_key || { warn "Cannot access Panel API key for egg update."; return 1; }
    local result="${DRAHOST_TMP}/egg-update-import.json" rc=0
    panel_helper_call "$result" "import/update eggs" import-egg "--file=${resolved}" "--nest=${nest_name}" "--author=${ADMIN_EMAIL}" || rc=$?
    if (( rc != 0 )); then
        local err
        err=$(json_get "$result" error "" 2>/dev/null || true)
        warn "Egg import step failed during update: ${err:-rc=$rc}"
        shred_secret_file "$resolved"
        return 1
    fi
    local nest_id
    nest_id=$(json_get "$result" nest.id "")
    # For each egg present in the source, compare exported egg with new definition;
    # update only when content differs, backing up the old egg first.
    local tmpdir="${DRAHOST_TMP}/egg-update"
    mkdir -p "$tmpdir"; chmod 700 "$tmpdir"
    local idx count
    count=$(json_get "$result" count "0")
    # count isn't in import result; compute from eggs array
    count=$(json_len "$result" eggs)
    local updated=0 created=0 unchanged=0 failed=0
    for ((idx = 0; idx < count; idx++)); do
        local name egg_id status
        name=$(json_get "$result" "eggs.${idx}.name" "")
        egg_id=$(json_get "$result" "eggs.${idx}.egg_id" "")
        status=$(json_get "$result" "eggs.${idx}.status" "")
        if [[ -z "$egg_id" ]]; then failed=$((failed + 1)); continue; fi
        if [[ "$status" == "imported" ]]; then created=$((created + 1)); continue; fi
        # Extract this egg from the (possibly multi-egg) source file.
        local single="${tmpdir}/single-${idx}.json" exported="${tmpdir}/exported-${idx}.json"
        local old_backup
        old_backup="${BACKUP_DIR}/eggs/egg-${egg_id}-before-update-$(date -u '+%Y%m%d-%H%M%S').json"
        if ! python3 - "$resolved" "$idx" "$name" "$single" <<'PY'
import json, sys
src, idx, name, out = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
data = json.load(open(src, "r", encoding="utf-8"))
eggs = data if isinstance(data, list) else [data]
# Prefer matching by name so ordering differences don't matter.
match = next((e for e in eggs if e.get("name") == name), None)
if match is None:
    sys.exit(1)
json.dump(match, open(out, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
PY
        then
            warn "Could not locate egg '${name}' in the source file for update comparison."
            failed=$((failed + 1)); continue
        fi
        local exp_rc=0 exp_summary="${tmpdir}/export-summary-${idx}.json"
        # --file is the exported egg JSON; --output receives the JSON summary.
        panel_helper export-egg "--egg-id=${egg_id}" "--file=${exported}" "--output=${exp_summary}" >/dev/null 2>"${exp_summary}.err" || exp_rc=$?
        if (( exp_rc != 0 )) || [[ ! -s "$exported" ]]; then
            warn "Could not export existing egg '${name}' for comparison."
            failed=$((failed + 1)); continue
        fi
        if python3 - "$single" "$exported" <<'PY'
import json, sys
def norm(path):
    d = json.load(open(path, "r", encoding="utf-8"))
    d = d[0] if isinstance(d, list) else d
    if d.get("meta", {}).get("version") == "PTDL_v1":
        imgs = d.get("images") or ([d["image"]] if d.get("image") else [])
        d["docker_images"] = {i: i for i in imgs}
    keys = ["name","author","description","features","docker_images","file_denylist","startup","config","scripts","variables"]
    out = {}
    for k in keys:
        v = d.get(k)
        if k == "features" and v is None: v = []
        if k == "file_denylist" and v is None: v = []
        out[k] = v
    return out
a = norm(sys.argv[1]); b = norm(sys.argv[2])
diff = [k for k in a if json.dumps(a[k], sort_keys=True) != json.dumps(b.get(k), sort_keys=True)]
if diff:
    print("differs in: " + ", ".join(diff))
    sys.exit(1)
sys.exit(0)
PY
        then
            unchanged=$((unchanged + 1))
            continue
        fi
        # Preserve the current egg export before updating.
        mkdir -p "$(dirname "$old_backup")"; chmod 700 "$(dirname "$old_backup")" 2>/dev/null || true
        cp -f "$exported" "$old_backup"; chmod 600 "$old_backup"
        local up_out="${tmpdir}/update-${idx}.json" up_rc=0
        panel_helper_call "$up_out" "update egg '${name}'" update-egg "--egg-id=${egg_id}" "--file=${single}" || up_rc=$?
        if (( up_rc != 0 )); then
            local umsg
            umsg=$(json_get "$up_out" error "" 2>/dev/null || true)
            warn "Failed to update egg '${name}': ${umsg:-unknown error} (previous export saved at ${old_backup})"
            failed=$((failed + 1))
        else
            updated=$((updated + 1))
            ok "Egg '${name}' updated from the egg source (old export saved in ${BACKUP_DIR}/eggs/)."
        fi
    done
    shred_secret_file "$resolved"
    # Refresh stored names/status
    _eggs_encode_names "$result" "${DRAHOST_TMP}/egg-names.b64" 2>/dev/null || true
    if [[ -s "${DRAHOST_TMP}/egg-names.b64" ]]; then
        EGG_NAMES_B64=$(cat "${DRAHOST_TMP}/egg-names.b64")
        config_set EGG_NAMES_B64 "$EGG_NAMES_B64"
    fi
    config_set EGG_STATUS "imported"
    config_set EGG_NEST_ID "$nest_id"
    config_set EGG_NEST_NAME "$nest_name"
    if (( failed > 0 )); then
        warn "Egg update summary: created=${created}, updated=${updated}, unchanged=${unchanged}, failed=${failed}."
        return 1
    fi
    ok "Egg update summary: created=${created}, updated=${updated}, unchanged=${unchanged}, failed=${failed}."
    return 0
}
