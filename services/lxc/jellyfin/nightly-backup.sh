#!/bin/bash

# Jellyfin Nightly Backup Script
# Stops Jellyfin, archives locally, starts Jellyfin, then uploads the archive
# to the NAS with smbclient.
#
# Nothing here touches the SMB bind mount. After a NAS dropout, a process
# reading a file on that mount while another writes it can deadlock in the
# kernel (Alloy tailing this script's log), leaving every later run stuck in
# D state and the host unable to sync. smbclient runs in userspace: a stalled
# NAS fails or times out the upload, and timeout can always kill it.
#
# Logs stay local (Alloy tails them there); each run's log is uploaded next
# to the archives at the end.

set -o pipefail

# Set timezone to Europe/Bucharest (EEST)
export TZ="Europe/Bucharest"

# NAS_HOST, NAS_SHARE, NAS_BACKUP_DIR, NAS_LOG_DIR come from
# /etc/jellyfin-runtime.env (written by deploy.sh)
if [[ -f /etc/jellyfin-runtime.env ]]; then
    set -a; source /etc/jellyfin-runtime.env; set +a
fi
: "${NAS_HOST:?NAS_HOST not set - re-run jellyfin deploy}"
: "${NAS_SHARE:?NAS_SHARE not set - re-run jellyfin deploy}"
: "${NAS_BACKUP_DIR:?NAS_BACKUP_DIR not set - re-run jellyfin deploy}"
: "${NAS_LOG_DIR:?NAS_LOG_DIR not set - re-run jellyfin deploy}"

NAS_CREDENTIALS="/root/.nas-credentials"
LOCAL_ROOT="/var/backups/jellyfin"
STAGING_DIR="$LOCAL_ROOT/staging"
LOG_DIR="$LOCAL_ROOT/logs"

# Count-based, so a run of failed nights can never prune the last good copies
RETENTION_COUNT=7
LOG_RETENTION_DAYS=14

TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
BACKUP_NAME="jellyfin_backup_${TIMESTAMP}.tar.gz"
LOCAL_ARCHIVE="$STAGING_DIR/$BACKUP_NAME"
LOG_FILE="$LOG_DIR/backup_${TIMESTAMP}.log"

mkdir -p "$STAGING_DIR" "$LOG_DIR"

# Redirect all output to log file AND console
exec > >(tee -a "$LOG_FILE") 2>&1

log()   { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $1"; }
error() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $1"; }

# nas_upload, nas_prune, nas_put_log - shared with the other nightly backups
source /usr/local/lib/homelab/nas-upload.sh || { error "nas-upload library missing - re-run jellyfin deploy"; exit 1; }

upload_log() { nas_put_log "$LOG_FILE" "$NAS_LOG_DIR"; }

echo "================================================================"
echo "Jellyfin Backup Started: $(date '+%Y-%m-%d %H:%M:%S')"
echo "================================================================"

# Stop Jellyfin to prevent database corruption
log "Stopping Jellyfin..."
systemctl stop jellyfin
sleep 5

if systemctl is-active --quiet jellyfin; then
    error "Jellyfin failed to stop!"
    upload_log
    exit 1
fi

# Includes /var/lib/jellyfin (database, metadata, plugins)
# and /etc/jellyfin (system.xml with wizard flag, network config, etc.)
log "Archiving Jellyfin data locally..."
tar -czf "$LOCAL_ARCHIVE" -C / var/lib/jellyfin etc/jellyfin
tar_status=$?

log "Starting Jellyfin..."
systemctl start jellyfin
sleep 3
if ! systemctl is-active --quiet jellyfin; then
    error "Jellyfin failed to start!"
    systemctl status jellyfin --no-pager
fi

if [[ $tar_status -ne 0 ]]; then
    error "Archive failed (tar exit $tar_status)"
    rm -f "${LOCAL_ARCHIVE:?}"
    upload_log
    exit 1
fi

# A newer local archive exists now; drop any left over from failed uploads
find "$STAGING_DIR" -maxdepth 1 -name "jellyfin_backup_*.tar.gz" ! -name "$BACKUP_NAME" -delete

log "Uploading $BACKUP_NAME ($(du -h "$LOCAL_ARCHIVE" | cut -f1)) to the NAS..."
if ! nas_upload "$LOCAL_ARCHIVE" "$NAS_BACKUP_DIR"; then
    log "Local archive kept for a manual retry: $LOCAL_ARCHIVE"
    upload_log
    exit 1
fi
rm -f "${LOCAL_ARCHIVE:?}"

log "Cleaning up old backups (keeping last $RETENTION_COUNT)..."
nas_prune "$NAS_BACKUP_DIR" 'jellyfin_backup_[0-9_]+\.tar\.gz' "$RETENTION_COUNT"
nas_prune "$NAS_LOG_DIR" 'backup_[0-9_]+\.log' "$LOG_RETENTION_DAYS"

# Cleanup old per-run logs (only backup_<timestamp>.log - append-only logs
# such as backup_cron.log are rotated by logrotate)
OLD_LOG_COUNT=$(find "$LOG_DIR" -maxdepth 1 -name "backup_[0-9]*.log" -type f -mtime +$LOG_RETENTION_DAYS 2>/dev/null | wc -l)
find "$LOG_DIR" -maxdepth 1 -name "backup_[0-9]*.log" -type f -mtime +$LOG_RETENTION_DAYS -delete 2>/dev/null
log "Deleted $OLD_LOG_COUNT local log(s) older than $LOG_RETENTION_DAYS days"

echo "================================================================"
echo "Jellyfin Backup Completed: $(date '+%Y-%m-%d %H:%M:%S')"
echo "================================================================"

upload_log
