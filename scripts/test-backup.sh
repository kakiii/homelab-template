#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/scripts" "$WORK/fake" "$WORK/vw-data/attachments" "$WORK/ha" "$WORK/rclone"
cp "$ROOT_DIR/scripts/backup.sh" "$WORK/scripts/backup.sh"
printf 'consistent database\n' >"$WORK/database"
printf 'unrelated snapshot\n' >"$WORK/vw-data/db_20260101_000000.sqlite3"
printf 'attachment\n' >"$WORK/vw-data/attachments/example"
printf 'homeassistant:\n' >"$WORK/ha/configuration.yaml"
cat >"$WORK/compose.yaml" <<'EOF'
services: {unconfigured: {}}
EOF
cat >"$WORK/heartbeat.env" <<'EOF'
BACKUP_TEST_HEARTBEAT_HOST=example.invalid
BACKUP_HEALTHCHECKS_URL="https://${BACKUP_TEST_HEARTBEAT_HOST}/backup=a=b" # Test heartbeat
EOF
unset BACKUP_HEALTHCHECKS_URL BACKUP_TEST_HEARTBEAT_HOST
BACKUP_TEST_DOCKER=$(command -v docker)
BACKUP_TEST_PYTHON=$(command -v python3)
export BACKUP_TEST_DOCKER BACKUP_TEST_PYTHON
export BACKUP_TEST_ROOT="$WORK"
export PATH="$WORK/fake:$PATH"
export RCLONE_CONFIG_DIR="$WORK/rclone"

cat >"$WORK/fake/docker" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "$1 $2" in
  'compose --project-directory') exec "$BACKUP_TEST_DOCKER" "$@" ;;
  'exec vaultwarden')
    [[ $BACKUP_TEST_CASE != database-failure ]] || exit 1
    cp "$BACKUP_TEST_ROOT/database" "$BACKUP_TEST_ROOT/vw-data/db_20260102_000000.sqlite3"
    echo "Backup to 'data/db_20260102_000000.sqlite3' was successful"
    ;;
  'inspect homeassistant')
    [[ $BACKUP_TEST_CASE != ha-missing ]] || exit 1
    echo running
    ;;
  'exec homeassistant')
    [[ $BACKUP_TEST_CASE != ha-failure ]] || { echo partial; exit 1; }
    tar -czf - -C "$BACKUP_TEST_ROOT/ha" .
    ;;
  'run --rm')
    printf '%s\n' "${*: -2}" >>"$BACKUP_TEST_ROOT/uploads"
    [[ ${*: -1} == backup-crypt:* ]] || exit 2
    [[ $BACKUP_TEST_CASE != upload-failure ]] || exit 1
    ;;
  *) exit 2 ;;
esac
STUB
cat >"$WORK/fake/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${*: -1}" >>"$BACKUP_TEST_ROOT/pings"
STUB
# flock is unavailable on some test hosts.
cat >"$WORK/fake/flock" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
cat >"$WORK/fake/python3" <<'STUB'
#!/usr/bin/env bash
if [[ $1 == -c ]]; then exec "$BACKUP_TEST_PYTHON" "$@"; fi
printf '%s\n' "$2" >>"$BACKUP_TEST_ROOT/verified"
[[ $BACKUP_TEST_CASE != invalid-archive ]]
STUB
chmod 755 "$WORK/fake/"*

for BACKUP_TEST_CASE in success no-heartbeat unrelated-env no-config legacy-config wrong-type ha-missing ha-failure upload-failure database-failure invalid-archive; do
  export BACKUP_TEST_CASE
  rm -rf "$WORK/backups"
  rm -f "$WORK/uploads" "$WORK/pings" "$WORK/verified" "$WORK/rclone/rclone.conf"
  cp "$WORK/heartbeat.env" "$WORK/.env"
  case "$BACKUP_TEST_CASE" in
  no-heartbeat) rm "$WORK/.env" ;;
  unrelated-env)
    cat >"$WORK/.env" <<'EOF'
OTHER='multiline
BACKUP_HEALTHCHECKS_URL=https://example.invalid/not-configured
value'
EOF
    ;;
  esac
  case "$BACKUP_TEST_CASE" in
  legacy-config)
    printf '[r2]\ntype = s3\n' >"$WORK/rclone/rclone.conf"
    mkdir "$WORK/backups"
    touch -t 202001010000 "$WORK/backups/"{vaultwarden-old.tar.gz,homeassistant-old.tar.gz,backup-old.log}
    ;;
  wrong-type) printf '[backup-crypt]\ntype = s3\n' >"$WORK/rclone/rclone.conf" ;;
  no-config) ;;
  *) printf '[backup-crypt]\ntype = crypt\n' >"$WORK/rclone/rclone.conf" ;;
  esac
  rc=0
  bash "$WORK/scripts/backup.sh" >"$WORK/output" 2>&1 || rc=$?
  [[ ! -e $WORK/vw-data/db_20260102_000000.sqlite3 ]]
  [[ $(cat "$WORK/vw-data/db_20260101_000000.sqlite3") == 'unrelated snapshot' ]]
  if [[ $BACKUP_TEST_CASE == success || $BACKUP_TEST_CASE == no-heartbeat || $BACKUP_TEST_CASE == unrelated-env ]]; then
    [[ $rc -eq 0 ]]
    [[ $(cat "$WORK/verified") == $'vaultwarden\nhomeassistant' ]]
    if [[ $BACKUP_TEST_CASE == success ]]; then
      [[ $(cat "$WORK/pings") == https://example.invalid/backup=a=b ]]
    else
      [[ ! -e $WORK/pings ]]
    fi
    [[ $(wc -l <"$WORK/uploads" | tr -d ' ') == 2 ]]
    [[ $(tar -xOf "$WORK"/backups/vaultwarden-*.tar.gz vw-data/db.sqlite3) == 'consistent database' ]]
    [[ $(tar -xOf "$WORK"/backups/vaultwarden-*.tar.gz vw-data/attachments/example) == attachment ]]
    [[ $(tar -xOf "$WORK"/backups/homeassistant-*.tar.gz ./configuration.yaml) == 'homeassistant:' ]]
  else
    [[ $rc -ne 0 ]]
    [[ $(cat "$WORK/pings") == https://example.invalid/backup=a=b/fail ]]
    if [[ $BACKUP_TEST_CASE != database-failure && $BACKUP_TEST_CASE != invalid-archive ]]; then
      [[ $(tar -xOf "$WORK"/backups/vaultwarden-*.tar.gz vw-data/db.sqlite3) == 'consistent database' ]]
    fi
    case "$BACKUP_TEST_CASE" in
    legacy-config)
      [[ ! -f $WORK/uploads ]]
      [[ ! -e $WORK/backups/vaultwarden-old.tar.gz && ! -e $WORK/backups/homeassistant-old.tar.gz && ! -e $WORK/backups/backup-old.log ]]
      [[ -f $(find "$WORK/backups" -name 'homeassistant-*.tar.gz') ]]
      ;;
    no-config | wrong-type | database-failure | invalid-archive) [[ ! -f $WORK/uploads ]] ;;
    ha-missing | ha-failure)
      [[ $(wc -l <"$WORK/uploads" | tr -d ' ') == 1 ]]
      [[ $(/usr/bin/find "$WORK/backups" -name 'homeassistant-*.tar.gz' | wc -l | tr -d ' ') == 0 ]]
      ;;
    esac
  fi
  printf 'backup test passed: %s\n' "$BACKUP_TEST_CASE"
done
