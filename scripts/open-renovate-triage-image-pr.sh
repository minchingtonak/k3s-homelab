#!/usr/bin/env bash
# Open a GitHub PR that pins the triage Job to the image just built by Forgejo.
set -euo pipefail

REPO="minchingtonak/k3s-homelab"
DAG="k8s/apps/dagu/dags/renovate-triage.yaml"
: "${TRIAGE_IMAGE_REF:?built image reference required}"
: "${DIGEST_PR_TOKEN:?GitHub PR token required}"
[[ "$TRIAGE_IMAGE_REF" =~ ^forgejo\.item\.fyi/akmin/renovate-triage-agent:[^@]+@sha256:[0-9a-f]{64}$ ]] || {
  printf 'invalid triage image reference: %s\n' "$TRIAGE_IMAGE_REF" >&2
  exit 1
}

digest="${TRIAGE_IMAGE_REF##*@sha256:}"
short="${digest:0:12}"
tagged_image="${TRIAGE_IMAGE_REF%%@*}"
image_tag="${tagged_image##*:}"
branch="renovate-triage-image/${short}"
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

existing="$(api GET "/repos/${REPO}/pulls?state=open&head=minchingtonak:${branch}" | jq -r '.[0].html_url // empty')"
if [[ -n "$existing" ]]; then
  printf 'digest PR already open: %s\n' "$existing"
  exit 0
fi

umask 077
printf 'https://x-access-token:%s@github.com\n' "$DIGEST_PR_TOKEN" >"$work/credentials"
git config --global credential.helper "store --file=$work/credentials"
git clone --quiet --depth 1 "https://github.com/${REPO}.git" "$work/repo"
cd "$work/repo"
git switch --quiet -c "$branch"

[[ "$(grep -c '^      image: ' "$DAG")" == "1" ]] || {
  printf 'expected exactly one triage image line in %s\n' "$DAG" >&2
  exit 1
}
sed -E "s#^      image: .*#      image: ${TRIAGE_IMAGE_REF}#" "$DAG" >"$work/dag.yaml"
mv "$work/dag.yaml" "$DAG"

if git diff --quiet; then
  printf 'main already references %s\n' "$TRIAGE_IMAGE_REF"
  exit 0
fi

git config user.name "homelab-image-builder"
git config user.email "image-builder@minch.cc"
git add "$DAG"
git commit --quiet -m "chore(deps): update renovate-triage-agent image to ${image_tag}"
git push --quiet origin "$branch"

title="chore(deps): update renovate-triage-agent image to ${image_tag}"
payload="$(jq -n --arg title "$title" --arg head "$branch" --arg image "$TRIAGE_IMAGE_REF" --arg build "$build_url" '{
  title: $title,
  head: $head,
  base: "main",
  body: "Pin the Renovate triage Job to the image built by Forgejo Actions.\n\nImage: `\($image)`\nBuild: \($build)"
}')"
api POST "/repos/${REPO}/pulls" "$payload" | jq -r '.html_url'
