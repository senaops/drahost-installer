#!/usr/bin/env bash
# Managed by DraHost Installer - runs after Certbot successfully renews a certificate.
# Reloads Nginx (so the Panel picks up the renewed cert) and restarts Wings when
# the node certificate was renewed (Wings reads its TLS files at startup).
set -euo pipefail

LOG="/var/log/drahost-installer/letsencrypt-hook.log"
mkdir -p "$(dirname "$LOG")"
printf '[%s] certificate renewal hook triggered for %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "${RENEWED_LINEAGE:-unknown}" >> "$LOG"

if systemctl is-active --quiet nginx 2>/dev/null; then
    nginx -t >> "$LOG" 2>&1 && systemctl reload nginx >> "$LOG" 2>&1 || true
fi
if [[ "${RENEWED_LINEAGE:-}" == *"__NODE_DOMAIN__"* ]] && systemctl is-active --quiet wings 2>/dev/null; then
    systemctl restart wings >> "$LOG" 2>&1 || true
fi
exit 0
