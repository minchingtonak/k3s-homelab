#!/usr/bin/env bash
# Authenticated GitHub REST request with bounded, rate-limit-aware retries.
set -uo pipefail

if (($# != 1)); then
  printf 'usage: github-api.sh <absolute API URL or /path>\n' >&2
  exit 2
fi
: "${GITHUB_READ_TOKEN:?GITHUB_READ_TOKEN is required}"

url="$1"
[[ "$url" == /* ]] && url="https://api.github.com${url}"
if [[ "$url" != https://api.github.com/* ]]; then
  printf 'github-api: only https://api.github.com URLs are allowed\n' >&2
  exit 2
fi

headers="$(mktemp)"
body="$(mktemp)"
trap 'rm -f "$headers" "$body"' EXIT

header_value() {
  awk -v name="$1" 'tolower($1) == tolower(name) ":" { gsub(/\r/, "", $2); print $2; exit }' "$headers"
}

max_attempts=6
http_code=000
for ((attempt = 1; attempt <= max_attempts; attempt++)); do
  : >"$headers"
  : >"$body"
  http_code="$(curl --silent --show-error \
    --dump-header "$headers" --output "$body" --write-out '%{http_code}' \
    -H "Authorization: Bearer ${GITHUB_READ_TOKEN}" \
    -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    "$url")"
  curl_status=$?

  if ((curl_status == 0)) && [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
    cat "$body"
    exit 0
  fi

  retry=false
  if ((curl_status != 0)) || [[ "$http_code" == 000 || "$http_code" =~ ^5 ]]; then
    retry=true
  elif [[ "$http_code" == 429 ]]; then
    retry=true
  elif [[ "$http_code" == 403 ]] && {
    [[ "$(header_value x-ratelimit-remaining)" == 0 ]] ||
      [[ -n "$(header_value retry-after)" ]] ||
      grep -qi 'rate limit' "$body"
  }; then
    retry=true
  fi

  if [[ "$retry" != true ]]; then
    cat "$body" >&2
    printf 'github-api: HTTP %s\n' "$http_code" >&2
    exit 1
  fi
  ((attempt < max_attempts)) || break

  retry_after="$(header_value retry-after)"
  remaining="$(header_value x-ratelimit-remaining)"
  reset="$(header_value x-ratelimit-reset)"
  if [[ "$retry_after" =~ ^[0-9]+$ ]]; then
    delay="$retry_after"
  elif [[ "$remaining" == 0 && "$reset" =~ ^[0-9]+$ ]]; then
    delay=$((reset - $(date +%s)))
    ((delay > 0)) || delay=1
  else
    delay=$(((1 << (attempt - 1)) + RANDOM % 3))
    ((delay <= 60)) || delay=60
  fi
  printf 'github-api: HTTP %s; retrying in %ss (attempt %s/%s)\n' \
    "$http_code" "$delay" "$attempt" "$max_attempts" >&2
  sleep "$delay"
done

cat "$body" >&2
printf 'github-api: request failed after %s attempts (HTTP %s)\n' "$max_attempts" "$http_code" >&2
exit 1
