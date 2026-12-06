#!/usr/bin/env bash
# ==============================================================================
# Sessionist - build helper (sourced by deploy.sh and update.sh)
# ==============================================================================
# Clones the private app repo inside the CT and builds the image there. The CT
# stays small at runtime: it gets extra RAM and cores only while building, and
# the source and build cache are removed afterwards.
#
# Requires: CT_ID, CT_MEMORY, CT_CORES, BUILD_MEMORY, BUILD_CORES,
# SERVICE_REPO_URL, SERVICE_REPO_REF, SESSIONIST_IMAGE, DEPLOY_ROOT.
# ==============================================================================

DEPLOY_KEY_FILE="${DEPLOY_ROOT}/config/deploy_key"
CT_DEPLOY_KEY="/root/.sessionist_deploy_key"
CT_KNOWN_HOSTS="/root/.sessionist_known_hosts"

# Pinned rather than trusted on first use, so the key is only ever offered to GitHub.
GITHUB_HOST_KEY="github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"

remove_deploy_key() {
    rm -f "${DEPLOY_KEY_FILE:?}"
    pct exec "$CT_ID" -- rm -f /root/.sessionist_deploy_key /root/.sessionist_known_hosts 2>/dev/null || true
}

restore_ct_resources() {
    pct set "$CT_ID" --memory "$CT_MEMORY" --cores "$CT_CORES" 2>/dev/null || true
}

clone_app_source() {
    log_section "Cloning App Source"

    if [[ ! -f "$DEPLOY_KEY_FILE" ]]; then
        log_error "Deploy key not found - expected ~/.ssh/sessionist_deploy_key on the Mac"
        exit 1
    fi

    pct exec "$CT_ID" -- bash -c "
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq git openssh-client > /dev/null
    "

    pct push "$CT_ID" "$DEPLOY_KEY_FILE" "$CT_DEPLOY_KEY" --perms 600
    pct exec "$CT_ID" -- bash -c "echo '${GITHUB_HOST_KEY}' > ${CT_KNOWN_HOSTS}"

    local clone_status=0
    pct exec "$CT_ID" -- bash -c "
        rm -rf /opt/sessionist/src
        GIT_SSH_COMMAND='ssh -i ${CT_DEPLOY_KEY} -o IdentitiesOnly=yes -o UserKnownHostsFile=${CT_KNOWN_HOSTS}' \
            git clone --quiet --depth 1 --branch '${SERVICE_REPO_REF}' '${SERVICE_REPO_URL}' /opt/sessionist/src
    " || clone_status=$?

    remove_deploy_key

    if [[ $clone_status -ne 0 ]]; then
        log_error "Clone failed - is the deploy key added to the repo?"
        exit 1
    fi

    log_info "Source cloned (${SERVICE_REPO_REF}), deploy key removed"
}

build_app_image() {
    log_section "Building Image (this takes a few minutes)"

    # Set again on EXIT so a failed build can't leave the CT at build size.
    trap restore_ct_resources EXIT
    pct set "$CT_ID" --memory "$BUILD_MEMORY" --cores "$BUILD_CORES"

    pct exec "$CT_ID" -- bash -c "docker build -t ${SESSIONIST_IMAGE} /opt/sessionist/src"

    restore_ct_resources
    trap - EXIT

    pct exec "$CT_ID" -- bash -c "
        rm -rf /opt/sessionist/src
        docker builder prune -af > /dev/null
        docker image prune -f > /dev/null
    "

    log_info "Image built: ${SESSIONIST_IMAGE}"
}

push_runtime_files() {
    local target="/opt/sessionist"

    pct push "$CT_ID" "${SCRIPT_DIR}/docker-compose.yml" "${target}/docker-compose.yml"
    pct push "$CT_ID" "${SCRIPT_DIR}/nightly-backup.sh" "${target}/nightly-backup.sh"
    pct push "$CT_ID" "${SCRIPT_DIR}/restore.sh" "${target}/restore.sh"
    pct exec "$CT_ID" -- chmod +x "${target}/nightly-backup.sh" "${target}/restore.sh"

    # nightly-backup.sh uploads with smbclient, not through the bind mount
    install_nas_upload_lxc "$PROXMOX_PRIVATE_PATH" "/${CONTAINER_PRIVATE_PATH}"

    pct exec "$CT_ID" -- bash -c "cat > ${target}/.env << 'ENVEOF'
SESSIONIST_IMAGE=${SESSIONIST_IMAGE}
SESSIONIST_PORT=${SESSIONIST_PORT}
APP_UID=${NAS_SMB_UID}
BACKUP_DIR=/${CONTAINER_PRIVATE_PATH}/private/sessionist/backups
ENVEOF"
}
