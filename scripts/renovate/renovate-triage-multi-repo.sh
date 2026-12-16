#!/usr/bin/env bash
# Mocked multi-repository collector/publisher regression test; no network or GitHub mutation.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FIXTURES="$TMP/fixtures"
MOCK_BIN="$TMP/bin"
WORK="$TMP/work"
ARTIFACTS="$TMP/artifacts"
mkdir -p "$FIXTURES" "$MOCK_BIN" "$WORK" "$ARTIFACTS"
export FIXTURES

grep -F 'RENOVATE_TRIAGE_REPO: ${params.repo}' "$ROOT/k8s/apps/dagu/dags/renovate-triage.yaml" >/dev/null
grep -F '.prompt | select((startswith("/") | not) and (contains("..") | not))' "$ROOT/scripts/renovate/renovate-triage-agent.sh" >/dev/null
grep -F 'jq -cs --argjson latency' "$ROOT/scripts/renovate/renovate-triage-agent.sh" >/dev/null
grep -F '"$PI" update --models' "$ROOT/scripts/renovate/renovate-triage-agent.sh" >/dev/null

K3S_CACHED_SHA=1111111111111111111111111111111111111111
K3S_QUEUED_SHA=5555555555555555555555555555555555555555
HAC_SHA=2222222222222222222222222222222222222222
HAC_MAJOR_SHA=4444444444444444444444444444444444444444
HAC_DOCOCD_SHA=6666666666666666666666666666666666666666
HAC_DOZZLE_SHA=7777777777777777777777777777777777777777
PAC_SHA=3333333333333333333333333333333333333333

cat >"$MOCK_BIN/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
method=GET
url="${!#}"
while (($#)); do
  if [[ "$1" == "-X" ]]; then
    method="$2"
    shift 2
  else
    shift
  fi
done
printf '%s %s\n' "$method" "$url" >>"$FIXTURES/requests.log"
path="${url#https://api.github.com}"
if [[ "$path" == "/user" ]]; then
  cat "$FIXTURES/user.json"
  exit 0
fi
if [[ "$method" == "GET" && "$path" =~ ^/repos/([^/]+/[^/]+)/pulls\?state=open ]]; then
  repo="${BASH_REMATCH[1]}"
  cat "$FIXTURES/open-${repo//\//-}.json"
  exit 0
fi
if [[ "$method" == "GET" && "$path" =~ ^/repos/([^/]+/[^/]+)/pulls/([0-9]+)/files\?per_page=100$ ]]; then
  repo="${BASH_REMATCH[1]}"
  number="${BASH_REMATCH[2]}"
  cat "$FIXTURES/files-${repo//\//-}-${number}.json"
  exit 0
fi
if [[ "$method" == "GET" && "$path" =~ ^/repos/([^/]+/[^/]+)/issues/([0-9]+)/comments\?per_page=100$ ]]; then
  repo="${BASH_REMATCH[1]}"
  number="${BASH_REMATCH[2]}"
  cat "$FIXTURES/comments-${repo//\//-}-${number}.json"
  exit 0
fi
if [[ "$method" == "GET" && "$path" =~ ^/repos/([^/]+/[^/]+)/pulls/([0-9]+)$ ]]; then
  repo="${BASH_REMATCH[1]}"
  number="${BASH_REMATCH[2]}"
  cat "$FIXTURES/live-${repo//\//-}-${number}.json"
  exit 0
fi
if [[ "$method" == "PUT" || "$method" == "POST" ]]; then
  printf '{}\n'
  exit 0
fi
printf 'unexpected mock request: %s %s\n' "$method" "$url" >&2
exit 1
EOF
chmod +x "$MOCK_BIN/curl"
: >"$FIXTURES/requests.log"
printf '{"login":"triage-publisher"}\n' >"$FIXTURES/user.json"

jq -n \
  --arg cached_sha "$K3S_CACHED_SHA" --arg queued_sha "$K3S_QUEUED_SHA" '[
    {number: 990, title: "cached k3s PR", html_url: "https://example.test/k3s/990", created_at: "2026-01-01T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $cached_sha}},
    {number: 991, title: "queued k3s PR", html_url: "https://example.test/k3s/991", created_at: "2026-01-02T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $queued_sha}}
  ]' >"$FIXTURES/open-minchingtonak-k3s-homelab.json"
jq -n --arg sha "$HAC_SHA" --arg major_sha "$HAC_MAJOR_SHA" --arg dococd_sha "$HAC_DOCOCD_SHA" --arg dozzle_sha "$HAC_DOZZLE_SHA" '[
  {number: 990, title: "same-numbered HaC PR", html_url: "https://example.test/hac/990", created_at: "2026-01-03T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $sha}},
  {number: 816, title: "major HaC PR", html_url: "https://example.test/hac/816", created_at: "2026-01-04T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [{name: "type/major"}], head: {sha: $major_sha}},
  {number: 104, title: "HaC doco-cd PR", html_url: "https://example.test/hac/104", created_at: "2026-01-06T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $dococd_sha}},
  {number: 798, title: "HaC routine stack PR", html_url: "https://example.test/hac/798", created_at: "2026-01-07T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $dozzle_sha}}
]' >"$FIXTURES/open-minchingtonak-HaC.json"
jq -n --arg sha "$PAC_SHA" '[
  {number: 109, title: "PaC ingress PR", html_url: "https://example.test/pac/109", created_at: "2026-01-05T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $sha}}
]' >"$FIXTURES/open-minchingtonak-PaC.json"

printf '[{"filename":"k8s/apps/wallos/deployment.yaml"}]\n' >"$FIXTURES/files-minchingtonak-k3s-homelab-990.json"
printf '[{"filename":"k8s/apps/wallos/deployment.yaml"}]\n' >"$FIXTURES/files-minchingtonak-k3s-homelab-991.json"
printf '[{"filename":"hosts/stacks/dozzle/compose.hbs.yaml"}]\n' >"$FIXTURES/files-minchingtonak-HaC-990.json"
printf '[{"filename":"hosts/stacks/pocket-id/compose.hbs.yaml"}]\n' >"$FIXTURES/files-minchingtonak-HaC-816.json"
printf '[{"filename":"stacks/doco-cd/compose.yaml"}]\n' >"$FIXTURES/files-minchingtonak-HaC-104.json"
printf '[{"filename":"stacks/dozzle/compose.yaml"}]\n' >"$FIXTURES/files-minchingtonak-HaC-798.json"
printf '[{"filename":"stacks/pangolin/compose.yaml"}]\n' >"$FIXTURES/files-minchingtonak-PaC-109.json"

marker="$(jq -cn --arg sha "$K3S_CACHED_SHA" '{schema_version: 1, pr: 990, head_sha: $sha, verdict: "read-first"}' | base64 -w0)"
jq -n --arg marker "$marker" '[{user: {login: "triage-publisher"}, body: ("<!-- renovate-triage:" + $marker + " -->\ncached")}]' \
  >"$FIXTURES/comments-minchingtonak-k3s-homelab-990.json"
for key in minchingtonak-k3s-homelab-991 minchingtonak-HaC-990 minchingtonak-HaC-816 minchingtonak-HaC-104 minchingtonak-HaC-798 minchingtonak-PaC-109; do
  printf '[]\n' >"$FIXTURES/comments-${key}.json"
done

PATH="$MOCK_BIN:$PATH" GH_TOKEN=test-token \
  RENOVATE_TRIAGE_REGISTRY="$ROOT/k8s/apps/dagu/renovate-triage-repositories.json" \
  DAG_RUN_WORK_DIR="$WORK" DAG_RUN_ARTIFACTS_DIR="$ARTIFACTS" DAGU_OUTPUT_FILE="$TMP/outputs" \
  FORCE=false MAX_PRS=40 TARGET_PR=0 \
  bash "$ROOT/k8s/apps/dagu/scripts/renovate_triage_collect.sh" >"$TMP/collector.out"

jq -e 'length == 6' "$WORK/triage-items.json" >/dev/null
jq -e '[.[] | select(.number == 990)] | length == 1 and .[0].repo == "minchingtonak/HaC"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/k3s-homelab" and .number == 991) | .floor == "merge-now"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/HaC" and .number == 990) | .floor == "merge-now" and .service_account == "renovate-triage-repo-only"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/HaC" and .number == 816) | .floor == "read-first"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/HaC" and .number == 104) | .floor == "read-first"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/HaC" and .number == 798) | .floor == "merge-now"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/PaC" and .number == 109) | .floor == "read-first" and .service_account == "renovate-triage-repo-only"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '
  .open_renovate_prs == 7 and (.cached | length) == 1 and (.queued | length) == 6 and
  (.repositories[] | select(.repo == "minchingtonak/k3s-homelab") | .open_renovate_prs == 2 and .cached == 1 and .queued == 1) and
  (.repositories[] | select(.repo == "minchingtonak/HaC") | .open_renovate_prs == 4 and .cached == 0 and .queued == 4) and
  (.repositories[] | select(.repo == "minchingtonak/PaC") | .open_renovate_prs == 1 and .cached == 0 and .queued == 1)
' "$ARTIFACTS/collection.json" >/dev/null

# pr=0 means all repositories; a bare PR number retains the original k3s target.
SINGLE_WORK="$TMP/single-work"
SINGLE_ARTIFACTS="$TMP/single-artifacts"
mkdir -p "$SINGLE_WORK" "$SINGLE_ARTIFACTS"
PATH="$MOCK_BIN:$PATH" GH_TOKEN=test-token \
  RENOVATE_TRIAGE_REGISTRY="$ROOT/k8s/apps/dagu/renovate-triage-repositories.json" \
  DAG_RUN_WORK_DIR="$SINGLE_WORK" DAG_RUN_ARTIFACTS_DIR="$SINGLE_ARTIFACTS" DAGU_OUTPUT_FILE="$TMP/single-outputs" \
  FORCE=false MAX_PRS=40 TARGET_PR=991 \
  bash "$ROOT/k8s/apps/dagu/scripts/renovate_triage_collect.sh" >"$TMP/single-collector.out"
jq -e 'length == 1 and .[0].repo == "minchingtonak/k3s-homelab" and .[0].number == 991' \
  "$SINGLE_WORK/triage-items.json" >/dev/null
jq -e '.repositories | length == 1 and .[0].repo == "minchingtonak/k3s-homelab"' \
  "$SINGLE_ARTIFACTS/collection.json" >/dev/null

jq -c '.[]' "$WORK/triage-items.json" | while IFS= read -r item; do
  repo="$(jq -r '.repo' <<<"$item")"
  number="$(jq -r '.number' <<<"$item")"
  repo_slug="${repo//\//-}"
  jq -cn --argjson item "$item" '{
    number: $item.number,
    head: {sha: $item.head_sha},
    base: {ref: $item.base, repo: {full_name: $item.repo}},
    labels: [],
    body: "mock PR"
  }' >"$FIXTURES/live-${repo_slug}-${number}.json"
done

jq -c '{results: [.[] as $item | {
  status: "succeeded",
  outputValues: {verdict: {
    schema_version: 1,
    pr: $item.number,
    head_sha: $item.head_sha,
    verdict: "merge-now",
    reason: "Mock evidence supports the requested verdict.",
    evidence: ["Mock release notes and diff were checked."]
  }}
}]}' "$WORK/triage-items.json" >"$TMP/fanout-results.json"

PATH="$MOCK_BIN:$PATH" GH_TOKEN=test-token \
  DAG_RUN_WORK_DIR="$WORK" DAG_RUN_ARTIFACTS_DIR="$ARTIFACTS" RESULTS_FILE="$TMP/fanout-results.json" \
  DRY_RUN=false bash "$ROOT/k8s/apps/dagu/scripts/renovate_triage_publish.sh" >"$TMP/publisher.out"

jq -e '(.published | length) == 6 and (.errors | length) == 0 and .total == 7 and .cached == 1' \
  "$ARTIFACTS/published.json" >/dev/null
jq -e '.published[] | select(.repo == "minchingtonak/HaC" and .pr == 990) | .verdict == "merge-now"' \
  "$ARTIFACTS/published.json" >/dev/null
jq -e '.published[] | select(.repo == "minchingtonak/HaC" and .pr == 816) | .verdict == "read-first"' \
  "$ARTIFACTS/published.json" >/dev/null
jq -e '.published[] | select(.repo == "minchingtonak/PaC" and .pr == 109) | .verdict == "read-first"' \
  "$ARTIFACTS/published.json" >/dev/null
grep -F 'PUT https://api.github.com/repos/minchingtonak/HaC/issues/990/labels' "$FIXTURES/requests.log" >/dev/null
grep -F 'POST https://api.github.com/repos/minchingtonak/HaC/issues/990/comments' "$FIXTURES/requests.log" >/dev/null
if grep -F '/repos/minchingtonak/k3s-homelab/issues/990/labels' "$FIXTURES/requests.log" >/dev/null; then
  printf 'cached k3s PR was incorrectly published through the HaC result\n' >&2
  exit 1
fi

marker_line="$(head -n 1 "$WORK/comment-minchingtonak-HaC-990.md")"
encoded="${marker_line#<!-- renovate-triage:}"
encoded="${encoded%% -->*}"
printf '%s' "$encoded" | base64 -d | jq -e '
  (keys_unsorted | sort) == ["head_sha", "pr", "schema_version", "verdict"] and
  .schema_version == 1 and .pr == 990
' >/dev/null

# The bounded agent input retains repository identity but not its ServiceAccount.
jq -c '.[] | select(.repo == "minchingtonak/HaC" and .number == 990)' "$WORK/triage-items.json" >"$TMP/metadata.json"
node "$ROOT/scripts/renovate/renovate-triage-runtime/verdict.mjs" prepare \
  "$TMP/metadata.json" "$FIXTURES/live-minchingtonak-HaC-990.json" \
  "$FIXTURES/files-minchingtonak-HaC-990.json" "$TMP/agent-input.json"
jq -e '
  .repo == "minchingtonak/HaC" and .base == "main" and .profile == "hac" and
  (has("service_account") | not)
' "$TMP/agent-input.json" >/dev/null

# Empty fanout logs must fall back to the empty result object.
EMPTY_WORK="$TMP/empty-work"
EMPTY_ARTIFACTS="$TMP/empty-artifacts"
mkdir -p "$EMPTY_WORK" "$EMPTY_ARTIFACTS"
printf '[]\n' >"$EMPTY_WORK/triage-items.json"
jq '.queued = [] | .cached = [] | .deferred = [] | .repositories |= map(.queued = 0 | .cached = 0 | .deferred = 0)' \
  "$ARTIFACTS/collection.json" >"$EMPTY_ARTIFACTS/collection.json"
: >"$EMPTY_WORK/fanout.test.out"
: >"$EMPTY_WORK/report_empty.out"
PATH="$MOCK_BIN:$PATH" GH_TOKEN=test-token \
  DAG_RUN_WORK_DIR="$EMPTY_WORK" DAG_RUN_ARTIFACTS_DIR="$EMPTY_ARTIFACTS" \
  DAG_RUN_STEP_STDOUT_FILE="$EMPTY_WORK/report_empty.out" RESULTS_JSON='{}' DRY_RUN=true \
  bash "$ROOT/k8s/apps/dagu/scripts/renovate_triage_publish.sh" >"$TMP/empty-publisher.out"
jq -e '(.published | length) == 0 and (.errors | length) == 0 and (.repositories | length) == 3' \
  "$EMPTY_ARTIFACTS/published.json" >/dev/null

printf '%s\n' 'multi-repository triage regression tests passed'
