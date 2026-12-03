# Repository Guidelines

## Provider-Neutral AI Context

This file is the shared adapter for Codex, Claude Code, OpenCode, and other coding agents. Claude Code reads it natively; do not add a `CLAUDE.md` or other provider-specific instructions.

## Project Structure

- `docker-compose.yml`, `setup.sh`, and `scripts/` define the Vaultwarden, tunnel, and R2 backup deployment.
- `homepage/config/` holds optional dashboard configuration; `.github/` contains CI and dependency automation.

## Build, Test, and Development Commands

- `./scripts/check.sh` runs the full infrastructure suite on a Docker host.
- `./setup.sh --check` verifies an installed deployment; `docker compose up -d` starts it. Never start an existing vault with an empty `vw-data/`.

## Coding Style

Write documentation, code, and comments so a person can read them fast. Short, clear, to the point. Start with what the reader needs to do, and always keep safety warnings. Use plain words; common tech terms (server, linter, backport) are fine.

Use two-space indentation for CSS, JavaScript, JSON, and YAML. Shell scripts use Bash, LF endings, `set -euo pipefail`, quoted variables, `snake_case` functions, and uppercase environment variables. Use kebab-case for assets. Keep modules single-purpose and interfaces small. Reuse existing abstractions; avoid one-use helpers, speculative layers, and style-only churn. Split non-mechanical changes approaching 500 lines or mixing concerns into review stages.

## Dependencies & Maintainability

Prefer platform or standard-library features before adding a package. If a dependency is justified, verify the latest stable release against its official registry or repository that day, pin it in the manifest and lockfile (or container tag and digest), and explain it in the pull request. Dependabot checks Docker Compose and GitHub Actions weekly. Minor and patch Docker Compose updates come as one grouped PR. When the `DEPENDABOT_AUTOMERGE` repository variable is `true` and the ruleset in `.github/rulesets/require-ci.json` is active, GitHub merges Dependabot PRs to `main` after the required deployment check passes, except Home Assistant: a person merges its PR after a backup and a read of the breaking changes.

## Testing Guidelines

Turn on the git hooks once per clone: `git config core.hooksPath .githooks`. The pre-commit hook formats staged shell scripts with shfmt (2-space indent), then runs ShellCheck and markdownlint on staged files. Install the tools with `brew install shellcheck shfmt markdownlint-cli2` (or apt). CI runs the same checks.

Test changed behavior rather than static values; compare complete outputs where practical. Infrastructure changes require Bash syntax checks, ShellCheck, `docker compose config --quiet --no-env-resolution`, and `bash scripts/test-setup-sudo.sh setup.sh`. Run these checks without asking for approval, using the narrowest selection that proves the change. Never run destructive restore tests against production data.

## Agent Workflow

The default workflow is autonomous: a direct request is enough to start work. The human reviews the finished change, not intermediate process steps.

1. Work from an up-to-date `main` on a short-lived branch.
2. Implement the request and run the narrowest validation from Testing Guidelines that proves the change.
3. Commit, push, and open a PR. Do not stop for a separate plan or approval unless an ambiguity would materially change the result.

GitHub Issues are an optional backlog, not a gate. When work has an issue, link it from the PR with `Closes #N`.

Use subagents in parallel for independent workstreams. Give each a bounded, non-overlapping scope and one owner per edited file, then integrate and validate centrally. Keep tightly coupled work with one agent when coordination would cost more than it saves.

## Commits & Pull Requests

Use concise Conventional Commits such as `feat:`, `fix:`, `chore:`, or `ci:`. Summaries must be clear and descriptive ("fix backup cron ownership", not "fix bug"). Do not add co-author or AI-attribution trailers. Keep commits scoped. Pull requests explain what changed, why, user impact, and validation; include screenshots for visible changes. Use feature branches such as `chore/harden-backups` and never push unreviewed work directly to `main`.

## Security

Never commit `.env`, `vw-data/`, backups, private keys, tunnel tokens, or `rclone.conf`. Commit only sanitized examples and keep Cloudflare and GitHub credentials external.
