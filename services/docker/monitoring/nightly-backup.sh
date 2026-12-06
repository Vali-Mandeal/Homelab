#!/bin/bash

# Nightly backup script for Monitoring Stack
# Exports Grafana dashboards, stops containers, archives the Grafana +
# Prometheus + Loki volumes locally, restarts, then uploads the archive to the
# NAS with smbclient (shared nas-upload library) - never through the SMB bind
# mount, where a NAS dropout can hang the host kernel. Runs as root: the
# Docker volume dirs are root-only. Logs stay local; each run's log is copied
# to the NAS.

set -o pipefail

export TZ="Europe/Bucharest"

COMPOSE_DIR="/opt/monitoring"

# BACKUP_DIR (NAS location, under the bind mount), LOG_DIR (local), the
# Grafana settings and the share connection settings are written by deploy.sh
if [[ -f /opt/monitoring/.env ]]; then
    set -a; source /opt/monitoring/.env; set +a
fi
if [[ -f /etc/homelab/nas.env ]]; then
    set -a; source /etc/homelab/nas.env; set +a
fi
: "${BACKUP_DIR:?BACKUP_DIR not set - re-run monitoring deploy}"
: "${LOG_DIR:?LOG_DIR not set - re-run monitoring deploy}"
: "${NAS_MOUNT:?NAS_MOUNT not set - re-run monitoring deploy}"
: "${GRAFANA_ADMIN_PASSWORD:?}"

STAGING_DIR="/var/backups/monitoring/staging"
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
source /usr/local/lib/homelab/nas-upload.sh || { error "nas-upload library missing - re-run monitoring deploy"; exit 1; }
NAS_BACKUP_DIR=$(nas_rel "$BACKUP_DIR")
NAS_LOG_DIR=$(nas_rel "$(dirname "$BACKUP_DIR")/logs")

fail() {
    error "$1"
    nas_put_log "$LOG_FILE" "$NAS_LOG_DIR"
    exit 1
}

log "=========================================="
log "Starting nightly backup of Monitoring Stack"
log "=========================================="
log "Backup Destination: //$NAS_HOST/$NAS_SHARE/$NAS_BACKUP_DIR"
log "Log file: $LOG_FILE"

# All three volumes are required - a partial archive is not a backup
GRAFANA_VOL=$(docker volume inspect monitoring_grafana-data -f '{{.Mountpoint}}' 2>/dev/null || echo "")
PROMETHEUS_VOL=$(docker volume inspect monitoring_prometheus-data -f '{{.Mountpoint}}' 2>/dev/null || echo "")
LOKI_VOL=$(docker volume inspect monitoring_loki-data -f '{{.Mountpoint}}' 2>/dev/null || echo "")
for vol in "$GRAFANA_VOL" "$PROMETHEUS_VOL" "$LOKI_VOL"; do
    [[ -n "$vol" && -d "$vol" ]] || fail "Docker volume missing (grafana: '$GRAFANA_VOL', prometheus: '$PROMETHEUS_VOL', loki: '$LOKI_VOL')"
done

# ==============================================================================
# Export Grafana dashboards (while still running)
# ==============================================================================

log "Exporting Grafana dashboards..."
DASHBOARDS_DIR="/tmp/grafana-dashboards-${TIMESTAMP}"
mkdir -p "$DASHBOARDS_DIR"

GRAFANA_URL="http://localhost:${GRAFANA_PORT:-3001}"
GRAFANA_AUTH="admin:${GRAFANA_ADMIN_PASSWORD}"

DASHBOARD_UIDS=$(curl -sf -u "$GRAFANA_AUTH" "${GRAFANA_URL}/api/search?type=dash-db" \
    2>/dev/null | python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
    for d in data:
        print(d.get('uid', ''))
except:
    pass
" 2>/dev/null || true)

DASH_COUNT=0
for uid in $DASHBOARD_UIDS; do
    [[ -z "$uid" ]] && continue
    curl -sf -u "$GRAFANA_AUTH" "${GRAFANA_URL}/api/dashboards/uid/${uid}" \
        > "${DASHBOARDS_DIR}/${uid}.json" 2>/dev/null && ((DASH_COUNT++)) || true
done

if [[ $DASH_COUNT -gt 0 ]]; then
    log "Exported ${DASH_COUNT} Grafana dashboard(s)"
else
    log "No custom dashboards to export (or Grafana not reachable)"
fi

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

BACKUP_NAME="monitoring_backup_${TIMESTAMP}.tar.gz"
LOCAL_ARCHIVE="$STAGING_DIR/$BACKUP_NAME"

log "Archiving volumes and dashboards locally..."
tar -czf "$LOCAL_ARCHIVE" \
    -C "$(dirname "$GRAFANA_VOL")" "$(basename "$GRAFANA_VOL")" \
    -C "$(dirname "$PROMETHEUS_VOL")" "$(basename "$PROMETHEUS_VOL")" \
    -C "$(dirname "$LOKI_VOL")" "$(basename "$LOKI_VOL")" \
    -C /tmp "grafana-dashboards-${TIMESTAMP}" 2>/dev/null
tar_status=$?
rm -rf "$DASHBOARDS_DIR"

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
find "$STAGING_DIR" -maxdepth 1 -name "monitoring_backup_*.tar.gz" ! -name "$BACKUP_NAME" -delete

log "Uploading $BACKUP_NAME to the NAS..."
if ! nas_upload "$LOCAL_ARCHIVE" "$NAS_BACKUP_DIR"; then
    log "Local archive kept for a manual retry: $LOCAL_ARCHIVE"
    fail "Upload failed"
fi
rm -f "$LOCAL_ARCHIVE"

log "Cleaning up old backups (keeping last $RETENTION_COUNT)..."
nas_prune "$NAS_BACKUP_DIR" 'monitoring_backup_[0-9_]+\.tar\.gz' "$RETENTION_COUNT"
nas_prune "$NAS_LOG_DIR" 'backup_[0-9_]+\.log' "$LOG_RETENTION_DAYS"

old_log_count=$(find "$LOG_DIR" -maxdepth 1 -name "backup_[0-9]*.log" -type f -mtime +$LOG_RETENTION_DAYS 2>/dev/null | wc -l)
find "$LOG_DIR" -maxdepth 1 -name "backup_[0-9]*.log" -type f -mtime +$LOG_RETENTION_DAYS -delete 2>/dev/null || true
log "Deleted $old_log_count local log(s) older than $LOG_RETENTION_DAYS days"

log "=========================================="
log "Monitoring Backup Completed: $(get_timestamp)"
log "=========================================="

nas_put_log "$LOG_FILE" "$NAS_LOG_DIR"
