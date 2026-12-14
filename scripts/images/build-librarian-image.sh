#!/usr/bin/env bash
# Build the Librarian image. LIBRARIAN_IMAGE_PUSH=1 also pushes it and prints its digest.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

REGISTRY="${LIBRARIAN_IMAGE_REGISTRY:-forgejo.item.fyi}"
OWNER="${LIBRARIAN_IMAGE_OWNER:-akmin}"
TAG="${LIBRARIAN_IMAGE_TAG:-$(date -u +%Y%m%d-%H%M%S)}"
PUSH="${LIBRARIAN_IMAGE_PUSH:-1}"
METADATA_FILE="${METADATA_FILE:-$(mktemp)}"

# Keep the Dockerfile outside the context so only the tool tree reaches the daemon.
DOCKERFILE="docker/librarian/Dockerfile"
CONTEXT="librarian"
IMAGE="${REGISTRY}/${OWNER}/librarian:${TAG}"

args=(
  buildx build
  --file "$DOCKERFILE"
  --tag "$IMAGE"
  --metadata-file "$METADATA_FILE"
)

if [[ "$PUSH" == "1" ]]; then
  # CI supplies these explicitly; locally Docker's existing login is enough.
  if [[ -n "${REGISTRY_TOKEN:-}" ]]; then
    : "${REGISTRY_USER:?registry username required with a token}"
    printf '%s' "$REGISTRY_TOKEN" | docker login "$REGISTRY" \
      --username "$REGISTRY_USER" --password-stdin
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
    printf 'LIBRARIAN_IMAGE_REF=%s\n' "$image_ref" >>"$GITHUB_ENV"
  fi
  printf '%s\n' "$image_ref"
else
  printf 'built %s locally (not pushed)\n' "$IMAGE"
fi
