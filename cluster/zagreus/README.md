# `cluster/zagreus/` — the CI build cluster

zagreus runs GitHub Actions jobs for private repositories on hardware of its
own, through actions-runner-controller (ARC) runner scale sets. A separate Argo
CD on zagreus syncs this tree; athena's root never sees it (it syncs only the
top level of `cluster/`). Bootstrap: `bootstrap/zagreus/README.md`.

## Why it is not part of athena

CI executes third-party code: a dependency-update pull request runs its new
packages' install scripts on the runner. On athena that code would share nodes
with production and sit one network policy away from everything production
reaches. zagreus is its own cluster on its own network with internet egress
only, so the router is the wall. Public repositories never use these runners
(a fork's pull request would run code on them); they stay on GitHub-hosted
runners.

## The rule that places everything

**No CI job ever runs on a control-plane node, and everything with secret or
cluster-admin access runs only there.** The control plane holds etcd, Argo
CD's cluster-admin, the External Secrets token and the GitHub App key ARC
registers runners with. Every component that can read those (Argo CD, ESO, the
kubelet CSR approver, the ARC controller and every listener, the Cilium
operator) is pinned there with a nodeSelector as well as tolerating the
control-plane taint; tolerating it alone would let a reschedule move it onto a
worker. Runner pods never tolerate it. CoreDNS also tolerates it and holds no
secrets.

A job that escapes its container lands on a worker. The Node authorizer lets
that worker's kubelet read only the secrets of pods bound to it: the runner
pods' own one-job registrations (JIT configs), nothing else. Inside the
cluster a job reaches only the internet and DNS
(`core/runner-network-policy.yaml`); Argo's own network policies close
repo-server and redis to everything but Argo.

## Runners

One Application per repository (or org) and runner class, under
`runners/<repo or org>/`: `runners/spritz/` for abradner/spritz, and
`runners/simplytics/` for the Simplytics org, whose sets are org-level and
registered with that org's own GitHub App (`core/github-app.yaml`).

**Each scale set shares a class label set with the classic runners**
(`scaleSetLabels`), so a job asking for a class's labels can go to whichever
matching runner takes it. It is a race, not a preference: GitHub offers a scale
set up to `maxRunners` jobs at once, whether or not its pods can be scheduled,
while it hands the rest to idle classic runners (probe, spritz run 39882337983,
23 Oct 2026). A scale set at `maxRunners: 0` is offered nothing, and raising it
on the live set takes effect within seconds (runs 39883352061 and 39883642252).
So "classic first, zagreus for the overflow" comes from `maxRunners`: the
node waker (`waker/README.md`) holds it at 0 while the amd64 nodes sleep and
raises it to the awake nodes' slots when the classic runners are saturated.
It drives `zagreus-ci`, `zagreus-docker-amd64` and
`zagreus-simplytics-ci` (`zagreus-ci-x64` was folded into `zagreus-ci` on 13 Nov 2026); their Applications ignore `spec.maxRunners`, and
the value written in each is the waker's ceiling. `zagreus-ci` and
`zagreus-simplytics-ci` share one set of slots, handed to whichever has
queued jobs (`waker/README.md`, "Sharing"). Until the waker leaves observe mode the static caps below
apply as written. Since the classic runners stopped (12 Nov 2026) nothing
races `zagreus-ci`: it takes up to eleven heavy jobs at a time, nine of them
claimed even while its nodes sleep (its floor; 14 Nov 2026: zag-amd64vm-02 and -03 added; 15 Nov 2026: zag-amd64vm-01 hosts Argo, no CI slot). Each job class matches at most one scale set; a job matching two
would go to either, so a heavy job could land in a light pod. The scale-set
name stays a label of its own, so `runs-on: zagreus-ci` still means zagreus
and nothing else (dependency-update PRs use it: zagreus is where third-party
code runs, above).

| Scale set | Labels (besides its name) | Classic runners sharing them | Nodes | Scale | For |
|---|---|---|---|---|---|
| `zagreus-ci-light` | `self-hosted, linux, light` (the `light` runner class, `runners/CLASSES.md`) | none: only this set carries `light` | prefers arm runners, may use arm64 builder nodes, falls back to amd64 | 1 warm, up to 2 while on the builder | path filters, doc checks, verify jobs |
| `zagreus-ci` | `self-hosted, linux, X64, heavy` (the `heavy` runner class, `runners/CLASSES.md`) | none today; the Macs become `heavy, ARM64` overflow in CLASSES.md step 4 | amd64 only, plus the always-on VMs zag-amd64vm-02 and -03 | 0–11, floor 9 (14 Nov 2026: zag-amd64vm-02 and -03 added; 15 Nov 2026: zag-amd64vm-01 hosts Argo, no CI slot) | every heavy spritz job, the e2e jobs (`heavy, X64`) included, and every heavy job of a bot's run (by name) |
| `zagreus-docker-arm64` | none: name only (`docker-arm64.yaml` says why) | none; the Mac builders keep `docker-arm64` | arm64 builder (always on) | 0–1 | bot-authored PR build checks; not release legs while they would share its data root |
| `zagreus-docker-amd64` | `self-hosted, linux, X64, docker-amd64` | none once ci-builder-core retires | amd64 | 0–1 | amd64 release legs, registry jobs, transcoder |
| `zagreus-simplytics-light` | `self-hosted, linux, simplytics-light` | none | as `zagreus-ci-light` | 1 warm, up to 2 | Simplytics' gating jobs (org-level) |
| `zagreus-simplytics-ci` | `self-hosted, linux, simplytics-ci` | none | amd64 only | 0–3, from the slots it shares with `zagreus-ci` | Simplytics CI (org-level) |
| `zagreus-simplytics-services` | `self-hosted, linux, simplytics-services` | none | the always-on VMs only (privileged dind; `runners/simplytics/services.yaml` says why) | 0–4, static, not in the waker | Simplytics jobs that need a Docker daemon: `services:` containers and docker builds without a push (org-level; since 15 Nov 2026) |
| `zagreus-simplytics-builder-amd64`, `-arm64` | none: name only | none | amd64 on the always-on VMs, arm64 on zag-arm64-02 (privileged dind; `runners/simplytics/builders.yaml`) | 0–1 each, static, not in the waker | spoor's docker.yml build legs, main only (the workflow keeps that, not GitHub: Free has no runner-group restrictions); since 15 Nov 2026 |

Two rules keep the overflow honest:

- **Labels reach GitHub only when ARC creates the scale set** (chart 0.15.0:
  the controller sends them in `CreateRunnerScaleSet` and never updates them;
  actions-runner-controller#4424). After changing `scaleSetLabels`, delete
  that AutoscalingRunnerSet while it is idle
  (`kubectl -n <arc-runners|arc-builders> delete autoscalingrunnerset <name>`)
  and let Argo recreate it. Note the set's id first
  (`kubectl -n <ns> get autoscalingrunnerset <name> -o jsonpath='{.metadata.annotations.runner-scale-set-id}'`),
  then check the labels landed: the recreated set's id must differ. If it does not, the old
  GitHub-side set survived the delete and was adopted with its old labels.
  Recreate a set only while it is idle and nothing is queued for it by name:
  deleting it fails any job running on it, and jobs that name a set have no
  classic fallback.
  For a set the waker drives, recreate it while the waker's nodes are awake:
  Argo creates it at the ceiling, and until the waker's next pass (30 s) it
  could claim jobs for nodes that are asleep.
  - For either docker set, the old dind pod must be gone before the new
    set can start one, since both would use the node's one dockerd data root.
    Turning off auto-sync on its own Application does not hold, because
    `zagreus-runners` and `zagreus-root` self-heal it back within seconds.
    Turn it off top-down instead (`zagreus-root`, `zagreus-runners`, then the
    set's Application), delete the set, wait for the pod to finish
    terminating, then turn sync back on bottom-up.
  - (Until 13 Nov 2026 this said to recreate `zagreus-ci` only once spritz's
    light jobs asked for `spritz-light`. Since spritz#1651 they ask for
    `light`, which only `zagreus-ci-light` carries, so that gate is done.)
- **`maxRunners` never exceeds what the nodes can schedule.** A claimed job is
  bound to its scale set, so a claim beyond capacity waits in a Pending pod
  while a classic runner could have taken it (seen in the probe above: the
  claimed job sat queued beside an idle classic runner until cancelled). `zagreus-ci`
  shares the amd64 nodes with the amd64 builder and the light pods; its cap
  (10 since the fold of 13 Nov 2026: 3 on 01, 4 on 02, 2 on 03, 1 on the
  always-on VM; before it, 7 and x64's 2 from 1 Nov 2026) is the 6 GiB pods that schedule with the builder and the light pods placed
  too, not the most that fit when nothing else runs (`ci.yaml` has the
  arithmetic).

ARC runners themselves show no labels on GitHub's Runners page or in the
runners API: the labels belong to the scale set (actions-runner-controller#4579).

Scale-set names are registered per repository (or per org, for an
org-level set). Simplytics' names carry the org (`zagreus-simplytics-*`) so
they read apart from spritz's in the cluster, where all of them share the
`arc-runners` namespace.

Simplytics' runners keep their own per-node caches
(`/var/lib/ci-cache/simplytics/`), apart from spritz's, so a job in one org
cannot leave anything in the other's toolchain cache; the trade below still
holds within each org.

**Shared state is a trade, made deliberately.** The caches and the builders'
data roots are shared by every job on a node, PR and main alike, so one job can
leave something for the next: the same single-collaborator trade the
persistent runners make today, recorded in the infrastructure repo's risk
register. Revisit it the day a second collaborator gets push access.

**Warm without being persistent.** Every runner pod lives for one job, but the
expensive state lives in per-node host-path caches under `/var/lib/ci-cache/`
(compiled Ruby via mise, the bun cache, Playwright browsers, a pre-installed
gem tree) and `/var/lib/arc-docker/` (each builder's dockerd data root and
layer cache). Those survive the pod and a power-off. The runner image's
entrypoint hands the mount points to the runner user (`RUNNER_CACHE_DIRS`).
Gems are never installed into the shared Ruby or a shared writable cache:
`runners/spritz/bundle-cache.yaml` builds one gem tree per node from main's
`Gemfile.lock`, and each pod copies it read-only into a `BUNDLE_PATH` of its
own, so concurrent jobs never write the same gem directory.

Nothing removes anything from those host paths on its own, so two things
bound them. `runners/ci-cache-prune.yaml` prunes `/var/lib/ci-cache/` once
`/var` passes 70%: old browser revisions, Ruby and Node installs unused for
two weeks, stale bun entries. Its tests run the embedded script against
fixture trees: `python3 -m unittest discover -s cluster/zagreus/runners/tests`. The builders' layer caches under
`/var/lib/arc-docker/` are capped where they are created: BuildKit GC limits
in spritz's `setup-buildx` steps, and dockerd's in `core/dind-daemon.yaml`.
Newer runner images also prune what each job leaves in its daemon (a
job-completed hook); the builders get it when their runner pin next moves.
node_exporter reports `/var`'s usage to the metrics store, which
alerts when it fills.

**Priority.** `ci-release-queued` (100) for spritz's amd64 release builder,
general CI at 0, `ci-light` (−100) and `ci-dev` (−200). None of these classes
preempts (general CI, with no class, may still evict the last two): a release
is tried first when room frees, and waits until it does.
Until January 2027 the builder could evict running CI jobs, and GitHub failed
each one as a lost runner. The cost of waiting is a slower release on a full
node: each of its steps is a new pod, and may wait for a CI job to end.

**Credentials.** One GitHub App, installed on the selected private
repositories, with repository Administration read/write and Metadata read
(required for repository-scope runners on a personal account). Its key is
synced by `core/github-app.yaml` from the CI-only vault into the scale-set
namespaces, and read only by the controller and listeners.

**Runner version.** ARC disables runner self-update, and GitHub stops queueing
jobs for a runner more than 30 days behind the latest release. An outdated
runner exits with code 7, and ARC then switches that scale set's autoscaling
off. Each runner image must track actions/runner releases.

## The node waker

`waker/` (its own Application, `waker.yaml`): powers the amd64 nodes on
through Intel AMT when the classic runners are saturated, off after an idle
hour, and drives the scale sets' `maxRunners` to match. It ships in observe
mode; `waker/README.md` has the design, the go-live steps and the rollback.

## Not yet here

- **A pull-through registry cache**, so each image crosses the uplink once (P2c).
- **An alert for long-Pending runner pods.** ARC has no pod-start timeout, so a
  job whose pod cannot schedule waits silently in GitHub's queue (unassigned
  after 24 h).
