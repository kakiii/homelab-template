#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RESTORE_ARCHIVE=""
ENV_SOURCE=""
RCLONE_SOURCE=""
DOMAIN=""
FRESH=false
CHECK_ONLY=false
RUN_BACKUP_TEST=true
ENABLE_AUTO_DEPLOY=false

log() { printf '\n==> %s\n' "$*"; }
warn() { printf 'Warning: %s\n' "$*" >&2; }
die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage:
  ./setup.sh [options]

Set up this Vaultwarden deployment on a Debian or Ubuntu host. The script is
idempotent: run it again to repair packages, pull images, restore the cron job,
and verify the deployment.

Data options (one is required when vw-data/db.sqlite3 does not exist):
  --restore FILE         Restore a vaultwarden-*.tar.gz backup
  --fresh                Explicitly create a new, empty Vaultwarden data folder

Configuration options:
  --env-file FILE        Install an existing production .env file
  --rclone-config FILE   Install an existing rclone.conf for R2 backups
  --domain URL           Public Vaultwarden URL, such as https://vault.example.com
                         (required unless .env sets DOMAIN; replaces it when given)
  --skip-backup-test     Do not create/upload a verification backup
  --enable-auto-deploy   Check origin/main every 15 minutes and deploy updates
  --check                Only check an already-installed deployment
  -h, --help             Show this help

Examples:
  ./setup.sh --restore ~/vaultwarden-latest.tar.gz --env-file ~/.vaultwarden.env \
    --rclone-config ~/.config/rclone/rclone.conf

  ./setup.sh --fresh --domain https://vault.example.com
  ./setup.sh --check
EOF
}

while (($#)); do
  case "$1" in
  --restore)
    [[ $# -ge 2 ]] || die "--restore needs a file"
    RESTORE_ARCHIVE=$2
    shift 2
    ;;
  --env-file)
    [[ $# -ge 2 ]] || die "--env-file needs a file"
    ENV_SOURCE=$2
    shift 2
    ;;
  --rclone-config)
    [[ $# -ge 2 ]] || die "--rclone-config needs a file"
    RCLONE_SOURCE=$2
    shift 2
    ;;
  --domain)
    [[ $# -ge 2 ]] || die "--domain needs a URL"
    DOMAIN=$2
    shift 2
    ;;
  --fresh)
    FRESH=true
    shift
    ;;
  --skip-backup-test)
    RUN_BACKUP_TEST=false
    shift
    ;;
  --enable-auto-deploy)
    ENABLE_AUTO_DEPLOY=true
    shift
    ;;
  --check)
    CHECK_ONLY=true
    shift
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *) die "unknown option: $1" ;;
  esac
done

[[ -z $DOMAIN || $DOMAIN == https://* ]] || die "--domain must be an https:// URL"
[[ -z $ENV_SOURCE || -f $ENV_SOURCE ]] || die "environment file not found: $ENV_SOURCE"
if [[ -z $DOMAIN ]] && ! grep -qsE '^[[:space:]]*DOMAIN[[:space:]]*=[[:space:]]*[^[:space:]#]' "${ENV_SOURCE:-$ROOT_DIR/.env}"; then
  die "set the public Vaultwarden URL with --domain or DOMAIN in .env"
fi
[[ -z $RESTORE_ARCHIVE || $FRESH == false ]] || die "use either --restore or --fresh, not both"

if [[ $(uname -s) != Linux ]]; then
  die "this script supports Linux hosts only"
fi

if [[ $CHECK_ONLY == true ]] && ! command -v python3 >/dev/null; then
  die "python3 is required for deployment checks; install it and retry"
fi

if [[ $EUID -eq 0 ]]; then
  SUDO=()
  TARGET_USER=${SUDO_USER:-root}
else
  command -v sudo >/dev/null || die "sudo is required to install system packages"
  SUDO=(sudo)
  TARGET_USER=$USER
fi

TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
[[ -n $TARGET_HOME ]] || die "could not determine the home directory for $TARGET_USER"
TARGET_GROUP=$(id -gn "$TARGET_USER")

as_root() { "${SUDO[@]}" "$@"; }

as_target() {
  if [[ $EUID -eq 0 && $TARGET_USER != root ]]; then
    runuser -u "$TARGET_USER" -- "$@"
  else
    "$@"
  fi
}

chown_to_target() {
  if [[ $EUID -eq 0 && $TARGET_USER != root ]]; then
    chown "$TARGET_USER:$TARGET_GROUP" "$@"
  fi
}

chown_to_target_recursive() {
  if [[ $EUID -eq 0 && $TARGET_USER != root ]]; then
    chown -R "$TARGET_USER:$TARGET_GROUP" "$@"
  fi
}

target_crontab_list() {
  if [[ $EUID -eq 0 && $TARGET_USER != root ]]; then
    crontab -u "$TARGET_USER" -l
  else
    crontab -l
  fi
}

target_crontab_install() {
  if [[ $EUID -eq 0 && $TARGET_USER != root ]]; then
    crontab -u "$TARGET_USER" -
  else
    crontab -
  fi
}

install_docker_and_cron() {
  local packages=()
  command -v python3 >/dev/null || packages+=(python3)
  command -v curl >/dev/null || packages+=(ca-certificates curl)
  if ((${#packages[@]})); then
    as_root apt-get update
    as_root apt-get install -y "${packages[@]}"
  fi
  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1 &&
    command -v crontab >/dev/null; then
    log "Docker, Compose, and cron are already installed"
  else
    log "Installing Docker Engine, Compose, and cron from official packages"
    as_root true
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-}" in
    debian | ubuntu) ;;
    *) die "automatic Docker installation supports Debian and Ubuntu only" ;;
    esac

    as_root apt-get update
    as_root apt-get install -y ca-certificates cron
    as_root install -m 0755 -d /etc/apt/keyrings
    as_root curl -fsSL "https://download.docker.com/linux/$ID/gpg" \
      -o /etc/apt/keyrings/docker.asc
    as_root chmod a+r /etc/apt/keyrings/docker.asc

    local arch source_file
    arch=$(dpkg --print-architecture)
    source_file=/etc/apt/sources.list.d/docker.sources
    printf '%s\n' \
      'Types: deb' \
      "URIs: https://download.docker.com/linux/$ID" \
      "Suites: $VERSION_CODENAME" \
      'Components: stable' \
      "Architectures: $arch" \
      'Signed-By: /etc/apt/keyrings/docker.asc' |
      as_root tee "$source_file" >/dev/null

    as_root apt-get update
    as_root apt-get install -y docker-ce docker-ce-cli containerd.io \
      docker-buildx-plugin docker-compose-plugin
  fi

  if ! systemctl is-active --quiet docker || ! systemctl is-enabled --quiet docker ||
    ! systemctl is-active --quiet cron || ! systemctl is-enabled --quiet cron; then
    as_root systemctl enable --now docker cron
  fi
  if [[ $TARGET_USER != root ]] && ! id -nG "$TARGET_USER" | tr ' ' '\n' | grep -qx docker; then
    log "Granting $TARGET_USER access to Docker"
    as_root usermod -aG docker "$TARGET_USER"
    warn "Docker group access takes effect for new logins; this run will use sudo where needed"
  fi
}

select_docker_command() {
  if docker info >/dev/null 2>&1; then
    DOCKER=(docker)
  elif as_root docker info >/dev/null 2>&1; then
    DOCKER=("${SUDO[@]}" docker)
  else
    die "Docker daemon is not accessible"
  fi
}

compose() { "${DOCKER[@]}" compose --project-directory "$ROOT_DIR" "$@"; }

install_env() {
  if [[ -n $ENV_SOURCE ]]; then
    [[ -f $ENV_SOURCE ]] || die "environment file not found: $ENV_SOURCE"
    if [[ $(readlink -f "$ENV_SOURCE") != $(readlink -f "$ROOT_DIR/.env") ]]; then
      install -m 600 "$ENV_SOURCE" "$ROOT_DIR/.env"
    fi
  elif [[ ! -f $ROOT_DIR/.env ]]; then
    [[ -t 0 ]] || die ".env is absent; use --env-file when running non-interactively"
    log "Creating .env (input is not echoed)"
    local tunnel_token push_id push_key
    read -rsp "Cloudflare Tunnel token: " tunnel_token
    printf '\n'
    [[ -n $tunnel_token ]] || die "Cloudflare Tunnel token cannot be empty"
    read -rsp "Vaultwarden push installation ID (optional): " push_id
    printf '\n'
    read -rsp "Vaultwarden push installation key (optional): " push_key
    printf '\n'
    umask 077
    {
      printf 'DOMAIN=%s\n' "$DOMAIN"
      printf 'TUNNEL_TOKEN=%s\n' "$tunnel_token"
      printf 'PUSH_INSTALLATION_ID=%s\n' "$push_id"
      printf 'PUSH_INSTALLATION_KEY=%s\n' "$push_key"
    } >"$ROOT_DIR/.env"
  fi

  chmod 600 "$ROOT_DIR/.env"
  grep -qE '^TUNNEL_TOKEN=.+$' "$ROOT_DIR/.env" ||
    die ".env must contain a non-empty TUNNEL_TOKEN"
  if [[ -n $DOMAIN ]]; then
    sed -i -E '/^[[:space:]]*DOMAIN[[:space:]]*=/d' "$ROOT_DIR/.env"
    printf 'DOMAIN=%s\n' "$DOMAIN" >>"$ROOT_DIR/.env"
  fi
  if [[ $FRESH == true ]] && ! grep -q '^SIGNUPS_ALLOWED=' "$ROOT_DIR/.env"; then
    printf 'SIGNUPS_ALLOWED=true\n' >>"$ROOT_DIR/.env"
    warn "fresh install: disable SIGNUPS_ALLOWED after creating the first account"
  fi
  chown_to_target "$ROOT_DIR/.env"
}

restore_data() {
  if [[ -f $ROOT_DIR/vw-data/db.sqlite3 ]]; then
    [[ -z $RESTORE_ARCHIVE ]] || die "vw-data already contains a database; refusing to overwrite it"
    log "Existing Vaultwarden data found"
    chown_to_target_recursive "$ROOT_DIR/vw-data"
    return
  fi

  if [[ -n $RESTORE_ARCHIVE ]]; then
    [[ -f $RESTORE_ARCHIVE ]] || die "restore archive not found: $RESTORE_ARCHIVE"
    log "Validating and restoring $RESTORE_ARCHIVE"
    python3 "$ROOT_DIR/scripts/verify-backup.py" vaultwarden "$RESTORE_ARCHIVE"
    local listing restore_dir
    listing=$(mktemp)
    restore_dir=$(mktemp -d "$ROOT_DIR/.restore.XXXXXX")
    trap 'rm -f "${listing:-}"; rm -rf "${restore_dir:-}"' RETURN
    tar -tzf "$RESTORE_ARCHIVE" >"$listing"
    grep -qx 'vw-data/db.sqlite3' "$listing" ||
      die "archive does not contain vw-data/db.sqlite3"
    if grep -Eq '(^/|(^|/)\.\.(/|$))' "$listing"; then
      die "archive contains an unsafe path"
    fi
    tar -xzf "$RESTORE_ARCHIVE" -C "$restore_dir"
    [[ -f $restore_dir/vw-data/db.sqlite3 ]] || die "restored database is missing"
    rmdir "$ROOT_DIR/vw-data" 2>/dev/null || true
    mv "$restore_dir/vw-data" "$ROOT_DIR/vw-data"
    rm -f "$listing"
    rmdir "$restore_dir"
    trap - RETURN
  elif [[ $FRESH == true ]]; then
    log "Creating a new empty Vaultwarden data directory"
    mkdir -p "$ROOT_DIR/vw-data"
  else
    die "no database found; use --restore FILE or explicitly use --fresh"
  fi
  chown_to_target_recursive "$ROOT_DIR/vw-data"
}

install_rclone_config() {
  [[ -n $RCLONE_SOURCE ]] || return 0
  [[ -f $RCLONE_SOURCE ]] || die "rclone config not found: $RCLONE_SOURCE"
  log "Installing R2 rclone configuration"
  install -d -m 700 "$TARGET_HOME/.config/rclone"
  if [[ $(readlink -f "$RCLONE_SOURCE") != $(readlink -f "$TARGET_HOME/.config/rclone/rclone.conf") ]]; then
    install -m 600 "$RCLONE_SOURCE" "$TARGET_HOME/.config/rclone/rclone.conf"
  else
    chmod 600 "$TARGET_HOME/.config/rclone/rclone.conf"
  fi
  chown_to_target "$TARGET_HOME/.config" "$TARGET_HOME/.config/rclone" \
    "$TARGET_HOME/.config/rclone/rclone.conf"
}

wait_for_vaultwarden() {
  local status
  for _ in $(seq 1 45); do
    status=$("${DOCKER[@]}" inspect vaultwarden \
      --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' \
      2>/dev/null || true)
    [[ $status == healthy ]] && return
    [[ $status == exited || $status == unhealthy ]] &&
      die "Vaultwarden failed health checks; run: docker logs vaultwarden"
    sleep 2
  done
  die "timed out waiting for Vaultwarden to become healthy"
}

install_backup_schedule() {
  log "Installing nightly backup schedule"
  chmod 700 "$ROOT_DIR/scripts/backup.sh"
  install -d -m 700 "$ROOT_DIR/backups"
  chown_to_target "$ROOT_DIR/scripts/backup.sh"
  chown_to_target_recursive "$ROOT_DIR/backups"
  local cron_line current
  cron_line="0 2 * * * umask 077; $ROOT_DIR/scripts/backup.sh >> $ROOT_DIR/backups/backup-\$(date +\\%F).log 2>&1"
  current=$(target_crontab_list 2>/dev/null || true)
  {
    printf '%s\n' "$current" | grep -vF "$ROOT_DIR/scripts/backup.sh" || true
    printf '%s\n' "$cron_line"
  } | sed '/^[[:space:]]*$/d' | target_crontab_install
}

install_auto_deploy() {
  [[ -d $ROOT_DIR/.git ]] || die "automatic deployment requires a Git checkout"
  command -v git >/dev/null || die "automatic deployment requires Git"
  [[ $(git -C "$ROOT_DIR" symbolic-ref --short HEAD) == main ]] ||
    die "automatic deployment requires the main branch"
  if ! git -C "$ROOT_DIR" diff --quiet ||
    ! git -C "$ROOT_DIR" diff --cached --quiet; then
    die "automatic deployment requires a clean checkout"
  fi
  git -C "$ROOT_DIR" remote get-url origin >/dev/null 2>&1 ||
    die "automatic deployment requires an origin remote"
  command -v flock >/dev/null || die "automatic deployment requires flock"

  log "Installing automatic deployment timer"
  chmod 700 "$ROOT_DIR/scripts/deploy.sh"
  chown_to_target "$ROOT_DIR/scripts/deploy.sh"

  local unit_dir
  unit_dir=$(mktemp -d)
  trap 'rm -rf "${unit_dir:-}"' RETURN
  cat >"$unit_dir/homelab-deploy.service" <<EOF
[Unit]
Description=Deploy homelab updates from origin/main
After=docker.service network-online.target
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
User=$TARGET_USER
Group=$TARGET_GROUP
Environment=HOME=$TARGET_HOME
WorkingDirectory=$ROOT_DIR
ExecStart=$ROOT_DIR/scripts/deploy.sh main
UMask=0077
TimeoutStartSec=30min
EOF
  cat >"$unit_dir/homelab-deploy.timer" <<'EOF'
[Unit]
Description=Check for homelab updates

[Timer]
OnBootSec=5min
OnUnitActiveSec=15min
RandomizedDelaySec=2min
Persistent=true

[Install]
WantedBy=timers.target
EOF

  as_root install -m 644 "$unit_dir/homelab-deploy.service" \
    /etc/systemd/system/homelab-deploy.service
  as_root install -m 644 "$unit_dir/homelab-deploy.timer" \
    /etc/systemd/system/homelab-deploy.timer
  install -d -m 700 "$ROOT_DIR/.git/homelab-deploy"
  git -C "$ROOT_DIR" rev-parse HEAD >"$ROOT_DIR/.git/homelab-deploy/deployed"
  chown_to_target_recursive "$ROOT_DIR/.git/homelab-deploy"
  as_root systemctl daemon-reload
  as_root systemctl enable --now homelab-deploy.timer
  rm -rf "$unit_dir"
  trap - RETURN
}

wait_for_service() {
  local service=$1 status
  for _ in $(seq 1 45); do
    status=$("${DOCKER[@]}" inspect "$service" \
      --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' \
      2>/dev/null || true)
    if [[ $status == running || $status == healthy ]]; then
      case "$service" in
      homeassistant) curl --fail --silent --max-time 3 http://127.0.0.1:8123/ >/dev/null && return ;;
      dozzle) curl --fail --silent --max-time 3 http://127.0.0.1:8080/ >/dev/null && return ;;
      glances)
        "${DOCKER[@]}" exec glances python3 -c \
          'import urllib.request; urllib.request.urlopen("http://127.0.0.1:61208/api/4/status", timeout=3).close()' \
          >/dev/null 2>&1 && return
        ;;
      docker-socket-proxy)
        "${DOCKER[@]}" exec homepage node -e \
          'fetch("http://docker-socket-proxy:2375/version", {signal: AbortSignal.timeout(3000)}).then(r => process.exit(r.ok ? 0 : 1)).catch(() => process.exit(1))' \
          >/dev/null 2>&1 && return
        ;;
      homepage) [[ $status == healthy ]] && return ;;
      esac
    fi
    sleep 2
  done
  die "$service failed readiness checks"
}

check_deployment() {
  [[ -f $ROOT_DIR/.env ]] || die ".env is missing"
  [[ -f $ROOT_DIR/vw-data/db.sqlite3 ]] || die "vw-data/db.sqlite3 is missing"
  compose config --quiet
  wait_for_vaultwarden
  "${DOCKER[@]}" inspect cloudflare-tunnel --format '{{.State.Status}}' | grep -qx running ||
    die "Cloudflare Tunnel is not running"
  for service in homeassistant dozzle glances homepage docker-socket-proxy; do
    wait_for_service "$service"
  done
  compose ps

  local public_domain
  public_domain=$(compose config --format json | python3 -c \
    'import json, sys; print(json.load(sys.stdin)["services"]["vaultwarden"]["environment"]["DOMAIN"])')
  [[ -n $public_domain ]] || die "DOMAIN is missing"
  if command -v curl >/dev/null; then
    local public_status
    for _ in $(seq 1 30); do
      if public_status=$(curl -q --silent --max-time 10 --output /dev/null \
        --write-out '%{http_code}' "$public_domain/alive") &&
        [[ $public_status == 2[0-9][0-9] ]]; then
        return
      fi
      sleep 2
    done
    die "public Vaultwarden endpoint did not respond with HTTP 2xx"
  else
    die "curl is required for deployment checks"
  fi
}

if [[ $CHECK_ONLY == true ]]; then
  select_docker_command
  log "Checking the existing deployment"
  check_deployment
  log "All checks passed"
  exit 0
fi

install_docker_and_cron
select_docker_command
install_env
restore_data
install_rclone_config

log "Validating and starting the pinned deployment"
compose config --quiet
compose pull
compose up -d --remove-orphans
wait_for_vaultwarden
install_backup_schedule

if [[ $RUN_BACKUP_TEST == true ]]; then
  if [[ ! -f $TARGET_HOME/.config/rclone/rclone.conf ]]; then
    warn "off-site backup is not configured; install an encrypted rclone remote and run scripts/backup.sh"
  elif as_target docker info >/dev/null 2>&1; then
    wait_for_service homeassistant
    if "${DOCKER[@]}" exec homeassistant python3 -c '
import json
from pathlib import Path

config = Path("/config")
storage = config / ".storage"
files = {path.name for path in storage.iterdir()} if storage.exists() else set()
if not (config / "configuration.yaml").is_file() or files & {"onboarding", "core.config", "auth_provider.homeassistant"}:
    raise SystemExit(1)
if "auth" in files:
    users = json.loads((storage / "auth").read_text())["data"]["users"]
    if any(user["is_owner"] or not user["system_generated"] for user in users):
        raise SystemExit(1)
if "core.config_entries" in files:
    entries = json.loads((storage / "core.config_entries").read_text())["data"]["entries"]
    # Home Assistant creates system entries and imports Sun before onboarding.
    if any(
        entry["source"] != "system" and (entry["domain"], entry["source"]) != ("sun", "import")
        for entry in entries
    ):
        raise SystemExit(1)
    '; then
      warn "complete Home Assistant onboarding, then run scripts/backup.sh to verify off-site protection"
    else
      log "Creating a verification backup"
      as_target "$ROOT_DIR/scripts/backup.sh"
    fi
  else
    warn "skipping the backup test until $TARGET_USER starts a new login session"
  fi
fi

log "Final health check"
check_deployment
if [[ $ENABLE_AUTO_DEPLOY == true ]]; then
  install_auto_deploy
fi

cat <<EOF

Vaultwarden setup is complete.
  Deployment: $ROOT_DIR
  Public URL: $(sed -n 's/^DOMAIN=//p' "$ROOT_DIR/.env" | tail -n 1)
  Backups:    daily at 02:00 via scripts/backup.sh

If Docker group access was added during this run, sign out and back in once.
EOF
