#!/bin/bash
set -euo pipefail
umask 077

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
STAMP=$(date +%Y-%m-%d-%H%M%S)
BACKUP_DIR="$ROOT_DIR/backups"
DATA_DIR="$ROOT_DIR/vw-data"
DB_BACKUP=""
ARCHIVE="$BACKUP_DIR/vaultwarden-$STAMP.tar.gz"
STAGING_DIR=$(mktemp -d)
RCLONE_CONFIG_DIR="${RCLONE_CONFIG_DIR:-$HOME/.config/rclone}"
RCLONE_IMAGE="rclone/rclone@sha256:c61954aaa32328a5486715dd063a81c7879f5195ad3505cd362deddd509dc4a1"
BACKUP_STATUS=0

on_exit() {
  local rc=$? url
  if [[ -n $DB_BACKUP ]]; then
    rm -f -- "$DB_BACKUP" || { ((rc != 0)) || rc=1; }
  fi
  rm -rf -- "$STAGING_DIR" || { ((rc != 0)) || rc=1; }
  # Resolve only the heartbeat value, even when the deployment model is invalid.
  if [[ -f $ROOT_DIR/.env ]] &&
    url=$(
      docker compose --project-directory "$ROOT_DIR" --env-file "$ROOT_DIR/.env" \
        -f - config --format json 2>/dev/null <<'YAML' |
services:
  heartbeat:
    image: scratch
    environment:
      BACKUP_HEALTHCHECKS_URL: ${BACKUP_HEALTHCHECKS_URL:-}
YAML
        python3 -c 'import json, sys; print(json.load(sys.stdin)["services"]["heartbeat"]["environment"]["BACKUP_HEALTHCHECKS_URL"])' 2>/dev/null
    ) &&
    [[ -n $url ]]; then
    if [[ $rc -ne 0 ]]; then url="$url/fail"; fi
    curl -q -fgs -m 10 --retry 3 -o /dev/null -- "$url" || true
  fi
  exit "$rc"
}
trap on_exit EXIT

mkdir -p "$BACKUP_DIR" "$STAGING_DIR/vw-data"
chmod 700 "$BACKUP_DIR"
exec 9>"$BACKUP_DIR/.backup.lock"
flock 9

# Ask Vaultwarden to create a consistent database backup using SQLite's
# VACUUM INTO support, then identify the file produced by that command.
backup_output=$(docker exec vaultwarden /vaultwarden backup) || {
  rc=$?
  printf '%s\n' "$backup_output" >&2
  exit "$rc"
}
snapshot_pattern="Backup to '/?data/(db_[0-9]{8}_[0-9]{6}\.sqlite3)' was successful$"
if [[ ! $backup_output =~ $snapshot_pattern ]]; then
  echo "Error: Vaultwarden did not report the generated database snapshot" >&2
  exit 1
fi
DB_BACKUP="$DATA_DIR/${BASH_REMATCH[1]}"
cp "$DB_BACKUP" "$STAGING_DIR/vw-data/db.sqlite3"

# Copy non-database data, then archive it with the consistent database backup.
tar -C "$DATA_DIR" --exclude='db.sqlite3*' --exclude='db_*.sqlite3' -cf - . |
  tar -C "$STAGING_DIR/vw-data" -xf -
tar -C "$STAGING_DIR" -czf "$STAGING_DIR/vaultwarden.tar.gz" vw-data
python3 "$ROOT_DIR/scripts/verify-backup.py" vaultwarden "$STAGING_DIR/vaultwarden.tar.gz"
mv "$STAGING_DIR/vaultwarden.tar.gz" "$ARCHIVE"

# Archive the Home Assistant configuration from inside the container, which
# owns the files as root. The recorder database holds only history and a hot
# copy of it could be inconsistent, so it is excluded.
HA_ARCHIVE=""
if docker inspect homeassistant --format '{{.State.Status}}' 2>/dev/null |
  grep -qx running; then
  if docker exec homeassistant \
    tar -czf - --exclude='home-assistant_v2.db*' -C /config . >"$STAGING_DIR/homeassistant.tar.gz" &&
    python3 "$ROOT_DIR/scripts/verify-backup.py" homeassistant "$STAGING_DIR/homeassistant.tar.gz"; then
    HA_ARCHIVE="$BACKUP_DIR/homeassistant-$STAMP.tar.gz"
    mv "$STAGING_DIR/homeassistant.tar.gz" "$HA_ARCHIVE"
  else
    echo "Error: Home Assistant backup failed" >&2
    BACKUP_STATUS=1
  fi
else
  echo "Error: homeassistant is not running; its backup is missing" >&2
  BACKUP_STATUS=1
fi

# Require encryption before uploading either archive.
if test -f "$RCLONE_CONFIG_DIR/rclone.conf"; then
  if awk '
    /^\[/ { section = ($0 ~ /^\[backup-crypt\][[:space:]]*$/) }
    section && /^[[:space:]]*type[[:space:]]*=/ {
      sub(/^[^=]*=[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      if ($0 == "crypt") found = 1
    }
    END { exit !found }
  ' "$RCLONE_CONFIG_DIR/rclone.conf"; then
    for archive in "$ARCHIVE" ${HA_ARCHIVE:+"$HA_ARCHIVE"}; do
      docker run --rm \
        --user "$(id -u):$(id -g)" \
        --volume "$RCLONE_CONFIG_DIR:/config/rclone:ro" \
        --volume "$BACKUP_DIR:/data:ro" \
        "$RCLONE_IMAGE" \
        copyto "/data/$(basename "$archive")" \
        "backup-crypt:$(basename "$archive")"
    done
  else
    echo "Error: configure backup-crypt as a crypt remote; refusing unencrypted upload" >&2
    BACKUP_STATUS=1
  fi
else
  echo "Error: rclone config not found; backups are local only" >&2
  BACKUP_STATUS=1
fi

# Keep seven days of local archives.
find "$BACKUP_DIR" -type f -name 'vaultwarden-*.tar.gz' -mtime +7 -delete
find "$BACKUP_DIR" -type f -name 'homeassistant-*.tar.gz' -mtime +7 -delete
find "$BACKUP_DIR" -type f -name 'backup-*.log' -mtime +7 -delete

if [[ $BACKUP_STATUS -ne 0 ]]; then
  echo "Backup incomplete; local Vaultwarden archive: $ARCHIVE" >&2
  exit "$BACKUP_STATUS"
fi
echo "Backup completed locally and off-site: $ARCHIVE"
