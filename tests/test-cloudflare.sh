#!/usr/bin/env bash
# DraHost Installer - Cloudflare module tests against the local mock API.
# Simulated tests: no request leaves 127.0.0.1 and no real Cloudflare token is used.
set -u
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
source "${DIR}/lib.sh"
test_init "cloudflare"
load_installer_libs

CF_TEST_TOKEN="cf-token-test-0123456789abcdef"
CF_TEST_IP="203.0.113.10"

# cf_mock_setup <token> <records_json> [extra_cf_json] [zones_json]
cf_mock_setup() {
    make_sandbox
    local out="${TEST_TMP}/cf-mock-${RANDOM}.json"
    MOCK_CF_TOKEN="$1" MOCK_RECORDS_JSON="$2" MOCK_CF_EXTRA_JSON="${3:-}" MOCK_ZONES_JSON="${4:-}" \
        python3 - "$out" <<'PY'
import json, os, sys
zones_raw = os.environ.get("MOCK_ZONES_JSON") or '[{"id":"zone-svk","name":"svk.my.id","status":"active"}]'
extra_raw = os.environ.get("MOCK_CF_EXTRA_JSON") or ""
cf = {
    "token": os.environ["MOCK_CF_TOKEN"],
    "zones": json.loads(zones_raw),
    "records": json.loads(os.environ.get("MOCK_RECORDS_JSON") or "[]"),
}
if extra_raw:
    cf.update(json.loads(extra_raw))
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump({"cloudflare": cf}, fh)
PY
    start_mock_server "$out" cf || return 1
    CF_API_BASE="$MOCK_URL"
    CF_TOKEN=""
    CF_ZONE_ID=""; CF_ZONE_NAME=""; CF_LAST_RECORD_ID=""; CF_PLAN_LINES=(); CF_PLAN_HAS_CONFLICTS=0
    CF_API_ERROR=""
    PANEL_DOMAIN="cp.svk.my.id"; NODE_DOMAIN="node01.svk.my.id"; PUBLIC_IPV4="$CF_TEST_IP"
    CF_PROXIED_PANEL="false"; CF_TTL="1"
    DRAHOST_DRY_RUN=0; DRAHOST_NONINTERACTIVE=0; DRAHOST_YES=0
    export CF_API_TOKEN="$CF_TEST_TOKEN"
    cloudflare_init
}

# Evaluate python expressions against the mock's Cloudflare records.
cf_get() {
    python3 - "$MOCK_DIR/state.json" "$@" <<'PY'
import json, sys
records = json.load(open(sys.argv[1], "r", encoding="utf-8"))["cloudflare"]["records"]
print("|".join(str(eval(expr, {"records": records, "len": len, "sum": sum})) for expr in sys.argv[2:]))
PY
}

cf_prepare_verified() {
    cloudflare_validate_token >/dev/null 2>&1 || return 1
    cloudflare_find_zone >/dev/null 2>&1 || return 1
}

plan_lines_contain() { # <needle>
    local line
    for line in "${CF_PLAN_LINES[@]}"; do
        [[ "$line" == *"$1"* ]] && return 0
    done
    return 1
}

t_init_secret_hygiene() {
    cf_mock_setup "$CF_TEST_TOKEN" '[]'
    assert_eq "$CF_TEST_TOKEN" "$CF_TOKEN" "CF_TOKEN picked up from CF_API_TOKEN"
    assert_file_exists "$CF_CURL_CFG" "curl config created"
    assert_file_mode "$CF_CURL_CFG" "600" "curl config mode"
    assert_file_mode "$CF_HTTP_DIR" "700" "cloudflare http dir mode"
    assert_contains "$(cat "$CF_CURL_CFG")" "Authorization: Bearer ${CF_TEST_TOKEN}" "credential file carries bearer token"
    local found=0 s
    for s in "${DRAHOST_SECRETS[@]:-}"; do [[ "$s" == "$CF_TEST_TOKEN" ]] && found=1; done
    assert_eq "1" "$found" "token registered as secret"
    assert_true "validate" cloudflare_validate_token
    assert_true "find zone" cloudflare_find_zone
    assert_eq "zone-svk" "$CF_ZONE_ID" "zone id"
    assert_eq "svk.my.id" "$CF_ZONE_NAME" "zone name"
    # Secrets must not leak into config, log or the mock request log.
    assert_file_exists "$DRAHOST_CONFIG_FILE" "config written"
    assert_file_mode "$DRAHOST_CONFIG_FILE" "600" "config mode 600"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "CF_ZONE_ID=zone-svk" "zone id persisted"
    assert_not_contains "$(cat "$DRAHOST_CONFIG_FILE")" "$CF_TEST_TOKEN" "token not in config.env"
    log_info "Authorization header debug: Bearer ${CF_TEST_TOKEN}"
    assert_not_contains "$(cat "$DRAHOST_LOG_FILE")" "$CF_TEST_TOKEN" "token not in installer log"
    assert_not_contains "$(cat "${MOCK_DIR}/requests.jsonl")" "$CF_TEST_TOKEN" "token not in mock request log"
    assert_contains "$(cat "${MOCK_DIR}/requests.jsonl")" '"auth_present": true' "requests were authenticated"
    assert_not_contains "$(redact_string "Authorization: Bearer ${CF_TEST_TOKEN}")" "$CF_TEST_TOKEN" "redact_string strips bearer token"
    # Malformed credentials are refused before a curl config is written.
    local bad="${TEST_TMP}/bad-curl.cfg"
    assert_cmd_fails "newline in token refused" http_curl_config "$bad" $'abc\ndef'
    assert_file_absent "$bad" "no config written for malformed token"
    assert_cmd_fails "quote in token refused" http_curl_config "$bad" 'abc"def'
    assert_cmd_fails "backslash in token refused" http_curl_config "$bad" 'abc\def'
}

t_token_rejected_401() {
    make_sandbox
    local out="${TEST_TMP}/cf-401.json"
    cat > "$out" <<'EOF'
{"cloudflare": {"token": "cf-token-test-0123456789abcdef", "zones": []}}
EOF
    start_mock_server "$out" cf
    CF_API_BASE="$MOCK_URL"; CF_TOKEN=""; CF_ZONE_ID=""
    export CF_API_TOKEN="cf-token-WRONG-0123456789abcdef"
    cloudflare_init
    assert_cmd_fails "wrong token rejected" cloudflare_validate_token
    assert_contains "$CMD_OUT" "401" "mentions HTTP 401"
    assert_contains "$CMD_OUT" "rejected" "explains rejection"
    assert_not_contains "$(cat "$DRAHOST_LOG_FILE")" "cf-token-WRONG-0123456789abcdef" "wrong token not logged"
    unset CF_API_TOKEN
}

t_token_inactive() {
    cf_mock_setup "$CF_TEST_TOKEN" '[]' '{"token_status": "disabled"}'
    assert_cmd_fails "disabled token rejected" cloudflare_validate_token
    assert_contains "$CMD_OUT" "not active" "mentions inactive token"
}

t_transport_failure() {
    make_sandbox
    CF_API_BASE="http://127.0.0.1:1"
    CF_TOKEN=""
    HTTP_CONNECT_TIMEOUT=2; HTTP_TIMEOUT=4
    export CF_API_TOKEN="$CF_TEST_TOKEN"
    cloudflare_init
    assert_cmd_fails "unreachable API fails cleanly" cloudflare_validate_token
    assert_contains "$CMD_OUT" "Cannot reach Cloudflare API" "transport error surfaced"
    unset CF_API_TOKEN
}

t_zone_missing_and_forbidden() {
    cf_mock_setup "$CF_TEST_TOKEN" '[]' '' '[{"id":"zone-other","name":"example.com","status":"active"}]'
    assert_true "token valid" cloudflare_validate_token
    assert_cmd_fails "missing zone fails" cloudflare_find_zone
    assert_contains "$CMD_OUT" "was not found" "explains missing zone"

    cf_mock_setup "$CF_TEST_TOKEN" '[]' '{"forbidden_paths": ["^/zones$"]}'
    assert_true "token valid" cloudflare_validate_token
    assert_cmd_fails "403 zone lookup fails" cloudflare_find_zone
    assert_contains "$CMD_OUT" "403" "mentions 403"
    assert_contains "$CMD_OUT" "Zone:Read" "mentions required permission"
}

t_plan_and_idempotent_create() {
    cf_mock_setup "$CF_TEST_TOKEN" '[]'
    cf_prepare_verified || _fail "prepare verified failed"
    cloudflare_plan_all || _fail "plan_all failed"
    assert_eq "2" "${#CF_PLAN_LINES[@]}" "two DNS plan lines"
    assert_contains "${CF_PLAN_LINES[0]}" "create A record" "panel create planned"
    assert_contains "${CF_PLAN_LINES[0]}" "cp.svk.my.id -> ${CF_TEST_IP}" "panel target"
    assert_contains "${CF_PLAN_LINES[1]}" "create A record" "node create planned"
    assert_contains "${CF_PLAN_LINES[1]}" "proxied=false" "node DNS-only"
    assert_eq "0" "$CF_PLAN_HAS_CONFLICTS" "no conflicts"

    cloudflare_apply_all || _fail "apply_all failed: $CF_API_ERROR"
    assert_eq "2" "$(mock_count_requests POST '/dns_records$')" "two POSTs"
    assert_eq "0" "$(mock_count_requests PUT '/dns_records/')" "no PUTs"
    assert_eq "rec-1" "$PANEL_RECORD_ID" "panel record id"
    assert_eq "rec-2" "$NODE_RECORD_ID" "node record id"
    assert_eq "rec-1|rec-2|A|A" "$(cf_get 'records[0]["id"]' 'records[1]["id"]' 'records[0]["type"]' 'records[1]["type"]')" "records created with A type"
    assert_eq "cp.svk.my.id|node01.svk.my.id" "$(cf_get 'records[0]["name"]' 'records[1]["name"]')" "record names"
    assert_eq "203.0.113.10|203.0.113.10" "$(cf_get 'records[0]["content"]' 'records[1]["content"]')" "record contents"
    assert_eq "False|False" "$(cf_get 'records[0]["proxied"]' 'records[1]["proxied"]')" "both DNS-only"
    assert_eq "1|1" "$(cf_get 'records[0]["ttl"]' 'records[1]["ttl"]')" "ttl auto (1)"
    # POST payloads carry JSON booleans (not strings) and the configured fields.
    assert_eq "2|0|0|0|0" "$(python3 - "${MOCK_DIR}/requests.jsonl" <<'PY'
import json, sys
posts = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
posts = [p for p in posts if p["method"] == "POST" and p["path"].endswith("/dns_records")]
bad_type = sum(1 for p in posts if not isinstance(p["body"].get("proxied"), bool))
bad_proxied = sum(1 for p in posts if p["body"].get("proxied") is not False)
bad_ttl = sum(1 for p in posts if p["body"].get("ttl") != 1)
bad_profile = sum(1 for p in posts if p["auth_scheme"] != "Bearer")
print(f"{len(posts)}|{bad_type}|{bad_proxied}|{bad_ttl}|{bad_profile}")
PY
)" "POST payload booleans and auth"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "PANEL_RECORD_ID=rec-1" "panel record persisted"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "NODE_RECORD_ID=rec-2" "node record persisted"

    # Second run is a no-op: no more POST/PUT and ids are unchanged.
    cloudflare_plan_all || _fail "second plan failed"
    assert_contains "${CF_PLAN_LINES[0]}" "no change" "panel unchanged"
    assert_contains "${CF_PLAN_LINES[1]}" "no change" "node unchanged"
    cloudflare_apply_all || _fail "second apply failed"
    assert_eq "2" "$(mock_count_requests POST '/dns_records$')" "still two POSTs"
    assert_eq "0" "$(mock_count_requests PUT '/dns_records/')" "still no PUTs"
    assert_eq "rec-1" "$PANEL_RECORD_ID" "panel id unchanged"
    assert_eq "rec-2" "$NODE_RECORD_ID" "node id unchanged"
    assert_eq "2" "$(cf_get 'len(records)')" "still two records"
}

t_update_existing_and_proxy_mode() {
    cf_mock_setup "$CF_TEST_TOKEN" '[
      {"id":"rec-old-panel","type":"A","name":"cp.svk.my.id","content":"198.51.100.1","proxied":true,"ttl":1},
      {"id":"rec-old-node","type":"A","name":"node01.svk.my.id","content":"203.0.113.10","proxied":false,"ttl":1}
    ]'
    cf_prepare_verified || _fail "prepare verified failed"
    cloudflare_plan_all || _fail "plan_all failed"
    assert_contains "${CF_PLAN_LINES[0]}" "update existing A record" "panel update planned"
    assert_contains "${CF_PLAN_LINES[0]}" "198.51.100.1 -> 203.0.113.10" "old -> new IP shown"
    assert_contains "${CF_PLAN_LINES[0]}" "proxied=false" "target proxy mode shown"
    assert_contains "${CF_PLAN_LINES[1]}" "no change" "node unchanged"
    assert_eq "0" "$CF_PLAN_HAS_CONFLICTS" "no conflicts"

    cloudflare_apply_all || _fail "apply_all failed: $CF_API_ERROR"
    assert_eq "0" "$(mock_count_requests POST '/dns_records$')" "no POST when updating"
    assert_eq "1" "$(mock_count_requests PUT '/dns_records/rec-old-panel$')" "PUT on panel record"
    assert_eq "0" "$(mock_count_requests PUT '/dns_records/rec-old-node$')" "node untouched"
    assert_eq "rec-old-panel" "$PANEL_RECORD_ID" "record id preserved"
    assert_eq "203.0.113.10|False" "$(cf_get 'records[0]["content"]' 'records[0]["proxied"]')" "panel updated"
    assert_eq "2" "$(cf_get 'len(records)')" "no duplicate records"

    # Panel proxy mode can be enabled explicitly; node stays DNS-only.
    CF_PROXIED_PANEL="true"
    cloudflare_plan_all || _fail "plan with proxy failed"
    assert_contains "${CF_PLAN_LINES[0]}" "update proxy mode" "proxy mode change planned"
    assert_contains "${CF_PLAN_LINES[1]}" "no change" "node still DNS-only"
    cloudflare_apply_all || _fail "apply with proxy failed: $CF_API_ERROR"
    assert_eq "True|False" "$(cf_get 'records[0]["proxied"]' 'records[1]["proxied"]')" "panel proxied, node direct"
    assert_eq "rec-old-panel|rec-old-node" "$(cf_get 'records[0]["id"]' 'records[1]["id"]')" "ids preserved"
}

t_conflicts_require_explicit_confirmation() {
    cf_mock_setup "$CF_TEST_TOKEN" '[
      {"id":"rec-cname","type":"CNAME","name":"cp.svk.my.id","content":"old.example.com","proxied":false,"ttl":1},
      {"id":"rec-aaaa","type":"AAAA","name":"node01.svk.my.id","content":"2001:db8::5","proxied":false,"ttl":1}
    ]'
    cf_prepare_verified || _fail "prepare verified failed"
    cloudflare_plan_all || _fail "plan_all failed"
    assert_eq "1" "$CF_PLAN_HAS_CONFLICTS" "plan flags conflicts"
    assert_true "panel CNAME conflict shown" plan_lines_contain "CONFLICT"
    assert_true "CNAME detail shown" plan_lines_contain "CNAME old.example.com"
    assert_true "node AAAA conflict shown" plan_lines_contain "AAAA 2001:db8::5"

    # Non-interactive: abort, delete nothing.
    DRAHOST_NONINTERACTIVE=1
    assert_cmd_fails "noninteractive conflict aborts" cloudflare_apply_all
    assert_eq "0" "$(mock_count_requests DELETE '/dns_records/')" "nothing deleted noninteractively"
    assert_eq "0" "$(mock_count_requests POST '/dns_records$')" "no records created"
    assert_eq "2" "$(cf_get 'len(records)')" "conflicting records intact"

    # --yes must NOT auto-approve destructive conflict handling.
    DRAHOST_YES=1
    assert_cmd_fails "--yes does not auto-approve conflict deletion" cloudflare_apply_all
    assert_eq "0" "$(mock_count_requests DELETE '/dns_records/')" "nothing deleted with --yes alone"
    assert_not_contains "$(cat "$DRAHOST_CONFIG_FILE" 2>/dev/null || true)" "PANEL_RECORD_ID=" "panel record id not persisted on abort"
    DRAHOST_NONINTERACTIVE=0; DRAHOST_YES=0

    # Interactive decline: returns failure, deletes nothing, creates nothing.
    local rc=0 out
    out=$(printf 'n\n' | ( cloudflare_apply_record "cp.svk.my.id" "$CF_TEST_IP" false "PANEL" ) 2>&1) || rc=$?
    assert_ne "0" "$rc" "declined conflict fails"
    assert_contains "$out" "Conflicting record found" "conflict reported"
    assert_eq "0" "$(mock_count_requests DELETE '/dns_records/')" "declined: no DELETE"
    assert_eq "0" "$(mock_count_requests POST '/dns_records$')" "declined: no POST"
    assert_eq "1" "$(cf_get 'sum(1 for r in records if r["type"]=="CNAME")')" "CNAME still present"

    # Interactive acceptance: one "y" per conflict, CNAME and AAAA removed then A created.
    out=$(printf 'y\ny\n' | ( cloudflare_apply_all ) 2>&1) || _fail "interactive conflict apply failed: $out"
    assert_eq "2" "$(mock_count_requests DELETE '/dns_records/')" "two conflicts deleted after approval"
    assert_eq "2" "$(mock_count_requests POST '/dns_records$')" "two A records created"
    assert_eq "2" "$(cf_get 'sum(1 for r in records if r["type"]=="A")')" "only A records remain"
    assert_eq "0" "$(cf_get 'sum(1 for r in records if r["type"] in ("CNAME","AAAA"))')" "conflicting types gone"
    assert_eq "cp.svk.my.id|node01.svk.my.id" "$(cf_get 'records[0]["name"]' 'records[1]["name"]')" "A records for both hosts"
    assert_eq "False|False" "$(cf_get 'records[0]["proxied"]' 'records[1]["proxied"]')" "created A records DNS-only"
}

t_multiple_a_refused() {
    cf_mock_setup "$CF_TEST_TOKEN" '[
      {"id":"rec-a1","type":"A","name":"cp.svk.my.id","content":"198.51.100.1","proxied":false,"ttl":1},
      {"id":"rec-a2","type":"A","name":"cp.svk.my.id","content":"198.51.100.2","proxied":false,"ttl":1}
    ]'
    cf_prepare_verified || _fail "prepare verified failed"
    cloudflare_plan_all || _fail "plan should succeed and flag conflict"
    assert_eq "1" "$CF_PLAN_HAS_CONFLICTS" "multiple A flagged"
    assert_true "plan mentions multiple A" plan_lines_contain "multiple A records"
    assert_false "apply refuses multiple A" cloudflare_apply_all
    assert_contains "$CF_API_ERROR" "multiple A records" "error mentions multiple A"
    assert_eq "0" "$(mock_count_requests PUT '/dns_records/')" "no PUT"
    assert_eq "0" "$(mock_count_requests DELETE '/dns_records/')" "no DELETE"
    assert_eq "0" "$(mock_count_requests POST '/dns_records$')" "no POST"
    assert_eq "2" "$(cf_get 'len(records)')" "records untouched"
    assert_not_contains "$(cat "$DRAHOST_CONFIG_FILE" 2>/dev/null || true)" "PANEL_RECORD_ID=" "id not persisted"
}

t_dry_run_makes_no_writes() {
    cf_mock_setup "$CF_TEST_TOKEN" '[]'
    cf_prepare_verified || _fail "prepare verified failed"
    DRAHOST_DRY_RUN=1
    local out="${TEST_TMP}/dry-run.out"
    { cloudflare_apply_all; } > "$out" 2>&1 || _fail "dry-run apply failed: $(cat "$out")"
    assert_contains "$(cat "$out")" "DRY-RUN" "dry-run notice"
    assert_eq "dry-run-record" "$PANEL_RECORD_ID" "dry-run panel id placeholder"
    assert_eq "dry-run-record" "$NODE_RECORD_ID" "dry-run node id placeholder"
    assert_eq "0" "$(mock_count_requests POST '/dns_records$')" "no POST in dry-run"
    assert_eq "0" "$(mock_count_requests PUT '/dns_records/')" "no PUT in dry-run"
    assert_eq "0" "$(mock_count_requests DELETE '/dns_records/')" "no DELETE in dry-run"
    assert_eq "0" "$(cf_get 'len(records)')" "remote state unchanged"
    assert_not_contains "$(cat "$DRAHOST_CONFIG_FILE" 2>/dev/null || true)" "PANEL_RECORD_ID=" "dry-run does not persist record ids"
    DRAHOST_DRY_RUN=0
}

t_tunnel_cname_convert_and_idempotent() {
    local tunnel_id="11111111-2222-3333-4444-555555555555"
    local target="${tunnel_id}.cfargotunnel.com"
    cf_mock_setup "$CF_TEST_TOKEN" '[
      {"id":"rec-a-panel","type":"A","name":"cp.svk.my.id","content":"203.0.113.10","proxied":false,"ttl":1},
      {"id":"rec-a-node","type":"A","name":"node01.svk.my.id","content":"203.0.113.10","proxied":false,"ttl":1}
    ]'
    INGRESS_MODE="tunnel"
    CF_TUNNEL_ID="$tunnel_id"
    cf_prepare_verified || _fail "prepare verified failed"
    cloudflare_plan_all || _fail "tunnel plan failed: $CF_API_ERROR"
    assert_eq "2" "${#CF_PLAN_LINES[@]}" "two tunnel DNS plan lines"
    assert_contains "${CF_PLAN_LINES[0]}" "convert A record to CNAME" "panel A -> CNAME planned"
    assert_contains "${CF_PLAN_LINES[0]}" "$target" "panel tunnel target shown"
    assert_contains "${CF_PLAN_LINES[1]}" "convert A record to CNAME" "node A -> CNAME planned"
    assert_eq "0" "$CF_PLAN_HAS_CONFLICTS" "A -> CNAME conversion is not a conflict"

    cloudflare_apply_all || _fail "tunnel apply failed: $CF_API_ERROR"
    assert_eq "0" "$(mock_count_requests PUT '/dns_records/')" "type change does not use PUT"
    assert_eq "2" "$(mock_count_requests DELETE '/dns_records/')" "old A records deleted (type change via replace)"
    assert_eq "2" "$(mock_count_requests POST '/dns_records$')" "proxied CNAME records created"
    assert_eq "CNAME|CNAME" "$(cf_get 'records[0]["type"]' 'records[1]["type"]')" "records converted to CNAME"
    assert_eq "${target}|${target}" "$(cf_get 'records[0]["content"]' 'records[1]["content"]')" "tunnel CNAME targets"
    assert_eq "True|True" "$(cf_get 'records[0]["proxied"]' 'records[1]["proxied"]')" "tunnel CNAMEs proxied"
    assert_eq "2|0|0|2" "$(python3 - "${MOCK_DIR}/requests.jsonl" <<'PY'
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
posts = [r for r in reqs if r["method"] == "POST" and r["path"].endswith("/dns_records")]
deletes = [r for r in reqs if r["method"] == "DELETE" and "/dns_records/" in r["path"]]
not_cname = sum(1 for r in posts if r["body"].get("type") != "CNAME")
not_bool = sum(1 for r in posts if not isinstance(r["body"].get("proxied"), bool))
not_true = sum(1 for r in posts if r["body"].get("proxied") is not True)
print(f"{len(posts)}|{not_cname}|{not_bool + not_true}|{len(deletes)}")
PY
)" "POST payloads are proxied CNAMEs and A deletes preceded them"

    # Second run is a no-op.
    cloudflare_plan_all || _fail "second tunnel plan failed"
    assert_contains "${CF_PLAN_LINES[0]}" "no change" "panel CNAME unchanged"
    assert_contains "${CF_PLAN_LINES[1]}" "no change" "node CNAME unchanged"
    cloudflare_apply_all || _fail "second tunnel apply failed"
    assert_eq "0" "$(mock_count_requests PUT '/dns_records/')" "no PUT on second run"
    assert_eq "2" "$(mock_count_requests DELETE '/dns_records/')" "no further DELETE on second run"
    assert_eq "2" "$(mock_count_requests POST '/dns_records$')" "no further POST on second run"
}

t_tunnel_cname_create_and_conflicts() {
    local tunnel_id="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    local target="${tunnel_id}.cfargotunnel.com"
    cf_mock_setup "$CF_TEST_TOKEN" '[
      {"id":"rec-other","type":"CNAME","name":"cp.svk.my.id","content":"old.example.com","proxied":true,"ttl":1},
      {"id":"rec-aaaa","type":"AAAA","name":"node01.svk.my.id","content":"2001:db8::5","proxied":false,"ttl":1}
    ]'
    INGRESS_MODE="tunnel"
    CF_TUNNEL_ID="$tunnel_id"
    cf_prepare_verified || _fail "prepare verified failed"
    cloudflare_plan_all || _fail "tunnel plan failed"
    assert_eq "1" "$CF_PLAN_HAS_CONFLICTS" "unrelated CNAME/AAAA flagged"
    assert_true "unrelated CNAME shown" plan_lines_contain "replace existing CNAME"
    assert_true "AAAA shown" plan_lines_contain "AAAA 2001:db8::5"

    DRAHOST_NONINTERACTIVE=1
    assert_cmd_fails "noninteractive tunnel conflicts abort" cloudflare_apply_all
    assert_eq "0" "$(mock_count_requests DELETE '/dns_records/')" "nothing deleted noninteractively"
    assert_eq "0" "$(mock_count_requests POST '/dns_records$')" "nothing created noninteractively"
    DRAHOST_NONINTERACTIVE=0

    local out
    out=$(printf 'y\ny\n' | ( cloudflare_apply_all ) 2>&1) || _fail "interactive tunnel apply failed: $out"
    assert_eq "2" "$(mock_count_requests DELETE '/dns_records/')" "conflicts deleted after approval"
    assert_eq "2" "$(mock_count_requests POST '/dns_records$')" "CNAME records created"
    assert_eq "0" "$(mock_count_requests PUT '/dns_records/')" "no PUT expected"
    assert_eq "CNAME|CNAME|True|True" "$(cf_get 'records[0]["type"]' 'records[1]["type"]' 'records[0]["proxied"]' 'records[1]["proxied"]')" "proxied CNAMEs stored"
    assert_eq "${target}|${target}" "$(cf_get 'records[0]["content"]' 'records[1]["content"]')" "created CNAMEs point to tunnel"

    # An existing tunnel CNAME for a different tunnel id is updated via PUT.
    cf_mock_setup "$CF_TEST_TOKEN" '[
      {"id":"rec-old-tunnel","type":"CNAME","name":"cp.svk.my.id","content":"00000000-0000-0000-0000-000000000000.cfargotunnel.com","proxied":false,"ttl":1}
    ]'
    INGRESS_MODE="tunnel"
    CF_TUNNEL_ID="$tunnel_id"
    cf_prepare_verified || _fail "prepare verified failed"
    cloudflare_plan_all || _fail "tunnel update plan failed"
    assert_eq "0" "$CF_PLAN_HAS_CONFLICTS" "old tunnel CNAME not a conflict"
    assert_true "old tunnel CNAME updated" plan_lines_contain "update existing CNAME"
    cloudflare_apply_all || _fail "tunnel update apply failed"
    assert_eq "0" "$(mock_count_requests DELETE '/dns_records/')" "no deletion needed"
    assert_eq "1" "$(mock_count_requests PUT '/dns_records/rec-old-tunnel$')" "PUT on old tunnel CNAME"
    assert_eq "${target}|True" "$(cf_get 'records[0]["content"]' 'records[0]["proxied"]')" "CNAME retargeted to selected tunnel"
}

t_cname_payload_writer() {
    make_sandbox
    local file="${TEST_TMP}/cname-payload.json"
    _cloudflare_cname_payload "$file" "cp.svk.my.id" "tunnel.cfargotunnel.com" "true"
    assert_file_mode "$file" "600" "CNAME payload mode 600"
    assert_eq "CNAME|cp.svk.my.id|tunnel.cfargotunnel.com|True|1|True" "$(python3 - "$file" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print("|".join(str(d[k]) for k in ("type", "name", "content", "proxied", "ttl")) + "|" + str(isinstance(d["proxied"], bool)))
PY
)" "CNAME payload fields"
}

t_payload_writer() {
    make_sandbox
    local file="${TEST_TMP}/payload.json"
    _cloudflare_write_payload "$file" "cp.svk.my.id" "$CF_TEST_IP" "false"
    assert_file_mode "$file" "600" "payload mode 600"
    assert_eq "A|cp.svk.my.id|203.0.113.10|False|1|True" "$(python3 - "$file" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print("|".join(str(d[k]) for k in ("type", "name", "content", "proxied", "ttl")) + "|" + str(isinstance(d["proxied"], bool)))
PY
)" "payload fields and boolean proxied"
    _cloudflare_write_payload "$file" "node01.svk.my.id" "$CF_TEST_IP" "true"
    assert_eq "True" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["proxied"])' "$file")" "proxied=true serialized as boolean"
}

run_test "cloudflare init, token validation, secret hygiene" t_init_secret_hygiene
run_test "Cloudflare API token rejected (401)" t_token_rejected_401
run_test "Cloudflare API token inactive" t_token_inactive
run_test "Cloudflare API transport failure" t_transport_failure
run_test "Cloudflare zone missing / lacking Zone:Read" t_zone_missing_and_forbidden
run_test "DNS plan + idempotent creation of A records (DNS-only)" t_plan_and_idempotent_create
run_test "update existing A record and explicit panel proxy mode" t_update_existing_and_proxy_mode
run_test "CNAME/AAAA conflicts require explicit confirmation" t_conflicts_require_explicit_confirmation
run_test "multiple A records are refused without changes" t_multiple_a_refused
run_test "dry-run performs no DNS writes" t_dry_run_makes_no_writes
run_test "tunnel CNAME conversion from A records is idempotent" t_tunnel_cname_convert_and_idempotent
run_test "tunnel CNAME creation, conflicts and retargeting" t_tunnel_cname_create_and_conflicts
run_test "CNAME record payload writer" t_cname_payload_writer
run_test "A record payload writer" t_payload_writer

test_summary "test-cloudflare.sh"
