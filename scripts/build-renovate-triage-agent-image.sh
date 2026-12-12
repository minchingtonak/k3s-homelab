#!/usr/bin/env bash
# Build the triage agent image. PUSH=1 also pushes it and prints its digest.
set -euo pipefail

REGISTRY="forgejo.item.fyi"
OWNER="akmin"
IMAGE_NAME="renovate-triage-agent"
TAG="${IMAGE_TAG:-$(date -u +%Y%m%d-%H%M%S)}"
IMAGE="${REGISTRY}/${OWNER}/${IMAGE_NAME}:${TAG}"
PUSH="${PUSH:-0}"
METADATA_FILE="${METADATA_FILE:-$(mktemp)}"
CONTEXT="scripts/renovate-triage-runtime"
DOCKERFILE="docker/renovate-triage-agent/Dockerfile"

KUBECTL_VERSION="$(sed -n 's#.*kubernetes/kubernetes/kubectl@\(v[^ #]*\).*#\1#p' aqua.yaml)"
[[ "$KUBECTL_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  printf 'could not read kubectl version from aqua.yaml\n' >&2
  exit 1
}

args=(
  buildx build
  --file "$DOCKERFILE"
  --build-arg "KUBECTL_VERSION=${KUBECTL_VERSION}"
  --tag "$IMAGE"
  --metadata-file "$METADATA_FILE"
)

if [[ "$PUSH" == "1" ]]; then
  # CI supplies these explicitly; locally Docker's existing login is enough.
  if [[ -n "${FORGEJO_REGISTRY_TOKEN:-}" ]]; then
    : "${FORGEJO_REGISTRY_USER:?registry username required with a token}"
    printf '%s' "$FORGEJO_REGISTRY_TOKEN" | docker login "$REGISTRY" \
      --username "$FORGEJO_REGISTRY_USER" --password-stdin
  fi
  args+=(--push)
else
  args+=(--load)
fi

args+=("$CONTEXT")
docker "${args[@]}"

if [[ "$PUSH" == "1" ]]; then
  digest="$(jq -er '."containerimage.digest"' "$METADATA_FILE")"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    printf 'invalid image digest in %s\n' "$METADATA_FILE" >&2
    exit 1
  }
  image_ref="${IMAGE}@${digest}"
  if [[ -n "${GITHUB_ENV:-}" ]]; then
    printf 'TRIAGE_IMAGE_REF=%s\n' "$image_ref" >>"$GITHUB_ENV"
  fi
  printf '%s\n' "$image_ref"
else
  printf 'built %s locally (not pushed)\n' "$IMAGE"
fi
