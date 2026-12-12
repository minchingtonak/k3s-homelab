#!/usr/bin/env bash
# Collect open Renovate PRs as small Dagu metadata objects.
set -euo pipefail

REPO="${RENOVATE_TRIAGE_REPO:-minchingtonak/k3s-homelab}"
API="https://api.github.com/repos/${REPO}"
TARGET_PR="${TARGET_PR:-}"
[[ "$TARGET_PR" != 0 ]] || TARGET_PR=""
FORCE="${FORCE:-false}"
MAX_PRS="${MAX_PRS:-40}"
WORK="${DAG_RUN_WORK_DIR:-$PWD}"
ARTIFACTS="${DAG_RUN_ARTIFACTS_DIR:-${WORK}/artifacts}"

mkdir -p "$WORK" "$ARTIFACTS"

fail() {
  printf 'renovate-triage collect: %s\n' "$*" >&2
  exit 1
}

[[ -n "${GH_TOKEN:-}" && "$GH_TOKEN" != FIXME* ]] || fail 'GH_TOKEN is missing or still a placeholder'
[[ "$MAX_PRS" =~ ^[0-9]+$ ]] || fail 'MAX_PRS must be an integer'
((MAX_PRS >= 1 && MAX_PRS <= 40)) || fail 'MAX_PRS must be between 1 and 40'
if [[ -n "$TARGET_PR" ]]; then
  [[ "$TARGET_PR" =~ ^[0-9]+$ ]] || fail 'TARGET_PR must be a PR number'
fi

api() {
  local path="$1"
  curl --fail --silent --show-error --retry 3 --retry-all-errors \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    "https://api.github.com${path}"
}

actor="$(api /user | jq -er '.login')" || fail 'could not identify the GitHub token owner'
api "/repos/${REPO}/pulls?state=open&sort=created&direction=asc&per_page=100" >"$WORK/open.json"
jq -e 'type == "array"' "$WORK/open.json" >/dev/null || fail 'open PR response was not an array'

: >"$WORK/queue.ndjson"
: >"$WORK/cached.ndjson"
: >"$WORK/deferred.ndjson"
matched_target=false

while IFS= read -r pr; do
  number="$(jq -r '.number' <<<"$pr")"
  if [[ -n "$TARGET_PR" && "$number" != "$TARGET_PR" ]]; then
    continue
  fi
  matched_target=true

  api "/repos/${REPO}/pulls/${number}/files?per_page=100" >"$WORK/files-${number}.json"
  api "/repos/${REPO}/issues/${number}/comments?per_page=100" >"$WORK/comments-${number}.json"

  # Only a marker from this GitHub identity at the same head skips triage.
  marker="$(jq -c --arg actor "$actor" '
    def valid:
      .schema_version == 1 and (.pr | type == "number") and
      (.head_sha | type == "string" and test("^[0-9a-f]{40}$")) and
      (.verdict == "merge-now" or .verdict == "read-first" or .verdict == "hold");
    [.[] | select(.user.login == $actor) | .body
      | capture("^<!-- renovate-triage:(?<data>[A-Za-z0-9+/=]+) -->")?
      | .data | @base64d | fromjson? | select(valid)] | last // empty
  ' "$WORK/comments-${number}.json")"

  floor="$(jq -r --argjson pr "$pr" '
    ($pr.labels | map(.name)) as $labels
    | [.[] .filename] as $files
    | if (($labels | index("do-not-merge")) != null or ($labels | index("hold")) != null) then "hold"
      elif ($labels | index("type/major")) != null then "read-first"
      elif ($pr.title | startswith("chore(deps): update stateful:")) then "read-first"
      elif any($files[];
        startswith("k8s/infrastructure/") or startswith("k8s/clusters/") or
        startswith("ansible/") or startswith("k8s/apps/dagu/") or
        startswith("k8s/apps/apprise/")) then "read-first"
      elif ($files | length) == 100 then "read-first"
      elif all($files[];
        startswith("k8s/apps/") or startswith("docker/") or
        startswith(".github/") or startswith(".renovate/") or
        startswith(".githooks/") or startswith("scripts/checks/") or
        startswith("docs/") or
        . == "renovate.json5" or . == "aqua.yaml" or . == "Makefile" or
        . == "dprint.json" or . == "scripts/lint-k8s.py" or
        . == "AGENTS.md" or . == "CLAUDE.md" or . == "README.md") then "merge-now"
      else "read-first" end
  ' "$WORK/files-${number}.json")" || fail "could not classify paths for PR #${number}"

  item="$(jq -cn --argjson pr "$pr" --arg floor "$floor" '{
    number: $pr.number,
    head_sha: $pr.head.sha,
    title: $pr.title,
    url: $pr.html_url,
    created_at: $pr.created_at,
    floor: $floor,
    security: (($pr.labels | map(.name) | index("security")) != null)
  }')"

  if [[ "$FORCE" != "true" && -n "$marker" ]]; then
    cached_sha="$(jq -r '.head_sha' <<<"$marker")"
    cached_number="$(jq -r '.pr' <<<"$marker")"
    if [[ "$cached_sha" == "$(jq -r '.head.sha' <<<"$pr")" && "$cached_number" == "$number" ]]; then
      jq -cn --argjson item "$item" --argjson marker "$marker" \
        '{item: $item, verdict: $marker.verdict}' >>"$WORK/cached.ndjson"
      continue
    fi
  fi

  printf '%s\n' "$item" >>"$WORK/queue.ndjson"
done < <(jq -c '.[] | select(.user.login == "renovate[bot]" and (.draft | not))' "$WORK/open.json")

if [[ -n "$TARGET_PR" && "$matched_target" != true ]]; then
  fail "open, non-draft Renovate PR #${TARGET_PR} was not found"
fi

jq -s 'sort_by([(if .security then 0 else 1 end), .created_at, .number])' \
  "$WORK/queue.ndjson" >"$WORK/queue-all.json"
jq -c ".[:${MAX_PRS}]" "$WORK/queue-all.json" >"$WORK/items.json"
jq -c ".[${MAX_PRS}:]" "$WORK/queue-all.json" >"$WORK/deferred.json"
cp "$WORK/items.json" "$WORK/triage-items.json"

jq -n \
  --slurpfile open "$WORK/open.json" \
  --slurpfile items "$WORK/items.json" \
  --slurpfile cached "$WORK/cached.ndjson" \
  --slurpfile deferred "$WORK/deferred.json" \
  --arg repo "$REPO" \
  '{
    generated_at: (now | todate),
    repo: $repo,
    open_renovate_prs: ($open[0] | map(select(.user.login == "renovate[bot]" and (.draft | not))) | length),
    queued: $items[0],
    cached: $cached,
    deferred: $deferred[0]
  }' >"$ARTIFACTS/collection.json"

{
  printf 'items<<ITEMS\n'
  cat "$WORK/items.json"
  printf '\nITEMS\n'
  jq -r '"count=\(length)"' "$WORK/items.json"
  jq -r '"total=\([.[] | select(.user.login == "renovate[bot]" and (.draft | not))] | length)"' "$WORK/open.json"
  printf 'cached=%s\n' "$(wc -l <"$WORK/cached.ndjson")"
  jq -r '"deferred=\(length)"' "$WORK/deferred.json"
} >>"$DAGU_OUTPUT_FILE"

jq -r '"queued=\(length)"' "$WORK/items.json"
