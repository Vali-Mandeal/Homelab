#!/bin/bash

# Nightly backup script for Sessionist
# Archives locally with the app stopped, restarts it, and only then copies to
# the NAS: a stalled SMB share can delay the copy but never holds the app down.

set -o pipefail

export TZ="Europe/Bucharest"

COMPOSE_DIR="/opt/sessionist"
DATA_DIR="/opt/sessionist/data"
TMP_DIR="/opt/sessionist/tmp"
LOG_DIR="/opt/sessionist/logs"

# BACKUP_DIR comes from /opt/sessionist/.env (written by deploy.sh)
if [[ -f /opt/sessionist/.env ]]; then
    set -a; source /opt/sessionist/.env; set +a
fi
: "${BACKUP_DIR:?BACKUP_DIR not set - re-run sessionist deploy}"

RETENTION_COUNT=7
LOG_RETENTION_DAYS=14
NAS_TIMEOUT=300

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_NAME="sessionist_backup_${TIMESTAMP}.tar.gz"
LOCAL_ARCHIVE="${TMP_DIR}/${BACKUP_NAME}"
NAS_ARCHIVE="${BACKUP_DIR}/${BACKUP_NAME}"

exec > >(tee -a "$LOG_DIR/backup_${TIMESTAMP}.log") 2>&1

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"; }

log "Stopping Sessionist for a clean copy of the database..."
cd "$COMPOSE_DIR" || exit 1
docker compose stop 2>&1

tar -czf "$LOCAL_ARCHIVE" -C "$DATA_DIR" .
tar_status=$?

log "Starting Sessionist..."
docker compose start 2>&1
start_status=$?

if [[ $tar_status -ne 0 ]]; then
    log "ERROR: archive failed"
    rm -f "${LOCAL_ARCHIVE:?}"
    exit 1
fi

log "Copying $BACKUP_NAME ($(du -h "$LOCAL_ARCHIVE" | cut -f1)) to the NAS..."
if ! timeout "$NAS_TIMEOUT" cp "$LOCAL_ARCHIVE" "$NAS_ARCHIVE"; then
    log "ERROR: copy to NAS failed or timed out"
    rm -f "${LOCAL_ARCHIVE:?}"
    timeout 30 rm -f "${NAS_ARCHIVE:?}"
    exit 1
fi
rm -f "${LOCAL_ARCHIVE:?}"

timeout 60 ls -t "$BACKUP_DIR"/sessionist_backup_*.tar.gz 2>/dev/null \
    | tail -n +$((RETENTION_COUNT + 1)) | xargs -r timeout 60 rm -f

find "$LOG_DIR" -maxdepth 1 -name "backup_[0-9]*.log" -type f -mtime +$LOG_RETENTION_DAYS -delete 2>/dev/null || true

if [[ $start_status -ne 0 ]]; then
    log "ERROR: backup saved, but Sessionist failed to start"
    exit 1
fi

log "Backup complete"
