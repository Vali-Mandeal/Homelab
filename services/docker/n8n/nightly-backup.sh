#!/bin/bash

# Nightly backup script for n8n
# Stops containers, archives the n8n + Postgres volumes locally, restarts,
# then uploads the archive to the NAS with smbclient (shared nas-upload
# library) - never through the SMB bind mount, where a NAS dropout can hang
# the host kernel. Runs as root: the Docker volume dirs are root-only.
# Logs stay local; each run's log is copied to the NAS.

set -o pipefail

export TZ="Europe/Bucharest"

COMPOSE_DIR="/opt/n8n"

# BACKUP_DIR (NAS location, under the bind mount), LOG_DIR (local) and the
# share connection settings are written by deploy.sh
if [[ -f /opt/n8n/.env ]]; then
    set -a; source /opt/n8n/.env; set +a
fi
if [[ -f /etc/homelab/nas.env ]]; then
    set -a; source /etc/homelab/nas.env; set +a
fi
: "${BACKUP_DIR:?BACKUP_DIR not set - re-run n8n deploy}"
: "${LOG_DIR:?LOG_DIR not set - re-run n8n deploy}"
: "${NAS_MOUNT:?NAS_MOUNT not set - re-run n8n deploy}"

STAGING_DIR="/var/backups/n8n/staging"
RETENTION_COUNT=7
LOG_RETENTION_DAYS=14

TIMESTAMP=$(date +%Y%m%d_%H%M%S)

get_timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

mkdir -p "$STAGING_DIR" "$LOG_DIR"

LOG_FILE="$LOG_DIR/backup_${TIMESTAMP}.log"
exec > >(tee -a "$LOG_FILE") 2>&1

log()     { echo "[$(get_timestamp)] [INFO] $1"; }
error()   { echo "[$(get_timestamp)] [ERROR] $1"; }
success() { echo "[$(get_timestamp)] [SUCCESS] $1"; }

# nas_upload, nas_prune, nas_put_log - shared nightly-backup library
source /usr/local/lib/homelab/nas-upload.sh || { error "nas-upload library missing - re-run n8n deploy"; exit 1; }
NAS_BACKUP_DIR=$(nas_rel "$BACKUP_DIR")
NAS_LOG_DIR=$(nas_rel "$(dirname "$BACKUP_DIR")/logs")

fail() {
    error "$1"
    nas_put_log "$LOG_FILE" "$NAS_LOG_DIR"
    exit 1
}

log "=========================================="
log "Starting nightly backup of n8n"
log "=========================================="
log "Backup Destination: //$NAS_HOST/$NAS_SHARE/$NAS_BACKUP_DIR"
log "Log file: $LOG_FILE"

# Both volumes are required - a backup without the database is no backup
N8N_VOL=$(docker volume inspect n8n_n8n-data    -f '{{.Mountpoint}}' 2>/dev/null || echo "")
DB_VOL=$(docker  volume inspect n8n_n8n-db-data -f '{{.Mountpoint}}' 2>/dev/null || echo "")
[[ -n "$N8N_VOL" && -d "$N8N_VOL" ]] || fail "n8n data volume not found (n8n_n8n-data)"
[[ -n "$DB_VOL" && -d "$DB_VOL" ]] || fail "Postgres data volume not found (n8n_n8n-db-data)"

# ==============================================================================
# Stop containers, archive locally, restart
# ==============================================================================

log "Stopping containers for clean backup..."
cd "$COMPOSE_DIR" || fail "Compose dir $COMPOSE_DIR missing"
if docker compose stop 2>&1; then
    log "Containers stopped successfully"
else
    error "Failed to stop containers, continuing anyway"
fi
sleep 5

BACKUP_NAME="n8n_backup_${TIMESTAMP}.tar.gz"
LOCAL_ARCHIVE="$STAGING_DIR/$BACKUP_NAME"

log "Archiving volumes locally..."
tar -czf "$LOCAL_ARCHIVE" \
    -C "$(dirname "$N8N_VOL")" "$(basename "$N8N_VOL")" \
    -C "$(dirname "$DB_VOL")" "$(basename "$DB_VOL")" 2>/dev/null
tar_status=$?

log "Restarting containers..."
if docker compose start 2>&1; then
    success "Containers restarted successfully"
else
    error "Failed to restart containers!"
fi

if [[ $tar_status -ne 0 ]]; then
    rm -f "$LOCAL_ARCHIVE"
    fail "Archive failed (tar exit $tar_status)"
fi
success "Backup created: $BACKUP_NAME ($(du -h "$LOCAL_ARCHIVE" | cut -f1))"

# ==============================================================================
# Upload, then retention
# ==============================================================================

# A newer local archive exists now; drop any left over from failed uploads
find "$STAGING_DIR" -maxdepth 1 -name "n8n_backup_*.tar.gz" ! -name "$BACKUP_NAME" -delete

log "Uploading $BACKUP_NAME to the NAS..."
if ! nas_upload "$LOCAL_ARCHIVE" "$NAS_BACKUP_DIR"; then
    log "Local archive kept for a manual retry: $LOCAL_ARCHIVE"
    fail "Upload failed"
fi
rm -f "$LOCAL_ARCHIVE"

log "Cleaning up old backups (keeping last $RETENTION_COUNT)..."
nas_prune "$NAS_BACKUP_DIR" 'n8n_backup_[0-9_]+\.tar\.gz' "$RETENTION_COUNT"
nas_prune "$NAS_LOG_DIR" 'backup_[0-9_]+\.log' "$LOG_RETENTION_DAYS"

old_log_count=$(find "$LOG_DIR" -maxdepth 1 -name "backup_[0-9]*.log" -type f -mtime +$LOG_RETENTION_DAYS 2>/dev/null | wc -l)
find "$LOG_DIR" -maxdepth 1 -name "backup_[0-9]*.log" -type f -mtime +$LOG_RETENTION_DAYS -delete 2>/dev/null || true
log "Deleted $old_log_count local log(s) older than $LOG_RETENTION_DAYS days"

log "=========================================="
log "n8n Backup Completed: $(get_timestamp)"
log "=========================================="

nas_put_log "$LOG_FILE" "$NAS_LOG_DIR"
