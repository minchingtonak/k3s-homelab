#!/usr/bin/env bash
# Open a GitHub PR that pins one or more deployment images built by Forgejo.
# Usage: open-image-update-pr.sh <image-name> <branch-prefix> <manifest> <image-ref> [image-ref...]
set -euo pipefail

REPO="minchingtonak/k3s-homelab"
: "${DIGEST_PR_TOKEN:?GitHub PR token required}"

if (( $# < 4 )); then
  printf 'usage: %s <image-name> <branch-prefix> <manifest> <image-ref> [image-ref...]\n' "$0" >&2
  exit 1
fi

IMAGE_NAME="$1"
BRANCH_PREFIX="$2"
MANIFEST="$3"
shift 3
image_refs=("$@")

[[ "$BRANCH_PREFIX" =~ ^[a-z0-9][a-z0-9/_-]*[a-z0-9]$ ]] || {
  printf 'invalid image branch prefix: %s\n' "$BRANCH_PREFIX" >&2
  exit 1
}
[[ "$MANIFEST" != /* && "$MANIFEST" != *".."* ]] || {
  printf 'manifest must be a relative repository path: %s\n' "$MANIFEST" >&2
  exit 1
}

image_pattern='^forgejo\.item\.fyi/akmin/([a-z0-9][a-z0-9._/-]*):([A-Za-z0-9_][A-Za-z0-9_.-]*)@sha256:([0-9a-f]{64})$'
declare -A seen_repositories=()
for image_ref in "${image_refs[@]}"; do
  [[ "$image_ref" =~ $image_pattern ]] || {
    printf 'invalid image reference: %s\n' "$image_ref" >&2
    exit 1
  }
  repository="${BASH_REMATCH[1]}"
  [[ -z "${seen_repositories[$repository]:-}" ]] || {
    printf 'multiple image references supplied for %s\n' "$repository" >&2
    exit 1
  }
  seen_repositories["$repository"]=1
done

tagged_image="${image_refs[0]%%@*}"
image_tag="${tagged_image##*:}"
digest="${image_refs[0]##*@sha256:}"
short="${digest:0:12}"
branch="${BRANCH_PREFIX}/${short}"
build_url="$(curl --fail --silent --show-error \
  "${GITHUB_SERVER_URL:-https://forgejo.item.fyi}/api/v1/repos/${GITHUB_REPOSITORY:-akmin/k3s-homelab}/actions/runs/${GITHUB_RUN_ID:?Forgejo run ID required}/jobs" \
  | jq -er '.[0].html_url')"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

api() {
  local method="$1" path="$2" payload="${3:-}"
  local args=(--fail --silent --show-error -X "$method"
    -H "Authorization: Bearer ${DIGEST_PR_TOKEN}"
    -H 'Accept: application/vnd.github+json'
    -H 'X-GitHub-Api-Version: 2022-11-28')
  if [[ -n "$payload" ]]; then
    args+=(-H 'Content-Type: application/json' --data-binary "$payload")
  fi
  curl "${args[@]}" "https://api.github.com${path}"
}

supersede_other_prs() {
  local current_number="$1" current_url="$2"
  local page=1 batch count payload number url
  while :; do
    batch="$(api GET "/repos/${REPO}/pulls?state=open&per_page=100&page=${page}")"
    count="$(jq 'length' <<<"$batch")"
    while IFS=$'\t' read -r number url; do
      [[ -n "$number" ]] || continue
      payload="$(jq -n --arg body "This PR was superseded by ${current_url}." '{body: $body}')"
      api POST "/repos/${REPO}/issues/${number}/comments" "$payload" >/dev/null
      api PATCH "/repos/${REPO}/pulls/${number}" '{"state":"closed"}' >/dev/null
      printf 'closed superseded PR: %s\n' "$url"
    done < <(jq -r --arg prefix "${BRANCH_PREFIX}/" --argjson current "$current_number" --arg repo "$REPO" \
      '.[] | select((.head.repo.full_name // "") == $repo) | select(.head.ref | startswith($prefix)) | select(.number != $current) | [.number, .html_url] | @tsv' <<<"$batch")
    if (( count < 100 )); then
      break
    fi
    page=$((page + 1))
  done
}

existing="$(api GET "/repos/${REPO}/pulls?state=open&head=${REPO%/*}:${branch}")"
existing_url="$(jq -r '.[0].html_url // empty' <<<"$existing")"
if [[ -n "$existing_url" ]]; then
  existing_number="$(jq -er '.[0].number' <<<"$existing")"
  printf 'digest PR already open: %s\n' "$existing_url"
  supersede_other_prs "$existing_number" "$existing_url"
  exit 0
fi

umask 077
printf 'https://x-access-token:%s@github.com\n' "$DIGEST_PR_TOKEN" >"$work/credentials"
git config --global credential.helper "store --file=$work/credentials"
git clone --quiet --depth 1 "https://github.com/${REPO}.git" "$work/repo"
cd "$work/repo"
git switch --quiet -c "$branch"

[[ -f "$MANIFEST" ]] || {
  printf 'manifest not found: %s\n' "$MANIFEST" >&2
  exit 1
}
for image_ref in "${image_refs[@]}"; do
  [[ "$image_ref" =~ $image_pattern ]]
  repository="${BASH_REMATCH[1]}"
  tagged_image="${image_ref%%@*}"
  image_repository="${tagged_image%:*}"
  mapfile -t matches < <(grep -n -F "image: ${image_repository}:" "$MANIFEST")
  (( ${#matches[@]} == 1 )) || {
    printf 'expected exactly one image line for %s in %s, found %s\n' \
      "$image_repository" "$MANIFEST" "${#matches[@]}" >&2
    exit 1
  }
  line_number="${matches[0]%%:*}"
  sed -E -i "${line_number}s#^([[:space:]]*image:[[:space:]]*).*#\1${image_ref}#" "$MANIFEST"
done

if git diff --quiet -- "$MANIFEST"; then
  printf 'main already references the supplied image(s)\n'
  exit 0
fi

git config user.name "homelab-image-builder"
git config user.email "image-builder@minch.cc"
git add -- "$MANIFEST"
git commit --quiet -m "chore(deps): update ${IMAGE_NAME} to ${image_tag}"
git push --quiet origin "$branch"

title="chore(deps): update ${IMAGE_NAME} to ${image_tag}"
images_json="$(printf '%s\n' "${image_refs[@]}" | jq -Rn '[inputs]')"
payload="$(jq -n --arg title "$title" --arg head "$branch" --arg name "$IMAGE_NAME" \
  --argjson images "$images_json" --arg build "$build_url" '{
  title: $title,
  head: $head,
  base: "main",
  body: "Pin the \($name) built by Forgejo Actions.\n\n" +
    ($images | map("Image: `" + . + "`") | join("\n")) +
    "\nBuild: \($build)"
}')"
created="$(api POST "/repos/${REPO}/pulls" "$payload")"
new_pr_number="$(jq -er '.number' <<<"$created")"
new_pr_url="$(jq -er '.html_url' <<<"$created")"
supersede_other_prs "$new_pr_number" "$new_pr_url"
printf '%s\n' "$new_pr_url"
