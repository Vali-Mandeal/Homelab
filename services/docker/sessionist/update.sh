#!/usr/bin/env bash
# ==============================================================================
# Sessionist - Update Script
# ==============================================================================
# Runs ON Proxmox. Patches the CT, backs up the library, rebuilds the image from
# the repo and restarts. Falls back to the previous image if the new one fails.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_ROOT="${SCRIPT_DIR}/../.."

source "${DEPLOY_ROOT}/lib/common.sh"
source "${DEPLOY_ROOT}/lib/docker-service.sh"

if [[ -f "${DEPLOY_ROOT}/config/homelab.env" ]]; then
    source "${DEPLOY_ROOT}/config/homelab.env"
fi

source "${SCRIPT_DIR}/config.env"
source "${SCRIPT_DIR}/build.sh"

ROLLBACK_IMAGE="${SESSIONIST_IMAGE%%:*}:rollback"

main() {
    display_banner "Updating Sessionist"

    verify_container
    update_container_os
    push_runtime_files
    run_pre_update_backup
    pct exec "$CT_ID" -- docker tag "$SESSIONIST_IMAGE" "$ROLLBACK_IMAGE"
    clone_app_source
    build_app_image
    restart_or_roll_back

    log_section "Sessionist Update Complete"
    echo "  Container:  ${CT_NAME} (CT ${CT_ID})"
    echo "  Status:     Healthy"
    echo ""
}

verify_container() {
    if ! pct status "$CT_ID" 2>/dev/null | grep -q "running"; then
        log_error "Container ${CT_ID} (${CT_NAME}) is not running"
        exit 1
    fi
}

update_container_os() {
    log_section "Applying OS Security Patches"
    pct exec "$CT_ID" -- bash -c "DEBIAN_FRONTEND=noninteractive apt-get update -qq && \
                                   DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq && apt-get clean"
    install_unattended_upgrades_lxc

    # An upgrade can flush Docker's iptables chains, which leaves containers unable
    # to start and builds without network. A restart recreates them.
    pct exec "$CT_ID" -- systemctl restart docker
    log_info "OS packages updated"
}

run_pre_update_backup() {
    log_section "Backing Up Library"

    if ! pct exec "$CT_ID" -- /opt/sessionist/nightly-backup.sh; then
        log_error "Backup failed - aborting update (unsafe to proceed without backup)"
        exit 1
    fi
}

restart_or_roll_back() {
    log_section "Restarting Sessionist"

    pct exec "$CT_ID" -- bash -c "cd /opt/sessionist && docker compose up -d --force-recreate"

    if wait_for_service "$SESSIONIST_PORT" 60; then
        pct exec "$CT_ID" -- docker rmi "$ROLLBACK_IMAGE" > /dev/null
        return 0
    fi

    log_error "New image failed - rolling back. Last 50 log lines:"
    pct exec "$CT_ID" -- docker logs --tail 50 sessionist 2>&1 || true
    pct exec "$CT_ID" -- docker tag "$ROLLBACK_IMAGE" "$SESSIONIST_IMAGE"
    pct exec "$CT_ID" -- bash -c "cd /opt/sessionist && docker compose up -d --force-recreate"
    exit 1
}

main "$@"
