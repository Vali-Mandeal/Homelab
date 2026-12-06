#!/usr/bin/env bash
# ==============================================================================
# Jellyfin - Update Script
# ==============================================================================
# Runs ON Proxmox. Updates the Jellyfin LXC in place (unlike deploy.sh, which
# always recreates it):
#   1. Backup first (nightly-backup.sh) - a Jellyfin upgrade migrates its DB
#   2. apt upgrade - OS patches and Jellyfin itself (its own apt repo)
#   3. Unattended security updates
#   4. Verify Jellyfin is serving again
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_ROOT="${SCRIPT_DIR}/../.."

source "${DEPLOY_ROOT}/lib/common.sh"
source "${DEPLOY_ROOT}/lib/lxc-service.sh"

if [[ -f "${DEPLOY_ROOT}/config/homelab.env" ]]; then
    source "${DEPLOY_ROOT}/config/homelab.env"
fi

source "${SCRIPT_DIR}/config.env"

main() {
    display_banner "Updating Jellyfin"

    verify_container
    run_pre_update_backup
    update_container_os
    verify_healthy

    log_section "Jellyfin Update Complete"
    echo "  Container:  ${CT_NAME} (CT ${CT_ID})"
    echo "  Version:    $(pct exec "$CT_ID" -- dpkg-query -W -f '${Version}' jellyfin-server 2>/dev/null)"
    echo ""
}

verify_container() {
    if ! pct status "$CT_ID" 2>/dev/null | grep -q "running"; then
        log_error "Container ${CT_ID} (${CT_NAME}) is not running"
        exit 1
    fi
}

run_pre_update_backup() {
    log_section "Backing Up Jellyfin"
    if ! pct exec "$CT_ID" -- /root/nightly-backup.sh; then
        log_error "Backup failed - aborting update (unsafe to proceed without backup)"
        exit 1
    fi
}

update_container_os() {
    log_section "Applying OS and Jellyfin Updates"
    pct exec "$CT_ID" -- bash -c "DEBIAN_FRONTEND=noninteractive apt-get update -qq && \
                                   DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq && apt-get clean"
    install_unattended_upgrades_lxc
    pct exec "$CT_ID" -- systemctl restart jellyfin
    log_info "Packages updated"
}

verify_healthy() {
    local elapsed=0
    log_info "Waiting for Jellyfin on port 8096..."
    while [[ $elapsed -lt 120 ]]; do
        if pct exec "$CT_ID" -- curl -sf -o /dev/null --max-time 5 http://localhost:8096/health 2>/dev/null; then
            log_info "Jellyfin is up"
            return 0
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    log_error "Jellyfin did not respond on port 8096 within 120s"
    exit 1
}

main "$@"
