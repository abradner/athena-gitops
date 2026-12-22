#!/usr/bin/env bash
set -euo pipefail

# Gives Argo CD a credential for a Git repository it cannot read anonymously:
# a GitHub App installation, which Argo CD turns into short-lived tokens by
# itself. Writes one Secret in the argocd namespace, labelled as a repository.
#
# Loaded by hand, like the 1Password token, and for the same reason: External
# Secrets is installed by Argo CD from a repository, so a credential Argo CD
# needs in order to read that repository cannot be delivered by External
# Secrets. Argo CD does not track this Secret, so its prune leaves it alone.
#
# Usage (the key never goes on the command line or into the environment):
#   REPO_URL=https://github.com/<owner>/<repo>.git \
#   GITHUB_APP_ID=<id> GITHUB_APP_INSTALLATION_ID=<id> \
#   GITHUB_APP_PRIVATE_KEY_FILE=<path to a 0600 .pem, or - for stdin> \
#   EXPECT_CONTEXT=<cluster> ./load-repo-credential.sh
#
# REPO_URL must be the exact string the Applications use as repoURL: Argo CD
# matches a repository Secret to a source by URL.
# SECRET_NAME defaults to repo-<repo name>; set it when the repository's name
# is not a valid Secret name.

fail() { echo "❌ $1" >&2; exit 1; }

for var in REPO_URL GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID GITHUB_APP_PRIVATE_KEY_FILE; do
  [ -n "${!var:-}" ] || fail "$var is not set."
done

case "$REPO_URL" in
  https://*) ;;
  *) fail "REPO_URL must be an https:// URL (a GitHub App credential does not work over ssh)." ;;
esac
case "$GITHUB_APP_ID$GITHUB_APP_INSTALLATION_ID" in
  *[!0-9]*) fail "GITHUB_APP_ID and GITHUB_APP_INSTALLATION_ID must be numbers." ;;
esac

if [ -n "${EXPECT_CONTEXT:-}" ]; then
  context="$(kubectl config current-context)"
  case "$context" in
    *"$EXPECT_CONTEXT"*) ;;
    *) fail "Current kube context is '$context', not $EXPECT_CONTEXT. Refusing." ;;
  esac
fi

# Hold the key in a private temp file only long enough to check it and hand it
# to kubectl by path. A locked password manager can return an empty value with
# a zero exit, so empty is an error here, not a default.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
chmod 700 "$work"
key="$work/key.pem"
( umask 077
  if [ "$GITHUB_APP_PRIVATE_KEY_FILE" = "-" ]; then
    cat > "$key"
  else
    [ -r "$GITHUB_APP_PRIVATE_KEY_FILE" ] || fail "Cannot read $GITHUB_APP_PRIVATE_KEY_FILE."
    cat "$GITHUB_APP_PRIVATE_KEY_FILE" > "$key"
  fi )
[ -s "$key" ] || fail "The private key is empty."
grep -q -- "-----BEGIN [A-Z ]*PRIVATE KEY-----" "$key" || fail "The private key is not a PEM private key."

repo_name="$(basename "$REPO_URL" .git)"
name="${SECRET_NAME:-repo-$repo_name}"
# A repository name can hold characters a Secret name cannot (uppercase, "_").
# Say so here, by name, instead of letting kubectl reject it after the
# namespace has already been applied. Not rewritten silently: two repositories
# could then land on one Secret.
if ! [[ "$name" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] || [ "${#name}" -gt 253 ]; then
  fail "'$name' is not a valid Secret name (lowercase letters, digits, '-' and '.'). Set SECRET_NAME."
fi

kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic "$name" -n argocd \
  --from-literal=type=git \
  --from-literal=url="$REPO_URL" \
  --from-literal=githubAppID="$GITHUB_APP_ID" \
  --from-literal=githubAppInstallationID="$GITHUB_APP_INSTALLATION_ID" \
  --from-file=githubAppPrivateKey="$key" \
  --dry-run=client -o yaml \
  | kubectl label --local -f - argocd.argoproj.io/secret-type=repository -o yaml \
  | kubectl apply -f -

echo "✅ repository credential '$name' applied to namespace argocd for $REPO_URL."
