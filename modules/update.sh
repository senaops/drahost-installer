#!/usr/bin/env bash
# DraHost Installer - update workflow.
#  - checks installer and Panel versions
#  - backs up before changing anything
#  - updates the theme preview and eggs with per-component rollback
#  - updates Panel only within the Pterodactyl 1.x series, requires explicit
#    opt-in/confirmation and rolls back files + database if post-update checks fail
#  - never silently upgrades to Pterodactyl 2.x

UPDATE_PRE_BACKUP_DIR=""
UPDATE_CONFIRM="${DRAHOST_UPDATE_CONFIRM:-}"

update_semver_gt() {
    # returns 0 when $1 > $2 (semver x.y.z)
    local a="$1" b="$2"
    [[ "$a" == "$b" ]] && return 1
    [[ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n 1)" == "$a" ]]
}

update_confirm() {
    local what="$1"
    if [[ "$UPDATE_CONFIRM" == "UPDATE" ]]; then
        return 0
    fi
    if (( DRAHOST_NONINTERACTIVE )); then
        err "Updating ${what} in non-interactive mode requires DRAHOST_UPDATE_CONFIRM=UPDATE."
        return 1
    fi
    confirm_typed "You are about to update ${what}. A backup will be created first." "UPDATE"
}

update_check_versions() {
    local latest_installer="" panel_info=""
    printf '%sVersion check%s\n' "${C_BOLD}" "$C_RESET"
    printf '  Installed installer : %s\n' "${DRAHOST_VERSION:-unknown}"
    latest_installer=$(curl -fsSL --connect-timeout 10 --max-time 20 \
        -H 'Accept: application/vnd.github+json' -H 'User-Agent: DraHost-Installer' \
        "https://api.github.com/repos/${DRAHOST_REPO}/releases/latest" 2>/dev/null \
        | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin); t=(d.get("tag_name") or "").lstrip("v")
    print(t if t and t[0].isdigit() else "")
except Exception: print("")' 2>/dev/null || true)
    if [[ -n "$latest_installer" ]]; then
        if update_semver_gt "$latest_installer" "${DRAHOST_VERSION:-0.0.0}"; then
            printf '  Latest installer    : %s (update available: install.sh --update --self)\n' "$latest_installer"
        else
            printf '  Latest installer    : %s (up to date)\n' "$latest_installer"
        fi
    else
        printf '  Latest installer    : could not check (no published release or offline)\n'
    fi
    panel_info=$(update_panel_latest_info 2>/dev/null || true)
    if [[ -n "$panel_info" ]]; then
        local pver="${panel_info%%|*}"
        local current="${PANEL_INSTALLED_VERSION:-${PANEL_VERSION:-unknown}}"
        if update_semver_gt "$pver" "$current"; then
            printf '  Panel installed     : v%s\n' "$current"
            printf '  Latest Panel 1.x    : v%s (opt-in update: install.sh --update --panel)\n' "$pver"
        else
            printf '  Panel installed     : v%s (latest 1.x is v%s; Pterodactyl 2.x is intentionally not offered)\n' "$current" "$pver"
        fi
    else
        printf '  Latest Panel 1.x    : could not check (offline or API unavailable)\n'
    fi
    return 0
}

# Echoes "version|asset_url|sha256" for the newest non-prerelease 1.x release.
update_panel_latest_info() {
    curl -fsSL --connect-timeout 10 --max-time 25 \
        -H 'Accept: application/vnd.github+json' -H 'User-Agent: DraHost-Installer' \
        "https://api.github.com/repos/${PANEL_REPO}/releases?per_page=30" 2>/dev/null \
        | python3 -c '
import json, re, sys
try:
    releases = json.load(sys.stdin)
except Exception:
    sys.exit(1)
best = None
for rel in releases:
    if rel.get("draft") or rel.get("prerelease"):
        continue
    tag = (rel.get("tag_name") or "").strip()
    m = re.fullmatch(r"v?(1)\.(\d+)\.(\d+)", tag)
    if not m:
        continue
    ver = (int(m.group(2)), int(m.group(3)))
    key = (1, ver[0], ver[1])
    if best is None or key > best[0]:
        best = (key, tag.lstrip("v"), rel)
if best is None:
    sys.exit(1)
_, version, rel = best
asset = None
for a in rel.get("assets", []):
    if a.get("name") == "panel.tar.gz":
        asset = a; break
if asset is None:
    sys.exit(1)
digest = (asset.get("digest") or "")
sha = digest.split(":", 1)[1] if digest.startswith("sha256:") else ""
url = asset.get("browser_download_url", "")
print("{}|{}|{}".format(version, url, sha))
'
}

update_self() {
    info "Checking for installer updates..."
    local latest="" asset_url="" sha=""
    local rel_json
    rel_json=$(curl -fsSL --connect-timeout 10 --max-time 20 \
        -H 'Accept: application/vnd.github+json' -H 'User-Agent: DraHost-Installer' \
        "https://api.github.com/repos/${DRAHOST_REPO}/releases/latest" 2>/dev/null || true)
    if [[ -z "$rel_json" ]]; then
        warn "Could not reach the release API for ${DRAHOST_REPO}; self-update skipped. No changes made."
        return 1
    fi
    latest=$(python3 -c 'import json,sys
try:
    d=json.loads(sys.argv[1]); print((d.get("tag_name") or "").lstrip("v"))
except Exception: print("")' "$rel_json" 2>/dev/null || true)
    if [[ -z "$latest" ]]; then
        warn "No published release found for ${DRAHOST_REPO}. Self-update skipped."
        return 1
    fi
    if ! update_semver_gt "$latest" "${DRAHOST_VERSION:-0.0.0}"; then
        ok "Installer is already up to date (v${DRAHOST_VERSION:-unknown}; latest v${latest})."
        return 0
    fi
    # Prefer a release asset with a GitHub-provided sha256 digest.
    local asset_info
    asset_info=$(python3 -c 'import json,sys
d=json.loads(sys.argv[1])
for a in d.get("assets", []):
    if a.get("name") == "drahost-installer.tar.gz":
        dig=(a.get("digest") or "")
        print(a.get("browser_download_url","")+"|"+(dig.split(":",1)[1] if dig.startswith("sha256:") else ""))
        break' "$rel_json" 2>/dev/null || true)
    asset_url="${asset_info%%|*}"
    sha="${asset_info#*|}"
    if [[ -z "$asset_url" ]]; then
        asset_url="https://github.com/${DRAHOST_REPO}/archive/refs/tags/v${latest}.tar.gz"
        sha="${DRAHOST_SELF_SHA256:-}"
    fi
    if [[ -z "$sha" && -n "${DRAHOST_SELF_SHA256:-}" ]]; then sha="$DRAHOST_SELF_SHA256"; fi
    if [[ -z "$sha" ]]; then
        err "Cannot verify the installer update download: the release provides no SHA256 digest and DRAHOST_SELF_SHA256 is not set. Refusing to install unverified code."
        return 1
    fi
    if dry_run_skip "self-update installer v${DRAHOST_VERSION:-?} -> v${latest} from ${asset_url} (sha256 verified)"; then
        return 0
    fi
    # Do not overwrite a git working tree.
    local target="${DRAHOST_INSTALLER_DIR:-/opt/drahost-installer}"
    if [[ -d "${DRAHOST_ROOT_DIR}/.git" ]]; then
        warn "This installer is running from a git checkout (${DRAHOST_ROOT_DIR}); use 'git pull' to update it instead of --self."
        return 1
    fi
    if ! update_confirm "DraHost Installer v${DRAHOST_VERSION:-?} -> v${latest} at ${target}"; then
        warn "Installer self-update cancelled."
        return 1
    fi
    local work archive extract
    work=$(mktemp -d "${DRAHOST_TMP:-/tmp}/self-update.XXXXXX")
    chmod 700 "$work"
    archive="${work}/installer.tar.gz"
    if ! download_verified "$asset_url" "$archive" "$sha" "DraHost Installer v${latest}"; then
        rm -rf "$work"
        err "Installer update download failed: ${DRAHOST_LAST_ERROR:-unknown}"
        return 1
    fi
    mkdir -p "${work}/extract"
    if ! tar -xzf "$archive" -C "${work}/extract"; then
        rm -rf "$work"
        err "Extracted installer archive is corrupt."
        return 1
    fi
    extract="${work}/extract"
    if [[ ! -f "${extract}/install.sh" ]]; then
        local single
        single=$(find "$extract" -mindepth 1 -maxdepth 1 -type d | head -1)
        if [[ -n "$single" && -f "${single}/install.sh" ]]; then extract="$single"; else
            rm -rf "$work"; err "Downloaded archive does not contain install.sh."; return 1
        fi
    fi
    if [[ ! -f "${extract}/lib/core.sh" || ! -f "${extract}/VERSION" ]]; then
        rm -rf "$work"
        err "Downloaded archive is missing expected installer files."
        return 1
    fi
    mkdir -p "$(dirname "$target")"
    local prev="${target}.prev"
    rm -rf "$prev"
    if [[ -d "$target" ]]; then mv "$target" "$prev" || { rm -rf "$work"; return 1; }; fi
    if ! mv "$extract" "$target"; then
        [[ -d "$prev" ]] && mv "$prev" "$target"
        rm -rf "$work"
        err "Could not install the updated files into ${target}; previous version restored."
        return 1
    fi
    chmod 755 "${target}/install.sh"
    rm -rf "$work"
    ok "DraHost Installer updated to v${latest} in ${target}. Previous version kept at ${prev} (not removed)."
    info "The new version takes effect the next time the installer runs."
    return 0
}

update_panel_rollback() {
    local backup_dir="$1" rollback_dir="$2" reason="$3"
    warn "Panel update failed (${reason}); rolling back files and database..."
    if [[ -n "$rollback_dir" && -d "$rollback_dir" ]]; then
        rm -rf "${PANEL_DIR}.failed-update.$$"
        if [[ -d "$PANEL_DIR" ]]; then mv "$PANEL_DIR" "${PANEL_DIR}.failed-update.$$"; fi
        if mv "$rollback_dir" "$PANEL_DIR"; then
            rm -rf "${PANEL_DIR}.failed-update.$$"
        else
            warn "Could not move previous Panel files back; attempting archive restore."
            _backup_restore_panel_files "$backup_dir" || warn "Archive restore also failed!"
        fi
    else
        _backup_restore_panel_files "$backup_dir" || warn "Could not restore Panel files from backup!"
    fi
    if [[ -f "${backup_dir}/database.sql" ]]; then
        _backup_restore_db "$backup_dir" || warn "Could not restore the database from ${backup_dir}!"
    fi
    chown -R "${PANEL_USER:-www-data}:${PANEL_GROUP:-www-data}" "$PANEL_DIR" 2>/dev/null || true
    if [[ -f "${PANEL_DIR}/.env" ]]; then chmod 640 "${PANEL_DIR}/.env" 2>/dev/null || true; fi
    run_in_dir_logged "bring Panel back up after rollback" "$PANEL_DIR" "$PHP_BIN" artisan up --no-interaction >/dev/null 2>&1 || true
    run_in_dir_logged "clear caches after rollback" "$PANEL_DIR" "$PHP_BIN" artisan optimize:clear --no-interaction >/dev/null 2>&1 || true
    systemctl restart "php${PHP_VERSION}-fpm" >/dev/null 2>&1 || true
    systemctl reload nginx >/dev/null 2>&1 || true
    systemctl restart pteroq >/dev/null 2>&1 || true
    warn "Rollback finished. Database and Panel files were restored from ${backup_dir}."
}

_update_panel_health() {
    sleep 2
    if cert_exists_for "$PANEL_DOMAIN" 2>/dev/null; then
        panel_check_http_local https 443
    else
        panel_check_http_local http 80
    fi
}

update_panel() {
    local requested="${1:-}" current backup_dir="" info_line="" target_version="" url="" sha=""
    if [[ ! -f "${PANEL_DIR}/artisan" ]] || ! panel_is_ours; then
        err "No DraHost-managed Panel installation found at ${PANEL_DIR}; refusing to update."
        return 1
    fi
    current="${PANEL_INSTALLED_VERSION:-$(config_get PANEL_INSTALLED_VERSION 2>/dev/null || echo "$PANEL_VERSION")}"
    if [[ -n "$requested" ]]; then
        requested="${requested#v}"
        if [[ ! "$requested" =~ ^1\.[0-9]+\.[0-9]+$ ]]; then
            if [[ "$requested" =~ ^2\.[0-9]+\.[0-9]+$ ]]; then
                err "Pterodactyl ${requested} is a different major release (2.x). DraHost Installer will not silently migrate to it. Update stays within 1.x."
            else
                err "Unsupported Panel target version '${requested}'. Only stable Pterodactyl 1.x versions (e.g. 1.15.4) are supported."
            fi
            return 1
        fi
        info_line=$(update_panel_latest_info 2>/dev/null || true)
        # Fetch asset URL for the requested 1.x version if it is newer than installed.
        url="https://github.com/${PANEL_REPO}/releases/download/v${requested}/panel.tar.gz"
        sha=""
        local rel_json
        rel_json=$(curl -fsSL --connect-timeout 10 --max-time 25 \
            -H 'Accept: application/vnd.github+json' -H 'User-Agent: DraHost-Installer' \
            "https://api.github.com/repos/${PANEL_REPO}/releases/tags/v${requested}" 2>/dev/null || true)
        sha=$(python3 -c 'import json,sys
try:
    d=json.loads(sys.argv[1])
    for a in d.get("assets", []):
        if a.get("name") == "panel.tar.gz":
            dig=a.get("digest") or ""
            if dig.startswith("sha256:"): print(dig.split(":",1)[1])
            break
except Exception: pass' "$rel_json" 2>/dev/null || true)
        target_version="$requested"
    else
        info_line=$(update_panel_latest_info 2>/dev/null || true)
        if [[ -z "$info_line" ]]; then
            warn "Could not determine the latest Pterodactyl 1.x release (offline or API failure)."
            return 1
        fi
        IFS='|' read -r target_version url sha <<< "$info_line"
    fi
    if [[ -n "${PANEL_UPDATE_SHA256:-}" ]]; then sha="$PANEL_UPDATE_SHA256"; fi
    if [[ -z "$sha" ]]; then
        err "No SHA256 digest is available for Pterodactyl v${target_version} panel.tar.gz. Refusing to install an unverified release. Set PANEL_UPDATE_SHA256=<sha256> to provide a trusted digest."
        return 1
    fi
    if [[ "$target_version" == "$current" ]] || ! update_semver_gt "$target_version" "$current"; then
        ok "Panel is already up to date (installed v${current}; latest 1.x v${target_version})."
        return 0
    fi
    info "Panel update available: v${current} -> v${target_version} (same 1.x series)."
    if dry_run_skip "update Panel v${current} -> v${target_version} (backup, maintenance mode, staged files, migrations, verify, rollback on failure)"; then
        return 0
    fi
    if ! update_confirm "Pterodactyl Panel v${current} -> v${target_version}"; then
        warn "Panel update cancelled; nothing was changed."
        return 1
    fi

    backup_dir="${UPDATE_PRE_BACKUP_DIR:-}"
    if [[ -z "$backup_dir" || ! -f "${backup_dir}/database.sql" || ! -f "${backup_dir}/panel-files.tar.gz" ]]; then
        if ! backup_create "pre-update" "before Panel v${current} -> v${target_version}"; then
            err "Pre-update backup failed; aborting Panel update."
            return 1
        fi
        backup_dir="$BACKUP_LAST_DIR"
        if [[ ! -f "${backup_dir}/database.sql" || ! -f "${backup_dir}/panel-files.tar.gz" ]]; then
            err "Pre-update backup at ${backup_dir} is incomplete (missing database or Panel files). Aborting Panel update."
            return 1
        fi
    fi
    ok "Pre-update backup verified at ${backup_dir}."

    local work="${DRAHOST_TMP}/panel-update"
    rm -rf "$work"
    mkdir -p "$work"; chmod 700 "$work"
    local archive="${work}/panel-${target_version}.tar.gz"
    if ! download_verified "$url" "$archive" "$sha" "Pterodactyl Panel v${target_version}"; then
        err "Panel update download failed: ${DRAHOST_LAST_ERROR:-unknown}. Nothing was changed."
        return 1
    fi

    # Enter maintenance mode (best effort; tracked so we always bring it back).
    if ! run_in_dir_logged "enable Panel maintenance mode" "$PANEL_DIR" "$PHP_BIN" artisan down --retry=60 --no-interaction >/dev/null 2>&1; then
        log_warn "php artisan down returned non-zero; continuing (maintenance mode may already be active)."
    fi

    local raw="${work}/raw" stage="${work}/stage"
    mkdir -p "$raw"
    if ! tar -xzf "$archive" -C "$raw"; then
        run_in_dir_logged "leave maintenance mode" "$PANEL_DIR" "$PHP_BIN" artisan up --no-interaction >/dev/null 2>&1 || true
        err "Downloaded Panel archive could not be extracted. Live installation untouched."
        return 1
    fi
    if [[ -f "${raw}/artisan" ]]; then
        stage="$raw"
    else
        local top
        top=$(find "$raw" -mindepth 1 -maxdepth 1 -type d | head -1)
        if [[ -n "$top" && -f "${top}/artisan" ]]; then stage="$top"; else
            run_in_dir_logged "leave maintenance mode" "$PANEL_DIR" "$PHP_BIN" artisan up --no-interaction >/dev/null 2>&1 || true
            err "Panel update archive does not contain a Pterodactyl Panel (missing artisan). Live installation untouched."
            return 1
        fi
    fi

    # Carry over runtime state from the live installation: .env, storage, and
    # any custom public assets that the release does not ship.
    cp -a "${PANEL_DIR}/.env" "${stage}/.env" || { run_in_dir_logged "leave maintenance mode" "$PANEL_DIR" "$PHP_BIN" artisan up --no-interaction >/dev/null 2>&1 || true; err "Could not stage .env"; return 1; }
    mkdir -p "${stage}/storage"
    cp -a "${PANEL_DIR}/storage/." "${stage}/storage/" 2>/dev/null || true
    rm -rf "${stage}/bootstrap/cache/"* 2>/dev/null || true

    local composer_bin
    composer_bin=$(command -v composer 2>/dev/null || true)
    if [[ -z "$composer_bin" ]]; then
        run_in_dir_logged "leave maintenance mode" "$PANEL_DIR" "$PHP_BIN" artisan up --no-interaction >/dev/null 2>&1 || true
        err "Composer is not installed; cannot update the Panel."
        return 1
    fi
    if ! run_in_dir_logged "composer install (staged update)" "$stage" \
        env COMPOSER_ALLOW_SUPERUSER=1 COMPOSER_HOME="${DRAHOST_TMP}/composer" COMPOSER_CACHE_DIR="${DRAHOST_TMP}/composer-cache" \
        "$PHP_BIN" "$composer_bin" install --no-dev --optimize-autoloader --no-interaction --no-progress --prefer-dist; then
        run_in_dir_logged "leave maintenance mode" "$PANEL_DIR" "$PHP_BIN" artisan up --no-interaction >/dev/null 2>&1 || true
        err "composer install failed for the staged update. Live installation untouched. Output: $(printf '%s' "${DRAHOST_LAST_ERROR:-}" | tail -c 500)"
        return 1
    fi

    chown -R "${PANEL_USER}:${PANEL_GROUP}" "$stage" || true
    chown root:"${PANEL_GROUP}" "${stage}/.env" 2>/dev/null || true
    chmod 640 "${stage}/.env"

    local rollback_dir="${PANEL_DIR}.update-rollback.$$"
    rm -rf "$rollback_dir"
    if ! mv "$PANEL_DIR" "$rollback_dir" || ! mv "$stage" "$PANEL_DIR"; then
        [[ -d "$rollback_dir" && ! -d "$PANEL_DIR" ]] && mv "$rollback_dir" "$PANEL_DIR"
        run_in_dir_logged "leave maintenance mode" "$PANEL_DIR" "$PHP_BIN" artisan up --no-interaction >/dev/null 2>&1 || true
        err "Could not swap the staged Panel files into place. Live installation was restored."
        return 1
    fi
    ok "Panel v${target_version} files staged into ${PANEL_DIR}; running migrations..."

    if ! run_in_dir_logged "run Panel migrations (update to v${target_version})" "$PANEL_DIR" "$PHP_BIN" artisan migrate --force --no-interaction; then
        update_panel_rollback "$backup_dir" "$rollback_dir" "migrations failed"
        if _update_panel_health; then
            err "Panel update to v${target_version} failed during migrations. Rolled back to v${current}; the Panel is healthy again."
        else
            err "Panel update failed during migrations AND the rolled-back Panel is unhealthy. Restore manually: install.sh --restore '${backup_dir}'"
        fi
        return 1
    fi
    run_in_dir_logged "clear Panel caches after update" "$PANEL_DIR" "$PHP_BIN" artisan optimize:clear --no-interaction >/dev/null 2>&1 || true
    run_in_dir_logged "restart queue workers after update" "$PANEL_DIR" "$PHP_BIN" artisan queue:restart --no-interaction >/dev/null 2>&1 || true
    systemctl restart pteroq >/dev/null 2>&1 || warn "Could not restart pteroq after update."

    if ! _update_panel_health; then
        local reason="health check failed: ${DRAHOST_LAST_ERROR:-unknown}"
        update_panel_rollback "$backup_dir" "$rollback_dir" "$reason"
        if _update_panel_health; then
            err "Panel update to v${target_version} failed verification. Rolled back to v${current}; the Panel is healthy again."
        else
            err "Panel update failed verification AND the rolled-back Panel is unhealthy. Restore manually: install.sh --restore '${backup_dir}'"
        fi
        return 1
    fi

    # Make sure maintenance mode is off in the updated install and re-check.
    run_in_dir_logged "leave maintenance mode" "$PANEL_DIR" "$PHP_BIN" artisan up --no-interaction >/dev/null 2>&1 || true
    if ! _update_panel_health; then
        local reason="health check failed after leaving maintenance mode"
        update_panel_rollback "$backup_dir" "$rollback_dir" "$reason"
        err "Panel update to v${target_version} failed after leaving maintenance mode; rolled back to v${current}."
        return 1
    fi

    rm -rf "$rollback_dir" "${PANEL_DIR}.failed-update.$$" 2>/dev/null || true
    config_set PANEL_VERSION "$target_version"
    config_set PANEL_INSTALLED_VERSION "$target_version"
    PANEL_VERSION="$target_version"
    PANEL_INSTALLED_VERSION="$target_version"
    ok "Panel updated to v${target_version}, migrations applied and health check passed."
    info "Pre-update backup kept at ${backup_dir}. If anything looks wrong: install.sh --restore '${backup_dir}'"
    info "Eggs and theme were not changed by the Panel update; run 'install.sh --update --eggs' / '--theme' if desired."
    return 0
}

update_run() {
    local do_check=0 do_self=0 do_theme=0 do_eggs=0 do_panel=0 panel_version="" any_flag=0
    while (( $# > 0 )); do
        case "$1" in
            --check) do_check=1; any_flag=1 ;;
            --self) do_self=1; any_flag=1 ;;
            --theme) do_theme=1; any_flag=1 ;;
            --eggs) do_eggs=1; any_flag=1 ;;
            --panel) do_panel=1; any_flag=1 ;;
            --panel=*) do_panel=1; panel_version="${1#--panel=}"; any_flag=1 ;;
            --all) do_theme=1; do_eggs=1; do_panel=1; any_flag=1 ;;
            --help|-h)
                printf 'Usage: install.sh --update [--check] [--self] [--theme] [--eggs] [--panel[=1.x.y]] [--all]\n'
                return 0 ;;
            *) err "Unknown update option: $1"; return 2 ;;
        esac
        shift
    done
    if (( ! any_flag )); then
        do_theme=1
        do_eggs=1
    fi
    if (( do_check )); then
        update_check_versions
        if (( ! do_self && ! do_theme && ! do_eggs && ! do_panel )); then
            return 0
        fi
    fi

    local failures=0
    if (( do_self )); then
        update_self || failures=$((failures + 1))
    fi

    # One consistent backup before any component mutation.
    if (( do_theme || do_eggs || do_panel )); then
        if dry_run_skip "create pre-update backup before component updates"; then
            : # dry-run: individual steps also print their planned actions
        else
            if backup_create "pre-update" "before update (theme=${do_theme} eggs=${do_eggs} panel=${do_panel})"; then
                UPDATE_PRE_BACKUP_DIR="$BACKUP_LAST_DIR"
                ok "Pre-update backup: ${UPDATE_PRE_BACKUP_DIR}"
            else
                err "Pre-update backup failed. Aborting updates; nothing was changed."
                return 1
            fi
        fi
    fi

    if (( do_theme )); then
        if declare -F theme_update >/dev/null 2>&1; then
            theme_update || { err "Theme update failed (previous preview restored where possible)."; failures=$((failures + 1)); }
        else
            err "Theme module is not loaded."; failures=$((failures + 1))
        fi
    fi
    if (( do_eggs )); then
        if declare -F eggs_update >/dev/null 2>&1; then
            eggs_update || { err "Egg update failed. Existing eggs were backed up under ${BACKUP_DIR}/eggs/; nothing was deleted."; failures=$((failures + 1)); }
        else
            err "Eggs module is not loaded."; failures=$((failures + 1))
        fi
    fi
    if (( do_panel )); then
        update_panel "$panel_version" || failures=$((failures + 1))
    fi

    if (( failures > 0 )); then
        err "Update finished with ${failures} failed action(s). Review the log: ${DRAHOST_LOG_FILE:-$LOG_DIR}"
        return 1
    fi
    ok "Update finished successfully."
    return 0
}
