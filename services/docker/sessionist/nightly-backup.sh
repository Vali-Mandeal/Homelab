#!/bin/bash

# Nightly backup script for Sessionist
# Archives locally with the app stopped, restarts it, and only then uploads
# to the NAS with smbclient (shared nas-upload library) - never through the
# SMB bind mount, where a NAS dropout can hang the host kernel. A stalled NAS
# fails or times out the upload but never holds the app down.
# Logs stay local; each run's log is copied to the NAS.

set -o pipefail

export TZ="Europe/Bucharest"

COMPOSE_DIR="/opt/sessionist"
DATA_DIR="/opt/sessionist/data"
STAGING_DIR="/opt/sessionist/tmp"
LOG_DIR="/opt/sessionist/logs"

# BACKUP_DIR (NAS location, under the bind mount) and the share connection
# settings are written by deploy.sh
if [[ -f /opt/sessionist/.env ]]; then
    set -a; source /opt/sessionist/.env; set +a
fi
if [[ -f /etc/homelab/nas.env ]]; then
    set -a; source /etc/homelab/nas.env; set +a
fi
: "${BACKUP_DIR:?BACKUP_DIR not set - re-run sessionist deploy}"
: "${NAS_MOUNT:?NAS_MOUNT not set - re-run sessionist deploy}"

RETENTION_COUNT=7
LOG_RETENTION_DAYS=14

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_NAME="sessionist_backup_${TIMESTAMP}.tar.gz"
LOCAL_ARCHIVE="${STAGING_DIR}/${BACKUP_NAME}"
LOG_FILE="$LOG_DIR/backup_${TIMESTAMP}.log"

mkdir -p "$STAGING_DIR" "$LOG_DIR"
exec > >(tee -a "$LOG_FILE") 2>&1

log()   { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $1"; }
error() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $1"; }

# nas_upload, nas_prune, nas_put_log - shared nightly-backup library
source /usr/local/lib/homelab/nas-upload.sh || { error "nas-upload library missing - re-run sessionist deploy"; exit 1; }
NAS_BACKUP_DIR=$(nas_rel "$BACKUP_DIR")
NAS_LOG_DIR=$(nas_rel "$(dirname "$BACKUP_DIR")/logs")

fail() {
    error "$1"
    nas_put_log "$LOG_FILE" "$NAS_LOG_DIR"
    exit 1
}

log "Stopping Sessionist for a clean copy of the database..."
cd "$COMPOSE_DIR" || fail "Compose dir $COMPOSE_DIR missing"
docker compose stop 2>&1

tar -czf "$LOCAL_ARCHIVE" -C "$DATA_DIR" .
tar_status=$?

log "Starting Sessionist..."
docker compose start 2>&1
start_status=$?

if [[ $tar_status -ne 0 ]]; then
    rm -f "${LOCAL_ARCHIVE:?}"
    fail "Archive failed (tar exit $tar_status)"
fi

# A newer local archive exists now; drop any left over from failed uploads
find "$STAGING_DIR" -maxdepth 1 -name "sessionist_backup_*.tar.gz" ! -name "$BACKUP_NAME" -delete

log "Uploading $BACKUP_NAME ($(du -h "$LOCAL_ARCHIVE" | cut -f1)) to the NAS..."
if ! nas_upload "$LOCAL_ARCHIVE" "$NAS_BACKUP_DIR"; then
    log "Local archive kept for a manual retry: $LOCAL_ARCHIVE"
    fail "Upload failed"
fi
rm -f "${LOCAL_ARCHIVE:?}"

nas_prune "$NAS_BACKUP_DIR" 'sessionist_backup_[0-9_]+\.tar\.gz' "$RETENTION_COUNT"
nas_prune "$NAS_LOG_DIR" 'backup_[0-9_]+\.log' "$LOG_RETENTION_DAYS"

find "$LOG_DIR" -maxdepth 1 -name "backup_[0-9]*.log" -type f -mtime +$LOG_RETENTION_DAYS -delete 2>/dev/null || true

if [[ $start_status -ne 0 ]]; then
    fail "Backup saved, but Sessionist failed to start"
fi

log "Sessionist Backup Completed: $(date '+%Y-%m-%d %H:%M:%S')"
nas_put_log "$LOG_FILE" "$NAS_LOG_DIR"
