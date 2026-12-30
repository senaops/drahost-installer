#!/usr/bin/env bash
# DraHost Installer - dependency installation for Ubuntu 22.04 / 24.04.
# Package versions are chosen per OS release (official Pterodactyl guidance).

APT_OPTS=(-o DPKG::Lock::Timeout=180 -o Acquire::Retries=3)
PHP_BIN=""
BASE_PACKAGES=(software-properties-common curl apt-transport-https ca-certificates gnupg lsb-release tar unzip git cron ufw python3 openssl dnsutils jq)
REDIS_KEYRING="/usr/share/keyrings/redis-archive-keyring.gpg"
REDIS_LIST="/etc/apt/sources.list.d/redis.list"
DOCKER_KEYRING="/etc/apt/keyrings/docker.gpg"
DOCKER_LIST="/etc/apt/sources.list.d/docker.list"

requirements_php_packages() {
    local v="${1:-$PHP_VERSION}"
    printf '%s\n' \
        "php${v}-cli" "php${v}-common" "php${v}-fpm" "php${v}-mysql" "php${v}-mbstring" \
        "php${v}-bcmath" "php${v}-xml" "php${v}-curl" "php${v}-gd" "php${v}-zip"
}

requirements_php_repo_needed() {
    # Ubuntu 22.04 ships PHP 8.1; Pterodactyl 1.15 requires PHP 8.2/8.3.
    # Ubuntu 24.04 ships PHP 8.3 in the official repositories.
    [[ "${OS_ID:-ubuntu}" == "ubuntu" && "${OS_VERSION_ID:-}" == "22.04" ]]
}

requirements_required_php_extensions() {
    printf '%s\n' json mbstring openssl PDO pdo_mysql posix zip gd bcmath xml curl tokenizer dom
}

# Print required PHP extensions missing from the given PHP binary (one per line).
# Extension names are compared case-insensitively because `php -m` prints some
# extensions in upper case (for example PDO).
requirements_php_missing_extensions() {
    local php_bin="${1:-${PHP_BIN:-php}}"
    local ext loaded
    loaded=$("$php_bin" -m 2>/dev/null | tr '[:upper:]' '[:lower:]')
    while IFS= read -r ext; do
        [[ -z "$ext" ]] && continue
        if ! grep -qx "${ext,,}" <<< "$loaded"; then
            printf '%s\n' "$ext"
        fi
    done < <(requirements_required_php_extensions)
}

requirements_apt_update() {
    if dry_run_skip "apt-get update"; then return 0; fi
    log_info "Refreshing APT package lists"
    DEBIAN_FRONTEND=noninteractive run_logged "apt-get update" apt-get "${APT_OPTS[@]}" update -qq || {
        warn "APT update failed. Output: $(printf '%s' "${DRAHOST_LAST_ERROR:-}" | tail -n 5)"
        return 1
    }
    return 0
}

requirements_apt_install() {
    local -a pkgs=("$@")
    if (( ${#pkgs[@]} == 0 )); then return 0; fi
    if dry_run_skip "install packages: ${pkgs[*]}"; then return 0; fi
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
        run_logged "install packages: ${pkgs[*]}" \
        apt-get "${APT_OPTS[@]}" install -y -qq --no-install-recommends "${pkgs[@]}" || return 1
    return 0
}

requirements_install_base() {
    requirements_apt_update || return 1
    requirements_apt_install "${BASE_PACKAGES[@]}" || return 1
    return 0
}

requirements_install_php() {
    local v="${PHP_VERSION}"
    if requirements_php_repo_needed; then
        if dry_run_skip "add ondrej/php PPA (Ubuntu 22.04 needs it for PHP ${v})"; then
            log_info "Ubuntu 22.04: would add ppa:ondrej/php"
        else
            if ! compgen -G "/etc/apt/sources.list.d/ondrej-ubuntu-php-*.list" >/dev/null && [[ ! -f /etc/apt/sources.list.d/ondrej-php.list ]]; then
                LC_ALL=C.UTF-8 run_logged "add PPA ondrej/php" add-apt-repository -y ppa:ondrej/php || {
                    warn "Could not add ondrej/php PPA."
                    return 1
                }
                requirements_apt_update || return 1
            else
                log_info "ondrej/php PPA already configured."
            fi
        fi
    else
        log_info "Ubuntu 24.04: using distribution PHP ${v} packages (no PPA required)."
    fi

    local -a pkgs=()
    mapfile -t pkgs < <(requirements_php_packages "$v")
    requirements_apt_install "${pkgs[@]}" || return 1

    PHP_BIN=$(command -v "php${v}" 2>/dev/null || true)
    if [[ -z "$PHP_BIN" ]]; then
        if dry_run_skip "locate php${v}"; then PHP_BIN="/usr/bin/php${v}"; else
            warn "PHP ${v} binary not found after package installation."
            return 1
        fi
    fi
    config_set PHP_BIN "$PHP_BIN"
    config_set PHP_VERSION "$v"

    if ! dry_run_skip "verify PHP ${v} extensions"; then
        local missing
        missing=$(requirements_php_missing_extensions "$PHP_BIN" | tr '\n' ' ')
        missing="${missing% }"
        if [[ -n "$missing" ]]; then
            warn "PHP ${v} is missing required extension(s): ${missing}"
            return 1
        fi
        ok "PHP ${v} installed with all required extensions ($PHP_BIN)."
    else
        ok "PHP ${v} packages planned."
    fi
    return 0
}

requirements_install_redis_repo() {
    if [[ -f "$REDIS_LIST" && -f "$REDIS_KEYRING" ]]; then
        log_info "Redis APT repository already configured."
        return 0
    fi
    if dry_run_skip "configure official Redis APT repository"; then return 0; fi
    local key_tmp
    key_tmp=$(mktemp "${DRAHOST_TMP:-/tmp}/redis-key.XXXXXX")
    chmod 600 "$key_tmp"
    if ! curl -fsSL --connect-timeout 15 --max-time 60 -o "$key_tmp" https://packages.redis.io/gpg; then
        rm -f "$key_tmp"
        warn "Could not download the Redis APT signing key; falling back to distribution redis-server."
        return 0
    fi
    gpg --dearmor --yes -o "$REDIS_KEYRING" "$key_tmp" 2>/dev/null || {
        rm -f "$key_tmp"; warn "gpg --dearmor failed for Redis key"; return 1
    }
    rm -f "$key_tmp"
    chmod 644 "$REDIS_KEYRING"
    printf 'deb [signed-by=%s] https://packages.redis.io/deb %s main\n' "$REDIS_KEYRING" "${OS_CODENAME:-jammy}" > "$REDIS_LIST"
    chmod 644 "$REDIS_LIST"
    requirements_apt_update || return 1
    return 0
}

requirements_install_redis() {
    requirements_install_redis_repo || return 1
    requirements_apt_install redis-server || return 1
    if ! dry_run_skip "enable and start redis-server"; then
        run_logged "enable and start redis-server" systemctl enable --now redis-server || return 1
    fi
    return 0
}

requirements_install_mariadb_nginx() {
    requirements_apt_install mariadb-server nginx || return 1
    if ! dry_run_skip "enable and start MariaDB and Nginx"; then
        run_logged "enable and start mariadb" systemctl enable --now mariadb || return 1
        run_logged "enable and start nginx" systemctl enable --now nginx || return 1
    fi
    return 0
}

requirements_install_composer() {
    local php="${PHP_BIN:-$(command -v "php${PHP_VERSION}" 2>/dev/null || command -v php || true)}"
    if [[ -z "$php" ]]; then warn "PHP binary unavailable; cannot install Composer."; return 1; fi
    if command -v composer >/dev/null 2>&1 && composer --version 2>/dev/null | grep -q 'Composer version 2'; then
        ok "Composer already installed: $(composer --version 2>/dev/null | head -1)"
        return 0
    fi
    if dry_run_skip "install Composer 2 into /usr/local/bin/composer"; then return 0; fi
    local dir installer expected actual
    dir=$(mktemp -d "${DRAHOST_TMP:-/tmp}/composer.XXXXXX")
    chmod 700 "$dir"
    installer="${dir}/composer-setup.php"
    if ! curl -fsSL --connect-timeout 15 --max-time 90 -o "$installer" https://getcomposer.org/installer; then
        rm -rf "$dir"; warn "Failed to download the Composer installer."; return 1
    fi
    if ! curl -fsSL --connect-timeout 15 --max-time 30 -o "${dir}/installer.sig" https://composer.github.io/installer.sig; then
        rm -rf "$dir"; warn "Failed to download the Composer installer signature."; return 1
    fi
    expected=$(tr -d '[:space:]' < "${dir}/installer.sig")
    actual=$("$php" -r 'echo hash_file("sha384", $argv[1]);' "$installer" 2>/dev/null)
    if [[ -z "$expected" || "${actual,,}" != "${expected,,}" ]]; then
        rm -rf "$dir"
        warn "Composer installer signature verification failed."
        return 1
    fi
    run_logged "run Composer installer" "$php" "$installer" --install-dir=/usr/local/bin --filename=composer || {
        rm -rf "$dir"; return 1
    }
    chmod 755 /usr/local/bin/composer
    rm -rf "$dir"
    if ! composer --version 2>/dev/null | grep -q 'Composer version 2'; then
        warn "Composer installation could not be verified."
        return 1
    fi
    ok "Composer installed: $(composer --version 2>/dev/null | head -1)"
    return 0
}

requirements_install_certbot() {
    requirements_apt_install certbot || return 1
    if ! dry_run_skip "verify certbot"; then
        command -v certbot >/dev/null 2>&1 || { warn "certbot binary not found after installation."; return 1; }
    fi
    return 0
}

requirements_docker_installed_ok() {
    command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1
}

requirements_install_docker() {
    if requirements_docker_installed_ok; then
        ok "Docker is already installed and running ($(docker --version 2>/dev/null | head -1))."
        return 0
    fi
    local arch
    arch=$(dpkg --print-architecture 2>/dev/null || echo "${ARCH_WINGS:-amd64}")
    if dry_run_skip "install Docker CE (${arch}) from download.docker.com"; then return 0; fi

    local key_tmp="${DRAHOST_TMP:-/tmp}/docker.asc"
    if ! curl -fsSL --connect-timeout 15 --max-time 60 -o "$key_tmp" https://download.docker.com/linux/ubuntu/gpg; then
        warn "Failed to download the Docker APT signing key."
        return 1
    fi
    install -m 0755 -d /etc/apt/keyrings
    gpg --dearmor --yes -o "$DOCKER_KEYRING" "$key_tmp" 2>/dev/null || { rm -f "$key_tmp"; warn "Failed to dearmor Docker key."; return 1; }
    rm -f "$key_tmp"
    chmod 644 "$DOCKER_KEYRING"
    printf 'deb [arch=%s signed-by=%s] https://download.docker.com/linux/ubuntu %s stable\n' \
        "$arch" "$DOCKER_KEYRING" "${OS_CODENAME:-jammy}" > "$DOCKER_LIST"
    chmod 644 "$DOCKER_LIST"

    requirements_apt_update || return 1
    requirements_apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin || return 1
    run_logged "enable and start Docker" systemctl enable --now docker || return 1
    if ! requirements_docker_installed_ok; then
        warn "Docker was installed but the daemon is not operational."
        return 1
    fi
    ok "Docker installed: $(docker --version 2>/dev/null | head -1)"
    return 0
}

# Definitive runtime test: pulls a tiny image and runs a container.
# Detects restricted containers (OpenVZ/LXC without Docker support) and broken kernels.
requirements_docker_smoke_test() {
    if dry_run_skip "run Docker smoke test (${DOCKER_SMOKE_IMAGE:-hello-world:latest})"; then return 0; fi
    local out rc=0
    out=$(timeout "${DOCKER_SMOKE_TIMEOUT:-180}" docker run --rm "${DOCKER_SMOKE_IMAGE:-hello-world:latest}" 2>&1) || rc=$?
    if (( rc != 0 )); then
        DRAHOST_LAST_ERROR="$out"
        log_error "Docker smoke test failed: $(redact_string "$out")"
        return 1
    fi
    log_info "Docker smoke test output: $(printf '%s' "$out" | head -n 3 | tr '\n' ' ')"
    return 0
}

requirements_install_all() {
    info "Installing base packages..."
    requirements_install_base || { warn "Failed to install base packages."; return 1; }
    info "Installing PHP ${PHP_VERSION} and extensions..."
    requirements_install_php || { warn "Failed to install PHP ${PHP_VERSION}."; return 1; }
    info "Installing Redis..."
    requirements_install_redis || { warn "Failed to install Redis."; return 1; }
    info "Installing MariaDB and Nginx..."
    requirements_install_mariadb_nginx || { warn "Failed to install MariaDB/Nginx."; return 1; }
    info "Installing Composer..."
    requirements_install_composer || { warn "Failed to install Composer."; return 1; }
    info "Installing Certbot..."
    requirements_install_certbot || { warn "Failed to install Certbot."; return 1; }
    ok "All base dependencies are installed."
    return 0
}
