#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT_DIR"

failures=0
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  failures=$((failures + 1))
}

# 1. Provider-neutral AI instructions only.
for forbidden in CLAUDE.md .cursorrules .cursor/rules .github/copilot-instructions.md; do
  if [[ -e $forbidden ]]; then
    fail "Provider-specific instruction file not allowed: $forbidden (use AGENTS.md)"
  fi
done

# 2. Never track secrets, keys, or runtime data directories.
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  while IFS= read -r tracked; do
    case "$tracked" in
    .env | rclone.conf | vw-data/* | ha-config/* | *.pem | *.key | *.age | *.tar.gz | *.tgz)
      fail "Sensitive or runtime file must not be tracked: $tracked"
      ;;
    esac
  done < <(git ls-files)
fi

# 3. Every active Compose service image must pin both a non-latest tag and a sha256 digest.
while IFS= read -r line; do
  image=${line#*image:}
  image=${image#"${image%%[![:space:]]*}"}
  image=${image%"${image##*[![:space:]]}"}
  if [[ ! $image =~ ^[^[:space:]:]+:[^[:space:]@]+@sha256:[0-9a-f]{64}$ ]]; then
    fail "docker-compose.yml image must pin tag and sha256 digest: $image"
  elif [[ $image == *":latest@"* ]]; then
    fail "docker-compose.yml image must not use :latest tag: $image"
  fi
done < <(grep -E '^[[:space:]]*image:' docker-compose.yml)

# 4. Shell scripts use Bash, LF endings, and strict mode.
for file in setup.sh scripts/*.sh .githooks/pre-commit; do
  first_line=$(head -n 1 "$file")
  if [[ $first_line != '#!/usr/bin/env bash' && $first_line != '#!/bin/bash' ]]; then
    fail "$file: missing Bash shebang"
  fi
  if ! grep -Eq '^set -[A-Za-z]*e[A-Za-z]*u[A-Za-z]*o pipefail$' "$file"; then
    fail "$file: missing strict mode (set -euo pipefail)"
  fi
  if LC_ALL=C grep -q $'\r' "$file"; then
    fail "$file: CRLF line endings not allowed (use LF)"
  fi
done

if [[ $failures -gt 0 ]]; then
  exit 1
fi
printf 'Repository invariants passed\n'
