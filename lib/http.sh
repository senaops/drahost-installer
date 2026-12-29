#!/usr/bin/env bash
# DraHost Installer - HTTP helpers.
# Credentials are passed to curl through a mode-0600 config file, never on the
# command line (so they do not show up in `ps`).

HTTP_STATUS=""
HTTP_BODY_FILE=""
HTTP_ERROR=""
HTTP_TIMEOUT="${HTTP_TIMEOUT:-120}"
HTTP_CONNECT_TIMEOUT="${HTTP_CONNECT_TIMEOUT:-15}"

_json_helper() {
    local lib_dir
    lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    python3 "$lib_dir/json_helper.py" "$@"
}

json_validate() { _json_helper validate "$1"; }
json_get() {
    if (( $# >= 3 )); then
        _json_helper get "$1" "${2:-}" "$3"
    else
        _json_helper get "$1" "${2:-}"
    fi
}
json_len()     { _json_helper len "$1" "${2:-}"; }
json_keys()    { _json_helper keys "$1" "${2:-}"; }

urlencode() {
    python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

# http_curl_config <file> <token> [extra header]
# Writes a curl config file with restrictive permissions.
http_curl_config() {
    local file="$1" token="${2:-}" extra="${3:-}"
    if [[ "$token" == *$'\n'* || "$token" == *'"'* || "$token" == *\\* ]]; then
        die "Refusing to use malformed credential (contains quotes, backslash or newline)." 2
    fi
    umask 077
    {
        printf 'header = "Accept: application/json"\n'
        printf 'header = "User-Agent: DraHost-Installer/%s"\n' "${DRAHOST_VERSION:-dev}"
        if [[ -n "$token" ]]; then
            printf 'header = "Authorization: Bearer %s"\n' "$token"
        fi
        if [[ -n "$extra" ]]; then
            if [[ "$extra" == *$'\n'* || "$extra" == *'"'* ]]; then
                die "Refusing to use malformed extra header." 2
            fi
            printf 'header = "%s"\n' "$extra"
        fi
    } > "$file"
    chmod 600 "$file"
}

# http_call <curl_cfg> <METHOD> <URL> <out_file> [data_file] [content_type]
# Returns 0 when an HTTP response was received (check HTTP_STATUS),
# 1 on transport failure (HTTP_ERROR contains the reason).
http_call() {
    local cfg="$1" method="$2" url="$3" out="$4" data="${5:-}" ctype="${6:-application/json}"
    local -a args=(-sS -X "$method" -o "$out" -w '%{http_code}'
        --connect-timeout "$HTTP_CONNECT_TIMEOUT" --max-time "$HTTP_TIMEOUT"
        -K "$cfg")
    if [[ -n "$data" ]]; then
        args+=(-H "Content-Type: $ctype" --data-binary "@$data")
    fi
    local code rc=0
    code=$(curl "${args[@]}" "$url" 2>"${out}.err") || rc=$?
    HTTP_STATUS="$code"
    HTTP_ERROR=""
    if (( rc != 0 )); then
        HTTP_ERROR=$(cat "${out}.err" 2>/dev/null || true)
        log_error "HTTP transport error ($method $url): $HTTP_ERROR"
        return 1
    fi
    log_debug "HTTP $method $url -> $HTTP_STATUS"
    return 0
}

http_status_ok() {
    [[ "${1:-$HTTP_STATUS}" =~ ^2[0-9][0-9]$ ]]
}

http_status_ok_or_404() {
    [[ "${1:-$HTTP_STATUS}" =~ ^(2[0-9][0-9]|404)$ ]]
}

# download_verified <url> <dest> <sha256|""> <label>
download_verified() {
    local url="$1" dest="$2" expected="$3" label="${4:-$2}"
    local part="${dest}.part" actual rc=0
    if dry_run_skip "download $url -> $dest"; then return 0; fi
    mkdir -p "$(dirname "$dest")"
    log_info "Downloading $label from $url"
    HTTP_TIMEOUT="${DOWNLOAD_TIMEOUT:-600}"
    curl -fsSL --retry 3 --retry-delay 3 --connect-timeout "$HTTP_CONNECT_TIMEOUT" --max-time "$HTTP_TIMEOUT" -o "$part" "$url" 2>"${part}.err" || rc=$?
    HTTP_TIMEOUT="${HTTP_TIMEOUT:-120}"
    if (( rc != 0 )) || [[ ! -s "$part" ]]; then
        HTTP_ERROR=$(cat "${part}.err" 2>/dev/null || true)
        rm -f "$part"
        DRAHOST_LAST_ERROR="download failed for $label: $HTTP_ERROR"
        return 1
    fi
    if [[ -n "$expected" ]]; then
        actual=$(file_sha256 "$part")
        if [[ "${actual,,}" != "${expected,,}" ]]; then
            rm -f "$part"
            DRAHOST_LAST_ERROR="checksum mismatch for $label (expected $expected, got $actual)"
            return 1
        fi
    fi
    mv -f "$part" "$dest"
    rm -f "${part}.err"
    return 0
}

# dns_lookup_a <fqdn> [resolver] - prints unique IPv4 answers, one per line.
dns_lookup_a() {
    local fqdn="$1" resolver="${2:-}"
    if command -v dig >/dev/null 2>&1; then
        if [[ -n "$resolver" ]]; then
            dig +short +time=3 +tries=2 "@${resolver}" "$fqdn" A 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort -u
        else
            dig +short +time=3 +tries=2 "$fqdn" A 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | sort -u
        fi
    elif command -v getent >/dev/null 2>&1 && [[ -z "$resolver" ]]; then
        getent ahostsv4 "$fqdn" 2>/dev/null | awk '{print $1}' | sort -u
    else
        python3 - "$fqdn" "$resolver" <<'PY'
import socket, sys
host, resolver = sys.argv[1], sys.argv[2]
try:
    if resolver:
        # minimal DNS A query against the chosen resolver (no external deps)
        import struct, random
        tid = random.randint(0, 65535)
        q = struct.pack('>HHHHHH', tid, 0x0100, 1, 0, 0, 0)
        for part in host.split('.'):
            q += bytes([len(part)]) + part.encode()
        q += b'\x00' + struct.pack('>HH', 1, 1)
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(3)
        s.sendto(q, (resolver, 53))
        data, _ = s.recvfrom(2048)
        ancount = struct.unpack('>H', data[6:8])[0]
        idx = 12
        while data[idx] != 0:
            idx += data[idx] + 1
        idx += 5
        out = set()
        for _ in range(ancount):
            if data[idx] & 0xC0 == 0xC0:
                idx += 2
            else:
                while data[idx] != 0:
                    idx += data[idx] + 1
                idx += 1
            rtype, _rclass, _ttl, rdlen = struct.unpack('>HHIH', data[idx:idx+10])
            idx += 10
            if rtype == 1 and rdlen == 4:
                out.add('.'.join(str(b) for b in data[idx:idx+4]))
            idx += rdlen
        for ip in sorted(out):
            print(ip)
    else:
        for info in socket.getaddrinfo(host, None, socket.AF_INET):
            print(info[4][0])
except Exception:
    pass
PY
    fi
}
