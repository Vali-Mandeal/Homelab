#!/bin/bash

# Nightly backup script for Nextcloud
# Backs up the PostgreSQL database and Nextcloud config. Uses maintenance mode
# instead of stopping containers.
#
# The archive is built locally and uploaded with smbclient (shared nas-upload
# library), never written through the SMB mount: after a NAS dropout that
# mount can reject every write until remounted. Logs stay local (the
# monitoring agent tails them there); each run's log is copied to the NAS.

set -o pipefail

if [ ! -f "/opt/nextcloud/.env" ]; then
    echo "[ERROR] .env file not found at /opt/nextcloud/.env" >&2
    exit 1
fi

source /opt/nextcloud/.env
export TZ

TIMESTAMP=$(date +%Y%m%d_%H%M%S)

get_timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

if [ -z "$LOCAL_DB_ROOT" ] || [ -z "$BACKUP_DIR" ]; then
    echo "[$(get_timestamp)] [ERROR] Required environment variables not set." >&2
    exit 1
fi

mkdir -p "$LOGS_DIR"

LOG_FILE="$LOGS_DIR/backup_${TIMESTAMP}.log"

exec > >(tee -a "$LOG_FILE")
exec 2>&1

STAGING_DIR="/var/backups/nextcloud/staging"
RETENTION_COUNT=7
LOG_RETENTION_DAYS=14

log() { echo "[$(get_timestamp)] [INFO] $1"; }
info() { echo "[$(get_timestamp)] [INFO] $1"; }
warn() { echo "[$(get_timestamp)] [WARN] $1"; }
error() { echo "[$(get_timestamp)] [ERROR] $1"; }
success() { echo "[$(get_timestamp)] [SUCCESS] $1"; }

# nas_use_mount, nas_upload, nas_prune, nas_put_log - shared nightly-backup library
source /usr/local/lib/homelab/nas-upload.sh || { error "nas-upload library missing - re-run nextcloud deploy"; exit 1; }
nas_use_mount "$BACKUP_DIR" || exit 1
NAS_BACKUP_DIR=$(nas_rel "$BACKUP_DIR/backups")
NAS_LOG_DIR=$(nas_rel "$BACKUP_DIR/logs")

log "=========================================="
log "Starting nightly Nextcloud backup"
log "=========================================="
info "Local DB Root: $LOCAL_DB_ROOT"
info "Backup Destination: //$NAS_HOST/$NAS_SHARE/$NAS_BACKUP_DIR"
info "Log file: $LOG_FILE"

mkdir -p "$STAGING_DIR"

# Create temp directory for assembling backup
TMP_DIR=$(mktemp -d)
BACKUP_FAILED=false

# Enable maintenance mode
log "Enabling maintenance mode..."
if docker exec -u www-data nextcloud php occ maintenance:mode --on 2>&1; then
    info "Maintenance mode enabled"
else
    warn "Failed to enable maintenance mode, continuing anyway"
fi

# Dump PostgreSQL roles (cluster-level - not included in pg_dump)
# Nextcloud's occ maintenance:install creates an app-specific user (oc_<admin>)
# that must be restored alongside the database for authentication to work.
log "Dumping PostgreSQL roles..."
if docker exec nextcloud-db pg_dumpall -U "$DB_USER" --roles-only | gzip > "$TMP_DIR/nextcloud_roles.sql.gz" 2>/dev/null; then
    success "PostgreSQL roles dumped"
else
    warn "PostgreSQL roles dump failed (non-fatal - roles can be recreated)"
fi

# Dump PostgreSQL database
log "Dumping PostgreSQL database..."
if docker exec nextcloud-db pg_dump -U "$DB_USER" nextcloud | gzip > "$TMP_DIR/nextcloud_db.sql.gz" 2>/dev/null; then
    local_size=$(du -h "$TMP_DIR/nextcloud_db.sql.gz" | cut -f1)
    success "PostgreSQL dump complete ($local_size)"
else
    error "PostgreSQL dump failed"
    BACKUP_FAILED=true
fi

# Backup Nextcloud config
log "Backing up Nextcloud config..."
if [ -d "$DB_NEXTCLOUD/config" ]; then
    cp -a "$DB_NEXTCLOUD/config" "$TMP_DIR/nextcloud-config"
    success "Nextcloud config backed up"
else
    warn "Nextcloud config directory not found at $DB_NEXTCLOUD/config"
fi

# Backup Nextcloud custom_apps (app store installs like Talk)
log "Backing up custom_apps..."
if [ -d "$DB_NEXTCLOUD/custom_apps" ]; then
    cp -a "$DB_NEXTCLOUD/custom_apps" "$TMP_DIR/nextcloud-custom_apps"
    success "Nextcloud custom_apps backed up"
else
    info "No custom_apps directory found (no app store installs)"
fi

# Disable maintenance mode
log "Disabling maintenance mode..."
if docker exec -u www-data nextcloud php occ maintenance:mode --off 2>&1; then
    info "Maintenance mode disabled"
else
    error "Failed to disable maintenance mode! Run manually: docker exec -u www-data nextcloud php occ maintenance:mode --off"
fi

# Create final backup archive
log "Creating backup archive..."
BACKUP_NAME="nextcloud_backup_${TIMESTAMP}.tar.gz"
LOCAL_ARCHIVE="$STAGING_DIR/$BACKUP_NAME"
ARCHIVE_OK=false

if tar -czf "$LOCAL_ARCHIVE" -C "$TMP_DIR" . 2>/dev/null; then
    success "Backup archive created ($(du -h "$LOCAL_ARCHIVE" | cut -f1)): $BACKUP_NAME"
    ARCHIVE_OK=true
else
    error "Failed to create backup archive"
    rm -f "$LOCAL_ARCHIVE"
    BACKUP_FAILED=true
fi

# Cleanup temp dir
rm -rf "$TMP_DIR"

if [ "$ARCHIVE_OK" = true ]; then
    # A newer local archive exists now; drop any left over from failed uploads
    find "$STAGING_DIR" -maxdepth 1 -name "nextcloud_backup_*.tar.gz" ! -name "$BACKUP_NAME" -delete

    log "Uploading $BACKUP_NAME to the NAS..."
    if nas_upload "$LOCAL_ARCHIVE" "$NAS_BACKUP_DIR"; then
        rm -f "$LOCAL_ARCHIVE"
        log "Cleaning up old backups (keeping last $RETENTION_COUNT)..."
        nas_prune "$NAS_BACKUP_DIR" 'nextcloud_backup_[0-9_]+\.tar\.gz' "$RETENTION_COUNT"
    else
        info "Local archive kept for a manual retry: $LOCAL_ARCHIVE"
        BACKUP_FAILED=true
    fi
fi

nas_prune "$NAS_LOG_DIR" 'backup_[0-9_]+\.log' "$LOG_RETENTION_DAYS"

# Cleanup old per-run logs (backup_<timestamp>.log - append-only logs such as
# backup_cron.log are rotated by logrotate)
old_log_count=$(find "$LOGS_DIR" -maxdepth 1 -name "backup_[0-9]*.log" -type f -mtime +$LOG_RETENTION_DAYS 2>/dev/null | wc -l)
find "$LOGS_DIR" -maxdepth 1 -name "backup_[0-9]*.log" -type f -mtime +$LOG_RETENTION_DAYS -delete 2>/dev/null || true
log "Deleted $old_log_count local log(s) older than $LOG_RETENTION_DAYS days"

# Summary
log "=========================================="
if [ "$BACKUP_FAILED" = true ]; then
    error "Backup completed with errors. Check logs above."
    log "=========================================="
    nas_put_log "$LOG_FILE" "$NAS_LOG_DIR"
    exit 1
else
    success "Backup completed successfully!"
    log "=========================================="
    nas_put_log "$LOG_FILE" "$NAS_LOG_DIR"
    exit 0
fi
