#!/usr/bin/env bash
#
# Build the AzerothCore worldserver and db-import images with server-side
# modules compiled in, and optionally push them to the Forgejo registry.
#
# Run on the workstation or the Forgejo runner, not a cluster node: a full
# AzerothCore compile wants ~16 cores and several GB of RAM.
#
# Both targets are built from the same locked source SHAs before either is
# pushed. The deployment PR is opened only after both pushes and digest checks
# succeed, so Flux can never receive half of a source-compatible pair.

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

REGISTRY="${WOW_IMAGE_REGISTRY:-forgejo.item.fyi}"
OWNER="${WOW_IMAGE_OWNER:-akmin}"

# Dated rather than semantic: AzerothCore cuts no releases. Seconds avoid the
# same-day tag collisions possible with the previous date-only format.
TAG="${WOW_IMAGE_TAG:-$(date -u +%Y%m%d-%H%M%S)}"
PUSH="${WOW_IMAGE_PUSH:-1}"

SOURCE_LOCK="docker/azerothcore/sources.lock"
# shellcheck source=docker/azerothcore/sources.lock
source "$SOURCE_LOCK"

AC_REF="${WOW_AC_REF:-${AC_REF:?sources.lock missing AC_REF}}"
MOD_TRANSMOG_REF="${WOW_MOD_TRANSMOG_REF:-${MOD_TRANSMOG_REF:?sources.lock missing MOD_TRANSMOG_REF}}"
MOD_AUTOBALANCE_REF="${WOW_MOD_AUTOBALANCE_REF:-${MOD_AUTOBALANCE_REF:?sources.lock missing MOD_AUTOBALANCE_REF}}"
MOD_AOE_LOOT_REF="${WOW_MOD_AOE_LOOT_REF:-${MOD_AOE_LOOT_REF:?sources.lock missing MOD_AOE_LOOT_REF}}"
MOD_AH_BOT_REF="${WOW_MOD_AH_BOT_REF:-${MOD_AH_BOT_REF:?sources.lock missing MOD_AH_BOT_REF}}"
MOD_SOLO_LFG_REF="${WOW_MOD_SOLO_LFG_REF:-${MOD_SOLO_LFG_REF:?sources.lock missing MOD_SOLO_LFG_REF}}"

ref_names=(
  AC_REF
  MOD_TRANSMOG_REF
  MOD_AUTOBALANCE_REF
  MOD_AOE_LOOT_REF
  MOD_AH_BOT_REF
  MOD_SOLO_LFG_REF
)
for ref_name in "${ref_names[@]}"; do
  [[ "${!ref_name}" =~ ^[0-9a-f]{40}$ ]] || {
    printf '%s must be a full lowercase commit SHA, got: %s\n' "$ref_name" "${!ref_name}" >&2
    exit 1
  }
done

DOCKERFILE="docker/azerothcore/Dockerfile"
# The Dockerfile clones its own sources, so the context only carries build
# metadata. Do not use the repository root: it could include decrypted secrets.
CONTEXT="docker/azerothcore"

# stage:image-name
TARGETS=(
  "worldserver:ac-wotlk-worldserver"
  "db-import:ac-wotlk-db-import"
)

echo "registry : ${REGISTRY}/${OWNER}"
echo "tag      : ${TAG}"
echo "sources  : azerothcore-wotlk@${AC_REF}"
echo "           mod-transmog@${MOD_TRANSMOG_REF}"
echo "           mod-autobalance@${MOD_AUTOBALANCE_REF}"
echo "           mod-aoe-loot@${MOD_AOE_LOOT_REF}"
echo "           mod-ah-bot@${MOD_AH_BOT_REF}"
echo "           mod-solo-lfg@${MOD_SOLO_LFG_REF}"
echo

if [[ "$PUSH" == "1" && -n "${REGISTRY_TOKEN:-}" ]]; then
  : "${REGISTRY_USER:?registry username required with a token}"
  printf '%s' "$REGISTRY_TOKEN" | docker login "$REGISTRY" \
    --username "$REGISTRY_USER" --password-stdin
fi

for entry in "${TARGETS[@]}"; do
  target="${entry%%:*}"
  name="${entry#*:}"
  ref="${REGISTRY}/${OWNER}/${name}:${TAG}"

  echo "==> building ${ref} (target ${target})"
  docker build \
    --file "$DOCKERFILE" \
    --target "$target" \
    --tag "$ref" \
    --build-arg "AC_REF=${AC_REF}" \
    --build-arg "MOD_TRANSMOG_REF=${MOD_TRANSMOG_REF}" \
    --build-arg "MOD_AUTOBALANCE_REF=${MOD_AUTOBALANCE_REF}" \
    --build-arg "MOD_AOE_LOOT_REF=${MOD_AOE_LOOT_REF}" \
    --build-arg "MOD_AH_BOT_REF=${MOD_AH_BOT_REF}" \
    --build-arg "MOD_SOLO_LFG_REF=${MOD_SOLO_LFG_REF}" \
    "$CONTEXT"
  echo
done

if [[ "$PUSH" != "1" ]]; then
  echo "WOW_IMAGE_PUSH=${PUSH}, skipping push. Built locally:"
  for entry in "${TARGETS[@]}"; do
    echo "  ${REGISTRY}/${OWNER}/${entry#*:}:${TAG}"
  done
  exit 0
fi

declare -A image_refs=()
for entry in "${TARGETS[@]}"; do
  name="${entry#*:}"
  repo="${REGISTRY}/${OWNER}/${name}"
  ref="${repo}:${TAG}"

  echo "==> pushing ${ref}"
  docker push "$ref"

  repo_digest="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' \
    "$ref" | awk -v repo="$repo" 'index($1, repo "@") == 1 { print $1; exit }')"
  digest="${repo_digest#*@}"
  [[ -n "$repo_digest" && "${repo_digest%%@*}" == "$repo" && "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    printf 'could not validate registry digest for %s\n' "$ref" >&2
    exit 1
  }
  image_refs["$name"]="${ref}@${digest}"
  echo
done

worldserver_ref="${image_refs[ac-wotlk-worldserver]}"
db_import_ref="${image_refs[ac-wotlk-db-import]}"
if [[ -n "${GITHUB_ENV:-}" ]]; then
  printf 'WOW_WORLDSERVER_IMAGE_REF=%s\n' "$worldserver_ref" >>"$GITHUB_ENV"
  printf 'WOW_DB_IMPORT_IMAGE_REF=%s\n' "$db_import_ref" >>"$GITHUB_ENV"
fi

printf 'Built and pushed:\n  %s\n  %s\n' "$worldserver_ref" "$db_import_ref"
