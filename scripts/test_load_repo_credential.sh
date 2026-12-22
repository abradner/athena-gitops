#!/usr/bin/env bash
set -eo pipefail

# Tests for bootstrap/kubernetes/load-repo-credential.sh, run in CI.
#
# What they protect:
#   - the private key reaches the cluster only inside the Secret, never on a
#     command line (any user on the machine can read another process's argv);
#   - an empty or non-PEM key, a missing variable, an ssh URL and the wrong
#     kube context are each refused before anything is applied;
#   - what is applied is a Secret Argo CD will treat as a repository.
#
# The script runs for real with a wrapper `kubectl` first on PATH. The wrapper
# records every argv, answers `config current-context` itself, saves what
# `apply -f -` receives, and passes the client-side commands (create
# --dry-run=client, label --local) to the real kubectl. Contacts nothing.
# KUBECONFIG points at a file that does not exist, so even the real kubectl
# has no cluster to reach.
# Needs bash, kubectl, openssl and mikefarah yq 4.

for tool in kubectl openssl yq; do
  command -v "$tool" >/dev/null || { echo "❌ '$tool' is required for these tests." >&2; exit 1; }
done

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="${LOAD_REPO_CREDENTIAL:-$repo/bootstrap/kubernetes/load-repo-credential.sh}"
real_kubectl="$(command -v kubectl)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

failures=0
pass() { echo "  ✅ $1"; }
fail() { echo "  ❌ $1" >&2; failures=$((failures + 1)); }

mkdir -p "$work/bin"
cat > "$work/bin/kubectl" <<WRAP
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$work/argv.log"
if [ "\$1" = config ] && [ "\$2" = current-context ]; then
  echo "\${FAKE_CONTEXT:-admin@testcluster}"; exit 0
fi
if [ "\$1" = apply ]; then
  n=\$(ls "$work"/applied-*.yaml 2>/dev/null | wc -l | tr -d ' ')
  cat > "$work/applied-\$n.yaml"; exit 0
fi
exec "$real_kubectl" "\$@"
WRAP
chmod +x "$work/bin/kubectl"

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$work/app.pem" 2>/dev/null
# A line from the middle of the key: if it shows up in an argv, the key leaked.
marker="$(sed -n 5p "$work/app.pem")"
[ -n "$marker" ] || { echo "❌ could not generate the test key" >&2; exit 1; }

run() {
  rm -f "$work"/argv.log "$work"/applied-*.yaml
  : > "$work/argv.log"
  env -i PATH="$work/bin:$PATH" HOME="$HOME" KUBECONFIG="$work/kubeconfig" "$@" bash "$script" > "$work/out.log" 2>&1
}
good=(REPO_URL=https://github.com/example/gitops.git GITHUB_APP_ID=12345
      GITHUB_APP_INSTALLATION_ID=67890 "GITHUB_APP_PRIVATE_KEY_FILE=$work/app.pem")
applied_nothing() { ! ls "$work"/applied-*.yaml >/dev/null 2>&1; }

echo "A good run applies a repository Secret"
if run "${good[@]}" EXPECT_CONTEXT=testcluster; then
  secret="$work/applied-1.yaml"
  [ "$(yq '.kind' "$secret")" = Secret ] && pass "kind is Secret" || fail "kind is not Secret"
  [ "$(yq '.metadata.name' "$secret")" = repo-gitops ] && pass "named after the repo" || fail "wrong name: $(yq '.metadata.name' "$secret")"
  [ "$(yq '.metadata.namespace' "$secret")" = argocd ] && pass "in the argocd namespace" || fail "wrong namespace"
  [ "$(yq '.metadata.labels."argocd.argoproj.io/secret-type"' "$secret")" = repository ] && pass "labelled as a repository" || fail "missing the repository label"
  [ "$(yq '.data.url' "$secret" | base64 -d)" = https://github.com/example/gitops.git ] && pass "url is the one given" || fail "url differs"
  [ "$(yq '.data.type' "$secret" | base64 -d)" = git ] && pass "type is git" || fail "type differs"
  [ "$(yq '.data.githubAppID' "$secret" | base64 -d)" = 12345 ] && pass "app id carried" || fail "app id differs"
  [ "$(yq '.data.githubAppInstallationID' "$secret" | base64 -d)" = 67890 ] && pass "installation id carried" || fail "installation id differs"
  if yq '.data.githubAppPrivateKey' "$secret" | base64 -d | cmp -s - "$work/app.pem"; then
    pass "the key in the Secret is the key given"
  else
    fail "the key in the Secret is not the key given"
  fi
  if grep -qF -- "$marker" "$work/argv.log"; then
    fail "the private key appeared on a kubectl command line"
  else
    pass "the private key never appeared on a command line"
  fi
  # Positive control for the check above: the argv log is really being written.
  grep -q "create secret generic repo-gitops" "$work/argv.log" && pass "argv log recorded the create" || fail "argv log is empty: the leak check proves nothing"
else
  fail "a good run exited non-zero: $(tail -1 "$work/out.log")"
fi

echo "The key from stdin gives the same Secret"
rm -f "$work"/applied-*.yaml; : > "$work/argv.log"
if env -i PATH="$work/bin:$PATH" HOME="$HOME" KUBECONFIG="$work/kubeconfig" REPO_URL=https://github.com/example/gitops.git GITHUB_APP_ID=12345 \
     GITHUB_APP_INSTALLATION_ID=67890 GITHUB_APP_PRIVATE_KEY_FILE=- bash "$script" < "$work/app.pem" > "$work/out.log" 2>&1 \
   && yq '.data.githubAppPrivateKey' "$work/applied-1.yaml" | base64 -d | cmp -s - "$work/app.pem"; then
  pass "stdin key applied intact"
else
  fail "stdin key was not applied intact"
fi

echo "A custom SECRET_NAME is used"
if run "${good[@]}" SECRET_NAME=repo-other && [ "$(yq '.metadata.name' "$work/applied-1.yaml")" = repo-other ]; then
  pass "SECRET_NAME honoured"
else
  fail "SECRET_NAME ignored"
fi

refuses() { # description, then the env for run
  local what="$1"; shift
  if run "$@"; then
    fail "$what: exited zero"
  elif applied_nothing; then
    pass "$what: refused, nothing applied"
  else
    fail "$what: refused but something was applied first"
  fi
}

echo "Bad input is refused before anything is applied"
: > "$work/empty.pem"
echo "not a key" > "$work/junk.pem"
refuses "no REPO_URL" GITHUB_APP_ID=1 GITHUB_APP_INSTALLATION_ID=2 "GITHUB_APP_PRIVATE_KEY_FILE=$work/app.pem"
refuses "no key file variable" REPO_URL=https://github.com/example/gitops.git GITHUB_APP_ID=1 GITHUB_APP_INSTALLATION_ID=2
refuses "empty key" REPO_URL=https://github.com/example/gitops.git GITHUB_APP_ID=1 GITHUB_APP_INSTALLATION_ID=2 "GITHUB_APP_PRIVATE_KEY_FILE=$work/empty.pem"
refuses "key that is not PEM" REPO_URL=https://github.com/example/gitops.git GITHUB_APP_ID=1 GITHUB_APP_INSTALLATION_ID=2 "GITHUB_APP_PRIVATE_KEY_FILE=$work/junk.pem"
refuses "missing key file" REPO_URL=https://github.com/example/gitops.git GITHUB_APP_ID=1 GITHUB_APP_INSTALLATION_ID=2 "GITHUB_APP_PRIVATE_KEY_FILE=$work/nope.pem"
refuses "ssh URL" REPO_URL=git@github.com:example/gitops.git GITHUB_APP_ID=1 GITHUB_APP_INSTALLATION_ID=2 "GITHUB_APP_PRIVATE_KEY_FILE=$work/app.pem"
refuses "app id that is not a number" REPO_URL=https://github.com/example/gitops.git GITHUB_APP_ID=abc GITHUB_APP_INSTALLATION_ID=2 "GITHUB_APP_PRIVATE_KEY_FILE=$work/app.pem"
refuses "wrong kube context" "${good[@]}" EXPECT_CONTEXT=othercluster
refuses "repository name that is not a valid Secret name" REPO_URL=https://github.com/example/My_Repo.git GITHUB_APP_ID=1 GITHUB_APP_INSTALLATION_ID=2 "GITHUB_APP_PRIVATE_KEY_FILE=$work/app.pem"
refuses "SECRET_NAME that is not a valid Secret name" "${good[@]}" SECRET_NAME=Repo_Other

echo "A repository with an awkward name loads under an explicit SECRET_NAME"
if run REPO_URL=https://github.com/example/My_Repo.git GITHUB_APP_ID=1 GITHUB_APP_INSTALLATION_ID=2 "GITHUB_APP_PRIVATE_KEY_FILE=$work/app.pem" SECRET_NAME=repo-my-repo \
   && [ "$(yq '.data.url' "$work/applied-1.yaml" | base64 -d)" = https://github.com/example/My_Repo.git ]; then
  pass "applied, with the URL unchanged"
else
  fail "not applied, or the URL was altered"
fi

if [ "$failures" -gt 0 ]; then
  echo "❌ $failures check(s) failed." >&2
  exit 1
fi
echo "✅ load-repo-credential.sh: all checks passed."
