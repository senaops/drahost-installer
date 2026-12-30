#!/usr/bin/env bash
# DraHost Installer - DraHost Panel frontend integration.
#
# Finding from inspecting https://github.com/senaops/drahost-panel:
# the repository is a STATIC single-file HTML prototype (index.html with mock
# data and a cron-based file updater). It is NOT a Pterodactyl Blade theme and
# cannot replace the Panel UI. DraHost Installer therefore:
#   - keeps the original source checkout untouched in THEME_SRC_DIR
#   - classifies what the repository actually contains
#   - deploys a patched copy as a clearly-labelled preview at
#     https://<panel-domain>/drahost-preview/ (never replacing the Panel at /)
#   - never installs the repository's deploy/drahost-update.sh cron job
#   - keeps a backup of the previous preview and supports rollback/update.

THEME_SRC_DIR="${THEME_SRC_DIR:-/opt/drahost-theme}"
THEME_STATUS="${THEME_STATUS:-}"

theme_repo_dir() { printf '%s' "${THEME_SRC_DIR}"; }
theme_kind() { printf '%s' "${THEME_KIND:-unknown}"; }

# Classify the repository contents: static | blade | empty | unknown
theme_classify_dir() {
    local dir="$1"
    if [[ ! -d "$dir" ]]; then
        echo "empty"; return 0
    fi
    if find "$dir" -path "$dir/.git" -prune -o -name '*.blade.php' -print -quit 2>/dev/null | grep -q .; then
        echo "blade"; return 0
    fi
    if [[ -f "$dir/index.html" || -f "$dir/public/index.html" ]]; then
        # A static prototype: no Blade templates, no composer.json for a Laravel package.
        if [[ ! -f "$dir/composer.json" ]]; then
            echo "static"; return 0
        fi
    fi
    if [[ -f "$dir/theme.json" || -f "$dir/package.json" ]]; then
        # Unknown JS/theme package - do not automatically apply.
        echo "unknown"; return 0
    fi
    echo "empty"
}

theme_fetch_source() {
    local ref="${THEME_REF:-main}" url="${THEME_REPO_URL}" dir="${THEME_SRC_DIR}"
    if dry_run_skip "fetch theme repository ${url} (${ref}) into ${dir}"; then return 0; fi
    if [[ -d "${dir}/.git" ]]; then
        log_info "Updating existing theme source checkout at ${dir}"
        if ! run_logged "git fetch theme repository" git -C "$dir" fetch --depth 1 origin "$ref"; then
            return 1
        fi
        if ! run_logged "git checkout theme ref" git -C "$dir" checkout --detach --force FETCH_HEAD; then
            return 1
        fi
    else
        mkdir -p "$(dirname "$dir")"
        if [[ -d "$dir" && -n "$(ls -A "$dir" 2>/dev/null)" ]]; then
            warn "Theme source directory ${dir} exists but is not a git checkout; using it as-is."
        elif ! run_logged "clone theme repository" git clone --depth 1 --branch "$ref" "$url" "$dir"; then
            return 1
        fi
    fi
    # THEME_PINNED_COMMIT is an optional user pin. THEME_COMMIT records the
    # commit that was actually deployed and must never pin later updates.
    local pinned="${THEME_PINNED_COMMIT:-}"
    if [[ -n "$pinned" && "$pinned" != "auto" ]]; then
        if git -C "$dir" rev-parse --verify --quiet "${pinned}^{commit}" >/dev/null 2>&1; then
            run_logged "checkout pinned theme commit" git -C "$dir" checkout --detach --force "$pinned" || return 1
        else
            run_logged "fetch pinned theme commit" git -C "$dir" fetch --depth 1 origin "$pinned" || return 1
            run_logged "checkout pinned theme commit" git -C "$dir" checkout --detach --force FETCH_HEAD || return 1
        fi
    fi
    return 0
}

theme_source_commit() {
    git -C "${THEME_SRC_DIR}" rev-parse HEAD 2>/dev/null || true
}

# Patch the deployed copy of index.html: update the CONFIG block to the real
# Panel domain and inject a visible notice that this is a static demo preview.
theme_patch_index() {
    local src="$1" dst="$2" domain="$3" url="$4"
    python3 - "$src" "$dst" "$domain" "$url" <<'PY'
import re
import sys

src, dst, domain, url = sys.argv[1:5]
with open(src, "r", encoding="utf-8") as fh:
    html = fh.read()

# Restrict edits to the CONFIG object literal.
m = re.search(r"const\s+CONFIG\s*=\s*\{.*?\};", html, flags=re.S)
if not m:
    print("index.html does not contain the expected CONFIG block", file=sys.stderr)
    sys.exit(2)

block = m.group(0)

def sub_once(pattern, repl, text, what):
    new, n = re.subn(pattern, repl, text, count=1)
    if n != 1:
        print(f"could not patch {what} in CONFIG block", file=sys.stderr)
        sys.exit(2)
    return new

block = sub_once(r"domain\s*:\s*'[^']*'", f"domain:'{domain}'", block, "CONFIG.domain")
block = sub_once(r"panelUrl\s*:\s*'[^']*'", f"panelUrl:'{url}'", block, "CONFIG.panelUrl")
block = sub_once(
    r"user\s*:\s*\{[^}]*\}",
    f"user:{{username:'admin',email:'admin@{domain}',name:'Admin',rootAdmin:true}}",
    block,
    "CONFIG.user",
)
html = html[:m.start()] + block + html[m.end():]

notice = (
    '<div id="drahost-preview-notice" role="note" style="position:fixed;left:50%;bottom:14px;'
    'transform:translateX(-50%);z-index:2147483647;max-width:92vw;background:#111;color:#fff;'
    'border:1px solid #444;border-radius:10px;padding:8px 14px;font:13px/1.45 system-ui,sans-serif;'
    'box-shadow:0 6px 24px rgba(0,0,0,.35);text-align:center">'
    'DraHost UI preview &mdash; static demo with sample data, not connected to the Pterodactyl Panel. '
    f'<a href="/" style="color:#7dd3fc;text-decoration:underline">Open the real Panel</a>'
    '</div>'
)
if 'id="drahost-preview-notice"' not in html:
    body = re.search(r"<body[^>]*>", html, flags=re.I)
    if not body:
        print("index.html has no <body> tag", file=sys.stderr)
        sys.exit(2)
    html = html[:body.end()] + "\n" + notice + html[body.end():]

with open(dst, "w", encoding="utf-8") as fh:
    fh.write(html)
PY
}

# Back up the current deployed preview (if any). Echoes backup path or nothing.
theme_backup_current() {
    local dir="${THEME_DEPLOY_DIR}"
    [[ -d "$dir" ]] || return 0
    if dry_run_skip "back up current theme preview at ${dir}"; then return 0; fi
    mkdir -p "${BACKUP_DIR}"
    chmod 700 "${BACKUP_DIR}" 2>/dev/null || true
    local stamp backup
    stamp=$(date -u '+%Y%m%d-%H%M%S')
    backup="${BACKUP_DIR}/theme-preview-${stamp}"
    local n=1
    while [[ -e "$backup" ]]; do backup="${BACKUP_DIR}/theme-preview-${stamp}-${n}"; n=$((n + 1)); done
    mkdir -p "$backup"
    chmod 700 "$backup"
    if cp -a "${dir}/." "$backup/" 2>/dev/null; then
        chmod -R go-rwx "$backup" 2>/dev/null || true
        printf '%s' "$backup"
    else
        rm -rf "$backup"
        warn "Could not back up the existing theme preview."
        return 1
    fi
}

theme_restore_backup() {
    local backup="$1" dir="${THEME_DEPLOY_DIR}"
    [[ -d "$backup" ]] || return 1
    if dry_run_skip "restore theme preview from ${backup}"; then return 0; fi
    local tmp="${dir}.restore.$$"
    rm -rf "$tmp"
    mkdir -p "$tmp"
    cp -a "${backup}/." "$tmp/" || { rm -rf "$tmp"; return 1; }
    rm -rf "$dir.old.$$"
    if [[ -d "$dir" ]]; then mv "$dir" "$dir.old.$$"; fi
    if mv "$tmp" "$dir"; then
        rm -rf "$dir.old.$$"
        chmod -R u=rwX,go=rX "$dir"
        theme_write_nginx_snippet || true
        theme_reload_nginx || true
        return 0
    fi
    [[ -d "$dir.old.$$" ]] && mv "$dir.old.$$" "$dir"
    rm -rf "$tmp"
    return 1
}

theme_write_nginx_snippet() {
    local dir="${THEME_NGINX_DIR}"
    local preview_path="${THEME_PREVIEW_PATH:-/drahost-preview/}"
    preview_path="/${preview_path#/}"
    [[ "$preview_path" == */ ]] || preview_path="${preview_path}/"
    if dry_run_skip "write Nginx snippet for the theme preview"; then return 0; fi
    mkdir -p "$dir"
    chmod 755 "$dir"
    TPL_THEME_PREVIEW_NO_SLASH="${preview_path%/}" \
        TPL_THEME_PREVIEW_PATH="$preview_path" \
        TPL_THEME_DEPLOY_DIR="$THEME_DEPLOY_DIR" \
        render_template "${DRAHOST_ROOT_DIR}/assets/templates/nginx-theme-preview.conf.tpl" > "${DRAHOST_TMP}/theme-preview.conf"
    write_file_mode "${dir}/drahost-preview.conf" 644 root:root < "${DRAHOST_TMP}/theme-preview.conf" || return 1
    return 0
}

theme_remove_nginx_snippet() {
    if dry_run_skip "remove theme preview Nginx snippet"; then return 0; fi
    rm -f "${THEME_NGINX_DIR}/drahost-preview.conf"
}

theme_reload_nginx() {
    if ! command -v nginx >/dev/null 2>&1; then
        warn "Nginx is not installed yet; theme preview snippet will be activated with the Panel vhost."
        return 0
    fi
    if ! run_logged "nginx config test (theme preview)" nginx -t; then
        warn "Nginx configuration test failed after writing the theme preview snippet."
        return 1
    fi
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet nginx 2>/dev/null; then
        run_logged "reload nginx (theme preview)" systemctl reload nginx || return 1
    fi
    return 0
}

# Deploy the static preview from the source checkout. Returns 0 on success.
theme_deploy_static_preview() {
    local src="${THEME_SRC_DIR}" index=""
    if [[ -f "${src}/index.html" ]]; then index="${src}/index.html"
    elif [[ -f "${src}/public/index.html" ]]; then index="${src}/public/index.html"; fi
    if [[ -z "$index" ]]; then
        warn "Theme repository has no index.html; nothing to deploy as a static preview."
        return 1
    fi
    if dry_run_skip "deploy static DraHost UI preview to ${THEME_DEPLOY_DIR}"; then return 0; fi

    local backup="" deploy_tmp="${THEME_DEPLOY_DIR}.new.$$"
    backup=$(theme_backup_current || true)

    rm -rf "$deploy_tmp"
    mkdir -p "$deploy_tmp"
    # Copy the source tree (without VCS metadata or the repo's deploy/ updater)
    if ! (cd "$src" && tar --exclude='.git' --exclude='./deploy' -cf - .) | (cd "$deploy_tmp" && tar -xf -); then
        rm -rf "$deploy_tmp"
        warn "Could not copy theme source into the deployment directory."
        return 1
    fi
    local index_rel="${index#"${src}"/}"
    if ! theme_patch_index "${src}/${index_rel}" "${deploy_tmp}/${index_rel}" "$PANEL_DOMAIN" "https://${PANEL_DOMAIN}"; then
        rm -rf "$deploy_tmp"
        [[ -n "$backup" ]] && warn "Previous theme preview preserved at ${backup}."
        return 1
    fi
    # Remove the repo's updater from the deployed copy; it must never be scheduled.
    rm -f "${deploy_tmp}/deploy/drahost-update.sh" 2>/dev/null || true
    rmdir "${deploy_tmp}/deploy" 2>/dev/null || true
    find "$deploy_tmp" -type d -exec chmod 755 {} + 2>/dev/null || true
    find "$deploy_tmp" -type f -exec chmod 644 {} + 2>/dev/null || true

    local old="${THEME_DEPLOY_DIR}.old.$$"
    rm -rf "$old"
    if [[ -d "$THEME_DEPLOY_DIR" ]]; then mv "$THEME_DEPLOY_DIR" "$old" || { rm -rf "$deploy_tmp"; return 1; }; fi
    if ! mv "$deploy_tmp" "$THEME_DEPLOY_DIR"; then
        [[ -d "$old" ]] && mv "$old" "$THEME_DEPLOY_DIR"
        rm -rf "$deploy_tmp"
        return 1
    fi
    rm -rf "$old"

    if ! theme_write_nginx_snippet || ! theme_reload_nginx; then
        warn "Failed to activate the theme preview in Nginx; rolling back."
        rm -rf "$THEME_DEPLOY_DIR" 2>/dev/null || true
        if [[ -n "$backup" ]]; then theme_restore_backup "$backup" || true; fi
        return 1
    fi
    THEME_LAST_BACKUP="$backup"
    return 0
}

theme_verify_preview() {
    local scheme="${1:-http}" port="${2:-80}" preview_path
    preview_path="${THEME_PREVIEW_PATH:-/drahost-preview/}"
    preview_path="/${preview_path#/}"
    [[ "$preview_path" == */ ]] || preview_path="${preview_path}/"
    local body="${DRAHOST_TMP}/theme-preview.html" code attempt
    for attempt in 1 2 3; do
        code=$(curl -sS -L -o "$body" -w '%{http_code}' --connect-timeout 5 --max-time 20 \
            --resolve "${PANEL_DOMAIN}:${port}:127.0.0.1" "${scheme}://${PANEL_DOMAIN}${preview_path}" 2>/dev/null || true)
        if [[ "$code" == "200" ]] && grep -q 'drahost-preview-notice' "$body" 2>/dev/null; then
            return 0
        fi
        # A `systemctl reload nginx` right before this check can still be
        # finishing; retry briefly before reporting a failure.
        if (( attempt < 3 )); then sleep 1; fi
    done
    DRAHOST_LAST_ERROR="theme preview check failed (HTTP ${code:-none} at ${preview_path})"
    return 1
}

theme_record_state() {
    local status="$1" summary="$2"
    THEME_STATUS="$status"
    config_set THEME_STATUS "$status"
    config_set THEME_DEPLOY_SUMMARY "$summary"
    if [[ -n "${THEME_COMMIT:-}" ]]; then config_set THEME_COMMIT "$THEME_COMMIT"; fi
}

# ---------------------------------------------------------------------------
# Stage entry point (fresh install / resume)
# ---------------------------------------------------------------------------
theme_stage() {
    local mode="${THEME_MODE:-auto}"
    if [[ "$mode" == "skip" ]]; then
        info "Theme mode is 'skip': DraHost UI integration skipped by configuration."
        theme_record_state skipped "skipped by configuration (THEME_MODE=skip)"
        return 0
    fi
    if dry_run_skip "fetch, classify and deploy the DraHost theme repository"; then
        THEME_COMMIT="${THEME_COMMIT:-dryrun0000000}"
        theme_record_state preview "would deploy static preview from ${THEME_REPO_URL}"
        return 0
    fi

    if ! theme_fetch_source; then
        if [[ "$mode" == "preview" ]]; then
            die "Could not fetch the DraHost theme repository (${THEME_REPO_URL}). Set THEME_MODE=skip to install without it." 5
        fi
        warn "Could not fetch the DraHost theme repository; continuing without the optional UI preview (use --update --theme later)."
        theme_record_state skipped "theme repository could not be fetched"
        return 0
    fi

    THEME_COMMIT=$(theme_source_commit)
    THEME_KIND=$(theme_classify_dir "$THEME_SRC_DIR")
    log_info "Theme source ${THEME_REPO_URL} @ ${THEME_COMMIT:-unknown}: classified as '${THEME_KIND}'."
    ok "Theme repository inspected: commit ${THEME_COMMIT:-unknown}, type ${THEME_KIND}."

    case "$THEME_KIND" in
        static)
            warn "The DraHost theme repository is a static HTML prototype, not a Pterodactyl Blade theme."
            warn "Deploying it as a clearly-labelled preview at ${THEME_PREVIEW_PATH:-/drahost-preview/}; the real Panel is not replaced."
            if ! theme_deploy_static_preview; then
                if [[ "$mode" == "preview" ]]; then
                    die "Failed to deploy the DraHost static preview." 5
                fi
                warn "Theme preview deployment failed; continuing without it."
                theme_record_state failed "static preview deployment failed"
                return 0
            fi
            if theme_verify_preview http 80; then
                ok "Static preview available at http://${PANEL_DOMAIN}${THEME_PREVIEW_PATH:-/drahost-preview/} (HTTPS after the SSL stage)."
            else
                warn "Theme preview deployed but local check failed: ${DRAHOST_LAST_ERROR:-unknown}"
                if [[ "$mode" == "preview" ]]; then
                    die "Theme preview verification failed: ${DRAHOST_LAST_ERROR:-unknown}" 5
                fi
            fi
            theme_record_state preview "static preview at ${THEME_PREVIEW_PATH:-/drahost-preview/} (demo UI, not a functional Pterodactyl theme)"
            ;;
        blade)
            warn "Theme repository contains Blade templates. DraHost Installer does not automatically overwrite Panel Blade views."
            warn "Source preserved at ${THEME_SRC_DIR}; integrate manually or use the static preview repository."
            theme_record_state unsupported "repository contains Blade templates; automatic installation skipped (source preserved at ${THEME_SRC_DIR})"
            ;;
        *)
            warn "Theme repository contents are not a recognized static UI or Blade theme (type: ${THEME_KIND}); nothing deployed. Source preserved at ${THEME_SRC_DIR}."
            theme_record_state unsupported "unrecognized theme repository contents (${THEME_KIND}); source preserved at ${THEME_SRC_DIR}"
            ;;
    esac
    config_set THEME_KIND "$THEME_KIND"
    return 0
}

# Update the theme preview (used by update.sh). Returns non-zero on failure,
# in which case the previous preview is restored.
theme_update() {
    local mode="${THEME_MODE:-auto}"
    if [[ "$mode" == "skip" ]]; then
        info "THEME_MODE=skip: not updating the theme."
        return 0
    fi
    if dry_run_skip "update the DraHost theme preview"; then return 0; fi
    local previous_backup=""
    if [[ -d "$THEME_DEPLOY_DIR" ]]; then
        previous_backup=$(theme_backup_current || true)
    fi
    if ! theme_fetch_source; then
        warn "Could not fetch the theme repository."
        return 1
    fi
    THEME_COMMIT=$(theme_source_commit)
    THEME_KIND=$(theme_classify_dir "$THEME_SRC_DIR")
    if [[ "$THEME_KIND" != "static" ]]; then
        warn "Theme repository is now classified as '${THEME_KIND}' (expected static). The theme preview was not modified."
        return 1
    fi
    if ! theme_deploy_static_preview; then
        [[ -n "$previous_backup" ]] && theme_restore_backup "$previous_backup" || true
        return 1
    fi
    # Verify over HTTPS when the Panel certificate is already active.
    local check_ok=0
    if declare -F cert_exists_for >/dev/null 2>&1 && cert_exists_for "$PANEL_DOMAIN" 2>/dev/null; then
        if theme_verify_preview https 443; then check_ok=1; else check_ok=0; fi
    else
        if theme_verify_preview http 80; then check_ok=1; else check_ok=0; fi
    fi
    if (( ! check_ok )); then
        warn "Updated theme preview failed verification; restoring previous preview."
        if [[ -n "$previous_backup" ]]; then
            theme_restore_backup "$previous_backup" || warn "Could not restore previous theme preview from ${previous_backup}."
        else
            rm -rf "$THEME_DEPLOY_DIR"
            theme_remove_nginx_snippet || true
            theme_reload_nginx || true
        fi
        return 1
    fi
    config_set THEME_COMMIT "$THEME_COMMIT"
    theme_record_state preview "static preview at ${THEME_PREVIEW_PATH:-/drahost-preview/} (demo UI, not a functional Pterodactyl theme)"
    config_set THEME_KIND "$THEME_KIND"
    ok "DraHost theme preview updated to commit ${THEME_COMMIT:-unknown}."
    return 0
}

# Used by backup/restore when config specifies a different deploy dir.
theme_reset_runtime() {
    THEME_SRC_DIR="${THEME_SRC_DIR:-/opt/drahost-theme}"
    THEME_STATUS=""
}
