#!/usr/bin/env bash
set -euo pipefail

SCRIPT_UNDER_TEST=$(cd "$(dirname "${1:?pass deploy.sh path}")" && pwd)/$(basename "$1")
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
ORIGIN="$WORK/origin.git"
SEED="$WORK/seed"
FAKE="$WORK/fake"
TEST_LOG="$WORK/commands.log"
export TEST_LOG

git init --quiet --bare "$ORIGIN"
git init --quiet "$SEED"
git -C "$SEED" config user.email test@example.invalid
git -C "$SEED" config user.name "Deploy Test"
git -C "$SEED" branch -M main
mkdir -p "$SEED/scripts" "$SEED/vw-data" "$FAKE"
cp "$SCRIPT_UNDER_TEST" "$SEED/scripts/deploy.sh"
printf 'services: {}\n' >"$SEED/docker-compose.yml"
printf 'database\n' >"$SEED/vw-data/db.sqlite3"
printf 'initial\n' >"$SEED/README.md"
cat >"$SEED/scripts/backup.sh" <<'EOF'
#!/usr/bin/env bash
printf 'backup\n' >> "$TEST_LOG"
EOF
cat >"$SEED/setup.sh" <<'EOF'
#!/usr/bin/env bash
printf 'setup %s\n' "$*" >> "$TEST_LOG"
[[ ${FAIL_CHECK:-false} != true ]]
EOF
chmod 755 "$SEED/scripts/"*.sh "$SEED/setup.sh"
git -C "$SEED" add .
git -C "$SEED" commit --quiet -m initial
git -C "$SEED" remote add origin "$ORIGIN"
git -C "$SEED" push --quiet -u origin main

cat >"$FAKE/docker" <<'EOF'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$TEST_LOG"
EOF
cat >"$FAKE/flock" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod 755 "$FAKE/"*
export PATH="$FAKE:$PATH"

clone_host() {
  local destination=$1 head
  git clone --quiet --branch main "$ORIGIN" "$destination"
  head=$(git -C "$destination" rev-parse HEAD)
  mkdir -p "$destination/.git/homelab-deploy"
  printf '%s\n' "$head" >"$destination/.git/homelab-deploy/deployed"
}

push_change() {
  local message=$1
  printf '%s\n' "$message" >>"$SEED/README.md"
  git -C "$SEED" add README.md
  git -C "$SEED" commit --quiet -m "$message"
  git -C "$SEED" push --quiet
}

push_infra_change() {
  local message=$1
  printf '# %s\n' "$message" >>"$SEED/docker-compose.yml"
  git -C "$SEED" add docker-compose.yml
  git -C "$SEED" commit --quiet -m "$message"
  git -C "$SEED" push --quiet
}

HOST_NOOP="$WORK/host-noop"
clone_host "$HOST_NOOP"
"$HOST_NOOP/scripts/deploy.sh" main
[[ ! -s $TEST_LOG ]]

push_change docs-only
"$HOST_NOOP/scripts/deploy.sh" main
[[ $(git -C "$HOST_NOOP" rev-parse HEAD) == $(git -C "$SEED" rev-parse HEAD) ]]
[[ ! -s $TEST_LOG ]]

push_infra_change update-one
"$HOST_NOOP/scripts/deploy.sh" main
[[ $(git -C "$HOST_NOOP" rev-parse HEAD) == $(git -C "$SEED" rev-parse HEAD) ]]
[[ $(grep -c '^backup$' "$TEST_LOG") == 1 ]]
grep -q '^docker compose pull$' "$TEST_LOG"
grep -q '^docker compose up -d --remove-orphans$' "$TEST_LOG"
grep -q '^setup --check$' "$TEST_LOG"

HOST_DIRTY="$WORK/host-dirty"
clone_host "$HOST_DIRTY"
printf 'dirty\n' >>"$HOST_DIRTY/README.md"
push_change update-two
dirty_head=$(git -C "$HOST_DIRTY" rev-parse HEAD)
if "$HOST_DIRTY/scripts/deploy.sh" main 2>/dev/null; then
  echo "dirty checkout was not rejected" >&2
  exit 1
fi
[[ $(git -C "$HOST_DIRTY" rev-parse HEAD) == "$dirty_head" ]]

HOST_DIVERGED="$WORK/host-diverged"
clone_host "$HOST_DIVERGED"
git -C "$HOST_DIVERGED" config user.email test@example.invalid
git -C "$HOST_DIVERGED" config user.name "Deploy Test"
printf 'local\n' >>"$HOST_DIVERGED/README.md"
git -C "$HOST_DIVERGED" add README.md
git -C "$HOST_DIVERGED" commit --quiet -m local
push_change update-three
diverged_head=$(git -C "$HOST_DIVERGED" rev-parse HEAD)
if "$HOST_DIVERGED/scripts/deploy.sh" main 2>/dev/null; then
  echo "diverged checkout was not rejected" >&2
  exit 1
fi
[[ $(git -C "$HOST_DIVERGED" rev-parse HEAD) == "$diverged_head" ]]

HOST_RETRY="$WORK/host-retry"
clone_host "$HOST_RETRY"
push_infra_change update-four
: >"$TEST_LOG"
if FAIL_CHECK=true "$HOST_RETRY/scripts/deploy.sh" main; then
  echo "failed health check was not propagated" >&2
  exit 1
fi
[[ -f $HOST_RETRY/.git/homelab-deploy/pending ]]
old_deployed=$(<"$HOST_RETRY/.git/homelab-deploy/deployed")
[[ $old_deployed != $(git -C "$HOST_RETRY" rev-parse HEAD) ]]
push_infra_change recovery-after-failure
"$HOST_RETRY/scripts/deploy.sh" main
[[ $(grep -c '^backup$' "$TEST_LOG") == 1 ]]
[[ ! -f $HOST_RETRY/.git/homelab-deploy/pending ]]
[[ $(<"$HOST_RETRY/.git/homelab-deploy/deployed") == $(git -C "$HOST_RETRY" rev-parse HEAD) ]]
"$HOST_RETRY/scripts/deploy.sh" main
[[ $(grep -c '^backup$' "$TEST_LOG") == 1 ]]

HOST_REVERT="$WORK/host-revert"
clone_host "$HOST_REVERT"
push_infra_change failed-then-reverted
: >"$TEST_LOG"
if FAIL_CHECK=true "$HOST_REVERT/scripts/deploy.sh" main; then
  echo "failed health check was not propagated before revert" >&2
  exit 1
fi
[[ -f $HOST_REVERT/.git/homelab-deploy/pending ]]
git -C "$SEED" revert --no-edit HEAD >/dev/null
git -C "$SEED" push --quiet
"$HOST_REVERT/scripts/deploy.sh" main
[[ $(grep -c '^docker compose up -d --remove-orphans$' "$TEST_LOG") == 2 ]]
[[ ! -f $HOST_REVERT/.git/homelab-deploy/pending ]]
[[ $(<"$HOST_REVERT/.git/homelab-deploy/deployed") == $(git -C "$HOST_REVERT" rev-parse HEAD) ]]

HOST_PREPULLED="$WORK/host-prepulled"
clone_host "$HOST_PREPULLED"
push_infra_change manually-prepulled
git -C "$HOST_PREPULLED" pull --quiet --ff-only
: >"$TEST_LOG"
if FAIL_CHECK=true "$HOST_PREPULLED/scripts/deploy.sh" main; then
  echo "failed health check was not propagated after manual pull" >&2
  exit 1
fi
[[ $(grep -c '^backup$' "$TEST_LOG") == 1 ]]
[[ -f $HOST_PREPULLED/.git/homelab-deploy/pending ]]
"$HOST_PREPULLED/scripts/deploy.sh" main
[[ $(grep -c '^backup$' "$TEST_LOG") == 1 ]]
[[ $(grep -c '^docker compose up -d --remove-orphans$' "$TEST_LOG") == 2 ]]
[[ ! -f $HOST_PREPULLED/.git/homelab-deploy/pending ]]
[[ $(<"$HOST_PREPULLED/.git/homelab-deploy/deployed") == $(git -C "$HOST_PREPULLED" rev-parse HEAD) ]]

HOST_PROXY="$WORK/host-proxy"
clone_host "$HOST_PROXY"
mkdir -p "$SEED/docker-socket-proxy"
printf 'updated ACL\n' >"$SEED/docker-socket-proxy/haproxy.cfg"
git -C "$SEED" add docker-socket-proxy/haproxy.cfg
git -C "$SEED" commit --quiet -m proxy-acl-only
git -C "$SEED" push --quiet
: >"$TEST_LOG"
"$HOST_PROXY/scripts/deploy.sh" main
[[ $(cat "$TEST_LOG") == $'backup\ndocker compose config --quiet\ndocker compose pull\ndocker compose up -d --remove-orphans\ndocker compose restart docker-socket-proxy\nsetup --check' ]]
[[ $(<"$HOST_PROXY/.git/homelab-deploy/deployed") == $(git -C "$HOST_PROXY" rev-parse HEAD) ]]

echo "automatic deployment tests passed"
