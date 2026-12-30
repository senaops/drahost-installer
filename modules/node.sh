#!/usr/bin/env bash
# DraHost Installer - Pterodactyl location, node and allocation automation via
# the Application API, plus Wings config.yml generation through the Panel.

NODE_PAYLOAD_FILE=""
NODE_CONFIG_WRITTEN=0

node_validate_settings() {
    local mem_re='^[0-9]+$' disk_re='^[0-9]+$'

    if [[ ! "${NODE_NAME:-}" =~ ^[A-Za-z0-9_][A-Za-z0-9_.\ -]{0,99}$ ]]; then
        die "Invalid node name '${NODE_NAME:-}': use 1-100 letters, digits, spaces, dot, underscore or hyphen." 7
    fi
    if [[ -z "${LOCATION_SHORT:-}" || ${#LOCATION_SHORT} -gt 60 || ! "${LOCATION_SHORT}" =~ ^[A-Za-z0-9_-]+$ ]]; then
        die "Invalid location short code '${LOCATION_SHORT:-}': use 1-60 letters, digits, underscore or hyphen." 7
    fi
    if [[ -z "${LOCATION_LONG:-}" || ${#LOCATION_LONG} -gt 191 ]]; then
        die "Invalid location description '${LOCATION_LONG:-}': must be 1-191 characters." 7
    fi
    if [[ ! "${NODE_MEMORY_MB:-}" =~ $mem_re ]] || (( NODE_MEMORY_MB < 1 )); then
        die "Invalid node memory value '${NODE_MEMORY_MB:-}' (MiB, positive integer required)." 7
    fi
    if [[ ! "${NODE_DISK_MB:-}" =~ $disk_re ]] || (( NODE_DISK_MB < 1 )); then
        die "Invalid node disk value '${NODE_DISK_MB:-}' (MiB, positive integer required)." 7
    fi
    if [[ ! "${NODE_MEMORY_OVERALLOCATE:-0}" =~ ^-1$|^[0-9]+$ ]] || [[ ! "${NODE_DISK_OVERALLOCATE:-0}" =~ ^-1$|^[0-9]+$ ]]; then
        die "Overallocate values must be -1 (unlimited) or a non-negative integer percentage." 7
    fi
    if [[ ! "${NODE_UPLOAD_SIZE:-100}" =~ $mem_re ]] || (( NODE_UPLOAD_SIZE < 1 )); then
        die "Invalid upload size limit '${NODE_UPLOAD_SIZE:-}'." 7
    fi
    validate_port "${DAEMON_PORT:-8080}" || die "Invalid daemon port: $VALIDATE_ERROR" 7
    if [[ "${INGRESS_MODE:-direct}" == "tunnel" ]]; then
        if declare -F tunnel_daemon_port_allowed >/dev/null 2>&1 && ! tunnel_daemon_port_allowed "$DAEMON_PORT"; then
            die "Tunnel mode requires DAEMON_PORT to be a Cloudflare-supported HTTPS port (2053, 2083, 2087, 2096, 8443); '${DAEMON_PORT}' is not supported." 7
        fi
    fi
    validate_port "${WINGS_SFTP_PORT:-2022}" || die "Invalid SFTP port: $VALIDATE_ERROR" 7
    if [[ "$DAEMON_PORT" == "$WINGS_SFTP_PORT" ]]; then
        die "Daemon port and SFTP port must be different (both are ${DAEMON_PORT})." 7
    fi
    local p
    for p in 22 80 443; do
        if [[ "$DAEMON_PORT" == "$p" || "$WINGS_SFTP_PORT" == "$p" ]]; then
            die "Daemon/SFTP ports cannot use system port ${p}." 7
        fi
    done
    validate_allocation_range "${NODE_ALLOC_RANGE_START:-25565}" "${NODE_ALLOC_RANGE_END:-25614}" || {
        die "Invalid allocation range: $VALIDATE_ERROR" 7
    }
    return 0
}

# Build the node JSON payload in a file (no secrets inside).
node_build_payload() {
    local payload="$1"
    NODE_P_NAME="$NODE_NAME" NODE_P_LOCATION="$LOCATION_ID" NODE_P_FQDN="$NODE_DOMAIN" \
        NODE_P_MEM="$NODE_MEMORY_MB" NODE_P_MEM_OVER="${NODE_MEMORY_OVERALLOCATE:-0}" \
        NODE_P_DISK="$NODE_DISK_MB" NODE_P_DISK_OVER="${NODE_DISK_OVERALLOCATE:-0}" \
        NODE_P_UPLOAD="${NODE_UPLOAD_SIZE:-100}" NODE_P_LISTEN="$DAEMON_PORT" NODE_P_SFTP="$WINGS_SFTP_PORT" \
        NODE_P_BASE="$WINGS_DATA_DIR" \
        python3 - "$payload" <<'PY'
import json, os, sys
data = {
    "name": os.environ["NODE_P_NAME"],
    "description": "Managed by DraHost Installer",
    "location_id": int(os.environ["NODE_P_LOCATION"]),
    "public": True,
    "fqdn": os.environ["NODE_P_FQDN"],
    "scheme": "https",
    "behind_proxy": False,
    "maintenance_mode": False,
    "memory": int(os.environ["NODE_P_MEM"]),
    "memory_overallocate": int(os.environ["NODE_P_MEM_OVER"]),
    "disk": int(os.environ["NODE_P_DISK"]),
    "disk_overallocate": int(os.environ["NODE_P_DISK_OVER"]),
    "upload_size": int(os.environ["NODE_P_UPLOAD"]),
    "daemon_listen": int(os.environ["NODE_P_LISTEN"]),
    "daemon_sftp": int(os.environ["NODE_P_SFTP"]),
    "daemon_base": os.environ["NODE_P_BASE"],
}
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(data, fh)
PY
    chmod 600 "$payload"
}

node_ensure_location() {
    local out="${DRAHOST_TMP}/locations.json" payload="${DRAHOST_TMP}/location-create.json"
    panel_api_list_all "/api/application/locations" "$out" || {
        die "Could not list Panel locations: ${PANEL_API_ERROR}" 7
    }
    LOCATION_ID=$(python3 - "$out" "$LOCATION_SHORT" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
short = sys.argv[2]
for item in data.get("data", []):
    attrs = item.get("attributes", {})
    if attrs.get("short") == short:
        print(attrs.get("id", ""))
        break
PY
)
    if [[ -n "$LOCATION_ID" ]]; then
        config_set LOCATION_ID "$LOCATION_ID"
        ok "Location '${LOCATION_SHORT}' already exists (id ${LOCATION_ID})."
        return 0
    fi
    if dry_run_skip "create Panel location '${LOCATION_SHORT}'"; then
        LOCATION_ID="dry-run"; return 0
    fi
    LOCATION_JSON_SHORT="$LOCATION_SHORT" LOCATION_JSON_LONG="$LOCATION_LONG" python3 - "$payload" <<'PY'
import json, os, sys
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump({"short": os.environ["LOCATION_JSON_SHORT"], "long": os.environ["LOCATION_JSON_LONG"]}, fh)
PY
    chmod 600 "$payload"
    if ! panel_api_call POST "/api/application/locations" "$out" "$payload"; then
        # 422 from validation may mean it appeared concurrently; re-check once.
        if panel_api_list_all "/api/application/locations" "$out" 2>/dev/null; then
            LOCATION_ID=$(python3 - "$out" "$LOCATION_SHORT" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
for item in data.get("data", []):
    a = item.get("attributes", {})
    if a.get("short") == sys.argv[2]:
        print(a.get("id", "")); break
PY
)
            if [[ -n "$LOCATION_ID" ]]; then
                config_set LOCATION_ID "$LOCATION_ID"
                ok "Location '${LOCATION_SHORT}' exists (id ${LOCATION_ID})."
                return 0
            fi
        fi
        die "Could not create Panel location '${LOCATION_SHORT}': ${PANEL_API_ERROR}" 7
    fi
    LOCATION_ID=$(json_get "$out" attributes.id "")
    if [[ -z "$LOCATION_ID" ]]; then
        die "Panel API returned no location id after creation." 7
    fi
    config_set LOCATION_ID "$LOCATION_ID"
    ok "Created Panel location '${LOCATION_SHORT}' (id ${LOCATION_ID})."
    return 0
}

node_ensure_node() {
    local out="${DRAHOST_TMP}/nodes.json"
    local payload="${DRAHOST_TMP}/node-payload.json"
    panel_api_list_all "/api/application/nodes" "$out" || {
        die "Could not list Panel nodes: ${PANEL_API_ERROR}" 7
    }
    local match_id=""
    match_id=$(python3 - "$out" "$NODE_NAME" "$NODE_DOMAIN" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
name, fqdn = sys.argv[2], sys.argv[3].lower()
by_fqdn = by_name = None
for item in data.get("data", []):
    a = item.get("attributes", {})
    if (a.get("fqdn") or "").lower() == fqdn:
        by_fqdn = a
    if a.get("name") == name:
        by_name = a
if by_fqdn is not None and by_name is not None and by_fqdn.get("id") != by_name.get("id"):
    print("CONFLICT_NAME"); sys.exit(0)
chosen = by_fqdn or by_name
if chosen is not None:
    print(f"{chosen.get('id')}|{'fqdn' if chosen is by_fqdn else 'name'}|{(chosen.get('fqdn') or '').lower()}")
PY
)
    if [[ "$match_id" == CONFLICT_NAME* ]]; then
        die "A node named '${NODE_NAME}' and a different node with fqdn '${NODE_DOMAIN}' both exist. Resolve this conflict in the Panel before running the installer." 7
    fi
    local existing_id="" matched_by="" existing_fqdn=""
    if [[ -n "$match_id" ]]; then
        IFS='|' read -r existing_id matched_by existing_fqdn <<< "$match_id"
    fi
    if [[ -n "$existing_id" && "$matched_by" == "name" && "$existing_fqdn" != "${NODE_DOMAIN,,}" ]]; then
        die "A node named '${NODE_NAME}' already exists with a different FQDN (${existing_fqdn:-none}). Refusing to modify it; choose another NODE_NAME or resolve it in the Panel." 7
    fi

    node_build_payload "$payload" || die "Could not build node payload." 7
    if [[ -n "$existing_id" ]]; then
        NODE_ID="$existing_id"
        if dry_run_skip "update existing Panel node #${NODE_ID} to match installer configuration"; then
            config_set NODE_ID "$NODE_ID"
            return 0
        fi
        if ! panel_api_call PATCH "/api/application/nodes/${NODE_ID}" "$out" "$payload"; then
            die "Could not update Panel node #${NODE_ID}: ${PANEL_API_ERROR}" 7
        fi
        NODE_UUID=$(json_get "$out" attributes.uuid "")
        config_set NODE_ID "$NODE_ID"
        [[ -n "$NODE_UUID" ]] && config_set NODE_UUID "$NODE_UUID"
        ok "Updated existing Panel node '${NODE_NAME}' (id ${NODE_ID}) to use ${NODE_DOMAIN} over HTTPS."
        return 0
    fi

    if dry_run_skip "create Panel node '${NODE_NAME}' (${NODE_DOMAIN})"; then
        NODE_ID="dry-run"; return 0
    fi
    if ! panel_api_call POST "/api/application/nodes" "$out" "$payload"; then
        die "Could not create Panel node '${NODE_NAME}': ${PANEL_API_ERROR}" 7
    fi
    NODE_ID=$(json_get "$out" attributes.id "")
    NODE_UUID=$(json_get "$out" attributes.uuid "")
    if [[ -z "$NODE_ID" ]]; then
        die "Panel API returned no node id after creation." 7
    fi
    config_set NODE_ID "$NODE_ID"
    [[ -n "$NODE_UUID" ]] && config_set NODE_UUID "$NODE_UUID"
    ok "Created Panel node '${NODE_NAME}' (id ${NODE_ID}, fqdn ${NODE_DOMAIN}, scheme https, behind_proxy false)."
    return 0
}

node_ensure_allocations() {
    local out="${DRAHOST_TMP}/allocations.json"
    local payload="${DRAHOST_TMP}/allocations-payload.json"
    local alias="${NODE_ALLOC_ALIAS:-$NODE_DOMAIN}"
    panel_api_list_all "/api/application/nodes/${NODE_ID}/allocations" "$out" || {
        die "Could not list allocations for node #${NODE_ID}: ${PANEL_API_ERROR}" 7
    }
    python3 - "$out" "$PUBLIC_IPV4" "$alias" "$NODE_ALLOC_RANGE_START" "$NODE_ALLOC_RANGE_END" "$payload" <<'PY'
import json, sys
src, ip, alias, start, end, dst = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5]), sys.argv[6]
data = json.load(open(src, "r", encoding="utf-8"))
existing = set()
for item in data.get("data", []):
    a = item.get("attributes", {})
    if a.get("ip") == ip and a.get("port") is not None:
        existing.add(int(a["port"]))
missing = [p for p in range(start, end + 1) if p not in existing]
runs = []
i = 0
while i < len(missing):
    j = i
    while j + 1 < len(missing) and missing[j + 1] == missing[j] + 1:
        j += 1
    if j > i:
        runs.append(f"{missing[i]}-{missing[j]}")
    else:
        runs.append(str(missing[i]))
    i = j + 1
payload = {"ip": ip, "alias": alias, "ports": runs}
with open(dst, "w", encoding="utf-8") as fh:
    json.dump(payload, fh)
with open(dst + ".meta", "w", encoding="utf-8") as fh:
    json.dump({"existing": len(existing), "missing": len(missing), "runs": runs}, fh)
PY
    chmod 600 "$payload"
    local missing
    missing=$(json_get "${payload}.meta" missing "0")
    if [[ "$missing" == "0" ]]; then
        ok "All ${NODE_ALLOC_RANGE_START}-${NODE_ALLOC_RANGE_END} allocations already exist for ${PUBLIC_IPV4} (alias ${alias})."
        return 0
    fi
    if dry_run_skip "create ${missing} allocation(s) ${NODE_ALLOC_RANGE_START}-${NODE_ALLOC_RANGE_END} on ${PUBLIC_IPV4} (alias ${alias})"; then
        return 0
    fi
    if ! panel_api_call_no_content POST "/api/application/nodes/${NODE_ID}/allocations" "$payload"; then
        die "Could not create allocations for node #${NODE_ID}: ${PANEL_API_ERROR}" 7
    fi
    # Verify via API
    panel_api_list_all "/api/application/nodes/${NODE_ID}/allocations" "$out" || {
        die "Could not verify allocations for node #${NODE_ID}: ${PANEL_API_ERROR}" 7
    }
    if ! python3 - "$out" "$PUBLIC_IPV4" "$NODE_ALLOC_RANGE_START" "$NODE_ALLOC_RANGE_END" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
ip, start, end = sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
ports = {int(a.get("attributes", {}).get("port")) for a in data.get("data", [])
         if a.get("attributes", {}).get("ip") == ip}
missing = [p for p in range(start, end + 1) if p not in ports]
if missing:
    print(f"missing allocations after creation: {len(missing)} (first: {missing[0]})", file=sys.stderr)
    sys.exit(1)
print(len(ports))
PY
    then
        die "Allocations were not fully created on node #${NODE_ID}." 7
    fi
    ok "Allocated ports ${NODE_ALLOC_RANGE_START}-${NODE_ALLOC_RANGE_END} on ${PUBLIC_IPV4} (alias ${alias}, ${missing} new port(s))."
    return 0
}

node_write_config() {
    if dry_run_skip "generate ${WINGS_CONFIG_FILE} from the Panel node configuration"; then
        NODE_CONFIG_WRITTEN=1
        return 0
    fi
    mkdir -p "$(dirname "$WINGS_CONFIG_FILE")"
    chmod 700 "$(dirname "$WINGS_CONFIG_FILE")"
    local result="${DRAHOST_TMP}/node-yaml.json" rc=0
    panel_helper_call "$result" "generate Wings config.yml from Panel" node-yaml "--node-id=${NODE_ID}" "--yaml-output=${WINGS_CONFIG_FILE}" || rc=$?
    if (( rc != 0 )); then
        local msg
        msg=$(json_get "$result" error "" 2>/dev/null || true)
        die "Could not generate Wings configuration from the Panel: ${msg:-unknown error}" 7
    fi
    local ssl_enabled
    ssl_enabled=$(json_get "$result" ssl_enabled "")
    if [[ "$ssl_enabled" != "true" ]]; then
        die "Generated Wings configuration does not have api.ssl.enabled=true (node scheme must be https with behind_proxy=false)." 7
    fi
    if [[ ! -s "$WINGS_CONFIG_FILE" ]]; then
        die "Wings configuration file ${WINGS_CONFIG_FILE} was not written." 7
    fi
    chown root:root "$WINGS_CONFIG_FILE"
    chmod 600 "$WINGS_CONFIG_FILE"
    NODE_CONFIG_WRITTEN=1
    config_set NODE_CONFIG_SHA256 "$(json_get "$result" sha256 "")"
    ok "Wings configuration written to ${WINGS_CONFIG_FILE} (mode 600, SSL enabled, Panel token embedded)."
    log_info "Wings config generated for node ${NODE_ID} (${NODE_DOMAIN}); ssl_enabled=true; listen=${DAEMON_PORT}; sftp=${WINGS_SFTP_PORT}."
    return 0
}

node_verify_api() {
    local out="${DRAHOST_TMP}/node-view.json"
    if ! panel_api_call GET "/api/application/nodes/${NODE_ID}" "$out"; then
        die "Could not read back Panel node #${NODE_ID}: ${PANEL_API_ERROR}" 7
    fi
    if ! python3 - "$out" "$NODE_DOMAIN" "$DAEMON_PORT" "$WINGS_SFTP_PORT" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
a = data.get("attributes", {})
fqdn, listen, sftp = sys.argv[2].lower(), int(sys.argv[3]), int(sys.argv[4])
errors = []
if (a.get("fqdn") or "").lower() != fqdn: errors.append(f"fqdn={a.get('fqdn')} expected {fqdn}")
if a.get("scheme") != "https": errors.append(f"scheme={a.get('scheme')} expected https")
if a.get("behind_proxy") not in (False, 0): errors.append(f"behind_proxy={a.get('behind_proxy')} expected false")
if int(a.get("daemon_listen", 0)) != listen: errors.append(f"daemon_listen={a.get('daemon_listen')} expected {listen}")
if int(a.get("daemon_sftp", 0)) != sftp: errors.append(f"daemon_sftp={a.get('daemon_sftp')} expected {sftp}")
if errors:
    print("; ".join(errors), file=sys.stderr); sys.exit(1)
PY
    then
        die "Panel node #${NODE_ID} does not match the expected configuration." 7
    fi
    ok "Panel API confirms node #${NODE_ID}: fqdn=${NODE_DOMAIN}, scheme=https, behind_proxy=false, daemon=${DAEMON_PORT}, sftp=${WINGS_SFTP_PORT}."
    return 0
}

node_stage() {
    node_validate_settings || return 1
    if [[ -z "${ADMIN_USER_ID:-}" ]]; then
        ADMIN_USER_ID=$(config_get ADMIN_USER_ID)
    fi
    [[ -n "${ADMIN_USER_ID:-}" ]] || die "Panel administrator id is missing; cannot request an Application API key." 7
    panel_ensure_api_key || die "Could not obtain a Panel API key for node automation." 7
    panel_api_init || die "Could not initialise Panel API client: ${PANEL_API_ERROR}" 7

    node_ensure_location || return 1
    if dry_run_skip "create/update Panel node and allocations"; then
        NODE_ID="${NODE_ID:-dry-run}"
        NODE_CONFIG_WRITTEN=1
        return 0
    fi
    node_ensure_node || return 1
    node_ensure_allocations || return 1
    node_verify_api || return 1
    node_write_config || return 1
    config_set NODE_ID "$NODE_ID"
    config_set NODE_FQDN "$NODE_DOMAIN"
    return 0
}
