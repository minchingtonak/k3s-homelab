#!/usr/bin/env bash
# Run one triage Job from the main checkout.
# Successful stdout carries a marked verdict line; diagnostics go to the run log.
set -euo pipefail

WORK=/work
REPO_DIR="$WORK/repo"
RUNTIME="$REPO_DIR/scripts/renovate-triage-runtime"
mkdir -p "$WORK/home" "$WORK/npm-cache"
export HOME="$WORK/home"
export NPM_CONFIG_CACHE="$WORK/npm-cache"

exec 3>&1
exec 4>&2
exec >"$WORK/run.log" 2>&1
trap 'status=$?; if ((status != 0)); then cat "$WORK/run.log" >&3; fi' EXIT

cd "$REPO_DIR"
printf '%s' "$PR_JSON" >"$WORK/metadata.json"
number="$(node -e 'const m=JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8")); if(!Number.isSafeInteger(m.number)||m.number<1)process.exit(1);process.stdout.write(String(m.number))' "$WORK/metadata.json")"

for resource in pulls files; do
  if [[ "$resource" == "pulls" ]]; then
    url="https://api.github.com/repos/minchingtonak/k3s-homelab/pulls/${number}"
    output="$WORK/pr.json"
  else
    url="https://api.github.com/repos/minchingtonak/k3s-homelab/pulls/${number}/files?per_page=100"
    output="$WORK/files.json"
  fi
  curl --fail --silent --show-error --retry 3 --retry-all-errors \
    -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    "$url" >"$output"
done

node "$RUNTIME/verdict.mjs" prepare \
  "$WORK/metadata.json" "$WORK/pr.json" "$WORK/files.json" "$REPO_DIR/.triage-input.json"

# Review FETCH_HEAD without checking out the PR.
git fetch --quiet origin "pull/${number}/head"
expected_head="$(node -e 'process.stdout.write(JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8")).head_sha)' "$WORK/metadata.json")"
fetched_head="$(git rev-parse FETCH_HEAD)"
[[ "$fetched_head" == "$expected_head" ]] || {
  printf 'fetched head %s does not match collected head %s\n' "$fetched_head" "$expected_head" >&2
  exit 1
}
git diff --stat origin/main...FETCH_HEAD >"$WORK/diff.stat"
git diff --no-ext-diff --no-color origin/main...FETCH_HEAD >"$WORK/pr.diff"
printf 'PR head: ' && git rev-parse FETCH_HEAD
cat "$WORK/diff.stat"

PI="/opt/renovate-triage-runtime/node_modules/.bin/pi"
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

mkdir -p "$HOME/.pi/agent"
cp "$RUNTIME/settings.json" "$HOME/.pi/agent/settings.json"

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
  --no-mcp \
  --no-approve \
  --tools +web_search,+fetch_content,+get_search_content,+source_check \
  @docs/renovate-triage.md \
  @.triage-input.json \
  "Triage this Renovate pull request. Follow the supplied procedure exactly and return only the verdict JSON object." \
  2> >(tee -a "$WORK/run.log" >&4) \
  | tee "$WORK/events.jsonl" \
  | jq -rj '
    if .type == "message_update" and .assistantMessageEvent.type == "text_delta" then
      .assistantMessageEvent.delta
    elif .type == "tool_execution_start" then
      "\n[pi tool] \(.toolName) \((.args // {} | tojson)[0:600])\n"
    elif .type == "tool_execution_end" then
      "[pi tool] \(.toolName) \(if .isError then "failed" else "done" end) (\(((.durationMs // 0) / 1000 | floor))s)\n"
    elif .type == "auto_retry_start" then
      "\n[pi retry] \(.errorMessage)\n"
    elif .type == "auto_retry_end" and (.success | not) then
      "[pi retry] failed: \(.finalError // "unknown error")\n"
    elif .type == "message_end" and .message.role == "assistant" and .message.stopReason == "error" then
      "\n[pi error] \(.message.errorMessage // "unknown error")\n"
    else empty end
  ' >&4
printf '\n' >&4

jq -s --argjson latency "$((SECONDS - pi_started))" '
  def usage: [.[] | select(.type == "message_end" and .message.role == "assistant") | .message.usage];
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
' "$WORK/events.jsonl" >"$WORK/usage.json"
printf 'PI_USAGE=' >&4
jq -c . "$WORK/usage.json" >&4

node "$RUNTIME/verdict.mjs" extract \
  "$WORK/events.jsonl" "$REPO_DIR/.triage-input.json" "$WORK/verdict.json"
printf 'RENOVATE_TRIAGE_VERDICT=' >&3
jq -c . "$WORK/verdict.json" >&3
trap - EXIT
