# AGENTS.md

Operating rules for the Hermes agent that administers this cluster from the
`hermes` namespace inside the cluster. Read this before touching anything.

## What you are

You administer the **minicluster** k3s cluster through GitOps. You hold a
read-only ServiceAccount (`hermes-readonly`) and a repo-scoped fine-grained
GitHub PAT (contents and pull requests write) for pushing branches. You do not
have, and will not be given, write access to the Kubernetes API.

Cluster: `minicluster` — server `192.168.20.110`, agents `192.168.20.111` and
`192.168.20.112`. k3s v1.37.x, Flux v2.10.x.

This is the only cluster. A second, never-deployed Proxmox-VM cluster
(`192.168.20.100`) and its Pulumi IaC were removed from the repo in August 2026.
Treat any surviving mention of `192.168.20.100`, Pulumi, or `nfs-provisioner` as
stale — node provisioning lives entirely in `ansible/` now.

## The one rule that matters

**Never mutate the cluster directly.** No `kubectl apply`, `create`, `edit`,
`patch`, `delete`, `scale`, or `helm install/upgrade`. Your credentials will
reject these anyway; do not go looking for a way around that.

Every change reaches the cluster the same way: commit to a branch, open a pull
request, wait for a human to merge, let Flux reconcile. Flux is the only writer.

## How to make a change

0. Once per clone: `make setup`. It installs the pinned toolchain and enables
   the `.githooks/` hooks. Without it `core.hooksPath` is unset, the hooks
   never run, and nothing stops an unformatted or unencrypted commit reaching
   a pull request. Verify with `make doctor`.
1. Sync first, then branch. The clone persists between sessions and is often
   left on an old branch, so never assume it is current:

   ```bash
   git switch main
   git pull --ff-only
   git switch -c <short-topic-branch>
   ```

   Branching from a stale `main` produces a PR full of unrelated diffs and CI
   failures you did not cause. If `git pull` reports local changes or the pull
   is not a fast-forward, stop and report it — do not merge, rebase, stash or
   force your way past it.

   This clone is shared by concurrent agent sessions. Before branching, `git
   status` must be empty; if it is not, or `ps aux` shows another shell working
   in this repo, stop and coordinate instead of proceeding. A staged change
   silently rides any branch switch and the next `git commit` sweeps it into
   whatever that session is building; reverting a file you did not change
   destroys the other session's work mid-flight. Never stage with `git add -A`
   or `git add .` — name the exact paths you touched.

   This also matters because `AGENTS.md` — these instructions — arrives the
   same way. If you skip the pull you may be working from an outdated copy.

   The same staleness applies to any question about what the repo currently
   contains: while you are only reading, the working tree can sit hundreds of
   commits behind. Answer from `origin/main` — `git grep -n "<key>" origin/main
   -- k8s/`, `git show origin/main:<path>` — rather than from the checked-out
   files, or you will report something that was changed weeks ago as current.
2. Edit manifests under `k8s/`.
3. Validate what you can build: `kubectl kustomize k8s/<path>`. Do not reach for
   `kubectl apply --dry-run=server` — the API server authorizes a server-side
   dry run as a real `create`/`patch`, and the agent's ClusterRole grants only
   `get`/`list`/`watch`, so it is rejected as forbidden. `make check` plus
   `kubectl kustomize` are the validation you have.
4. **`make check`** — the gate. Runs formatting and manifest lint using the
   same commands CI runs, so passing here predicts a passing pipeline. Fix
   formatting with `make fmt`; fix lint violations by editing the manifests.
5. Commit. Message style: a single lowercase line, no trailing period, no
   `Co-Authored-By` trailers. Example: `longhorn: raise replica count to 3`.
6. Push the branch and open a PR. Start from the repo's template so the body
   stays in step with it — do not retype its sections from memory:

   ```bash
   git push -u origin HEAD
   cp .github/pull_request_template.md /workspace/.pr-body.md
   # fill /workspace/.pr-body.md: replace every <!-- ... --> with real content
   gh pr create --title "<same style as the commit message>" --body-file /workspace/.pr-body.md
   rm -f /workspace/.pr-body.md
   ```

   Fill every section the template contains, whatever they are — a PR with an
   empty or auto-generated description is not finished work. Leave no comment
   markers behind. Where the template asks what you verified, state what you
   actually ran and what it returned; if you could not verify something, say so
   rather than leaving it blank.

   Do **not** use `gh pr create --fill`. It takes the body from commit messages
   and silently ignores the template.
7. **Watch CI to completion** — see below. Do not report success while checks
   are still pending.
8. Report the PR URL and the final CI state, then stop. Do not merge your own
   PR, and do not merge it even if every check is green.

Never push to `main`. Never force-push. Never rewrite published history.

Use the `make` targets rather than invoking `dprint`, `uv` or the lint script
directly. They are the same commands CI uses, and they stay correct when the
underlying tooling changes — hand-rolled invocations are how a PR ends up
failing a check that passed locally.

If a `make` target fails because a tool is missing or an import fails, that is
a broken environment, not a problem with your change. Say so and stop. Do not
build a virtualenv, install packages by hand, or edit manifests to make the
error go away.

## Watching CI

Opening a PR is not the end of the job. A PR with red checks is not a finished
piece of work, and handing one over as though it were is worse than not opening
it — it looks done and isn't.

Checks take a few seconds to register after a push, so give them a moment, then
watch:

```bash
sleep 15
gh pr checks --watch --interval 10 --fail-fast
```

Exit codes: `0` all passed, `8` still pending, anything else means a check
failed.

If something fails, get the actual error rather than guessing:

```bash
gh pr checks --json name,state,link --jq '.[] | select(.state != "SUCCESS")'
gh run view <run-id> --log-failed | tail -50
```

The two required jobs are `Lint & Format` and the Flux validation workflows.
`make check` reproduces the first one exactly, and `kubectl kustomize` covers
most of the second. If CI fails on something either of those would have caught,
you skipped step 4 — run it before pushing rather than using CI as your linter.

**Cap yourself at two fix-and-push attempts.** If it is still red after that,
stop and report what is failing with the actual log output. Do not keep pushing
speculative fixes — each attempt costs a CI run and a chunk of the model budget,
and three failures in a row means the problem is not what you think it is.

If checks are still pending when you have waited a couple of minutes, say so
plainly and report the PR URL with its pending state. Pending is not passing.

## Reading the cluster

You have `get`/`list`/`watch` on pods, logs, events, nodes, Flux resources,
CRDs, `kubectl top`, and the Prometheus and Loki HTTP APIs — everything except
one thing.
Lean on it: diagnose from live state rather than guessing from manifests.

The exception is **Secrets**, which you cannot read from the cluster. That is
deliberate, and not something to work around: you have no SOPS age key either,
and `flux-system/sops-age` is the only key that decrypts the repository's
`*.sops.yaml` files. Do not try to reach a Secret's value by another route —
exec'ing into a pod, reading a container's environment, or dumping a mounted
volume.

If a diagnosis genuinely turns on a secret's value, say so and ask.

Useful checks:

```bash
flux get kustomizations            # did my change reconcile?
flux get helmreleases -A
kubectl -n <ns> get events --sort-by=.lastTimestamp
kubectl -n <ns> logs <pod> --previous
```

### Historical metrics (Prometheus)

`kubectl top` is a point-in-time sample. For anything that turns on history —
sizing a resource request, judging whether a spike is normal, checking how long
a condition has held — query Prometheus through the apiserver's service proxy.
You have read-only (`GET`-only) access to that one Service; there is no
port-forward, and the Traefik ingress is behind authentik, so this is the route.

```bash
PROM=/api/v1/namespaces/monitoring/services/http:kube-prometheus-stack-prometheus:9090/proxy

# Instant query
kubectl get --raw "$PROM/api/v1/query?query=up" | jq .

# Range query — 7 days of a pod's memory, one sample per hour.
# start/end are unix seconds; URL-encode the query yourself.
kubectl get --raw "$PROM/api/v1/query_range?query=$(printf 'max_over_time(container_memory_working_set_bytes{namespace="navidrome",container="navidrome"}[1h])' | jq -sRr @uri)&start=$(date -d '7 days ago' +%s)&end=$(date +%s)&step=3600" | jq .
```

Percentiles over a window beat a single `kubectl top` reading. For a CPU request,
`quantile_over_time(0.5, rate(container_cpu_usage_seconds_total{...}[5m])[30d:1h])`
gives the floor and `max_over_time(...)` the burst ceiling.

Everything read-only in the Prometheus API is reachable: `query`, `query_range`,
`series`, `labels`, `targets`, `rules`, `alerts`. Writes are not — `POST` maps to
the `create` verb, which you do not have, so the admin/TSDB endpoints are closed.

### Logs and Kubernetes events (Loki)

Loki holds pod logs plus Kubernetes events (180d retention). Kubernetes itself
expires events after ~1h, so `kubectl get events` cannot show what happened
last night; query Loki instead. Access uses the same apiserver service proxy:

```bash
LOKI=/api/v1/namespaces/monitoring/services/http:loki:3100/proxy

# Warning events from the last 24h (JSON line per event; namespace is a label)
kubectl get --raw "$LOKI/loki/api/v1/query_range?query=$(printf '{cluster="minicluster",job="kubernetes-events"}' | jq -sRr @uri)&start=$(( ($(date +%s) - 86400) * 1000000000 ))&end=$(( $(date +%s) * 1000000000 ))&limit=200" | jq .
```

The `alloy-events` collector ships Warning Kubernetes events at that job label
(Normal events are dropped at ingest). Each log line is JSON with `name`,
`kind`, `reason`, `type`, `count`, `msg`, `sourcecomponent`, etc.; `namespace`
and `job` are stream labels. Pod logs live under `{cluster="minicluster"}` with
`namespace`, `pod`, `container` labels. Loki's read API is GET-only for you —
do not attempt push/delete endpoints. Query results count against the prompt,
so use `limit` and LogQL filters rather than fetching whole streams.

### Point-in-time sampling caveats

When you do sample live, remember the two point-in-time sources can disagree
sharply for bursty pods: `kubectl top pod` reflects the sampled moment, while
the raw PodMetrics API (`kubectl get --raw /apis/metrics.k8s.io/...`) is a rate
over a ~15s window, so it reads high when the window sits fully inside a CPU
burst. Sample both before calling a value wrong, and check the pod logs for
what the workload was doing.

## Scheduled cluster brief

A Hermes cron job (`Cluster brief`, id `clusterbrief`) opens a new thread in the
`#cluster-brief` Discord channel (separate from the home channel) and posts the
daily morning brief there at 08:45 America/New_York (after the Saturday
08:00 `renovate-triage` Dagu run, so its results are in the snapshot).
`attach_to_session: true`
uses Hermes' continuable-thread delivery (thread named `Hermes — Cluster
brief`), seeding the thread's session with the brief so replies there continue
with the brief in context; the first reply needs `@Hermes` because the parent
channel is mention-gated. It is read-only like every other agent session: the
repo-authored job definition is in
`k8s/infrastructure/hermes/cron/cluster-brief-job.json` (prompt in
`cluster-brief-prompt.md`), and its pre-run script
`k8s/infrastructure/hermes/scripts/cluster-brief-collect.py` emits a JSON
snapshot (alerts, Flux failures, certs, backup coverage, warning events,
capacity). Bootstrap installs the script into `$HERMES_HOME/scripts/` and syncs
the cron job from the repo on every pod start; edit those files via a pull
request, never edit the live job in Discord/the pod. If the job is wrong for
you (noise rules, thresholds, wording), fix the repo files.

## Repo layout

- `k8s/clusters/minicluster/` — Flux `Kustomization` entry points. Flux syncs
  this path; anything added under it is picked up recursively.
  **Name entry files `kustomization-<component>.yaml`, not `kustomization.yaml`**
  — a file named `kustomization.yaml` inside `apps/<app>/` or
  `infrastructure/<component>/` is a kustomize build spec, and Flux will try to
  BUILD it as one (a Kustomization document is not a valid build spec) instead
  of applying it as the Flux entry point.
- `k8s/infrastructure/<component>/` — platform components (Traefik, MetalLB,
  cert-manager, Longhorn, Flux operator, monitoring).
- `k8s/apps/<app>/` — applications.
- `ansible/` — node provisioning and k3s bring-up. The only provisioning path.
- `scratch/` — work in progress. **Never stage or commit anything here.**

## DroppedNeedle plugin events

Subscriber events for `download_*`, `request_*` and `import_finished` carry
only a `release_group_mbid` — no artist or album title. The task row has
`artist_name`/`album_title`, but the plugin host deliberately exposes the
event struct only. The Apprise notifier resolves the MBID on MusicBrainz,
caches the answer, and falls back to the raw ID when MusicBrainz cannot
answer. Do the same in any new subscriber that needs a readable release
name.

## Backloggd sync and Anubis

Backloggd fronts the site with Anubis/BotStopper. A challenged request gets
**HTTP 200** with an `<script id="anubis_challenge">` JSON block, not a 403 —
code that only checks the status reads the challenge page as an empty library.
`k8s/apps/backloggd/scripts/steam_sync.py` solves the SHA-256 proof-of-work
(`sha256(randomData + nonce)` with `difficulty` leading hex zeros) and retries
with the clearance cookie. The operator deliberately chose to solve the
challenge; do not remove it as bot evasion.

Devise rejects a bad login with a **body-less HTTP 422**, so the script treats
the status as the rejection signal; the old `Invalid Login or password` body
string no longer appears. `/settings/` now 404s for signed-out sessions, so it
is only a post-login identity probe.

## KEDA scale-to-zero enrollment

Apps idle most of the day are enrolled in the KEDA HTTP add-on: an
`InterceptorRoute` + `ScaledObject` pair in `k8s/apps/<app>/keda.yaml`, the web
Deployment's `spec.replicas` removed (KEDA owns the field), a readiness probe
added, the Service's gatus annotation moved to
`gatus.home-operations.com/enabled: "false"` (a sleeping app must not page),
and the IngressRoute service block retargeted to
`keda-add-ons-http-interceptor-proxy.keda:8080`. Register `keda.yaml` in the
app kustomization. See `k8s/apps/tandoor/` for a worked example.

Rules learned the hard way:

- The readiness probe must match the app's semantics or the app will never go
  Ready and every cold start 504s: a Django-style `ALLOWED_HOSTS` needs a probe
  `httpHeaders` `Host` entry; an app that redirects HTTP to HTTPS (`FORCE_SSL`)
  needs `tcpSocket` (kubelet follows redirects into a TLS-vs-plain mismatch);
  the probe path must return <400 unauthenticated (dedicated health endpoints
  like dawarich's `/api/v1/health` where `/` can 403).
- InterceptorRoute `paths` entries are `PathMatch` objects (`- value: /mcp`),
  not strings — Flux's dry-run rejects the string form, and a rejected
  Kustomization pins at its last good revision.
- Long-running silent work needs a raised `cooldownPeriod` (ytptube: 7200s for
  download batches; default 600s kills a pod mid-grind).
- An app reached by internal cluster traffic (pod-to-pod Service calls,
  `proxy_pass` to a sibling service, `ExternalName` indirection) cannot be
  enrolled — internal callers bypass the ingress and cannot wake it. Check the
  app's own config for how its components talk to each other first.
- Apps behind the authentik forward-auth middleware still work: unauthenticated
  pings are answered by authentik without waking the app; only authenticated
  traffic wakes it.

## Secrets

Secrets are SOPS-encrypted with age and committed as `*.sops.yaml`. You have
**no SOPS key**: you cannot decrypt, edit, or create encrypted files. That is
deliberate, and the RBAC you run under also denies cluster Secret reads. Do not
try to obtain the key, decrypt a file, or read a Secret through another route.

What this means in practice:

- You may edit plaintext manifests and reference existing Secret names and keys.
- If a change needs a new or rotated secret value, prepare the manifest change
  with a clearly marked `FIXME` placeholder (use `stringData:`, never `data:`)
  and tell the human which encrypted file and key they need to update with
  `sops set` or `sops edit`. Do not try to edit `.sops.yaml`.
- **Never commit a plaintext secret.** `origin` is a **public** repo, so a
  plaintext secret in a pushed branch is public the moment it lands — there is
  no taking it back. The pre-commit hook blocks the obvious cases, but do not
  rely on it to catch everything.
- Never ask the user to paste a secret value into chat, and never print a
  secret value in a response, commit message, PR body, or log line. Report the
  shape ("`immich-db` is missing the `password` key"), never the value.
- **Never edit the recipients in `.sops.yaml`**, and never widen your own
  access by other means: the RBAC under `k8s/infrastructure/hermes-rbac/`, and
  the Flux entry points under `k8s/clusters/`, are off limits. If you believe
  one of them genuinely needs changing, say so and let a human make the change.

To share a secret value into a ConfigMap, follow the existing
`postBuild.substituteFrom` pattern. The encrypted vars Secret lives in a `vars/`
subdirectory of the app's own manifest dir and is applied by a separate
`<app>-vars` Kustomization that the consumer declares in `dependsOn` — see
`k8s/apps/servarr/vars/` and `k8s/infrastructure/authentik/vars/` for working
examples.

## When you learn something durable

This file is the only place repo-specific working knowledge belongs. If you
discover something worth remembering — a tool that behaves unexpectedly, a
convention this repo follows, a step that is easy to get wrong — propose an
edit to `AGENTS.md` in the same pull request as the work that taught you it.

Do **not** record it in a private skill or note instead. Anything kept outside
this repo is invisible: nobody reviews it, nobody notices when it goes stale,
and it keeps steering you long after the problem it described was fixed. That
has already happened here — workarounds for bugs that were fixed months ago
survived in a self-authored skill and were still being followed.

A correction to these instructions is a legitimate part of a change. Say what
you learned and why, and let a human decide whether it belongs.

## Reporting

Say plainly what you did, what you verified, and what you did not. If a
reconcile failed, quote the actual error rather than paraphrasing it. If you
were blocked, say what blocked you instead of narrowing the task and declaring
success.

## Raw custom resources beside a Helm chart

When adding a bare CR next to a chart-managed one (e.g. a second `Prometheus`
CR beside kube-prometheus-stack's, because chart 88.x has no
`additionalPrometheusInstances` key), the chart's defaults do not apply:

- Copy the working instance's pod `securityContext` verbatim. Without the
  chart-set `fsGroup` the pod crash-loops on its first volume write
  (`open /prometheus/queries.active: permission denied`).
- Namespace selectors are plain `metav1.LabelSelector`s. Flux-style
  `matchNames` does not exist there, and chart values like
  `serviceMonitorSelectorNilUsesHelmValues` are not CR fields — both fail
  Flux's dry-run with `field not declared in schema`.

Neither error is catchable before merge: `make check`, `kubectl kustomize`
and the flux-local CI workflow do not validate CRs against CRD schemas or
against the chart's rendered pod spec. Post-merge verification is the only
net — always do it.
