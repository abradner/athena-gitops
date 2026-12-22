#!/usr/bin/env bash
# Proves scripts/check_secrets.sh can fail: a check that has only ever been
# seen passing has not shown it detects anything.
#
# Builds a throwaway repository and checks, in order:
#   1. a clean history passes;
#   2. a private key that is staged but not committed fails --staged;
#   3. a private key committed and then deleted still fails the history scan.
# The key is generated here and never leaves the temp directory.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() { echo "❌ $1" >&2; exit 1; }

git init -q "$work/repo"
cd "$work/repo"
git config user.email test@example.com
git config user.name test
mkdir scripts
cp "$here/check_secrets.sh" scripts/
echo "hello" > README.md
git add -A && git commit -qm "clean"

scripts/check_secrets.sh >/dev/null 2>&1 || fail "a clean history was reported as leaking"
scripts/check_secrets.sh --staged >/dev/null 2>&1 || fail "an empty index was reported as leaking"

openssl genpkey -algorithm ed25519 -out key.pem 2>/dev/null
grep -q "PRIVATE KEY" key.pem || fail "could not generate the test key"

git add key.pem
if scripts/check_secrets.sh --staged >/dev/null 2>&1; then
  fail "--staged passed with a private key staged"
fi

git commit -qm "add key"
git rm -q key.pem && git commit -qm "remove key"
[ ! -e key.pem ] || fail "the key is still in the tree"
if scripts/check_secrets.sh >/dev/null 2>&1; then
  fail "the history scan passed with a private key in an earlier commit"
fi

echo "✅ check_secrets.sh: clean passes, staged key fails, key in history fails."
