#!/usr/bin/env bash
# DraHost Installer - tests for modules/system.sh and lib/core.sh basics.
# Simulated unit tests: they stub detected globals and never modify the host.
set -u
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
source "${DIR}/lib.sh"
# shellcheck source=lib/core.sh
source "${REPO_ROOT}/lib/core.sh"
# shellcheck source=lib/validate.sh
source "${REPO_ROOT}/lib/validate.sh"
# shellcheck source=modules/system.sh
source "${REPO_ROOT}/modules/system.sh"
# shellcheck source=modules/wings.sh
source "${REPO_ROOT}/modules/wings.sh"

test_init "system"
FIX="${REPO_ROOT}/tests/fixtures"

# Set globals that satisfy every system_check_compatibility check.
good_system_vars() {
    OS_ID="ubuntu"; OS_VERSION_ID="24.04"; OS_PRETTY_NAME="Ubuntu 24.04.1 LTS"; OS_CODENAME="noble"
    OS_KERNEL="6.8.0-test"; ARCH_RAW="x86_64"; ARCH_WINGS="amd64"
    CPU_CORES=4; CPU_MODEL="Test CPU"
    MEM_TOTAL_KB=4194304; MEM_AVAILABLE_KB=3145728
    DISK_TOTAL_KB=83886080; DISK_AVAIL_KB=41943040
    VIRT_TYPE="kvm"; VIRT_CLASS="vm"; SYSTEMD_DETECT_AVAIL=1; HAS_SYSTEMD=1
    PUBLIC_IPV4="203.0.113.10"; PUBLIC_IPV6=""
    HAS_DOCKER=0; DOCKER_VERSION=""; EXISTING_PANEL=0; EXISTING_PANEL_DIR="/nonexistent-drahost"
    HAS_NGINX=0; NGINX_VERSION=""; HAS_MARIADB=0; HAS_MYSQL=0; HAS_REDIS=0
    HAS_UFW=0; UFW_STATUS="not installed"; HAS_FIREWALLD=0; FIREWALLD_STATUS="not installed"
    EXISTING_WINGS=0; PANEL_VERSION_INSTALLED=""; NET_INTERFACES="eth0"; DEFAULT_IFACE="eth0"
    DRAHOST_SKIP_OS_CHECK=0
}

has_item() { # has_item <needle> <items...>
    local needle="$1"; shift
    local item
    for item in "$@"; do [[ "$item" == *"$needle"* ]] && return 0; done
    return 1
}

t_supported_os() {
    assert_true "Ubuntu 22.04 supported" system_supported_os ubuntu 22.04
    assert_true "Ubuntu 24.04 supported" system_supported_os ubuntu 24.04
    assert_false "Ubuntu 20.04 rejected" system_supported_os ubuntu 20.04
    assert_false "Ubuntu 26.04 rejected" system_supported_os ubuntu 26.04
    assert_false "Debian rejected" system_supported_os debian 12
    assert_false "empty rejected" system_supported_os "" ""
    assert_false "Ubuntu without version rejected" system_supported_os ubuntu ""
}

t_os_release_parse() {
    system_parse_os_release_file "${FIX}/os-release-ubuntu-22.04" || _fail "parse 22.04 fixture failed"
    assert_eq "ubuntu" "$OS_ID" "ID"
    assert_eq "22.04" "$OS_VERSION_ID" "VERSION_ID"
    assert_eq "Ubuntu 22.04.4 LTS" "$OS_PRETTY_NAME" "PRETTY_NAME"
    assert_eq "jammy" "$OS_CODENAME" "CODENAME"
    system_parse_os_release_file "${FIX}/os-release-ubuntu-24.04" || _fail "parse 24.04 fixture failed"
    assert_eq "24.04" "$OS_VERSION_ID" "24.04 VERSION_ID"
    system_parse_os_release_file "${FIX}/os-release-debian-12" || _fail "parse debian fixture failed"
    assert_eq "debian" "$OS_ID" "debian ID"
    assert_eq "12" "$OS_VERSION_ID" "debian VERSION_ID"
    assert_false "missing file fails" system_parse_os_release_file "${FIX}/does-not-exist"
}

t_arch_mapping() {
    assert_eq "amd64" "$(system_arch_to_wings x86_64)" "x86_64 -> amd64"
    assert_eq "amd64" "$(system_arch_to_wings amd64)" "amd64 -> amd64"
    assert_eq "arm64" "$(system_arch_to_wings aarch64)" "aarch64 -> arm64"
    assert_eq "arm64" "$(system_arch_to_wings arm64)" "arm64 -> arm64"
    assert_false "riscv64 unsupported" system_arch_to_wings riscv64
    assert_false "i686 unsupported" system_arch_to_wings i686
    assert_false "empty unsupported" system_arch_to_wings ""
}

t_virt_classification() {
    assert_eq "vm" "$(system_virt_class kvm)" "kvm -> vm"
    assert_eq "vm" "$(system_virt_class qemu)" "qemu -> vm"
    assert_eq "vm" "$(system_virt_class vmware)" "vmware -> vm"
    assert_eq "vm" "$(system_virt_class none)" "none -> vm (bare metal)"
    assert_eq "container" "$(system_virt_class lxc)" "lxc -> container"
    assert_eq "container" "$(system_virt_class openvz)" "openvz -> container"
    assert_eq "container" "$(system_virt_class docker)" "docker -> container"
    assert_eq "unknown" "$(system_virt_class "")" "empty -> unknown"
    assert_true "lxc risky" system_virt_is_risky lxc
    assert_true "openvz risky" system_virt_is_risky openvz
    assert_true "docker risky" system_virt_is_risky docker
    assert_true "wsl risky" system_virt_is_risky wsl
    assert_false "kvm not risky" system_virt_is_risky kvm
    assert_false "none not risky" system_virt_is_risky none
    assert_false "empty not risky" system_virt_is_risky ""
}

t_compat_accepts_2204_and_2404() {
    good_system_vars
    OS_VERSION_ID="22.04"; OS_PRETTY_NAME="Ubuntu 22.04.4 LTS"
    system_check_compatibility || _fail "22.04 should pass: ${CHECK_FAILURES[*]:-}"
    assert_eq "0" "${#CHECK_FAILURES[@]}" "no failures on 22.04"
    assert_eq "0" "${#CHECK_WARNINGS[@]}" "no warnings on 22.04"
    good_system_vars
    system_check_compatibility || _fail "24.04 should pass: ${CHECK_FAILURES[*]:-}"
    assert_eq "0" "${#CHECK_FAILURES[@]}" "no failures on 24.04"
    assert_eq "0" "${#CHECK_WARNINGS[@]}" "no warnings on 24.04"
}

t_compat_rejects_unsupported_os() {
    good_system_vars
    OS_ID="ubuntu"; OS_VERSION_ID="26.04"; OS_PRETTY_NAME="Ubuntu 26.04 LTS"
    if system_check_compatibility; then _fail "26.04 must fail compatibility"; fi
    assert_true "failure mentions unsupported OS" has_item "Unsupported operating system" "${CHECK_FAILURES[@]}"
    good_system_vars
    OS_ID="debian"; OS_VERSION_ID="12"; OS_PRETTY_NAME="Debian GNU/Linux 12"
    if system_check_compatibility; then _fail "Debian must fail compatibility"; fi
    assert_true "failure mentions Debian" has_item "Debian GNU/Linux 12" "${CHECK_FAILURES[@]}"
}

t_compat_os_skip_adds_warning() {
    good_system_vars
    OS_ID="ubuntu"; OS_VERSION_ID="26.04"; OS_PRETTY_NAME="Ubuntu 26.04 LTS"
    DRAHOST_SKIP_OS_CHECK=1
    system_check_compatibility || _fail "OS check bypass should pass: ${CHECK_FAILURES[*]:-}"
    assert_eq "0" "${#CHECK_FAILURES[@]}" "no failures when bypassed"
    assert_true "bypass warning present" has_item "bypassed" "${CHECK_WARNINGS[@]}"
}

t_compat_unsupported_arch() {
    good_system_vars
    ARCH_RAW="riscv64"; ARCH_WINGS=""
    if system_check_compatibility; then _fail "riscv64 must fail"; fi
    assert_true "mentions CPU architecture" has_item "Unsupported CPU architecture" "${CHECK_FAILURES[@]}"
}

t_compat_requires_systemd() {
    good_system_vars
    HAS_SYSTEMD=0
    if system_check_compatibility; then _fail "missing systemd must fail"; fi
    assert_true "mentions systemd" has_item "systemd" "${CHECK_FAILURES[@]}"
}

t_compat_memory_thresholds() {
    good_system_vars
    MEM_TOTAL_KB=1048576  # exactly 1 GiB: passes with warning
    system_check_compatibility || _fail "1 GiB should pass with warning: ${CHECK_FAILURES[*]:-}"
    assert_eq "0" "${#CHECK_FAILURES[@]}" "1 GiB no failure"
    assert_true "1 GiB low-memory warning" has_item "RAM" "${CHECK_WARNINGS[@]}"

    good_system_vars
    MEM_TOTAL_KB=2097152  # exactly 2 GiB: no memory warning
    system_check_compatibility || _fail "2 GiB should pass"
    if has_item "RAM" "${CHECK_WARNINGS[@]}"; then _fail "2 GiB should not trigger memory warning: ${CHECK_WARNINGS[*]}"; fi

    good_system_vars
    MEM_TOTAL_KB=524288  # 512 MiB: fails
    if system_check_compatibility; then _fail "512 MiB must fail"; fi
    assert_true "512 MiB failure" has_item "Less than 1 GiB RAM" "${CHECK_FAILURES[@]}"
}

t_compat_disk_thresholds() {
    good_system_vars
    DISK_AVAIL_KB=$((12 * 1024 * 1024))  # 12 GiB: warning
    system_check_compatibility || _fail "12 GiB free should pass with warning: ${CHECK_FAILURES[*]:-}"
    assert_true "12 GiB warning" has_item "free disk space" "${CHECK_WARNINGS[@]}"

    good_system_vars
    DISK_AVAIL_KB=$((25 * 1024 * 1024))
    system_check_compatibility || _fail "25 GiB should pass"
    if has_item "free disk space" "${CHECK_WARNINGS[@]}"; then _fail "25 GiB should not warn about disk"; fi

    good_system_vars
    DISK_AVAIL_KB=$((4 * 1024 * 1024))
    if system_check_compatibility; then _fail "4 GiB free must fail"; fi
    assert_true "4 GiB failure" has_item "Less than 8 GiB free disk space" "${CHECK_FAILURES[@]}"
}

t_compat_warnings_for_environment() {
    good_system_vars
    PUBLIC_IPV4=""; VIRT_TYPE="lxc"; VIRT_CLASS="container"
    HAS_DOCKER=1; DOCKER_VERSION="Docker version 27.0.0"
    EXISTING_PANEL=1; HAS_NGINX=1; NGINX_VERSION="nginx version: nginx/1.24.0"
    system_check_compatibility || _fail "warnings must not fail compatibility: ${CHECK_FAILURES[*]:-}"
    assert_eq "0" "${#CHECK_FAILURES[@]}" "no hard failures"
    assert_true "warns missing IPv4" has_item "Public IPv4 could not be detected" "${CHECK_WARNINGS[@]}"
    assert_true "warns lxc/Docker risk" has_item "'lxc'" "${CHECK_WARNINGS[@]}"
    assert_true "warns existing Docker" has_item "Existing Docker installation" "${CHECK_WARNINGS[@]}"
    assert_true "warns existing panel files" has_item "Existing files detected" "${CHECK_WARNINGS[@]}"
    assert_true "warns existing Nginx" has_item "Existing Nginx installation" "${CHECK_WARNINGS[@]}"
}

t_compat_unknown_virt_no_detect_tool() {
    good_system_vars
    VIRT_TYPE="unknown"; VIRT_CLASS="unknown"; SYSTEMD_DETECT_AVAIL=0
    system_check_compatibility || _fail "unknown virt alone should not fail: ${CHECK_FAILURES[*]:-}"
    assert_true "warns missing systemd-detect-virt" has_item "systemd-detect-virt is unavailable" "${CHECK_WARNINGS[@]}"
}

t_kb_to_human() {
    assert_eq "0 KiB" "$(kb_to_human 0)" "0"
    assert_eq "512 KiB" "$(kb_to_human 512)" "512 KiB"
    assert_eq "1.5 MiB" "$(kb_to_human 1536)" "1536 KiB"
    assert_eq "2.0 GiB" "$(kb_to_human 2097152)" "2 GiB"
}

t_public_ip_overrides() {
    DRAHOST_PUBLIC_IPV4="198.51.100.25"
    assert_eq "198.51.100.25" "$(system_detect_public_ipv4)" "IPv4 override used"
    DRAHOST_PUBLIC_IPV6="2001:db8::25"
    assert_eq "2001:db8::25" "$(system_detect_public_ipv6)" "IPv6 override used"
    unset DRAHOST_PUBLIC_IPV4 DRAHOST_PUBLIC_IPV6
}

t_wings_arch_and_checksums() {
    # shellcheck source=config/defaults.conf
    source "${REPO_ROOT}/config/defaults.conf"
    ARCH_WINGS="amd64"
    assert_eq "amd64" "$(wings_arch)" "wings_arch amd64"
    assert_eq "ce89437f232227cb7a5939e37babbdf4ec320f4b78a096ba1805840579a27ef3" "$(wings_expected_sha256)" "amd64 sha"
    ARCH_WINGS="arm64"
    assert_eq "arm64" "$(wings_arch)" "wings_arch arm64"
    assert_eq "49f0c89345b4f4e5197e25f6e5a36e4564feae5a0b7859118c25d401de40432a" "$(wings_expected_sha256)" "arm64 sha"
    ARCH_WINGS="riscv64"
    assert_false "invalid arch has no wings_arch" wings_arch
    assert_false "invalid arch has no sha" wings_expected_sha256
    unset ARCH_WINGS
}

t_system_print_report() {
    good_system_vars
    local out
    out=$(system_print_report)
    assert_contains "$out" "Operating system" "report header"
    assert_contains "$out" "Ubuntu 24.04.1 LTS" "report OS"
    assert_contains "$out" "203.0.113.10" "report IPv4"
    assert_contains "$out" "Pterodactyl Panel" "report panel line"
    local checks
    checks=$( { system_check_compatibility && system_print_checks; } 2>&1 )
    assert_contains "$checks" "Compatibility checks passed" "print_checks success line"
}

run_test "system_supported_os accepts only Ubuntu 22.04/24.04" t_supported_os
run_test "os-release parsing from fixtures" t_os_release_parse
run_test "architecture to Wings asset mapping" t_arch_mapping
run_test "virtualisation classification and risk" t_virt_classification
run_test "compatibility accepts Ubuntu 22.04 and 24.04" t_compat_accepts_2204_and_2404
run_test "compatibility rejects unsupported operating systems" t_compat_rejects_unsupported_os
run_test "DRAHOST_SKIP_OS_CHECK=1 warns instead of failing" t_compat_os_skip_adds_warning
run_test "compatibility rejects unsupported CPU architecture" t_compat_unsupported_arch
run_test "compatibility requires systemd" t_compat_requires_systemd
run_test "compatibility memory thresholds (1 GiB fail / 2 GiB warn)" t_compat_memory_thresholds
run_test "compatibility disk thresholds (8 GiB fail / 20 GiB warn)" t_compat_disk_thresholds
run_test "compatibility environment warnings (IPv4, Docker, Panel, Nginx)" t_compat_warnings_for_environment
run_test "compatibility unknown virt without systemd-detect-virt" t_compat_unknown_virt_no_detect_tool
run_test "kb_to_human formatting" t_kb_to_human
run_test "public IP detection honours env overrides" t_public_ip_overrides
run_test "Wings arch mapping and pinned checksums" t_wings_arch_and_checksums
run_test "system report and check output" t_system_print_report

test_summary "test-system.sh"
