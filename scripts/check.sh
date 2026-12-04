#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT_DIR"

DOCKER_ROOT_DIR=$ROOT_DIR
if command -v cygpath >/dev/null 2>&1; then
  DOCKER_ROOT_DIR=$(cygpath -w "$ROOT_DIR")
  export MSYS_NO_PATHCONV=1
fi

log() { printf '\n==> %s\n' "$*"; }
die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

log "Checking repository invariants"
bash scripts/check-invariants.sh

log "Testing automatic deployment behavior"
bash scripts/test-deploy.sh scripts/deploy.sh

log "Testing encrypted backups and archive verification"
bash scripts/test-backup.sh
python3 scripts/test-verify-backup.py

command -v docker >/dev/null || die "Docker is required for the complete local check"
docker info >/dev/null 2>&1 || die "Docker daemon is not accessible"

log "Checking Bash syntax"
bash -n setup.sh scripts/*.sh .githooks/pre-commit

log "Running ShellCheck"
if command -v shellcheck >/dev/null; then
  shellcheck setup.sh scripts/*.sh .githooks/pre-commit
else
  docker run --rm \
    --volume "$DOCKER_ROOT_DIR:/mnt:ro" \
    koalaman/shellcheck:stable \
    /mnt/setup.sh /mnt/scripts/backup.sh /mnt/scripts/check.sh \
    /mnt/scripts/check-invariants.sh \
    /mnt/scripts/configure-local-hostname.sh \
    /mnt/scripts/test-setup-sudo.sh /mnt/scripts/test-backup.sh \
    /mnt/scripts/test-socket-proxy.sh /mnt/.githooks/pre-commit
fi

log "Checking shell formatting"
if command -v shfmt >/dev/null; then
  shfmt -d -i 2 setup.sh scripts .githooks/pre-commit
else
  docker run --rm \
    --volume "$DOCKER_ROOT_DIR:/mnt:ro" \
    mvdan/shfmt:v3.14.0@sha256:31a9c73ffe9796b59ec8feadfe47584ebebf92d7dbf27a9e4acb4ac36e283b44 \
    -d -i 2 /mnt/setup.sh /mnt/scripts /mnt/.githooks/pre-commit
fi

log "Linting Markdown"
if command -v markdownlint-cli2 >/dev/null; then
  markdownlint-cli2 "**/*.md"
else
  docker run --rm \
    --volume "$DOCKER_ROOT_DIR:/mnt:ro" --workdir /mnt \
    davidanson/markdownlint-cli2:v0.23.2@sha256:839558fd0d36c46da0e01ea84fd1d20a2822b5a8a60c16dc9708f0bb7c9e903b \
    "**/*.md"
fi

log "Validating Compose configuration"
DOMAIN=https://vault.example.invalid \
  TUNNEL_TOKEN=validation-only \
  PUSH_INSTALLATION_ID='' \
  PUSH_INSTALLATION_KEY='' \
  docker compose config --quiet --no-env-resolution

log "Testing sudo ownership and crontab behavior"
bash scripts/test-setup-sudo.sh setup.sh

log "Testing Docker API permissions and monitoring clients"
bash scripts/test-socket-proxy.sh

log "All local checks passed"
