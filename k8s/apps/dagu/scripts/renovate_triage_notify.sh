#!/usr/bin/env bash
# Send the run summary through the dedicated Renovate triage Pushover application.
set -euo pipefail

STATUS="${1:-unknown}"
DRY_RUN="${DRY_RUN:-false}"
ARTIFACTS="${DAG_RUN_ARTIFACTS_DIR:-}"
[[ "$STATUS" == "succeeded" || "$STATUS" == "failed" ]] || {
  printf 'renovate-triage notify: invalid status %s\n' "$STATUS" >&2
  exit 2
}

if [[ "$DRY_RUN" == "true" ]]; then
  printf 'renovate-triage notify: dry run; notification suppressed\n'
  exit 0
fi
if [[ -z "$ARTIFACTS" || ! -f /dagu/dags/scripts/env.sh ]]; then
  printf 'renovate-triage notify: artifact directory or env.sh unavailable\n' >&2
  exit 1
fi

source /dagu/dags/scripts/env.sh
: "${SECRET_PUSHOVER_RENOVATE_TRIAGE_TOKEN:?missing Pushover app token}"
: "${SECRET_PUSHOVER_USER_TOKEN:?missing Pushover user token}"

if [[ -f "$ARTIFACTS/published.json" ]]; then
  message="$(jq -r '
    . as $report |
    "Open: \(.total) | Cached: \(.cached) | Classified: \(.published | length) | Deferred: \(.deferred) | Errors: \(.errors | length)",
    (($report.repositories // [])[] | . as $repo |
      "\($repo.repo): open \($repo.open_renovate_prs), classified \([$report.published[] | select(.repo == $repo.repo)] | length), cached \($repo.cached), deferred \($repo.deferred), errors \([$report.errors[] | select(.repo == $repo.repo)] | length)"
    )
  ' "$ARTIFACTS/published.json")"
elif [[ -n "$ARTIFACTS" && -f "$ARTIFACTS/summary.md" ]]; then
  message="$(cat "$ARTIFACTS/summary.md")"
else
  message="Dagu DAG ${DAG_NAME:-renovate-triage}, run ${DAG_RUN_ID:-unknown}: ${STATUS}. See the run log."
fi
# Pushover's message limit is 1024 characters.
message="${message:0:1000}"
payload="$(jq -n \
  --arg token "$SECRET_PUSHOVER_RENOVATE_TRIAGE_TOKEN" \
  --arg user "$SECRET_PUSHOVER_USER_TOKEN" \
  --arg title "Renovate triage: ${STATUS}" \
  --arg message "$message" \
  '{token: $token, user: $user, title: $title, message: $message}')"

curl --fail --silent --show-error --retry 2 --retry-all-errors \
  -H 'Content-Type: application/json' --data-binary "$payload" \
  https://api.pushover.net/1/messages.json >/dev/null
printf 'renovate-triage notify: %s notification delivered\n' "$STATUS"
