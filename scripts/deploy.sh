#!/usr/bin/env bash
set -euo pipefail
umask 077

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BRANCH=${1:-main}

log() { printf '==> %s\n' "$*"; }
die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

# Dead-man switch: ping healthchecks.io on every run when HEALTHCHECKS_URL is
# set in .env. Missed pings (failed runs, dead timer, dead host) raise an alert.
ping_healthcheck() {
  local url
  url=$(grep -s -m1 '^HEALTHCHECKS_URL=' "$ROOT_DIR/.env" | cut -d= -f2- | tr -d '\r') || true
  [[ -n $url ]] || return 0
  curl -fsS -m 10 --retry 3 -o /dev/null "$url$1" || true
}

on_exit() {
  local rc=$?
  if [[ $rc -eq 0 ]]; then ping_healthcheck ""; else ping_healthcheck "/fail"; fi
}

main() {
  cd "$ROOT_DIR"
  [[ -d .git ]] || die "$ROOT_DIR is not a Git checkout"
  command -v flock >/dev/null || die "flock is required"
  export GIT_TERMINAL_PROMPT=0
  export GIT_SSH_COMMAND=${GIT_SSH_COMMAND:-"ssh -o BatchMode=yes"}

  local state_dir deployed_file backup_file pending_file lock_file
  local current remote deployed backup_of
  state_dir=$(git rev-parse --git-path homelab-deploy)
  mkdir -p "$state_dir"
  deployed_file="$state_dir/deployed"
  backup_file="$state_dir/backup-of"
  pending_file="$state_dir/pending"
  lock_file="$state_dir/lock"

  exec 9>"$lock_file"
  if ! flock -n 9; then
    log "Another deployment is already running"
    return
  fi

  [[ $(git symbolic-ref --short HEAD) == "$BRANCH" ]] ||
    die "automatic deployment requires the $BRANCH branch"
  if ! git diff --quiet || ! git diff --cached --quiet; then
    die "tracked files have local changes; refusing to update"
  fi

  current=$(git rev-parse HEAD)
  if [[ -f $deployed_file ]]; then
    deployed=$(<"$deployed_file")
  else
    deployed=$current
  fi
  backup_of=""
  [[ ! -f $backup_file ]] || backup_of=$(<"$backup_file")

  log "Fetching origin/$BRANCH"
  git fetch --quiet origin "$BRANCH"
  remote=$(git rev-parse FETCH_HEAD)
  git merge-base --is-ancestor "$current" "$remote" ||
    die "origin/$BRANCH is not a fast-forward from the local checkout"
  git merge-base --is-ancestor "$deployed" "$remote" ||
    die "the deployed state is not an ancestor of origin/$BRANCH"

  if [[ $current == "$remote" && $deployed == "$remote" && ! -f $pending_file ]]; then
    log "Already deployed"
    return
  fi

  if [[ ! -f $pending_file ]] &&
    git diff --quiet "$deployed" "$remote" -- \
      docker-compose.yml setup.sh scripts .env.example rclone.conf.example \
      homepage/config glances docker-socket-proxy; then
    if [[ $current != "$remote" ]]; then
      log "Fast-forwarding non-homelab changes"
      git merge --quiet --ff-only "$remote"
    fi
    printf '%s\n' "$remote" >"$deployed_file.tmp"
    mv "$deployed_file.tmp" "$deployed_file"
    rm -f "$pending_file"
    log "No homelab deployment changes"
    return
  fi

  if [[ $backup_of != "$deployed" ]]; then
    [[ -f vw-data/db.sqlite3 ]] || die "vw-data/db.sqlite3 is missing"
    log "Creating a pre-deployment backup"
    "$ROOT_DIR/scripts/backup.sh"
    printf '%s\n' "$deployed" >"$backup_file"
  fi
  printf '%s\n' "$remote" >"$pending_file"

  if [[ $current != "$remote" ]]; then
    log "Fast-forwarding to $remote"
    git merge --quiet --ff-only "$remote"
  fi

  log "Applying the Compose deployment"
  docker compose config --quiet
  docker compose pull
  docker compose up -d --remove-orphans
  # The proxy renders its bind-mounted ACL only when its entrypoint starts.
  if ! git diff --quiet "$deployed" "$remote" -- docker-socket-proxy; then
    log "Restarting docker-socket-proxy to load changed ACL"
    docker compose restart docker-socket-proxy
  fi
  "$ROOT_DIR/setup.sh" --check

  printf '%s\n' "$remote" >"$deployed_file.tmp"
  mv "$deployed_file.tmp" "$deployed_file"
  rm -f "$pending_file"
  log "Deployment completed at $remote"
}

trap on_exit EXIT
main "$@"
