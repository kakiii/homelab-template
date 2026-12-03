#!/usr/bin/env bash
set -euo pipefail

SCRIPT_UNDER_TEST=${1:?pass setup.sh path}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
HOST_UID=$(id -u)
HOST_GID=$(id -g)
DOCKER_WORK=$WORK
if command -v cygpath >/dev/null 2>&1; then
  DOCKER_WORK=$(cygpath -w "$WORK")
  export MSYS_NO_PATHCONV=1
fi

install -m 755 "$SCRIPT_UNDER_TEST" "$WORK/setup.sh"
mkdir -p "$WORK/scripts" "$WORK/vw-data" "$WORK/fake"
printf 'services: {}\n' >"$WORK/docker-compose.yml"
printf '#!/usr/bin/env bash\ntouch /tmp/backup-ran\ntest -f /config/.storage/core.config && test -f /config/.storage/core.config_entries\n' >"$WORK/scripts/backup.sh"
chmod 755 "$WORK/scripts/backup.sh"
printf '# fixture accepts the test restore archive\n' >"$WORK/scripts/verify-backup.py"
printf 'placeholder\n' >"$WORK/vw-data/db.sqlite3"
printf 'TUNNEL_TOKEN=test-token\nDOMAIN=https://example.invalid\n' >"$WORK/.env"
printf '[backup-crypt]\ntype = crypt\n' >"$WORK/source-rclone.conf"

cat >"$WORK/domain-compose.yml" <<'EOF'
services:
  vaultwarden:
    image: vaultwarden/server
    environment:
      DOMAIN: ${DOMAIN}
EOF
for syntax in plain quoted commented interpolated whitespace; do
  printf 'TUNNEL_TOKEN=test-token\n' >"$WORK/domain-$syntax.env"
  case "$syntax" in
  plain) printf 'DOMAIN=https://example.invalid\n' ;;
  quoted) printf 'DOMAIN="https://example.invalid"\n' ;;
  commented) printf 'DOMAIN=https://example.invalid # public vault\n' ;;
  interpolated) printf "VAULT_HOST=example.invalid\nDOMAIN=\"https://\${VAULT_HOST}\"\n" ;;
  whitespace) printf 'DOMAIN = "https://example.invalid" # public vault\n' ;;
  esac >>"$WORK/domain-$syntax.env"
  env -u DOMAIN -u VAULT_HOST docker compose --project-directory "$WORK" \
    -f "$WORK/domain-compose.yml" --env-file "$WORK/domain-$syntax.env" \
    config --format json >"$WORK/domain-$syntax.json"
done
cp "$WORK/domain-plain.json" "$WORK/domain-resolved.json"

cat >"$WORK/fake/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> /tmp/docker-args
if [[ ${1:-} == info && $(id -un) == fixture ]]; then
  exit 1
elif [[ $* == *'config --format json' ]]; then
  cat /work/domain-resolved.json
elif [[ ${1:-} == inspect && ${2:-} == cloudflare-tunnel ]]; then
  printf 'running\n'
elif [[ ${1:-} == inspect ]]; then
  printf 'healthy\n'
elif [[ ${1:-} == exec && ${2:-} == homeassistant ]]; then
  shift 2
  exec "$@"
fi
exit 0
EOF

cat >"$WORK/fake/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat >"$WORK/curl-stub" <<'EOF'
#!/usr/bin/env bash
if [[ ${*: -1} == */alive && ${*: -1} != https://example.invalid/alive ]]; then
  exit 1
fi
if [[ ${FAIL_PUBLIC:-false} == true && ${*: -1} == https://example.invalid/alive ]]; then
  exit 1
fi
if [[ ${*: -1} == https://example.invalid/alive ]]; then
  printf '%s' "${PUBLIC_STATUS:-200}"
fi
if [[ ${FAIL_HA:-false} == true && ${*: -1} == http://127.0.0.1:8123/ ]]; then
  exit 1
fi
exit 0
EOF

cat >"$WORK/fake/apt-get" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> /tmp/apt-get-args
if [[ $1 == install && " $* " == *' curl '* ]]; then
  install -m 755 /work/curl-stub /work/fake/curl
  set -- install -y python3
fi
exec /usr/bin/apt-get "$@"
EOF

cat >"$WORK/fake/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat >"$WORK/fake/crontab" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> /tmp/crontab-args
if [[ ${*: -1} == - ]]; then
  cat > /tmp/crontab-content
fi
exit 0
EOF
chmod 755 "$WORK/fake/"*

docker run --rm \
  --env SUDO_USER=fixture \
  --env HOST_UID="$HOST_UID" \
  --env HOST_GID="$HOST_GID" \
  --volume "$DOCKER_WORK:/work" \
  debian:13-slim \
  bash -c '
    set -e
    groupadd docker
    useradd --create-home fixture
    export PATH=/work/fake:$PATH
    if command -v python3; then
      echo "setup fixture must start without python3" >&2
      exit 1
    fi
    if /work/setup.sh --check > /tmp/missing-python-output 2>&1; then
      echo "deployment check succeeded without python3" >&2
      exit 1
    fi
    grep -q "python3 is required for deployment checks" /tmp/missing-python-output
    mv /work/.env /work/.env.saved
    if /work/setup.sh --check > /tmp/missing-domain-output 2>&1; then
      echo "setup succeeded without DOMAIN" >&2
      exit 1
    fi
    grep -q "set the public Vaultwarden URL" /tmp/missing-domain-output
    mv /work/.env.saved /work/.env
    test ! -e /tmp/docker-args
    test ! -e /tmp/apt-get-args
    if command -v curl; then
      echo "curl fixture must start without curl" >&2
      exit 1
    fi
    /work/setup.sh --rclone-config /work/source-rclone.conf
    grep -qE "^install -y .*curl$" /tmp/apt-get-args
    if grep -q "docker-ce" /tmp/apt-get-args; then
      echo "installing curl also reinstalled Docker" >&2
      exit 1
    fi
    uid=$(id -u fixture)
    for path in /work/.env /work/vw-data /work/scripts/backup.sh /work/backups \
      /home/fixture/.config/rclone /home/fixture/.config/rclone/rclone.conf; do
      test "$(stat -c %u "$path")" = "$uid"
    done
    grep -q -- "-u fixture" /tmp/crontab-args
    grep -q "/work/scripts/backup.sh" /tmp/crontab-content
    grep -q "umask 077" /tmp/crontab-content
    grep -Fq "backup-\$(date +\\%F).log" /tmp/crontab-content
    grep -Fq "compose --project-directory /work up -d --remove-orphans" /tmp/docker-args
    test "$(stat -c %a /work/backups)" = 700
    test ! -e /tmp/backup-ran
    /work/setup.sh --check
    if FAIL_PUBLIC=true /work/setup.sh --check > /tmp/check-output 2>&1; then
      echo "public endpoint failure was not rejected" >&2
      exit 1
    fi
    grep -q "public Vaultwarden endpoint did not respond" /tmp/check-output
    if PUBLIC_STATUS=302 /work/setup.sh --check > /tmp/check-output 2>&1; then
      echo "public endpoint redirect was not rejected" >&2
      exit 1
    fi
    grep -q "public Vaultwarden endpoint did not respond with HTTP 2xx" /tmp/check-output
    if FAIL_HA=true /work/setup.sh --check > /tmp/check-output 2>&1; then
      echo "Home Assistant readiness failure was not rejected" >&2
      exit 1
    fi
    grep -q "homeassistant failed readiness checks" /tmp/check-output
    for syntax in plain quoted commented interpolated whitespace; do
      cp "/work/domain-$syntax.env" /work/.env
      cp "/work/domain-$syntax.json" /work/domain-resolved.json
      /work/setup.sh --check
    done
    cp /work/domain-plain.env /work/.env
    mkdir -p /config/.storage
    touch /config/configuration.yaml
    printf "%s\n" "{\"data\":{\"users\":[{\"is_owner\":false,\"system_generated\":true}]}}" > /config/.storage/auth
    printf "%s\n" "{\"data\":{\"entries\":[{\"domain\":\"sun\",\"source\":\"import\"},{\"domain\":\"backup\",\"source\":\"system\"}]}}" > /config/.storage/core.config_entries
    tar -C /work -czf /tmp/vaultwarden-restore.tar.gz vw-data
    rm -rf /work/vw-data
    SUDO_USER=root /work/setup.sh --restore /tmp/vaultwarden-restore.tar.gz \
      --rclone-config /work/source-rclone.conf > /tmp/restore-output 2>&1
    grep -q "complete Home Assistant onboarding" /tmp/restore-output
    test ! -e /tmp/backup-ran
    printf "%s\n" "{\"data\":{\"users\":[{\"is_owner\":false,\"system_generated\":false}]}}" > /config/.storage/auth
    if SUDO_USER=root /work/setup.sh > /tmp/partial-ha-auth-output 2>&1; then
      echo "Home Assistant account data skipped backup verification" >&2
      exit 1
    fi
    test -e /tmp/backup-ran
    rm /tmp/backup-ran /config/.storage/auth
    printf "%s\n" "{\"data\":{\"entries\":[{\"domain\":\"mqtt\",\"source\":\"user\"}]}}" > /config/.storage/core.config_entries
    if SUDO_USER=root /work/setup.sh > /tmp/partial-ha-output 2>&1; then
      echo "incomplete Home Assistant restore skipped backup verification" >&2
      exit 1
    fi
    test -e /tmp/backup-ran
    rm /tmp/backup-ran
    touch /config/.storage/core.config
    SUDO_USER=root /work/setup.sh --fresh > /tmp/fresh-output 2>&1
    test -e /tmp/backup-ran
    chown -R "$HOST_UID:$HOST_GID" /work
  '

echo "sudo ownership and crontab test passed"
