#!/usr/bin/env bash
# Publish validated, SHA-bound verdicts as advisory labels and comments.
set -euo pipefail

REPO="${RENOVATE_TRIAGE_REPO:-minchingtonak/k3s-homelab}"
WORK="${DAG_RUN_WORK_DIR:-$PWD}"
ARTIFACTS="${DAG_RUN_ARTIFACTS_DIR:-${WORK}/artifacts}"
ITEMS_FILE="${WORK}/triage-items.json"
RESULTS_FILE="${RESULTS_FILE:-}"
RESULTS_JSON="${RESULTS_JSON:-}"
if [[ -z "$RESULTS_FILE" && -n "${DAG_RUN_STEP_STDOUT_FILE:-}" ]]; then
  RESULTS_FILE="$(find "$(dirname "$DAG_RUN_STEP_STDOUT_FILE")" -maxdepth 1 -name 'fanout.*.out' -size +0c -print -quit)"
fi
[[ -n "$RESULTS_JSON" ]] || RESULTS_JSON='{}'
DRY_RUN="${DRY_RUN:-false}"
TOTAL="${TOTAL:-0}"
CACHED="${CACHED:-0}"
DEFERRED="${DEFERRED:-0}"
mkdir -p "$ARTIFACTS"

fail() {
  printf 'renovate-triage publish: %s\n' "$*" >&2
  exit 1
}

[[ -n "${GH_TOKEN:-}" && "$GH_TOKEN" != FIXME* ]] || fail 'GH_TOKEN is missing or still a placeholder'
[[ -f "$ITEMS_FILE" ]] || fail "missing collector output ${ITEMS_FILE}"
jq -e 'type == "array"' "$ITEMS_FILE" >/dev/null || fail 'collector items were not an array'
if [[ -n "$RESULTS_FILE" && -s "$RESULTS_FILE" ]]; then
  cp "$RESULTS_FILE" "$WORK/results.json"
else
  [[ -n "$RESULTS_JSON" ]] || RESULTS_JSON='{}'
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

while IFS= read -r verdict; do
    printf '%s\n' "$verdict" >"$WORK/verdict-current.json"
    if ! jq -e '
      (keys_unsorted | sort) == ["evidence", "head_sha", "pr", "reason", "schema_version", "verdict"] and
      .schema_version == 1 and (.pr | type == "number" and . > 0 and floor == .) and
      (.head_sha | type == "string" and test("^[0-9a-f]{40}$")) and
      (.verdict == "merge-now" or .verdict == "read-first" or .verdict == "hold") and
      (.reason | type == "string" and length > 0 and length <= 400) and
      (.evidence | type == "array" and length >= 1 and length <= 4 and
        all(.[]; type == "string" and length > 0 and length <= 300))
    ' "$WORK/verdict-current.json" >/dev/null; then
      jq -cn --argjson verdict "$verdict" '{error: "invalid verdict schema", verdict: $verdict}' >>"$WORK/errors.ndjson"
      continue
    fi

    number="$(jq -r '.pr' "$WORK/verdict-current.json")"
    item="$(jq -c --argjson number "$number" '.[] | select(.number == $number)' "$ITEMS_FILE")"
    if [[ -z "$item" ]]; then
      jq -cn --argjson number "$number" '{pr: $number, error: "verdict was not requested by the collector"}' >>"$WORK/errors.ndjson"
      continue
    fi

    # The model can escalate the floor, never lower it.
    effective="$(jq -r --argjson item "$item" '
      def rank: if . == "merge-now" then 0 elif . == "read-first" then 1 else 2 end;
      if (.verdict | rank) >= ($item.floor | rank) then .verdict else $item.floor end
    ' "$WORK/verdict-current.json")"
    jq --arg effective "$effective" '.verdict = $effective' "$WORK/verdict-current.json" >"$WORK/verdict-effective.json"

    if ! api GET "/repos/${REPO}/pulls/${number}" >"$WORK/live-pr-${number}.json"; then
      jq -cn --argjson number "$number" '{pr: $number, error: "could not re-read live PR head"}' >>"$WORK/errors.ndjson"
      ((publish_failures += 1))
      continue
    fi
    live_sha="$(jq -r '.head.sha // empty' "$WORK/live-pr-${number}.json")"
    expected_sha="$(jq -r '.head_sha' "$WORK/verdict-current.json")"
    collected_sha="$(jq -r '.head_sha' <<<"$item")"
    if [[ "$live_sha" != "$expected_sha" || "$collected_sha" != "$expected_sha" ]]; then
      jq -cn --argjson number "$number" --arg live "$live_sha" \
        '{pr: $number, error: "stale verdict; live head is \($live)"}' >>"$WORK/errors.ndjson"
      continue
    fi

    marker_payload="$(jq -c '{schema_version, pr, head_sha, verdict}' "$WORK/verdict-effective.json" | base64 -w0)"
    jq -r --arg marker "$marker_payload" '
      def clean: gsub("@"; "@\u200b");
      "<!-- renovate-triage:\($marker) -->\n" +
      "**Renovate triage: \(.verdict)** — \(.reason | clean)\n\n" +
      (.evidence | map("- \(clean)") | join("\n")) +
      "\n\n<sub>Head `\(.head_sha)`.</sub>"
    ' "$WORK/verdict-effective.json" >"$WORK/comment-${number}.md"

    if [[ "$DRY_RUN" == "true" ]]; then
      jq -cn --argjson number "$number" --arg verdict "$effective" \
        '{pr: $number, verdict: $verdict, dry_run: true}' >>"$WORK/published.ndjson"
      continue
    fi

    # Preserve every non-triage label and replace this job's verdict atomically.
    labels="$(jq -c '[.labels[].name | select(startswith("triage/") | not)]' "$WORK/live-pr-${number}.json")"
    if ! api PUT "/repos/${REPO}/issues/${number}/labels" "$(jq -cn --argjson labels "$labels" --arg verdict "$effective" '{labels: ($labels + ["triage/\($verdict)"] | unique)}')" >/dev/null; then
      jq -cn --argjson number "$number" '{pr: $number, error: "label update failed"}' >>"$WORK/errors.ndjson"
      ((publish_failures += 1))
      continue
    fi
    if ! api POST "/repos/${REPO}/issues/${number}/comments" "$(jq -n --rawfile body "$WORK/comment-${number}.md" '{body: $body}')" >/dev/null; then
      jq -cn --argjson number "$number" '{pr: $number, error: "comment creation failed"}' >>"$WORK/errors.ndjson"
      ((publish_failures += 1))
      continue
    fi
    jq -cn --argjson number "$number" --arg verdict "$effective" \
      '{pr: $number, verdict: $verdict, dry_run: false}' >>"$WORK/published.ndjson"
  done < <(jq -c '
    .results // [] | .[] | .outputValues.verdict // empty |
    if type == "string" then
      (split("\n") | map(select(startswith("RENOVATE_TRIAGE_VERDICT="))) | last // empty) |
      ltrimstr("RENOVATE_TRIAGE_VERDICT=") | fromjson
    else . end
  ' "$WORK/results.json")

# A failed child gets triage/error but no cache marker, so it retries next cycle.
while IFS= read -r index; do
  item="$(jq -c ".[$index] // empty" "$ITEMS_FILE")"
  [[ -n "$item" ]] || continue
  number="$(jq -r '.number' <<<"$item")"
  if [[ "$DRY_RUN" != "true" ]]; then
    if ! api GET "/repos/${REPO}/pulls/${number}" >"$WORK/failed-pr-${number}.json"; then
      ((publish_failures += 1))
    elif [[ "$(jq -r '.head.sha' "$WORK/failed-pr-${number}.json")" != "$(jq -r '.head_sha' <<<"$item")" ]]; then
      : # A new head will be collected normally; do not label a stale result.
    else
      labels="$(jq -c '[.labels[].name | select(startswith("triage/") | not)]' "$WORK/failed-pr-${number}.json")"
      payload="$(jq -cn --argjson labels "$labels" '{labels: ($labels + ["triage/error"] | unique)}')"
      if ! api PUT "/repos/${REPO}/issues/${number}/labels" "$payload" >/dev/null; then
        ((publish_failures += 1))
      fi
    fi
  fi
  jq -cn --argjson number "$number" '{pr: $number, error: "agent run failed; see its Dagu child log"}' >>"$WORK/errors.ndjson"
done < <(jq -c '.results // [] | to_entries[] | select(.value.status != "succeeded") | .key' "$WORK/results.json")

jq -n \
  --slurpfile published "$WORK/published.ndjson" \
  --slurpfile errors "$WORK/errors.ndjson" \
  --argjson total "$TOTAL" --argjson cached "$CACHED" --argjson deferred "$DEFERRED" \
  --arg dry_run "$DRY_RUN" \
  '{total: $total, cached: $cached, deferred: $deferred, dry_run: ($dry_run == "true"), published: $published, errors: $errors}' \
  >"$ARTIFACTS/published.json"

{
  printf '# Renovate triage — phase 1\n\n'
  printf -- '- Open Renovate PRs: %s\n- Cached at the same SHA: %s\n- Deferred by run cap: %s\n- Classified this run: %s\n- Errors: %s\n- Dry run: %s\n\n' \
    "$TOTAL" "$CACHED" "$DEFERRED" "$(wc -l <"$WORK/published.ndjson")" "$(wc -l <"$WORK/errors.ndjson")" "$DRY_RUN"
  printf '## Classified\n\n'
  jq -sr '.[] | "- #\(.pr): **\(.verdict)**\(if .dry_run then " (dry run)" else "" end)"' "$WORK/published.ndjson"
  printf '\n## Errors and stale results\n\n'
  jq -sr 'if length == 0 then "None." else .[] | "- #\(.pr // "?"): \(.error)" end' "$WORK/errors.ndjson"
  printf '\nNo pull request was merged.\n'
} >"$ARTIFACTS/summary.md"
cat "$ARTIFACTS/summary.md"

((publish_failures == 0)) || fail "${publish_failures} GitHub publication operation(s) failed"
