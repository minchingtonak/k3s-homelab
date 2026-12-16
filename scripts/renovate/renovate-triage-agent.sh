#!/usr/bin/env bash
# Run one triage Job from the trusted control checkout and a separate target checkout.
# Successful stdout carries a marked verdict line; diagnostics go to the run log.
set -euo pipefail

WORK=/work
CONTROL_REPO="${RENOVATE_TRIAGE_CONTROL_REPO:-$WORK/control}"
REPO_DIR="$WORK/target"
RUNTIME="$CONTROL_REPO/scripts/renovate/renovate-triage-runtime"
REGISTRY="${RENOVATE_TRIAGE_REGISTRY:-$CONTROL_REPO/k8s/apps/dagu/renovate-triage-repositories.json}"
PI="/opt/renovate-triage-runtime/node_modules/.bin/pi"

exec 3>&1
exec > >(tee "$WORK/run.log") 2>&1
trap 'status=$?; if ((status != 0)); then printf "renovate-triage agent failed; see the run log\n" >&3; fi' EXIT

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
    printf 'metadata %s does not match the repository registry\n' "$field" >&2
    exit 1
  }
done
base="$(jq -er '.base' <<<"$registry_entry")"
profile="$(jq -er '.profile' <<<"$registry_entry")"
export BASE_BRANCH="$base" TARGET_REPO="$repo"
prompt="$(jq -er '.prompt | select((startswith("/") | not) and (contains("..") | not))' <<<"$registry_entry")"

if ! git clone --quiet --filter=blob:none --branch "$base" \
  "https://github.com/${repo}.git" "$REPO_DIR"; then
  printf 'could not clone target repository %s\n' "$repo" >&2
  exit 1
fi
cd "$REPO_DIR"

# Review FETCH_HEAD without checking out the PR.
git fetch --quiet origin "pull/${number}/head"
expected_head="$(node -e 'process.stdout.write(JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8")).head_sha)' "$WORK/metadata.json")"
actual_head="$(git rev-parse FETCH_HEAD)"
[[ "$actual_head" == "$expected_head" ]] || {
  printf 'PR head changed after collection: expected %s, got %s\n' "$expected_head" "$actual_head" >&2
  exit 1
}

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
  printf 'in-cluster API reachable\n'
else
  printf 'cluster access disabled for %s profile\n' "$profile"
fi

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

node "$RUNTIME/verdict.mjs" prepare \
  "$WORK/metadata.json" "$WORK/pr.json" "$WORK/files.json" "$REPO_DIR/.triage-input.json"

git diff --stat "origin/${base}...FETCH_HEAD" >"$WORK/diff.stat"
git diff --no-ext-diff --no-color "origin/${base}...FETCH_HEAD" >"$WORK/pr.diff"

mkdir -p "$HOME/.pi/agent"
cp "$RUNTIME/settings.json" "$HOME/.pi/agent/settings.json"
# Pi refreshes its remote model catalog only in interactive mode; refresh before
# a non-interactive run so a newly released model does not silently fall back.
"$PI" update --models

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
  2> >(tee -a "$WORK/run.log" >&3) \
  | tee "$WORK/events.jsonl" \
  | jq --unbuffered -rj '
    if .type == "tool_execution_start" then
      "[pi tool] \(.toolName)\n"
    elif .type == "tool_execution_end" then
      "[pi tool] \(.toolName) \(if .isError then "failed" else "done" end) (\(((.durationMs // 0) / 1000 | floor))s)\n"
    elif .type == "message_end" and .message.role == "assistant" then
      "[pi model] \(.message.model // "unknown") (\(.message.usage.totalTokens // 0) tokens)\n"
    elif .type == "auto_retry_end" then
      "[pi retry] \(if .success then "succeeded" else "failed" end) after \(.attempt) attempt(s)\n"
    elif .type == "auto_retry_end" and (.success | not) then
      "[pi retry] failed: \(.finalError // "unknown error")\n"
    else empty end
  '
pi_latency=$((SECONDS - pi_started))

node "$RUNTIME/verdict.mjs" extract \
  "$WORK/events.jsonl" "$REPO_DIR/.triage-input.json" "$WORK/verdict.json"

jq -cs --argjson latency "$pi_latency" '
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
' "$WORK/events.jsonl" | sed 's/^/PI_USAGE=/' >&3
jq -c . "$WORK/verdict.json" | sed 's/^/RENOVATE_TRIAGE_VERDICT=/' >&3
