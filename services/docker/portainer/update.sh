#!/usr/bin/env bash
# ==============================================================================
# Portainer - Update Script
# ==============================================================================
# Runs ON Proxmox. Updates the Portainer LXC container:
#   1. OS security patches (apt upgrade) + unattended security updates
#   2. Pull new Docker images and restart
#   3. Clean up old images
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

COMPOSE_DIR="/opt/portainer"

main() {
    display_banner "Updating Portainer"

    verify_container
    update_container_os
    pull_and_restart
    cleanup_images
    verify_healthy

    log_section "Portainer Update Complete"
    echo "  Container:  ${CT_NAME} (CT ${CT_ID})"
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
    log_info "OS packages updated"
}

pull_and_restart() {
    log_section "Updating Docker Images"
    pct exec "$CT_ID" -- bash -c "cd ${COMPOSE_DIR} && docker compose pull && docker compose up -d"
    log_info "Services restarted with new images"
}

cleanup_images() {
    log_info "Cleaning up old Docker images..."
    pct exec "$CT_ID" -- docker image prune -f > /dev/null 2>&1 || true
}

verify_healthy() {
    log_info "Waiting for Portainer (HTTPS 9443)..."
    local elapsed=0
    while [[ $elapsed -lt 60 ]]; do
        if pct exec "$CT_ID" -- curl -kfs -o /dev/null https://localhost:9443 2>/dev/null; then
            log_info "Portainer is up"
            return 0
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    log_error "Portainer did not respond on port 9443 within 60s"
    exit 1
}

main "$@"
