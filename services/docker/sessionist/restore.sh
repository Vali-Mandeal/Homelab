#!/bin/bash

# Restore script for Sessionist
# Replaces the library with a backup chosen from the NAS. Run as root in the CT.

set -euo pipefail

COMPOSE_DIR="/opt/sessionist"
DATA_DIR="/opt/sessionist/data"

set -a; source /opt/sessionist/.env; set +a
: "${BACKUP_DIR:?BACKUP_DIR not set - re-run sessionist deploy}"

mapfile -t BACKUPS < <(ls -t "$BACKUP_DIR"/sessionist_backup_*.tar.gz 2>/dev/null)

if [[ ${#BACKUPS[@]} -eq 0 ]]; then
    echo "No backups found in $BACKUP_DIR"
    exit 1
fi

for i in "${!BACKUPS[@]}"; do
    echo "  $((i + 1))) $(basename "${BACKUPS[$i]}") ($(du -h "${BACKUPS[$i]}" | cut -f1))"
done

read -r -p "Select backup to restore (1-${#BACKUPS[@]}): " choice
if ! [[ "$choice" =~ ^[0-9]+$ ]] || [[ "$choice" -lt 1 ]] || [[ "$choice" -gt ${#BACKUPS[@]} ]]; then
    echo "Invalid selection"
    exit 1
fi
SELECTED="${BACKUPS[$((choice - 1))]}"

read -r -p "This replaces the current library. Continue? (y/N): " confirm
[[ "${confirm,,}" == "y" ]] || exit 0

cd "$COMPOSE_DIR"
docker compose stop
find "$DATA_DIR" -mindepth 1 -delete
tar -xzf "$SELECTED" -C "$DATA_DIR"
chown -R "${APP_UID}:${APP_UID}" "$DATA_DIR"
docker compose start

echo "Restored $(basename "$SELECTED")"
