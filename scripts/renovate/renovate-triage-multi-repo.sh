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
K3S_DIGEST_SHA=8888888888888888888888888888888888888888
K3S_OLD_CACHE_SHA=9999999999999999999999999999999999999999
K3S_EXPIRED_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
K3S_HOLD_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
HAC_SHA=2222222222222222222222222222222222222222
HAC_MAJOR_SHA=4444444444444444444444444444444444444444
HAC_DOCOCD_SHA=6666666666666666666666666666666666666666
HAC_DOZZLE_SHA=7777777777777777777777777777777777777777
HAC_DIGEST_SHA=cccccccccccccccccccccccccccccccccccccccc
HAC_TAG_SHA=dddddddddddddddddddddddddddddddddddddddd
HAC_DOCOCD_DIGEST_SHA=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
PAC_SHA=3333333333333333333333333333333333333333
PAC_DIGEST_SHA=ffffffffffffffffffffffffffffffffffffffff
NOW_EPOCH="$(date +%s)"
EXPIRED_EPOCH="$((NOW_EPOCH - 604801))"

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
  --arg cached_sha "$K3S_CACHED_SHA" --arg queued_sha "$K3S_QUEUED_SHA" \
  --arg digest_sha "$K3S_DIGEST_SHA" --arg old_cache_sha "$K3S_OLD_CACHE_SHA" \
  --arg expired_sha "$K3S_EXPIRED_SHA" --arg hold_sha "$K3S_HOLD_SHA" '[
    {number: 990, title: "cached k3s PR", html_url: "https://example.test/k3s/990", created_at: "2026-01-01T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $cached_sha}},
    {number: 991, title: "queued k3s PR", html_url: "https://example.test/k3s/991", created_at: "2026-01-02T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $queued_sha}},
    {number: 992, title: "chore(deps): update stateful: wallos docker digest to abcdef", html_url: "https://example.test/k3s/992", created_at: "2026-01-08T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [{name: "type/digest"}], head: {sha: $digest_sha}},
    {number: 994, title: "cached old-policy k3s PR", html_url: "https://example.test/k3s/994", created_at: "2026-01-09T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $old_cache_sha}},
    {number: 995, title: "cached expired k3s PR", html_url: "https://example.test/k3s/995", created_at: "2026-01-10T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $expired_sha}},
    {number: 996, title: "cached merge-now with hold label", html_url: "https://example.test/k3s/996", created_at: "2026-01-11T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [{name: "hold"}], head: {sha: $hold_sha}}
  ]' >"$FIXTURES/open-minchingtonak-k3s-homelab.json"
jq -n --arg sha "$HAC_SHA" --arg major_sha "$HAC_MAJOR_SHA" --arg dococd_sha "$HAC_DOCOCD_SHA" \
  --arg dozzle_sha "$HAC_DOZZLE_SHA" --arg digest_sha "$HAC_DIGEST_SHA" \
  --arg tag_sha "$HAC_TAG_SHA" --arg dococd_digest_sha "$HAC_DOCOCD_DIGEST_SHA" '[
  {number: 990, title: "same-numbered HaC PR", html_url: "https://example.test/hac/990", created_at: "2026-01-03T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $sha}},
  {number: 816, title: "major HaC PR", html_url: "https://example.test/hac/816", created_at: "2026-01-04T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [{name: "type/major"}], head: {sha: $major_sha}},
  {number: 104, title: "HaC doco-cd PR", html_url: "https://example.test/hac/104", created_at: "2026-01-06T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $dococd_sha}},
  {number: 798, title: "HaC routine stack PR", html_url: "https://example.test/hac/798", created_at: "2026-01-07T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $dozzle_sha}},
  {number: 825, title: "chore(deps): update ghcr.io/linuxserver/syncthing:2.2.0 docker digest to f482920", html_url: "https://example.test/hac/825", created_at: "2026-01-12T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [{name: "type/digest"}], head: {sha: $digest_sha}},
  {number: 826, title: "chore(deps): update ghcr.io/linuxserver/syncthing:2.2.1 docker digest to abcdef", html_url: "https://example.test/hac/826", created_at: "2026-01-13T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [{name: "type/digest"}], head: {sha: $tag_sha}},
  {number: 827, title: "chore(deps): update ghcr.io/linuxserver/doco-cd:1.2.3 docker digest to abcdef", html_url: "https://example.test/hac/827", created_at: "2026-01-14T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [{name: "type/digest"}], head: {sha: $dococd_digest_sha}}
]' >"$FIXTURES/open-minchingtonak-HaC.json"
jq -n --arg sha "$PAC_SHA" --arg digest_sha "$PAC_DIGEST_SHA" '[
  {number: 109, title: "PaC ingress PR", html_url: "https://example.test/pac/109", created_at: "2026-01-05T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [], head: {sha: $sha}},
  {number: 110, title: "PaC same-tag digest PR", html_url: "https://example.test/pac/110", created_at: "2026-01-15T00:00:00Z", draft: false, user: {login: "renovate[bot]"}, labels: [{name: "type/digest"}], head: {sha: $digest_sha}}
]' >"$FIXTURES/open-minchingtonak-PaC.json"

printf '[{"filename":"k8s/apps/wallos/deployment.yaml"}]\n' >"$FIXTURES/files-minchingtonak-k3s-homelab-990.json"
printf '[{"filename":"k8s/apps/wallos/deployment.yaml"}]\n' >"$FIXTURES/files-minchingtonak-k3s-homelab-991.json"
jq -n --arg patch '@@ -10,6 +10,6 @@
       containers:
         - name: wallos
-          image: ghcr.io/example/wallos:1.2.3@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
+          image: ghcr.io/example/wallos:1.2.3@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
           ports:' '[{filename: "k8s/apps/wallos/deployment.yaml", status: "modified", patch: $patch}]' \
  >"$FIXTURES/files-minchingtonak-k3s-homelab-992.json"
printf '[{"filename":"k8s/apps/wallos/deployment.yaml"}]\n' >"$FIXTURES/files-minchingtonak-k3s-homelab-994.json"
printf '[{"filename":"k8s/apps/wallos/deployment.yaml"}]\n' >"$FIXTURES/files-minchingtonak-k3s-homelab-995.json"
printf '[{"filename":"k8s/apps/wallos/deployment.yaml"}]\n' >"$FIXTURES/files-minchingtonak-k3s-homelab-996.json"
printf '[{"filename":"hosts/stacks/dozzle/compose.hbs.yaml"}]\n' >"$FIXTURES/files-minchingtonak-HaC-990.json"
printf '[{"filename":"hosts/stacks/pocket-id/compose.hbs.yaml"}]\n' >"$FIXTURES/files-minchingtonak-HaC-816.json"
printf '[{"filename":"stacks/doco-cd/compose.yaml"}]\n' >"$FIXTURES/files-minchingtonak-HaC-104.json"
printf '[{"filename":"stacks/dozzle/compose.yaml"}]\n' >"$FIXTURES/files-minchingtonak-HaC-798.json"
jq -n --arg patch '@@ -1,6 +1,6 @@
 services:
   syncthing:
-    image: ghcr.io/linuxserver/syncthing:2.2.0@sha256:5909827c8830dea5fd0b6c7fbed9139861bc9618516e12d7c8270a2c597fdb86
+    image: ghcr.io/linuxserver/syncthing:2.2.0@sha256:f48292008d25ac2322d009866166d26ef0fcd3ae9a469ddb6c3b19f9bedd51dc
     container_name: syncthing
     hostname: syncthing
     environment:' '[{filename: "stacks/syncthing/compose.yaml", status: "modified", patch: $patch}]' \
  >"$FIXTURES/files-minchingtonak-HaC-825.json"
jq -n --arg patch '@@ -1,4 +1,4 @@
 services:
   syncthing:
-    image: ghcr.io/linuxserver/syncthing:2.2.0@sha256:5909827c8830dea5fd0b6c7fbed9139861bc9618516e12d7c8270a2c597fdb86
+    image: ghcr.io/linuxserver/syncthing:2.2.1@sha256:f48292008d25ac2322d009866166d26ef0fcd3ae9a469ddb6c3b19f9bedd51dc
     container_name: syncthing' '[{filename: "stacks/syncthing/compose.yaml", status: "modified", patch: $patch}]' \
  >"$FIXTURES/files-minchingtonak-HaC-826.json"
jq -n --arg patch '@@ -1,4 +1,4 @@
 services:
   doco-cd:
-    image: ghcr.io/linuxserver/doco-cd:1.2.3@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
+    image: ghcr.io/linuxserver/doco-cd:1.2.3@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
     restart: unless-stopped' '[{filename: "stacks/doco-cd/compose.yaml", status: "modified", patch: $patch}]' \
  >"$FIXTURES/files-minchingtonak-HaC-827.json"
printf '[{"filename":"stacks/pangolin/compose.yaml"}]\n' >"$FIXTURES/files-minchingtonak-PaC-109.json"
jq -n --arg patch '@@ -1,4 +1,4 @@
 services:
   pangolin:
-    image: ghcr.io/fosrl/pangolin:1.2.3@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
+    image: ghcr.io/fosrl/pangolin:1.2.3@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
     restart: unless-stopped' '[{filename: "stacks/pangolin/compose.yaml", status: "modified", patch: $patch}]' \
  >"$FIXTURES/files-minchingtonak-PaC-110.json"

make_marker() {
  jq -cn --argjson pr "$1" --arg sha "$2" --arg verdict "$3" --argjson policy_version "$4" \
    --argjson evaluated_at "$5" '{
      schema_version: 2, pr: $pr, head_sha: $sha, verdict: $verdict,
      policy_version: $policy_version, evaluated_at: $evaluated_at
    }' | base64 -w0
}
write_marker_comment() {
  local path="$1" marker="$2"
  jq -n --arg marker "$marker" '[{user: {login: "triage-publisher"}, body: ("<!-- renovate-triage:" + $marker + " -->\ncached")}]' >"$path"
}
write_marker_comment "$FIXTURES/comments-minchingtonak-k3s-homelab-990.json" \
  "$(make_marker 990 "$K3S_CACHED_SHA" read-first 3 "$NOW_EPOCH")"
write_marker_comment "$FIXTURES/comments-minchingtonak-k3s-homelab-994.json" \
  "$(jq -cn --arg sha "$K3S_OLD_CACHE_SHA" '{schema_version: 2, pr: 994, head_sha: $sha, verdict: "read-first"}' | base64 -w0)"
write_marker_comment "$FIXTURES/comments-minchingtonak-k3s-homelab-995.json" \
  "$(make_marker 995 "$K3S_EXPIRED_SHA" read-first 3 "$EXPIRED_EPOCH")"
write_marker_comment "$FIXTURES/comments-minchingtonak-k3s-homelab-996.json" \
  "$(make_marker 996 "$K3S_HOLD_SHA" merge-now 3 "$NOW_EPOCH")"
for key in minchingtonak-k3s-homelab-991 minchingtonak-k3s-homelab-992 \
  minchingtonak-HaC-990 minchingtonak-HaC-816 minchingtonak-HaC-104 minchingtonak-HaC-798 \
  minchingtonak-HaC-825 minchingtonak-HaC-826 minchingtonak-HaC-827 \
  minchingtonak-PaC-109 minchingtonak-PaC-110; do
  printf '[]\n' >"$FIXTURES/comments-${key}.json"
done

PATH="$MOCK_BIN:$PATH" GH_TOKEN=test-token \
  RENOVATE_TRIAGE_REGISTRY="$ROOT/k8s/apps/dagu/renovate-triage-repositories.json" \
  DAG_RUN_WORK_DIR="$WORK" DAG_RUN_ARTIFACTS_DIR="$ARTIFACTS" DAGU_OUTPUT_FILE="$TMP/outputs" \
  FORCE=false MAX_PRS=40 TARGET_PR=0 \
  bash "$ROOT/k8s/apps/dagu/scripts/renovate_triage_collect.sh" >"$TMP/collector.out"

jq -e 'length == 14' "$WORK/triage-items.json" >/dev/null
jq -e '[.[] | select(.number == 990)] | length == 1 and .[0].repo == "minchingtonak/HaC"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/k3s-homelab" and .number == 991) | .floor == "merge-now"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/k3s-homelab" and .number == 992) | .floor == "merge-now"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '[.[] | select(.repo == "minchingtonak/k3s-homelab" and (.number == 994 or .number == 995 or .number == 996))] | length == 3' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/k3s-homelab" and .number == 996) | .floor == "hold"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/HaC" and .number == 990) | .floor == "merge-now" and .service_account == "renovate-triage-repo-only"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/HaC" and .number == 816) | .floor == "read-first"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/HaC" and .number == 104) | .floor == "read-first"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/HaC" and .number == 798) | .floor == "merge-now"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/HaC" and .number == 825) | .floor == "merge-now"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/HaC" and .number == 826) | .floor == "read-first"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/HaC" and .number == 827) | .floor == "read-first"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/PaC" and .number == 109) | .floor == "read-first" and .service_account == "renovate-triage-repo-only"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '.[] | select(.repo == "minchingtonak/PaC" and .number == 110) | .floor == "merge-now"' \
  "$WORK/triage-items.json" >/dev/null
jq -e '
  .open_renovate_prs == 15 and (.cached | length) == 1 and (.queued | length) == 14 and
  .cached[0].item.repo == "minchingtonak/k3s-homelab" and .cached[0].item.number == 990 and
  .cached[0].verdict == "read-first" and
  (.repositories[] | select(.repo == "minchingtonak/k3s-homelab") | .open_renovate_prs == 6 and .cached == 1 and .queued == 5) and
  (.repositories[] | select(.repo == "minchingtonak/HaC") | .open_renovate_prs == 7 and .cached == 0 and .queued == 7) and
  (.repositories[] | select(.repo == "minchingtonak/PaC") | .open_renovate_prs == 2 and .cached == 0 and .queued == 2)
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
    schema_version: 2,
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

jq -e '(.published | length) == 14 and (.errors | length) == 0 and .total == 15 and .cached == 1' \
  "$ARTIFACTS/published.json" >/dev/null
jq -e '.published[] | select(.repo == "minchingtonak/HaC" and .pr == 990) | .verdict == "merge-now"' \
  "$ARTIFACTS/published.json" >/dev/null
jq -e '.published[] | select(.repo == "minchingtonak/HaC" and .pr == 816) | .verdict == "read-first"' \
  "$ARTIFACTS/published.json" >/dev/null
jq -e '.published[] | select(.repo == "minchingtonak/HaC" and .pr == 825) | .verdict == "merge-now"' \
  "$ARTIFACTS/published.json" >/dev/null
jq -e '.published[] | select(.repo == "minchingtonak/HaC" and .pr == 826) | .verdict == "read-first"' \
  "$ARTIFACTS/published.json" >/dev/null
jq -e '.published[] | select(.repo == "minchingtonak/HaC" and .pr == 827) | .verdict == "read-first"' \
  "$ARTIFACTS/published.json" >/dev/null
jq -e '.published[] | select(.repo == "minchingtonak/k3s-homelab" and .pr == 992) | .verdict == "merge-now"' \
  "$ARTIFACTS/published.json" >/dev/null
jq -e '.published[] | select(.repo == "minchingtonak/k3s-homelab" and .pr == 996) | .verdict == "hold" and .unblock_kind == "decision"' \
  "$ARTIFACTS/published.json" >/dev/null
jq -e '.published[] | select(.repo == "minchingtonak/PaC" and .pr == 109) | .verdict == "read-first"' \
  "$ARTIFACTS/published.json" >/dev/null
jq -e '.published[] | select(.repo == "minchingtonak/PaC" and .pr == 110) | .verdict == "merge-now"' \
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
  (keys_unsorted | sort) == ["evaluated_at", "head_sha", "policy_version", "pr", "schema_version", "verdict"] and
  .schema_version == 2 and .pr == 990 and .policy_version == 3 and
  (.evaluated_at | type == "number" and . > 0)
' >/dev/null
marker_line="$(head -n 1 "$WORK/comment-minchingtonak-k3s-homelab-996.md")"
encoded="${marker_line#<!-- renovate-triage:}"
encoded="${encoded%% -->*}"
printf '%s' "$encoded" | base64 -d | jq -e '
  .verdict == "hold" and .unblock_kind == "decision" and
  (.unblock_detail | type == "string" and length > 0)
' >/dev/null
grep -F '**Unblock (decision):**' "$WORK/comment-minchingtonak-k3s-homelab-996.md" >/dev/null

# The bounded agent input retains repository identity but not its ServiceAccount.
jq -c '.[] | select(.repo == "minchingtonak/HaC" and .number == 990)' "$WORK/triage-items.json" >"$TMP/metadata.json"
node "$ROOT/scripts/renovate/renovate-triage-runtime/verdict.mjs" prepare \
  "$TMP/metadata.json" "$FIXTURES/live-minchingtonak-HaC-990.json" \
  "$FIXTURES/files-minchingtonak-HaC-990.json" "$TMP/agent-input.json"
jq -e '
  .repo == "minchingtonak/HaC" and .base == "main" and .profile == "hac" and
  .policy_version == 3 and (has("service_account") | not)
' "$TMP/agent-input.json" >/dev/null

# A model-supplied hold keeps its unblock classification in marker and comment.
HOLD_WORK="$TMP/hold-work"
HOLD_ARTIFACTS="$TMP/hold-artifacts"
mkdir -p "$HOLD_WORK" "$HOLD_ARTIFACTS"
jq -c '[.[] | select(.repo == "minchingtonak/k3s-homelab" and .number == 996)]' \
  "$WORK/triage-items.json" >"$HOLD_WORK/triage-items.json"
jq '{repositories: [.repositories[] | select(.repo == "minchingtonak/k3s-homelab")],
     open_renovate_prs: 1, queued: [], cached: [], deferred: []}' \
  "$ARTIFACTS/collection.json" >"$HOLD_ARTIFACTS/collection.json"
jq -cn --slurpfile items "$HOLD_WORK/triage-items.json" '{
  results: [{
    status: "succeeded",
    outputValues: {verdict: {
      schema_version: 2,
      pr: $items[0][0].number,
      head_sha: $items[0][0].head_sha,
      verdict: "hold",
      reason: "Upstream regression breaks this deployment.",
      evidence: ["Upstream issue #1 reports the regression."],
      unblock_kind: "repo-change",
      unblock_detail: "Set the compatibility flag in the app values before merging."
    }}
  }]
}' >"$TMP/hold-results.json"
PATH="$MOCK_BIN:$PATH" GH_TOKEN=test-token \
  DAG_RUN_WORK_DIR="$HOLD_WORK" DAG_RUN_ARTIFACTS_DIR="$HOLD_ARTIFACTS" \
  RESULTS_FILE="$TMP/hold-results.json" DRY_RUN=false \
  bash "$ROOT/k8s/apps/dagu/scripts/renovate_triage_publish.sh" >"$TMP/hold-publisher.out"
jq -e '.published | length == 1 and .[0].verdict == "hold" and .[0].unblock_kind == "repo-change"' \
  "$HOLD_ARTIFACTS/published.json" >/dev/null
marker_line="$(head -n 1 "$HOLD_WORK/comment-minchingtonak-k3s-homelab-996.md")"
encoded="${marker_line#<!-- renovate-triage:}"
encoded="${encoded%% -->*}"
printf '%s' "$encoded" | base64 -d | jq -e '
  .verdict == "hold" and .unblock_kind == "repo-change" and
  .unblock_detail == "Set the compatibility flag in the app values before merging." and
  .schema_version == 2 and .policy_version == 3
' >/dev/null
grep -F '**Unblock (repo-change):** Set the compatibility flag' \
  "$HOLD_WORK/comment-minchingtonak-k3s-homelab-996.md" >/dev/null

# verdict.mjs requires unblock fields on hold and rejects them on other verdicts.
jq -cn --slurpfile input "$TMP/agent-input.json" '
  {type: "agent_settled"},
  ({type: "message_end", message: {role: "assistant", content: [{
     type: "text",
     text: ({
       schema_version: 2, pr: $input[0].number, head_sha: $input[0].head_sha,
       verdict: "hold", reason: "Upstream regression.",
       evidence: ["Upstream issue #1 reports the regression."],
       unblock_kind: "upstream", unblock_detail: "Wait for the fixed upstream release."
     } | tojson)
  }]}})
' >"$TMP/hold-events.jsonl"
node "$ROOT/scripts/renovate/renovate-triage-runtime/verdict.mjs" extract \
  "$TMP/hold-events.jsonl" "$TMP/agent-input.json" "$TMP/hold-verdict.json"
jq -e '.schema_version == 2 and .verdict == "hold" and .unblock_kind == "upstream" and
  .unblock_detail == "Wait for the fixed upstream release."' "$TMP/hold-verdict.json" >/dev/null
for bad in extra missing; do
  if [[ "$bad" == extra ]]; then
    jq -cn --slurpfile input "$TMP/agent-input.json" '
      {type: "agent_settled"},
      ({type: "message_end", message: {role: "assistant", content: [{type: "text",
        text: ({schema_version: 2, pr: $input[0].number, head_sha: $input[0].head_sha,
          verdict: "read-first", reason: "Needs a closer look.", evidence: ["Mock evidence."],
          unblock_kind: "upstream", unblock_detail: "Wait."} | tojson)}]}})
    ' >"$TMP/bad-events.jsonl"
  else
    jq -cn --slurpfile input "$TMP/agent-input.json" '
      {type: "agent_settled"},
      ({type: "message_end", message: {role: "assistant", content: [{type: "text",
        text: ({schema_version: 2, pr: $input[0].number, head_sha: $input[0].head_sha,
          verdict: "hold", reason: "Upstream regression.", evidence: ["Mock evidence."]} | tojson)}]}})
    ' >"$TMP/bad-events.jsonl"
  fi
  if node "$ROOT/scripts/renovate/renovate-triage-runtime/verdict.mjs" extract \
    "$TMP/bad-events.jsonl" "$TMP/agent-input.json" "$TMP/bad-verdict.json" >/dev/null 2>&1; then
    printf 'verdict.mjs accepted an invalid %s hold/unblock shape\n' "$bad" >&2
    exit 1
  fi
done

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
