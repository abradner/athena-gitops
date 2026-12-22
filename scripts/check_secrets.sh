#!/usr/bin/env bash
# Scans for committed secrets with gitleaks.
#
#   scripts/check_secrets.sh            every commit reachable from HEAD (CI)
#   scripts/check_secrets.sh --staged   only what is staged (pre-commit hook)
#
# History, not just the tree: a secret added in one commit and removed in the
# next is still in the repository. Matches are redacted in the output, because
# CI logs are readable by anyone who can read the repo.
#
# Known non-secrets are listed by fingerprint in .gitleaksignore.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

command -v gitleaks >/dev/null || {
  echo "❌ gitleaks is required (mise install, or brew install gitleaks)." >&2
  exit 2
}

case "${1:-}" in
  --staged) exec gitleaks git --pre-commit --staged --redact=100 --no-banner . ;;
  # HEAD, not gitleaks's default of every ref: locally that would also scan
  # every other branch and worktree in the clone.
  "")       exec gitleaks git --log-opts="HEAD" --redact=100 --no-banner . ;;
  *)        echo "usage: $0 [--staged]" >&2; exit 2 ;;
esac
