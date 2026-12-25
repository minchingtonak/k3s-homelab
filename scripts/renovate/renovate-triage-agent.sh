#!/usr/bin/env bash
# Run one triage Job from the trusted control checkout and a separate target checkout.
# Human-readable progress goes to stdout; the marked verdict line is the machine contract.
set -euo pipefail

WORK=/work
CONTROL_REPO="${RENOVATE_TRIAGE_CONTROL_REPO:-$WORK/control}"
REPO_DIR="$WORK/target"
RUNTIME="$CONTROL_REPO/scripts/renovate/renovate-triage-runtime"
REGISTRY="${RENOVATE_TRIAGE_REGISTRY:-$CONTROL_REPO/k8s/apps/dagu/renovate-triage-repositories.json}"
PI="/opt/renovate-triage-runtime/node_modules/.bin/pi"

# Keep the job log stream separate from the Pi JSON event pipeline.
exec 4>&1

STARTED=$SECONDS
PHASE=start
PHASE_STARTED=$STARTED
ERROR_REPORTED=0

log() {
  printf '[triage] %s\n' "$*"
}

phase_begin() {
  PHASE="$1"
  PHASE_STARTED=$SECONDS
  log "phase=${PHASE} start"
}

phase_ok() {
  log "phase=${PHASE} ok ($((SECONDS - PHASE_STARTED))s)"
}

on_error() {
  local status=$?
  local line="$1"
  local command="$2"
  ERROR_REPORTED=1
  command="${command//$'\n'/ }"
  command="${command//$'\r'/ }"
  command="${command//$'\t'/ }"
  log "FAILED phase=${PHASE} line=${line} exit=${status} command=${command:0:200}"
}

on_exit() {
  local status=$?
  if ((status != 0)) && ((ERROR_REPORTED == 0)); then
    log "FAILED phase=${PHASE} exit=${status} elapsed=$((SECONDS - STARTED))s"
  fi
  cleanup_artifacts
}

on_term() {
  ERROR_REPORTED=1
  log "TERMINATED signal=TERM phase=${PHASE} elapsed=$((SECONDS - STARTED))s"
  exit 143
}

cleanup_artifacts() {
  rm -rf "$REPO_DIR"
  rm -f "$WORK"/metadata.json "$WORK"/pr.json "$WORK"/files.json \
    "$WORK"/pr.diff "$WORK"/diff.stat "$WORK"/kubeconfig \
    "$WORK"/events.jsonl "$WORK"/verdict.json
}

trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
trap on_exit EXIT
trap on_term TERM

phase_begin metadata
printf '%s' "$PR_JSON" >"$WORK/metadata.json"
number="$(node -e 'const m=JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8")); if(!Number.isSafeInteger(m.number)||m.number<1)process.exit(1);process.stdout.write(String(m.number))' "$WORK/metadata.json")"
repo="$(jq -er '.repo | select(type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))' "$WORK/metadata.json")"

jq -e --arg repo "$repo" '[.repositories[] | select(.repo == $repo)] | length == 1' \
  "$REGISTRY" >/dev/null
registry_entry="$(jq -ce --arg repo "$repo" '.repositories[] | select(.repo == $repo)' "$REGISTRY")"
for field in base profile service_account; do
  expected="$(jq -er --arg field "$field" '.[$field]' <<<"$registry_entry")"
  actual="$(jq -er --arg field "$field" '.[$field]' "$WORK/metadata.json")"
  [[ "$actual" == "$expected" ]] || {
    log "metadata ${field} does not match the repository registry"
    exit 1
  }
done
base="$(jq -er '.base' <<<"$registry_entry")"
profile="$(jq -er '.profile' <<<"$registry_entry")"
export BASE_BRANCH="$base" TARGET_REPO="$repo"
prompt="$(jq -er '.prompt | select((startswith("/") | not) and (contains("..") | not))' <<<"$registry_entry")"
log "job repo=${repo} pr=${number} base=${base} profile=${profile}"
phase_ok

phase_begin clone-target
if ! git clone --quiet --filter=blob:none --branch "$base" \
  "https://github.com/${repo}.git" "$REPO_DIR"; then
  log "could not clone target repository ${repo}"
  exit 1
fi
cd "$REPO_DIR"
phase_ok

phase_begin fetch-pr
# Review FETCH_HEAD without checking out the PR.
git fetch --quiet origin "pull/${number}/head"
expected_head="$(node -e 'process.stdout.write(JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8")).head_sha)' "$WORK/metadata.json")"
actual_head="$(git rev-parse FETCH_HEAD)"
if [[ "$actual_head" != "$expected_head" ]]; then
  log "PR head changed after collection: expected ${expected_head}, got ${actual_head}"
  exit 1
fi
log "pr_head=${actual_head}"
phase_ok

phase_begin cluster-access
if [[ "$profile" == "k3s" ]]; then
  export KUBECONFIG="$WORK/kubeconfig"
  cat >"$KUBECONFIG" <<EOF
apiVersion: v1
kind: Config
clusters:
  - name: in-cluster
    cluster:
      server: https://${KUBERNETES_SERVICE_HOST}:${KUBERNETES_SERVICE_PORT}
      certificate-authority: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
users:
  - name: in-cluster
    user:
      tokenFile: /var/run/secrets/kubernetes.io/serviceaccount/token
contexts:
  - name: in-cluster
    context: { cluster: in-cluster, user: in-cluster }
current-context: in-cluster
EOF
  kubectl version --client=true
  kubectl get namespaces --request-timeout=15s >/dev/null
  log "in-cluster API reachable"
else
  log "cluster access disabled for ${profile} profile"
fi
phase_ok

phase_begin github-input
for resource in pulls files; do
  if [[ "$resource" == "pulls" ]]; then
    url="https://api.github.com/repos/${repo}/pulls/${number}"
    output="$WORK/pr.json"
  else
    url="https://api.github.com/repos/${repo}/pulls/${number}/files?per_page=100"
    output="$WORK/files.json"
  fi
  bash "$RUNTIME/github-api.sh" "$url" >"$output"
done
phase_ok

phase_begin prepare-input
node "$RUNTIME/verdict.mjs" prepare \
  "$WORK/metadata.json" "$WORK/pr.json" "$WORK/files.json" "$REPO_DIR/.triage-input.json"
git diff --stat "origin/${base}...FETCH_HEAD" >"$WORK/diff.stat"
git diff --no-ext-diff --no-color "origin/${base}...FETCH_HEAD" >"$WORK/pr.diff"
phase_ok

phase_begin pi-setup
mkdir -p "$HOME/.pi/agent"
cp "$RUNTIME/settings.json" "$HOME/.pi/agent/settings.json"
# Pi refreshes its remote model catalog only in interactive mode; refresh before
# a non-interactive run so a newly released model does not silently fall back.
"$PI" update --models
phase_ok

phase_begin pi
pi_started=$SECONDS
"$PI" --mode json \
  --no-session \
  --no-extensions \
  -e builtin:codemode \
  -e builtin:tool-search \
  -e "/opt/renovate-triage-runtime/node_modules/pi-web-access" \
  --no-skills \
  --no-prompt-templates \
  --no-context-files \
  --tools +web_search,+fetch_content,+get_search_content,+source_check \
  "@$CONTROL_REPO/docs/renovate-triage.md" \
  "@$CONTROL_REPO/$prompt" \
  "@$REPO_DIR/.triage-input.json" \
  "Triage this Renovate pull request. Follow the supplied procedure exactly and return only the verdict JSON object." \
  2> >(node "$RUNTIME/format-events.mjs" --stderr >&4) \
  | tee "$WORK/events.jsonl" \
  | node "$RUNTIME/format-events.mjs"
pi_latency=$((SECONDS - pi_started))
phase_ok

phase_begin verdict
node "$RUNTIME/verdict.mjs" extract \
  "$WORK/events.jsonl" "$REPO_DIR/.triage-input.json" "$WORK/verdict.json"

usage_json="$(jq -cs --argjson latency "$pi_latency" '
  def usage: [.[] | select(.type == "message_end" and .message.role == "assistant") | .message.usage // {}];
  {
    latency_seconds: $latency,
    input_tokens: (usage | map(.input // 0) | add // 0),
    output_tokens: (usage | map(.output // 0) | add // 0),
    reasoning_tokens: (usage | map(.reasoning // 0) | add // 0),
    cache_read_tokens: (usage | map(.cacheRead // 0) | add // 0),
    cache_write_tokens: (usage | map(.cacheWrite // 0) | add // 0),
    total_tokens: (usage | map(.totalTokens // 0) | add // 0),
    cost_usd: (usage | map(.cost.total // 0) | add // 0),
    models: ([.[] | select(.type == "message_end" and .message.role == "assistant") | .message.model // empty] | unique)
  }
' "$WORK/events.jsonl")"
verdict_json="$(jq -c . "$WORK/verdict.json")"
verdict_bucket="$(jq -er '.verdict' "$WORK/verdict.json")"
verdict_reason="$(jq -er '.reason' "$WORK/verdict.json" | tr '\r\n\t' '   ' | sed 's/[[:space:]]*$//')"
if [[ "$verdict_bucket" == "hold" ]]; then
  verdict_unblock="$(jq -er '.unblock_kind' "$WORK/verdict.json")"
  log "verdict=${verdict_bucket} unblock=${verdict_unblock} pr=${number} reason=${verdict_reason:0:300}"
else
  log "verdict=${verdict_bucket} pr=${number} reason=${verdict_reason:0:300}"
fi
phase_ok

printf 'PI_USAGE=%s\n' "$usage_json"
printf 'RENOVATE_TRIAGE_VERDICT=%s\n' "$verdict_json"
