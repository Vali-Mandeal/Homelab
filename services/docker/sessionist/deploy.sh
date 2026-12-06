#!/usr/bin/env bash
# ==============================================================================
# Sessionist - Deploy Script
# ==============================================================================
# Runs ON Proxmox. Creates a small Docker LXC, builds the app from its private
# repo (see build.sh) and starts it. The library lives in SQLite on the CT's
# local disk, backed up nightly to the NAS and restored on a fresh deploy.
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

# ==============================================================================
# Main
# ==============================================================================

main() {
    display_banner "Deploying Sessionist"

    create_docker_lxc
    setup_backup_storage
    prepare_directories
    clone_app_source
    build_app_image
    push_runtime_files
    restore_latest_backup
    start_sessionist
    setup_backup_cron
    install_portainer_agent_in_container
    print_sessionist_summary
}

# ==============================================================================
# Backup Storage - Bind mount private NAS share into container
# ==============================================================================

setup_backup_storage() {
    log_section "Setting Up Backup Storage"

    if ! mountpoint -q "$PROXMOX_PRIVATE_PATH" 2>/dev/null; then
        log_error "SMB mount not found at ${PROXMOX_PRIVATE_PATH}. Run proxmox-dr first!"
        exit 1
    fi
    log_info "SMB mount OK: ${PROXMOX_PRIVATE_PATH}"

    mkdir -p "${PROXMOX_PRIVATE_PATH}/private/sessionist/backups"

    setup_uid_mapping
    setup_lxc_bind_mount "$PROXMOX_PRIVATE_PATH" "/${CONTAINER_PRIVATE_PATH}"

    pct exec "$CT_ID" -- bash -c "
        if ! id -u sessionist &>/dev/null; then
            groupadd -g ${NAS_SMB_UID} sessionist
            useradd -u ${NAS_SMB_UID} -g ${NAS_SMB_UID} -M -s /bin/bash sessionist
        fi
        usermod -aG docker sessionist
    "

    log_info "NAS user configured"
}

prepare_directories() {
    pct exec "$CT_ID" -- bash -c "
        mkdir -p /opt/sessionist/data /opt/sessionist/logs /opt/sessionist/tmp
        chown ${NAS_SMB_UID}:${NAS_SMB_UID} /opt/sessionist/data /opt/sessionist/logs /opt/sessionist/tmp
    "
}

# ==============================================================================
# Restore - a full deploy recreates the CT, so the library comes from the NAS
# ==============================================================================

restore_latest_backup() {
    log_section "Checking for Library Backup"

    pct exec "$CT_ID" -- bash -c "
        set -a; source /opt/sessionist/.env; set +a
        [[ -f /opt/sessionist/data/sessionist.db ]] && { echo 'Library already present - keeping it'; exit 0; }
        latest=\$(ls -t \"\$BACKUP_DIR\"/sessionist_backup_*.tar.gz 2>/dev/null | head -1)
        [[ -n \"\$latest\" ]] || { echo 'No backup found - starting with an empty library'; exit 0; }
        tar -xzf \"\$latest\" -C /opt/sessionist/data
        chown -R ${NAS_SMB_UID}:${NAS_SMB_UID} /opt/sessionist/data
        echo \"Restored \$(basename \"\$latest\")\"
    "
}

# ==============================================================================
# Start
# ==============================================================================

start_sessionist() {
    log_section "Starting Sessionist"

    pct exec "$CT_ID" -- bash -c "cd /opt/sessionist && docker compose up -d --force-recreate"

    if ! wait_for_service "$SESSIONIST_PORT" 60; then
        pct exec "$CT_ID" -- docker logs --tail 50 sessionist 2>&1 || true
        exit 1
    fi
}

setup_backup_cron() {
    log_info "Setting up nightly backup cron (3:30 AM) as root..."

    # Root: the upload no longer needs the NAS-UID user (older deploys put
    # the job in its crontab)
    pct exec "$CT_ID" -- bash -c '
        crontab -u sessionist -l 2>/dev/null | grep -v "nightly-backup.sh" | crontab -u sessionist - 2>/dev/null || true
        CRON_JOB="30 3 * * * /opt/sessionist/nightly-backup.sh > /dev/null 2>&1"
        (crontab -l 2>/dev/null | grep -v "nightly-backup.sh"; echo "$CRON_JOB") | crontab -
    '
}

# ==============================================================================
# Summary
# ==============================================================================

print_sessionist_summary() {
    log_section "Sessionist Deployed Successfully"

    echo "  Container:  ${CT_NAME} (CT ${CT_ID})"
    echo "  IP:         ${CT_IP}"
    echo "  Direct:     http://${CT_IP}:${SESSIONIST_PORT}"
    echo "  Traefik:    https://sessionist.${TRAEFIK_DOMAIN}"
    echo ""
    echo "  Library:    /opt/sessionist/data (local)"
    echo "  Backups:    Nightly at 3:30 AM to the private NAS share (keeps 7)"
    echo ""
}

main "$@"
