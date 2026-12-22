# Athena GitOps

Cluster management repository for the Athena homelab: a bare-metal Kubernetes
cluster on [Talos](https://www.talos.dev/), reconciled by
[Argo CD](https://argo-cd.readthedocs.io/) with secrets sourced from 1Password
via [External Secrets Operator](https://external-secrets.io/).

## Layout

| Path | Purpose |
| --- | --- |
| `bootstrap/` | Day-0 provisioning and the [disaster-recovery playbook](bootstrap/README.md): Talos config templates, Cilium/Gateway API/Argo CD install scripts. |
| `bootstrap/kubernetes/load-repo-credential.sh` | Gives Argo CD a GitHub App credential for a Git repository it cannot read anonymously. Loaded by hand at bootstrap. |
| `cluster/core/` | Foundational cluster services, synced by Argo CD: External Secrets Operator + 1Password `ClusterSecretStore`, metrics-server, Headlamp. |
| `cluster/apps/` | Workload sync targets: the `pmn` ApplicationSet (per-service, per-environment apps from `pmn-workloads`), repo credentials, the hello-world canary, and the first-party apps grouped per environment (`asn-*`: kaff/mcg, `spritz-*`; `simplytics-*` reserved) — each app+env owned by its own Application in the `workloads` project, each group-env namespace running its own Temporal instance. |
| `cluster/root.yaml` | The app-of-apps root. Applied once during bootstrap, self-managing afterwards; syncs only the top level of `cluster/` (AppProjects + the two child apps below). |
| `cluster/cluster-core.yaml`, `cluster/cluster-apps.yaml` | The two child Applications that own `cluster/core` and `cluster/apps` respectively. |
| `cluster/projects.yaml` | AppProjects: `core` (this repo + pinned chart repos, infra namespaces) and `pmn` (`pmn-workloads` → `pmn-*` namespaces only). |
| `scripts/validate_yaml.sh` | Syntactic YAML validation (yq), run by the pre-commit hook and CI. |
| `scripts/check_secrets.sh` | Secret scan (gitleaks) of the history, or of staged changes with `--staged`. Known non-secrets are listed in `.gitleaksignore`. |

## How syncing works

`cluster/root.yaml` syncs the top level of `cluster/` (non-recursive,
prune off): the AppProjects and two child Applications. `cluster-core` and
`cluster-apps` then recursively sync their directories with automated
prune and self-heal. **Anything merged to `main` applies to the cluster
automatically** — including deletions inside `core/` and `apps/`. Sync-wave
annotations order CRD-dependent resources (e.g. the `ClusterSecretStore`
waits for the External Secrets Operator), and Applications are scoped to
the `core`/`pmn` AppProjects to bound what each source repo can deploy
and where.

## Validation

- Local: the pre-commit hook in `scripts/hooks/` runs `scripts/validate_yaml.sh`
  and `scripts/check_secrets.sh --staged`. Turn it on once per clone with
  `git config core.hooksPath scripts/hooks`, and install `yq` and `gitleaks`
  with `mise install`.
- CI: `.github/workflows/validate.yaml` runs the same syntax check plus
  [kubeconform](https://github.com/yannh/kubeconform) schema validation and a
  [gitleaks](https://github.com/gitleaks/gitleaks) scan of the whole history
  on every push and pull request.

## Related repositories

- [`pmn-workloads`](https://github.com/abradner/pmn-workloads) — workload
  manifests synced by the `pmn` ApplicationSet.
- `tools-workflow` — automation pipeline (Talos config hydration from
  1Password, Argo manifest generation).

Agent onboarding notes live in [AGENTS.md](AGENTS.md).
