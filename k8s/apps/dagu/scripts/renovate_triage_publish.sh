#!/usr/bin/env bash
# Publish validated, repository-scoped, SHA-bound verdicts as advisory labels and comments.
set -euo pipefail

WORK="${DAG_RUN_WORK_DIR:-$PWD}"
ARTIFACTS="${DAG_RUN_ARTIFACTS_DIR:-${WORK}/artifacts}"
ITEMS_FILE="${WORK}/triage-items.json"
COLLECTION_FILE="$ARTIFACTS/collection.json"
RESULTS_FILE="${RESULTS_FILE:-}"
RESULTS_JSON="${RESULTS_JSON:-}"
if [[ -z "$RESULTS_FILE" && -n "${DAG_RUN_STEP_STDOUT_FILE:-}" ]]; then
  RESULTS_FILE="$(find "$(dirname "$DAG_RUN_STEP_STDOUT_FILE")" -maxdepth 1 -name 'fanout.*.out' -size +0c -print -quit)"
fi
[[ -n "$RESULTS_JSON" ]] || RESULTS_JSON='{}'
DRY_RUN="${DRY_RUN:-false}"
mkdir -p "$ARTIFACTS"

fail() {
  printf 'renovate-triage publish: %s\n' "$*" >&2
  exit 1
}

[[ -n "${GH_TOKEN:-}" && "$GH_TOKEN" != FIXME* ]] || fail 'GH_TOKEN is missing or still a placeholder'
[[ -f "$ITEMS_FILE" ]] || fail "missing collector output ${ITEMS_FILE}"
[[ -f "$COLLECTION_FILE" ]] || fail "missing collection artifact ${COLLECTION_FILE}"
jq -e 'type == "array"' "$ITEMS_FILE" >/dev/null || fail 'collector items were not an array'
jq -e '
  type == "object" and
  (.repositories | type == "array") and
  (.open_renovate_prs | type == "number") and
  (.cached | type == "array") and
  (.deferred | type == "array")
' "$COLLECTION_FILE" >/dev/null || fail 'collection artifact is invalid'
jq -e --slurpfile collection "$COLLECTION_FILE" '
  all(.[];
    . as $item |
    ($item.repo | type == "string") and
    ($item.number | type == "number") and
    ($item.head_sha | type == "string") and
    ($item.policy_version | type == "number" and floor == . and . >= 1) and
    any($collection[0].repositories[]; .repo == $item.repo)
  )
' "$ITEMS_FILE" >/dev/null || fail 'collector items contain an invalid repository'
if [[ -n "$RESULTS_FILE" && -s "$RESULTS_FILE" ]]; then
  cp "$RESULTS_FILE" "$WORK/results.json"
else
  printf '%s' "$RESULTS_JSON" >"$WORK/results.json"
fi
jq -e 'type == "object"' "$WORK/results.json" >/dev/null || fail 'fanout result was not an object'

api() {
  local method="$1" path="$2" payload="${3:-}"
  local args=(--fail --silent --show-error
    -X "$method" -H "Authorization: Bearer ${GH_TOKEN}"
    -H 'Accept: application/vnd.github+json'
    -H 'X-GitHub-Api-Version: 2022-11-28')
  if [[ "$method" == "GET" ]]; then
    args+=(--retry 3 --retry-all-errors)
  fi
  if [[ -n "$payload" ]]; then
    args+=(-H 'Content-Type: application/json' --data-binary "$payload")
  fi
  curl "${args[@]}" "https://api.github.com${path}"
}

: >"$WORK/published.ndjson"
: >"$WORK/errors.ndjson"
publish_failures=0

while IFS= read -r result; do
  index="$(jq -r '.index' <<<"$result")"
  jq -c '.verdict' <<<"$result" >"$WORK/verdict-current.json"
  item="$(jq -c ".[$index] // empty" "$ITEMS_FILE")"
  if [[ -z "$item" ]]; then
    jq -cn --argjson index "$index" '{pr: $index, error: "fanout result was not requested by the collector"}' >>"$WORK/errors.ndjson"
    continue
  fi
  repo="$(jq -r '.repo' <<<"$item")"
  repo_slug="${repo//\//-}"
  number="$(jq -r '.number' <<<"$item")"

  if ! jq -e '
    def base_keys: ["evidence", "head_sha", "pr", "reason", "schema_version", "verdict"];
    def unblock_kind_ok:
      . == "repo-change" or . == "upstream" or . == "live-state" or
      . == "decision" or . == "not-worth";
    (if .verdict == "hold" then
       (keys_unsorted | sort) == ((base_keys + ["unblock_detail", "unblock_kind"]) | sort) and
       (.unblock_kind | type) == "string" and
       (.unblock_kind | unblock_kind_ok) and
       (.unblock_detail | type) == "string" and
       (.unblock_detail | length) > 0 and
       (.unblock_detail | length) <= 400
     else
       (keys_unsorted | sort) == (base_keys | sort)
     end) and
    .schema_version == 2 and (.pr | type == "number" and . > 0 and floor == .) and
    (.head_sha | type == "string" and test("^[0-9a-f]{40}$")) and
    (.verdict == "merge-now" or .verdict == "read-first" or .verdict == "hold") and
    (.reason | type == "string" and length > 0 and length <= 400) and
    (.evidence | type == "array" and length >= 1 and length <= 4 and
      all(.[]; type == "string" and length > 0 and length <= 300))
  ' "$WORK/verdict-current.json" >/dev/null; then
    jq -cn --arg repo "$repo" --argjson number "$number" --argjson verdict "$(cat "$WORK/verdict-current.json")" \
      '{repo: $repo, pr: $number, error: "invalid verdict schema", verdict: $verdict}' >>"$WORK/errors.ndjson"
    continue
  fi

  verdict_number="$(jq -r '.pr' "$WORK/verdict-current.json")"
  expected_sha="$(jq -r '.head_sha' "$WORK/verdict-current.json")"
  collected_sha="$(jq -r '.head_sha' <<<"$item")"
  if [[ "$verdict_number" != "$number" || "$collected_sha" != "$expected_sha" ]]; then
    jq -cn --arg repo "$repo" --argjson number "$number" \
      '{repo: $repo, pr: $number, error: "verdict does not match the requested repository/PR/head"}' >>"$WORK/errors.ndjson"
    continue
  fi

  # The model can escalate the floor, never lower it.
  jq --argjson item "$item" '
    def rank: if . == "merge-now" then 0 elif . == "read-first" then 1 else 2 end;
    if (.verdict | rank) >= ($item.floor | rank) then .
    else
      .verdict = $item.floor
      | if .verdict == "hold" and (has("unblock_kind") | not) then
          .unblock_kind = "decision"
          | .unblock_detail = "Operator hold/do-not-merge label is set; confirm the blocker or remove the label."
        else . end
    end
  ' "$WORK/verdict-current.json" >"$WORK/verdict-effective.json"
  effective="$(jq -r '.verdict' "$WORK/verdict-effective.json")"
  unblock_kind="$(jq -r '.unblock_kind // empty' "$WORK/verdict-effective.json")"

  if ! api GET "/repos/${repo}/pulls/${number}" >"$WORK/live-pr-${repo_slug}-${number}.json"; then
    jq -cn --arg repo "$repo" --argjson number "$number" \
      '{repo: $repo, pr: $number, error: "could not re-read live PR head"}' >>"$WORK/errors.ndjson"
    ((publish_failures += 1))
    continue
  fi
  live_sha="$(jq -r '.head.sha // empty' "$WORK/live-pr-${repo_slug}-${number}.json")"
  live_repo="$(jq -r '.base.repo.full_name // empty' "$WORK/live-pr-${repo_slug}-${number}.json")"
  if [[ "$live_repo" != "$repo" ]]; then
    fail "live PR repository mismatch for ${repo}#${number}"
  fi
  if [[ "$live_sha" != "$expected_sha" ]]; then
    jq -cn --arg repo "$repo" --argjson number "$number" --arg live "$live_sha" \
      '{repo: $repo, pr: $number, error: "stale verdict; live head is \($live)"}' >>"$WORK/errors.ndjson"
    continue
  fi

  policy_version="$(jq -er '.policy_version' <<<"$item")"
  evaluated_at="$(date +%s)"
  marker_payload="$(jq -c --argjson policy_version "$policy_version" --argjson evaluated_at "$evaluated_at" '
    {schema_version, pr, head_sha, verdict, policy_version: $policy_version, evaluated_at: $evaluated_at}
    + (if .verdict == "hold" then {unblock_kind, unblock_detail} else {} end)
  ' "$WORK/verdict-effective.json" | base64 -w0)"
  jq -r --arg marker "$marker_payload" '
    def clean: gsub("@"; "@\u200b");
    "<!-- renovate-triage:\($marker) -->\n" +
    "**Renovate triage: \(.verdict)** — \(.reason | clean)\n\n" +
    (.evidence | map("- \(clean)") | join("\n")) +
    (if .verdict == "hold" then
       "\n\n**Unblock (\(.unblock_kind)):** \(.unblock_detail | clean)"
     else "" end) +
    "\n\n<sub>Head `\(.head_sha)`.</sub>"
  ' "$WORK/verdict-effective.json" >"$WORK/comment-${repo_slug}-${number}.md"

  if [[ "$DRY_RUN" == "true" ]]; then
    jq -cn --arg repo "$repo" --argjson number "$number" --arg verdict "$effective" --arg unblock_kind "$unblock_kind" \
      '{repo: $repo, pr: $number, verdict: $verdict, dry_run: true} + (if $unblock_kind != "" then {unblock_kind: $unblock_kind} else {} end)' >>"$WORK/published.ndjson"
    continue
  fi

  # Preserve every non-triage label and replace this job's verdict atomically.
  labels="$(jq -c '[.labels[].name | select(startswith("triage/") | not)]' "$WORK/live-pr-${repo_slug}-${number}.json")"
  if ! api PUT "/repos/${repo}/issues/${number}/labels" "$(jq -cn --argjson labels "$labels" --arg verdict "$effective" '{labels: ($labels + ["triage/\($verdict)"] | unique)}')" >/dev/null; then
    jq -cn --arg repo "$repo" --argjson number "$number" \
      '{repo: $repo, pr: $number, error: "label update failed"}' >>"$WORK/errors.ndjson"
    ((publish_failures += 1))
    continue
  fi
  if ! api POST "/repos/${repo}/issues/${number}/comments" "$(jq -n --rawfile body "$WORK/comment-${repo_slug}-${number}.md" '{body: $body}')" >/dev/null; then
    jq -cn --arg repo "$repo" --argjson number "$number" \
      '{repo: $repo, pr: $number, error: "comment creation failed"}' >>"$WORK/errors.ndjson"
    ((publish_failures += 1))
    continue
  fi
  jq -cn --arg repo "$repo" --argjson number "$number" --arg verdict "$effective" --arg unblock_kind "$unblock_kind" \
    '{repo: $repo, pr: $number, verdict: $verdict, dry_run: false} + (if $unblock_kind != "" then {unblock_kind: $unblock_kind} else {} end)' >>"$WORK/published.ndjson"
done < <(jq -c '
  .results // [] | to_entries[] |
  .key as $index |
  .value.outputValues.verdict // empty |
  if type == "string" then
    (split("\n") | map(select(startswith("RENOVATE_TRIAGE_VERDICT="))) | last // empty) |
    ltrimstr("RENOVATE_TRIAGE_VERDICT=") | fromjson
  else . end |
  {index: $index, verdict: .}
' "$WORK/results.json")

# A failed child gets triage/error but no cache marker, so it retries next cycle.
while IFS= read -r index; do
  item="$(jq -c ".[$index] // empty" "$ITEMS_FILE")"
  [[ -n "$item" ]] || continue
  repo="$(jq -r '.repo' <<<"$item")"
  repo_slug="${repo//\//-}"
  number="$(jq -r '.number' <<<"$item")"
  if [[ "$DRY_RUN" != "true" ]]; then
    if ! api GET "/repos/${repo}/pulls/${number}" >"$WORK/failed-pr-${repo_slug}-${number}.json"; then
      ((publish_failures += 1))
    elif [[ "$(jq -r '.head.sha' "$WORK/failed-pr-${repo_slug}-${number}.json")" != "$(jq -r '.head_sha' <<<"$item")" ]]; then
      : # A new head will be collected normally; do not label a stale result.
    else
      labels="$(jq -c '[.labels[].name | select(startswith("triage/") | not)]' "$WORK/failed-pr-${repo_slug}-${number}.json")"
      payload="$(jq -cn --argjson labels "$labels" '{labels: ($labels + ["triage/error"] | unique)}')"
      if ! api PUT "/repos/${repo}/issues/${number}/labels" "$payload" >/dev/null; then
        ((publish_failures += 1))
      fi
    fi
  fi
  jq -cn --arg repo "$repo" --argjson number "$number" \
    '{repo: $repo, pr: $number, error: "agent run failed; see its Dagu child log"}' >>"$WORK/errors.ndjson"
done < <(jq -c '.results // [] | to_entries[] | select(.value.status != "succeeded") | .key' "$WORK/results.json")

jq -n \
  --slurpfile collection "$COLLECTION_FILE" \
  --slurpfile published "$WORK/published.ndjson" \
  --slurpfile errors "$WORK/errors.ndjson" \
  --arg dry_run "$DRY_RUN" \
  '{
    total: $collection[0].open_renovate_prs,
    cached: ($collection[0].cached | length),
    deferred: ($collection[0].deferred | length),
    repositories: $collection[0].repositories,
    dry_run: ($dry_run == "true"),
    published: $published,
    errors: $errors
  }' >"$ARTIFACTS/published.json"

{
  printf '# Renovate triage — phase 1\n\n'
  printf -- '- Open Renovate PRs: %s\n- Cached at the same SHA: %s\n- Deferred by run cap: %s\n- Classified this run: %s\n- Errors: %s\n- Dry run: %s\n\n' \
    "$(jq -r '.total' "$ARTIFACTS/published.json")" \
    "$(jq -r '.cached' "$ARTIFACTS/published.json")" \
    "$(jq -r '.deferred' "$ARTIFACTS/published.json")" \
    "$(wc -l <"$WORK/published.ndjson")" \
    "$(wc -l <"$WORK/errors.ndjson")" \
    "$DRY_RUN"
  printf '## Repositories\n\n'
  jq -r '.repositories[] | "- `\(.repo)`: \(.open_renovate_prs) open, \(.cached) cached, \(.queued) queued, \(.deferred) deferred"' \
    "$COLLECTION_FILE"
  printf '\n## Classified\n\n'
  jq -sr '.[] | "- `\(.repo)` #\(.pr): **\(.verdict)**\(if .unblock_kind then " (unblock: \(.unblock_kind))" else "" end)\(if .dry_run then " (dry run)" else "" end)"' "$WORK/published.ndjson"
  printf '\n## Errors and stale results\n\n'
  jq -sr 'if length == 0 then "None." else .[] | "- \(if .repo then "`\(.repo)` " else "" end)#\(.pr // "?"): \(.error)" end' "$WORK/errors.ndjson"
  printf '\nNo pull request was merged.\n'
} >"$ARTIFACTS/summary.md"
cat "$ARTIFACTS/summary.md"

((publish_failures == 0)) || fail "${publish_failures} GitHub publication operation(s) failed"
