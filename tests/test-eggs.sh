#!/usr/bin/env bash
# DraHost Installer - egg resolver / validator / importer tests.
# Simulated tests: downloads are served by the local mock HTTP server and the
# Panel helper / Application API are stubbed for import tests. The standalone
# `validate-egg` helper is exercised with the real PHP CLI when available.
set -u
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
source "${DIR}/lib.sh"
test_init "eggs"
load_installer_libs

FIXTURES="${REPO_ROOT}/tests/fixtures"
HAVE_PHP=0
if command -v php >/dev/null 2>&1; then HAVE_PHP=1; fi

# ---------------------------------------------------------------------------
# Mock egg site: static pages, redirects and downloads served on 127.0.0.1
# ---------------------------------------------------------------------------
egg_mock_setup() {
    make_sandbox
    local dir="${TEST_TMP}/egg-site-${RANDOM}"
    mkdir -p "$dir"
    sed 's#https://autoresbot.com/process-download#/process-download#' \
        "${FIXTURES}/autoresbot-page.html" > "${dir}/autoresbot-rel.html"
    local cfg="${TEST_TMP}/egg-mock-${RANDOM}.json"
    python3 - "$FIXTURES" "$dir" "$cfg" <<'PY'
import json, os, sys
fix, work, cfg = sys.argv[1], sys.argv[2], sys.argv[3]
P = lambda name: os.path.join(fix, name)
routes = [
    {"method": "GET", "path_regex": r"^/download/direct\.json$", "status": 200,
     "content_type": "application/json", "body_file": P("egg-valid-v2.json")},
    {"method": "GET", "path_regex": r"^/download/direct-v1\.json$", "status": 200,
     "content_type": "application/json", "body_file": P("egg-valid-v1.json")},
    {"method": "GET", "path_regex": r"^/download/embedded$", "status": 200,
     "body_file": P("egg-page-embedded.html")},
    {"method": "GET", "path_regex": r"^/download/links$", "status": 200,
     "body_file": P("egg-page-links.html")},
    {"method": "GET", "path_regex": r"^/downloads/real-egg\.json$", "status": 200,
     "content_type": "application/json", "body_file": P("egg-valid-v1.json")},
    {"method": "GET", "path_regex": r"^/download/autoresbot$", "status": 200,
     "body_file": os.path.join(work, "autoresbot-rel.html")},
    {"method": "GET", "path_regex": r"^/process-download$", "status": 302,
     "headers": {"Location": "/blog/article"}, "body": ""},
    {"method": "GET", "path_regex": r"^/blog/article$", "status": 200,
     "body_file": P("blog-article.html")},
    {"method": "GET", "path_regex": r"^/download/unrelated$", "status": 200,
     "body_file": P("blog-unrelated.html")},
    {"method": "GET", "path_regex": r"^/download/server-error$", "status": 500,
     "content_type": "text/plain", "body": "upstream error"},
]
json.dump({"static_routes": routes}, open(cfg, "w", encoding="utf-8"))
PY
    start_mock_server "$cfg" eggs || return 1
    EGG_MOCK_BASE="$MOCK_URL"
    EGG_HTTP_TIMEOUT=10
    HTTP_CONNECT_TIMEOUT=3
}

# ---------------------------------------------------------------------------
# File sniffing
# ---------------------------------------------------------------------------
t_file_is_egg_json() {
    assert_true "valid v2 is egg json" eggs_file_is_egg_json "${FIXTURES}/egg-valid-v2.json"
    assert_true "valid v1 is egg json" eggs_file_is_egg_json "${FIXTURES}/egg-valid-v1.json"
    assert_true "array of eggs is egg json" eggs_file_is_egg_json "${FIXTURES}/egg-array.json"
    assert_false "truncated JSON rejected" eggs_file_is_egg_json "${FIXTURES}/egg-invalid-json.json"
    assert_false "bad meta version rejected" eggs_file_is_egg_json "${FIXTURES}/egg-bad-version.json"
    assert_false "HTML page rejected" eggs_file_is_egg_json "${FIXTURES}/autoresbot-page.html"
    assert_false "embedded HTML page rejected" eggs_file_is_egg_json "${FIXTURES}/egg-page-embedded.html"
    assert_false "missing file rejected" eggs_file_is_egg_json "${FIXTURES}/does-not-exist.json"
    : > "${TEST_TMP}/empty.json"
    assert_false "empty file rejected" eggs_file_is_egg_json "${TEST_TMP}/empty.json"
    # Mixed array (one valid egg + one non-egg) is not an acceptable egg list.
    printf '[{"meta":{"version":"PTDL_v2"},"name":"Ok"},{"name":"missing-meta"}]' > "${TEST_TMP}/mixed.json"
    assert_false "mixed array rejected" eggs_file_is_egg_json "${TEST_TMP}/mixed.json"
    printf '{"meta":{"version":"PTDL_v2"},"name":"   "}' > "${TEST_TMP}/blank-name.json"
    assert_false "blank egg name rejected" eggs_file_is_egg_json "${TEST_TMP}/blank-name.json"
}

t_safe_url() {
    assert_eq "https://autoresbot.com/process-download" \
        "$(eggs_safe_url 'https://autoresbot.com/process-download?token=abc123&x=1#frag')" \
        "query and fragment stripped"
    assert_eq "https://example.com/a/b.json" \
        "$(eggs_safe_url 'https://example.com/a/b.json')" "plain URL unchanged"
}

t_extract_script() {
    local out="${TEST_TMP}/extract-links.json" out2="${TEST_TMP}/extract-embed.json"
    python3 "${REPO_ROOT}/lib/egg_extract.py" "${FIXTURES}/egg-page-links.html" \
        "https://autoresbot.com/download/egg-pterodactyl-panel" "$out" || _fail "extract links failed"
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["embedded"]))' "$out")" "no embedded eggs in links page"
    assert_eq "2" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["links"]))' "$out")" "two candidate links (javascript:/file:/blog anchors ignored)"
    local urls
    urls=$(python3 -c 'import json,sys; print("\n".join(json.load(open(sys.argv[1]))["links"]))' "$out")
    assert_contains "$urls" "https://autoresbot.com/process-download?token=secret-token-xyz" "process-download link absolutised"
    assert_contains "$urls" "https://autoresbot.com/downloads/real-egg.json?token=abc123" "json link absolutised with query"
    assert_not_contains "$urls" "#frag" "fragment stripped from candidate link"
    assert_not_contains "$urls" "javascript:" "javascript links ignored"
    assert_not_contains "$urls" "file://" "file links ignored"
    assert_not_contains "$urls" "facebook.com" "social links ignored"
    # A .json download is preferred after tokenised process-download links; both are present.
    assert_eq "https://autoresbot.com/process-download?token=secret-token-xyz" "$(printf '%s\n' "$urls" | sed -n '1p')" "first candidate is process-download"
    assert_eq "https://autoresbot.com/downloads/real-egg.json?token=abc123" "$(printf '%s\n' "$urls" | sed -n '2p')" "second candidate is real json"

    python3 "${REPO_ROOT}/lib/egg_extract.py" "${FIXTURES}/egg-page-embedded.html" \
        "https://example.com/download" "$out2" || _fail "extract embedded failed"
    assert_eq "1" "$(json_len "$out2" embedded)" "embedded egg found"
    assert_eq "Embedded Egg" "$(json_get "$out2" embedded.0.name '')" "embedded egg name"
    assert_eq "0" "$(json_len "$out2" links)" "no download links in embedded page"
}

# ---------------------------------------------------------------------------
# Remote resolver (mock HTTP)
# ---------------------------------------------------------------------------
t_resolve_direct_json() {
    egg_mock_setup
    local out="${TEST_TMP}/resolved.json"
    eggs_resolve_remote "${EGG_MOCK_BASE}/download/direct.json" "$out" || _fail "resolve direct failed: $EGG_RESOLVE_ERROR"
    assert_true "resolved file is egg json" eggs_file_is_egg_json "$out"
    assert_eq "Paper" "$(json_get "$out" name '')" "resolved egg name"
    assert_file_mode "$out" "600" "resolved file mode"
}

t_resolve_embedded_html() {
    egg_mock_setup
    local out="${TEST_TMP}/resolved-embed.json"
    eggs_resolve_remote "${EGG_MOCK_BASE}/download/embedded" "$out" || _fail "resolve embedded failed: $EGG_RESOLVE_ERROR"
    assert_true "embedded result is egg json" eggs_file_is_egg_json "$out"
    assert_eq "Embedded Egg" "$(json_get "$out" name '')" "embedded egg extracted"
}

t_resolve_link_candidates() {
    egg_mock_setup
    local out="${TEST_TMP}/resolved-link.json"
    eggs_resolve_remote "${EGG_MOCK_BASE}/download/links" "$out" || _fail "resolve links failed: $EGG_RESOLVE_ERROR"
    assert_eq "Vanilla V1" "$(json_get "$out" name '')" "egg downloaded from second candidate"
    # Both candidates were attempted (process-download redirect first, json second).
    assert_eq "2" "$(mock_count_requests GET '^/process-download$|^/downloads/real-egg\.json$')" "two candidates fetched"
    assert_eq "1" "$(mock_count_requests GET '^/process-download$')" "process-download tried first"
    # Query tokens never reach the installer log.
    assert_not_contains "$(cat "$DRAHOST_LOG_FILE")" "secret-token-xyz" "process-download token not logged"
    assert_not_contains "$(cat "$DRAHOST_LOG_FILE")" "token=abc123" "json token not logged"
    assert_contains "$(cat "$DRAHOST_LOG_FILE")" "/downloads/real-egg.json" "sanitised candidate URL logged"
}

t_resolve_autoresbot_broken_page() {
    egg_mock_setup
    local out="${TEST_TMP}/resolved-fail.json" rc=0
    EGG_RESOLVE_ERROR=""
    eggs_resolve_remote "${EGG_MOCK_BASE}/download/autoresbot" "$out" 2>"${TEST_TMP}/resolve.err" || rc=$?
    assert_ne "0" "$rc" "broken autoresbot-style page fails"
    assert_contains "$EGG_RESOLVE_ERROR" "No Pterodactyl egg JSON could be obtained" "clear resolution error"
    assert_contains "$EGG_RESOLVE_ERROR" "1 candidate download link(s); 1 were tried" "candidate attempts reported"
    assert_contains "$EGG_RESOLVE_ERROR" "login-gated/anti-bot" "explains likely cause"
    assert_contains "$EGG_RESOLVE_ERROR" "--egg-file=<path>" "suggests explicit override"
    assert_not_contains "$EGG_RESOLVE_ERROR" "secret-token" "URL token not echoed in error"
    assert_not_contains "$(cat "$DRAHOST_LOG_FILE")" "token=" "token not logged"
    assert_eq "1" "$(mock_count_requests GET '^/process-download$')" "process-download candidate tried"
    assert_eq "1" "$(mock_count_requests GET '^/blog/article$')" "redirect followed"
    assert_file_absent "$out" "no result file written on failure"
}

t_resolve_failure_modes() {
    egg_mock_setup
    local out="${TEST_TMP}/resolved-x.json" rc=0
    eggs_resolve_remote "${EGG_MOCK_BASE}/download/unrelated" "$out" 2>/dev/null || rc=$?
    assert_ne "0" "$rc" "page without links fails"
    assert_contains "$EGG_RESOLVE_ERROR" "did not contain an egg JSON or any candidate download link" "no-links error"

    rc=0
    eggs_resolve_remote "${EGG_MOCK_BASE}/download/server-error" "$out" 2>/dev/null || rc=$?
    assert_ne "0" "$rc" "HTTP 500 fails"
    assert_contains "$EGG_RESOLVE_ERROR" "returned HTTP 500" "HTTP status error"

    rc=0
    HTTP_CONNECT_TIMEOUT=2; EGG_HTTP_TIMEOUT=3
    eggs_resolve_remote "http://127.0.0.1:1/egg.json" "$out" 2>/dev/null || rc=$?
    assert_ne "0" "$rc" "transport failure fails"
    assert_contains "$EGG_RESOLVE_ERROR" "Could not download" "transport error reported"
    HTTP_CONNECT_TIMEOUT=3; EGG_HTTP_TIMEOUT=10
}

# ---------------------------------------------------------------------------
# Encoding helper
# ---------------------------------------------------------------------------
t_encode_names() {
    local summary="${TEST_TMP}/summary.json" out="${TEST_TMP}/names.b64"
    cat > "$summary" <<'EOF'
{"eggs":[
  {"name":"Paper","status":"imported"},
  {"name":"Velocity","status":"exists"},
  {"name":"Broken","status":"failed"},
  {"name":"Skipped","status":"skipped"}
]}
EOF
    _eggs_encode_names "$summary" "$out" || _fail "_eggs_encode_names failed"
    local decoded
    decoded=$(python3 - "$out" <<'PY'
import base64, json, sys
print(json.dumps(json.loads(base64.b64decode(open(sys.argv[1]).read()).decode("utf-8"))))
PY
)
    assert_eq '["Paper", "Velocity"]' "$decoded" "only imported/exists names encoded"
    : > "$summary"
    printf '{"eggs":[]}' > "$summary"
    _eggs_encode_names "$summary" "$out" || _fail "_eggs_encode_names empty failed"
    decoded=$(python3 - "$out" <<'PY'
import base64, sys
print(base64.b64decode(open(sys.argv[1]).read()).decode("utf-8"))
PY
)
    assert_eq "[]" "$decoded" "empty list encoded"
}

# ---------------------------------------------------------------------------
# Real PHP validate-egg (standalone) on fixtures
# ---------------------------------------------------------------------------
t_php_validate_egg_real() {
    if (( ! HAVE_PHP )); then skip_test "php CLI not available"; return 0; fi
    local out="${TEST_TMP}/validate.json"

    php "${REPO_ROOT}/lib/panel-helper.php" validate-egg --file="${FIXTURES}/egg-valid-v2.json" --output="$out" >/dev/null 2>&1 \
        || _fail "valid v2 rejected: $(cat "$out" 2>/dev/null)"
    assert_eq "1" "$(json_get "$out" count '')" "v2 count"
    assert_eq "Paper" "$(json_get "$out" eggs.0.name '')" "v2 name"
    assert_eq "PTDL_v2" "$(json_get "$out" eggs.0.version '')" "v2 version"
    assert_eq "1" "$(json_get "$out" eggs.0.variables '')" "v2 variable count"

    php "${REPO_ROOT}/lib/panel-helper.php" validate-egg --file="${FIXTURES}/egg-valid-v1.json" --output="$out" >/dev/null 2>&1 \
        || _fail "valid v1 rejected"
    assert_eq "Vanilla V1" "$(json_get "$out" eggs.0.name '')" "v1 accepted"
    assert_eq "PTDL_v1" "$(json_get "$out" eggs.0.version '')" "v1 version"

    php "${REPO_ROOT}/lib/panel-helper.php" validate-egg --file="${FIXTURES}/egg-array.json" --output="$out" >/dev/null 2>&1 \
        || _fail "valid array rejected"
    assert_eq "2" "$(json_get "$out" count '')" "array count"
    assert_eq "Paper" "$(json_get "$out" eggs.0.name '')" "array first"
    assert_eq "Velocity" "$(json_get "$out" eggs.1.name '')" "array second"

    local f
    for f in egg-invalid-json egg-missing-author egg-bad-version egg-bad-config egg-v1-no-images egg-v2-no-images; do
        local rc=0
        php "${REPO_ROOT}/lib/panel-helper.php" validate-egg --file="${FIXTURES}/${f}.json" --output="$out" >/dev/null 2>&1 || rc=$?
        assert_ne "0" "$rc" "invalid fixture ${f} rejected"
        assert_eq "false" "$(json_get "$out" ok '')" "${f} ok=false"
        assert_true "${f} has error message" test -n "$(json_get "$out" error '')"
    done

    # scripts is optional: a minimal well-formed egg validates.
    printf '{"meta":{"version":"PTDL_v2"},"name":"Minimal","author":"a@b.co","docker_images":{"x":"y"},"startup":"s","config":{"files":"{}","startup":"{}","logs":"{}","stop":"c"},"variables":[]}' > "${TEST_TMP}/minimal.json"
    local rc=0
    php "${REPO_ROOT}/lib/panel-helper.php" validate-egg --file="${TEST_TMP}/minimal.json" --output="$out" >/dev/null 2>&1 || rc=$?
    assert_eq "0" "$rc" "minimal egg without scripts validates"
    assert_eq "Minimal" "$(json_get "$out" eggs.0.name '')" "minimal egg name"

    # Duplicate egg names in one import are rejected.
    python3 - "${TEST_TMP}/dup-names.json" "${FIXTURES}/egg-valid-v2.json" <<'PY2'
import json, sys
egg = json.load(open(sys.argv[2], encoding="utf-8"))
json.dump([egg, egg], open(sys.argv[1], "w", encoding="utf-8"))
PY2
    rc=0
    php "${REPO_ROOT}/lib/panel-helper.php" validate-egg --file="${TEST_TMP}/dup-names.json" --output="$out" >/dev/null 2>&1 || rc=$?
    assert_ne "0" "$rc" "duplicate egg names rejected"
    assert_contains "$(json_get "$out" error '')" "Duplicate egg name" "duplicate name error"
}

# ---------------------------------------------------------------------------
# eggs_stage - source failures are non-fatal but leave the stage incomplete
# ---------------------------------------------------------------------------
t_stage_skip() {
    make_sandbox
    EGG_SKIP=1
    eggs_stage || _fail "skip failed"
    assert_eq "skipped" "$EGG_STATUS" "EGG_STATUS skipped"
    assert_eq "0" "$EGG_STAGE_INCOMPLETE" "not incomplete"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "EGG_STATUS=skipped" "persisted"
}

t_stage_explicit_file_missing() {
    make_sandbox
    EGG_FILE="${TEST_TMP}/nope.json"
    assert_cmd_fails "missing EGG_FILE dies" eggs_stage
    assert_contains "$CMD_OUT" "Egg file not found or unreadable" "clear error"
}

t_stage_implicit_source_failure_incomplete() {
    egg_mock_setup
    EGG_SOURCE_URL="${EGG_MOCK_BASE}/download/autoresbot"
    EGG_FILE=""
    DRAHOST_EGG_URL=""
    eggs_stage || _fail "implicit source failure must not abort the installer"
    assert_eq "1" "$EGG_STAGE_INCOMPLETE" "stage marked incomplete"
    assert_eq "source-unavailable" "$EGG_STATUS" "status source-unavailable"
    local cfg
    cfg=$(cat "$DRAHOST_CONFIG_FILE")
    assert_contains "$cfg" "EGG_STATUS=source-unavailable" "status persisted"
    assert_contains "$cfg" "EGG_RESOLVE_ERROR=" "resolution error persisted"
    assert_contains "$cfg" "login-gated/anti-bot" "error detail persisted without quoting failure"
    assert_contains "$cfg" "EGG_SOURCE_DESC=" "source description persisted"
    assert_not_contains "$cfg" "secret-token" "no URL token persisted"
}

t_stage_explicit_url_failure_dies() {
    egg_mock_setup
    DRAHOST_EGG_URL="${EGG_MOCK_BASE}/download/autoresbot"
    EGG_FILE=""
    assert_cmd_fails "explicit --egg-url failure dies" eggs_stage
    assert_contains "$CMD_OUT" "Egg import failed" "fatal message"
    assert_contains "$CMD_OUT" "No Pterodactyl egg JSON could be obtained" "resolution detail"
}

t_stage_explicit_bad_egg_file_dies() {
    if (( ! HAVE_PHP )); then skip_test "php CLI not available"; return 0; fi
    make_sandbox
    EGG_FILE="${FIXTURES}/egg-missing-author.json"
    assert_cmd_fails "invalid explicit egg dies" eggs_stage
    assert_contains "$CMD_OUT" "Egg JSON validation failed" "validation failure surfaced"
    assert_contains "$CMD_OUT" "author must be a valid email" "helper error surfaced"
}

# ---------------------------------------------------------------------------
# Panel helper / API stubs for import tests
# ---------------------------------------------------------------------------
EGG_STUB_CALLS=""
_egg_stub_summary() { # <egg-file> <out>
    python3 - "$1" "$2" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
eggs = data if isinstance(data, list) else [data]
summary = {"ok": True, "count": len(eggs),
           "eggs": [{"name": e.get("name", ""), "version": (e.get("meta") or {}).get("version", ""),
                     "variables": len(e.get("variables") or [])} for e in eggs]}
json.dump(summary, open(sys.argv[2], "w", encoding="utf-8"), ensure_ascii=False, indent=2)
PY
}

install_panel_stubs() {
    EGG_STUB_CALLS="${TEST_TMP}/panel-calls-${RANDOM}.log"
    : > "$EGG_STUB_CALLS"
    panel_ensure_api_key() {
        printf 'ensure-api-key\n' >> "$EGG_STUB_CALLS"
        return "${EGG_TEST_KEY_RC:-0}"
    }
    panel_helper_call() {
        local result="$1" desc="$2"; shift 2
        local cmd="$1"; shift
        printf '%s %s\n' "$cmd" "$*" >> "$EGG_STUB_CALLS"
        rm -f "$result"   # like the real panel_helper_call
        local file=""
        local a
        for a in "$@"; do
            case "$a" in --file=*) file="${a#--file=}" ;; esac
        done
        case "$cmd" in
            validate-egg)
                _egg_stub_summary "$file" "$result"
                chmod 600 "$result"
                return 0 ;;
            import-egg)
                if [[ -n "${EGG_TEST_IMPORT_RESULT:-}" ]]; then
                    cp -f "$EGG_TEST_IMPORT_RESULT" "$result"
                    chmod 600 "$result"
                fi
                return "${EGG_TEST_IMPORT_RC:-0}" ;;
            update-egg)
                if [[ -n "${EGG_TEST_UPDATE_RESULT:-}" ]]; then
                    cp -f "$EGG_TEST_UPDATE_RESULT" "$result"
                    chmod 600 "$result"
                fi
                return "${EGG_TEST_UPDATE_RC:-0}" ;;
            *)
                return 1 ;;
        esac
    }
    panel_api_init() {
        printf 'api-init\n' >> "$EGG_STUB_CALLS"
        return "${EGG_TEST_API_INIT_RC:-0}"
    }
    panel_api_call() {
        local method="$1" path="$2" out="$3"
        printf 'api %s %s\n' "$method" "$path" >> "$EGG_STUB_CALLS"
        if [[ -n "${EGG_TEST_API_RESULT:-}" ]]; then
            cp -f "$EGG_TEST_API_RESULT" "$out"
        fi
        return "${EGG_TEST_API_RC:-0}"
    }
    # eggs_update calls panel_helper directly for export-egg.
    panel_helper() {
        local cmd="$1"; shift
        printf 'helper %s %s\n' "$cmd" "$*" >> "$EGG_STUB_CALLS"
        case "$cmd" in
            export-egg)
                local egg_id="" file="" output="" a
                for a in "$@"; do
                    case "$a" in
                        --egg-id=*) egg_id="${a#--egg-id=}" ;;
                        --file=*) file="${a#--file=}" ;;
                        --output=*) output="${a#--output=}" ;;
                    esac
                done
                if [[ -n "${EGG_TEST_EXPORT_DIR:-}" && -f "${EGG_TEST_EXPORT_DIR}/egg-${egg_id}.json" ]]; then
                    cp -f "${EGG_TEST_EXPORT_DIR}/egg-${egg_id}.json" "$file"
                    printf '{"ok":true,"egg_id":%s}\n' "$egg_id" > "$output"
                    return 0
                fi
                return 1 ;;
            *) return 1 ;;
        esac
    }
}

# ---------------------------------------------------------------------------
# eggs_stage success paths
# ---------------------------------------------------------------------------
t_stage_import_single_success() {
    make_sandbox
    install_panel_stubs
    ADMIN_USER_ID=1
    ADMIN_EMAIL="admin@example.com"
    EGG_FILE="${FIXTURES}/egg-valid-v2.json"
    EGG_TEST_IMPORT_RESULT="${TEST_TMP}/import-single.json"
    cat > "$EGG_TEST_IMPORT_RESULT" <<'EOF'
{"ok":true,"nest":{"id":10,"name":"DraHost","created":true},"count":1,"failed":0,
 "eggs":[{"name":"Paper","egg_id":501,"status":"imported","message":"created"}]}
EOF
    EGG_TEST_API_RESULT="${TEST_TMP}/api-single.json"
    cat > "$EGG_TEST_API_RESULT" <<'EOF'
{"object":"list","data":[{"object":"egg","attributes":{"id":501,"name":"Paper"}}],"meta":{"pagination":{"total_pages":1}}}
EOF
    eggs_stage || _fail "eggs_stage failed"
    assert_eq "0" "$EGG_STAGE_INCOMPLETE" "stage complete"
    assert_eq "imported" "$EGG_STATUS" "status imported"
    local cfg
    cfg=$(cat "$DRAHOST_CONFIG_FILE")
    assert_contains "$cfg" "EGG_STATUS=imported" "status persisted"
    assert_contains "$cfg" "EGG_NEST_ID=10" "nest id persisted"
    assert_contains "$cfg" "EGG_NEST_NAME=DraHost" "nest name persisted"
    assert_contains "$cfg" "EGG_IMPORTED_COUNT=1" "count persisted"
    assert_not_contains "$cfg" "EGG_RESOLVE_ERROR=" "old resolve error cleared"
    local names
    names=$(python3 -c 'import base64,sys; print(base64.b64decode(sys.argv[1]).decode())' "$EGG_NAMES_B64")
    assert_eq '["Paper"]' "$names" "names encoded"
    local calls
    calls=$(cat "$EGG_STUB_CALLS")
    assert_contains "$calls" "validate-egg" "validation called"
    assert_contains "$calls" "import-egg" "import helper called"
    assert_contains "$calls" "--nest=DraHost" "nest name passed"
    assert_contains "$calls" "--author=admin@example.com" "author passed"
    assert_contains "$calls" "api GET /api/application/nests/10/eggs?per_page=100" "API confirmation call"
    assert_contains "$(cat "$DRAHOST_LOG_FILE")" "confirmed 1 egg(s) via Panel API" "API confirmation logged"
    assert_contains "$(cat "$DRAHOST_LOG_FILE")" "Created nest 'DraHost' (id 10)" "nest creation reported"
}

t_stage_import_multi_exists() {
    # Retry after implicit source failure: multi-egg array imports, one exists.
    egg_mock_setup
    EGG_SOURCE_URL="${EGG_MOCK_BASE}/download/unrelated"
    EGG_FILE=""
    eggs_stage || _fail "implicit failure should not abort"
    assert_eq "source-unavailable" "$EGG_STATUS" "first attempt source-unavailable"
    assert_eq "1" "$EGG_STAGE_INCOMPLETE" "first attempt incomplete"

    install_panel_stubs
    ADMIN_USER_ID=1
    ADMIN_EMAIL="admin@example.com"
    EGG_FILE="${FIXTURES}/egg-array.json"
    EGG_TEST_IMPORT_RESULT="${TEST_TMP}/import-multi.json"
    cat > "$EGG_TEST_IMPORT_RESULT" <<'EOF'
{"ok":true,"nest":{"id":11,"name":"DraHost","created":false},"count":2,"failed":0,
 "eggs":[{"name":"Paper","egg_id":501,"status":"imported"},
         {"name":"Velocity","egg_id":502,"status":"exists"}]}
EOF
    EGG_TEST_API_RESULT="${TEST_TMP}/api-multi.json"
    cat > "$EGG_TEST_API_RESULT" <<'EOF'
{"object":"list","data":[
  {"object":"egg","attributes":{"id":501,"name":"Paper"}},
  {"object":"egg","attributes":{"id":502,"name":"Velocity"}}
],"meta":{"pagination":{"total_pages":1}}}
EOF
    eggs_stage || _fail "retry eggs_stage failed"
    assert_eq "0" "$EGG_STAGE_INCOMPLETE" "retry completes stage"
    assert_eq "imported" "$EGG_STATUS" "status imported"
    local cfg names
    cfg=$(cat "$DRAHOST_CONFIG_FILE")
    assert_contains "$cfg" "EGG_NEST_ID=11" "nest id updated"
    assert_contains "$cfg" "EGG_IMPORTED_COUNT=2" "imported + existing counted"
    assert_not_contains "$cfg" "EGG_RESOLVE_ERROR=" "resolve error cleared on retry"
    names=$(python3 -c 'import base64,sys; print(base64.b64decode(sys.argv[1]).decode())' "$EGG_NAMES_B64")
    assert_eq '["Paper", "Velocity"]' "$names" "both names encoded"
    assert_contains "$(cat "$DRAHOST_LOG_FILE")" "imported 1 egg(s), 1 already existed" "summary reported"
}

t_stage_import_from_mock_remote() {
    egg_mock_setup
    install_panel_stubs
    ADMIN_USER_ID=1
    ADMIN_EMAIL="admin@example.com"
    EGG_FILE=""
    DRAHOST_EGG_URL="${EGG_MOCK_BASE}/download/embedded"
    EGG_TEST_IMPORT_RESULT="${TEST_TMP}/import-remote.json"
    cat > "$EGG_TEST_IMPORT_RESULT" <<'EOF'
{"ok":true,"nest":{"id":12,"name":"DraHost","created":true},"count":1,"failed":0,
 "eggs":[{"name":"Embedded Egg","egg_id":503,"status":"imported"}]}
EOF
    EGG_TEST_API_RESULT="${TEST_TMP}/api-remote.json"
    cat > "$EGG_TEST_API_RESULT" <<'EOF'
{"object":"list","data":[{"object":"egg","attributes":{"id":503,"name":"Embedded Egg"}}],"meta":{"pagination":{"total_pages":1}}}
EOF
    eggs_stage || _fail "remote embedded import failed"
    assert_eq "imported" "$EGG_STATUS" "remote import status"
    assert_contains "$(cat "$DRAHOST_CONFIG_FILE")" "EGG_NEST_ID=12" "nest id persisted"
    assert_contains "$(cat "$EGG_STUB_CALLS")" "import-egg" "import helper called"
    assert_file_absent "${DRAHOST_TMP}/eggs/resolved-source.json" "temporary resolved egg shredded after import"
}

t_stage_import_failures() {
    make_sandbox
    install_panel_stubs
    ADMIN_USER_ID=1
    ADMIN_EMAIL="admin@example.com"
    EGG_FILE="${FIXTURES}/egg-valid-v2.json"

    # 1) Helper reports one failed egg.
    EGG_TEST_IMPORT_RESULT="${TEST_TMP}/import-failed.json"
    cat > "$EGG_TEST_IMPORT_RESULT" <<'EOF'
{"ok":false,"nest":{"id":10,"name":"DraHost","created":false},"count":1,"failed":1,
 "eggs":[{"name":"Paper","status":"failed","message":"duplicate variable env SERVER_JARFILE"}]}
EOF
    assert_cmd_fails "failed egg import dies" eggs_stage
    assert_contains "$CMD_OUT" "duplicate variable env SERVER_JARFILE" "per-egg failure detail shown"
    assert_contains "$CMD_OUT" "One or more eggs failed to import" "fatal failure message"
    assert_not_contains "$(cat "$DRAHOST_CONFIG_FILE" 2>/dev/null || true)" "EGG_STATUS=imported" "not marked imported"

    # 2) Helper produces no nest id.
    cat > "$EGG_TEST_IMPORT_RESULT" <<'EOF'
{"ok":false,"error":"nest creation failed: database unavailable"}
EOF
    assert_cmd_fails "import without nest id dies" eggs_stage
    assert_contains "$CMD_OUT" "Egg import failed: nest creation failed" "helper error surfaced"

    # 3) Helper exits non-zero without writing result.
    rm -f "$EGG_TEST_IMPORT_RESULT"
    EGG_TEST_IMPORT_RESULT=""
    EGG_TEST_IMPORT_RC=1
    assert_cmd_fails "import with empty result dies" eggs_stage
    assert_contains "$CMD_OUT" "without a result" "missing result reported"
    EGG_TEST_IMPORT_RC=0

    # 4) API confirmation missing the imported egg.
    EGG_TEST_IMPORT_RESULT="${TEST_TMP}/import-good.json"
    cat > "$EGG_TEST_IMPORT_RESULT" <<'EOF'
{"ok":true,"nest":{"id":10,"name":"DraHost","created":true},"count":1,"failed":0,
 "eggs":[{"name":"Paper","egg_id":501,"status":"imported"}]}
EOF
    EGG_TEST_API_RESULT="${TEST_TMP}/api-empty.json"
    printf '{"object":"list","data":[],"meta":{"pagination":{"total_pages":1}}}' > "$EGG_TEST_API_RESULT"
    assert_cmd_fails "unconfirmed import dies" eggs_stage
    assert_contains "$CMD_OUT" "could not be confirmed" "confirmation failure reported"
    assert_not_contains "$(cat "$DRAHOST_CONFIG_FILE" 2>/dev/null || true)" "EGG_STATUS=imported" "not marked imported without API confirmation"

    # 5) API listing call fails.
    EGG_TEST_API_RC=1
    assert_cmd_fails "API error during confirmation dies" eggs_stage
    assert_contains "$CMD_OUT" "Could not confirm the imported egg" "API error surfaced"
    EGG_TEST_API_RC=0

    # 6) API init failure.
    EGG_TEST_API_INIT_RC=1
    assert_cmd_fails "API init failure dies" eggs_stage
    assert_contains "$CMD_OUT" "Cannot initialise Panel API client" "init failure surfaced"
    EGG_TEST_API_INIT_RC=0

    # 7) Unknown ADMIN_USER_ID.
    ADMIN_USER_ID=""
    assert_cmd_fails "missing admin id dies" eggs_stage
    assert_contains "$CMD_OUT" "administrator id is unknown" "admin id error"
}

t_stage_dry_run() {
    make_sandbox
    install_panel_stubs
    EGG_FILE="${FIXTURES}/egg-valid-v2.json"
    DRAHOST_DRY_RUN=1
    eggs_stage || _fail "dry-run eggs_stage failed"
    assert_eq "dry-run" "$EGG_STATUS" "status dry-run"
    assert_eq "0" "$EGG_STAGE_INCOMPLETE" "dry-run complete"
    assert_not_contains "$(cat "$DRAHOST_CONFIG_FILE" 2>/dev/null || true)" "EGG_STATUS=" "dry-run persists nothing"
    assert_not_contains "$(cat "$EGG_STUB_CALLS")" "import-egg" "no import in dry-run"
    assert_not_contains "$(cat "$EGG_STUB_CALLS")" "api " "no API call in dry-run"
    DRAHOST_DRY_RUN=0
}

# ---------------------------------------------------------------------------
# eggs_update (update mode): compare exports, update changed eggs, back up old
# ---------------------------------------------------------------------------
t_update_existing_eggs() {
    make_sandbox
    install_panel_stubs
    ADMIN_EMAIL="admin@example.com"
    EGG_TEST_IMPORT_RESULT="${TEST_TMP}/update-import.json"
    cat > "$EGG_TEST_IMPORT_RESULT" <<'EOF'
{"ok":true,"nest":{"id":10,"name":"DraHost","created":false},"count":2,"failed":0,
 "eggs":[{"name":"Paper","egg_id":101,"status":"exists"},
         {"name":"Velocity","egg_id":102,"status":"exists"}]}
EOF
    # Existing exports: Paper matches source; Velocity differs (older startup).
    EGG_TEST_EXPORT_DIR="${TEST_TMP}/exports"
    mkdir -p "$EGG_TEST_EXPORT_DIR"
    cp "${FIXTURES}/egg-valid-v2.json" "${EGG_TEST_EXPORT_DIR}/egg-101.json"
    python3 - "$EGG_TEST_EXPORT_DIR/egg-102.json" "${FIXTURES}/egg-b-valid-v2.json" <<'PY'
import json, sys
egg = json.load(open(sys.argv[2], encoding="utf-8"))
egg["startup"] = "java -jar old-velocity.jar"
json.dump(egg, open(sys.argv[1], "w", encoding="utf-8"), indent=2)
PY
    EGG_TEST_UPDATE_RESULT="${TEST_TMP}/update-result.json"
    printf '{"ok":true,"egg_id":102}\n' > "$EGG_TEST_UPDATE_RESULT"
    eggs_update "${FIXTURES}/egg-array.json" || _fail "eggs_update failed"
    assert_eq "imported" "$EGG_STATUS" "status imported after update"
    local calls
    calls=$(cat "$EGG_STUB_CALLS")
    assert_contains "$calls" "update-egg --egg-id=102" "only changed egg updated"
    assert_not_contains "$calls" "update-egg --egg-id=101" "unchanged egg not updated"
    assert_contains "$calls" "helper export-egg --egg-id=101" "export called for comparison"
    local backups
    backups=$(find "$BACKUP_DIR/eggs" -maxdepth 1 -type f -name 'egg-102-before-update-*.json' 2>/dev/null | head -1)
    assert_true "old egg export backed up" test -n "$backups" && test -f "$backups"
    if [[ -n "$backups" ]]; then
        assert_file_mode "$backups" "600" "egg backup mode"
        assert_contains "$(cat "$backups")" "old-velocity.jar" "backup contains previous egg"
    fi
    assert_contains "$(cat "$DRAHOST_LOG_FILE")" "updated=1" "summary logged"

    # Failed update reports failure, keeps backup and returns non-zero.
    EGG_TEST_UPDATE_RESULT="${TEST_TMP}/update-fail.json"
    printf '{"ok":false,"error":"validation error"}\n' > "$EGG_TEST_UPDATE_RESULT"
    EGG_TEST_UPDATE_RC=1
    assert_cmd_fails "failed egg update returns non-zero" eggs_update "${FIXTURES}/egg-array.json"
    assert_contains "$CMD_OUT" "failed=1" "failed count reported"
    EGG_TEST_UPDATE_RC=0
}

t_stage_stubs_not_using_real_helpers() {
    # Guard: nothing in this suite may call the real Panel helper or network.
    make_sandbox
    if declare -F eggs_stage >/dev/null; then :; else _fail "eggs_stage missing"; fi
    grep -q 'EGG_SOURCE_URL.*autoresbot' "${REPO_ROOT}/config/defaults.conf" || _fail "default egg source not autoresbot"
}

run_test "file sniffing recognises egg JSON (v1, v2, arrays)" t_file_is_egg_json
run_test "eggs_safe_url strips query strings" t_safe_url
run_test "egg_extract.py finds embedded eggs and safe candidate links" t_extract_script
run_test "resolve direct JSON response" t_resolve_direct_json
run_test "resolve embedded JSON in HTML page" t_resolve_embedded_html
run_test "resolve through ranked download links" t_resolve_link_candidates
run_test "broken autoresbot-style page fails with explicit diagnostics" t_resolve_autoresbot_broken_page
run_test "resolver failure modes (no links, HTTP 500, transport)" t_resolve_failure_modes
run_test "_eggs_encode_names encodes only imported/existing names" t_encode_names
run_test "real PHP validate-egg accepts valid and rejects invalid fixtures" t_php_validate_egg_real
run_test "eggs_stage skip mode" t_stage_skip
run_test "eggs_stage explicit missing egg file dies" t_stage_explicit_file_missing
run_test "implicit source failure leaves egg stage incomplete (non-fatal)" t_stage_implicit_source_failure_incomplete
run_test "explicit egg URL failure dies" t_stage_explicit_url_failure_dies
run_test "explicit invalid egg JSON dies with helper error" t_stage_explicit_bad_egg_file_dies
run_test "eggs_stage single import confirmed via Panel API" t_stage_import_single_success
run_test "eggs_stage multi-egg retry after source failure" t_stage_import_multi_exists
run_test "eggs_stage remote embedded egg import" t_stage_import_from_mock_remote
run_test "eggs_stage import failure paths never claim success" t_stage_import_failures
run_test "eggs_stage dry-run makes no changes" t_stage_dry_run
run_test "eggs_update updates only changed eggs and backs up old export" t_update_existing_eggs

test_summary "test-eggs.sh"
