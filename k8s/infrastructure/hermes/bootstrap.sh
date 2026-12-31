#!/usr/bin/env bash
#
# Provisions the in-cluster Hermes agent's persistent workspace, config, CLI
# toolchain and ephemeral GitHub credentials. Runs as the bootstrap
# initContainer using the same pinned hermes-agent image as the main container.
#
# Everything on the state and workspace PVCs is owned by the image's runtime
# user (uid/gid 10000, "hermes"). The main container starts through the image's
# root entrypoint, which re-chowns HERMES_HOME and drops the gateway process to
# hermes; this script mirrors that ownership split.

set -euo pipefail

log() { printf '[hermes-bootstrap] %s\n' "$*"; }
die() {
  printf '[hermes-bootstrap] ERROR: %s\n' "$*" >&2
  exit 1
}

OWNER_UID=10000
OWNER_GID=10000

HERMES_HOME="${HERMES_HOME:-/opt/data}"
WORKSPACE="${HERMES_WORKSPACE:-/workspace}"
REPO_DIR="${WORKSPACE}/k3s-homelab"
REPO_URL="${HERMES_REPO_URL:-https://github.com/minchingtonak/k3s-homelab.git}"
BOOTSTRAP_DIR="${HERMES_BOOTSTRAP_DIR:-/opt/hermes-bootstrap}"
BIN_DIR="${HERMES_HOME}/bin"
PYLIBS="${HERMES_HOME}/pylibs"
SCRIPTS_DIR="${HERMES_HOME}/scripts"
CONFIG_SRC="${BOOTSTRAP_DIR}/config.yaml"
CONFIG_DST="${HERMES_HOME}/config.yaml"
CONFIG_STAMP="${HERMES_HOME}/.config.repo-sha256"
AGENT_AQUA_CONFIG="${BOOTSTRAP_DIR}/agent-aqua.yaml"
GH_DIR="${GH_CONFIG_DIR:-/run/hermes-auth/gh}"
AUTH_DIR="$(dirname "${GH_DIR}")"

CLONED=0

log "preparing persistent directories"
mkdir -p "${HERMES_HOME}" "${BIN_DIR}" "${PYLIBS}" "${SCRIPTS_DIR}" "${WORKSPACE}" "${AUTH_DIR}" "${GH_DIR}"
chown "${OWNER_UID}:${OWNER_GID}" "${HERMES_HOME}" "${WORKSPACE}" "${AUTH_DIR}"

if [ -d "${REPO_DIR}/.git" ]; then
  log "workspace checkout already present at ${REPO_DIR}"
else
  if [ -e "${REPO_DIR}" ] && [ -n "$(ls -A "${REPO_DIR}" 2>/dev/null)" ]; then
    die "${REPO_DIR} exists but is not a git checkout; refusing to overwrite"
  fi
  log "cloning ${REPO_URL} into ${REPO_DIR}"
  if ! git clone "${REPO_URL}" "${REPO_DIR}"; then
    die "git clone failed — is the public HTTPS repository reachable?"
  fi
  CLONED=1
fi

# The repo's workflow is the single source of truth for the aqua version CI
# uses. Renovate updates that line; this script follows it instead of keeping a
# second pin that can drift.
AQUA_VERSION="$(sed -n 's/.*aqua_version:[[:space:]]*\(v[0-9][0-9.]*\).*/\1/p' \
  "${REPO_DIR}/.github/workflows/lint-format.yaml" | head -n 1)"
[ -n "${AQUA_VERSION}" ] || die "could not determine aqua_version from .github/workflows/lint-format.yaml"

file_hash() { sha256sum "$1" | awk '{print $1}'; }
WANT="aqua=${AQUA_VERSION} agent=$(file_hash "${AGENT_AQUA_CONFIG}") repo=$(file_hash "${REPO_DIR}/aqua.yaml") setup=1"

if [ -f "${BIN_DIR}/.tools-version" ] && [ "$(cat "${BIN_DIR}/.tools-version")" = "${WANT}" ]; then
  log "toolchain already provisioned (${WANT})"
else
  log "provisioning CLI toolchain with aqua ${AQUA_VERSION}"
  WORK="$(mktemp -d)"
  trap 'rm -rf "${WORK}"' EXIT

  AQUA_BASE="https://github.com/aquaproj/aqua/releases/download/${AQUA_VERSION}"
  curl -fsSL --retry 3 --retry-delay 2 -o "${WORK}/aqua.tgz" \
    "${AQUA_BASE}/aqua_linux_amd64.tar.gz"
  curl -fsSL --retry 3 --retry-delay 2 -o "${WORK}/checksums.txt" \
    "${AQUA_BASE}/aqua_${AQUA_VERSION#v}_checksums.txt"

  expected="$(awk '$2 == "aqua_linux_amd64.tar.gz" {print $1}' "${WORK}/checksums.txt")"
  got="$(sha256sum "${WORK}/aqua.tgz" | awk '{print $1}')"
  [ -n "${expected}" ] || die "aqua checksum entry not found in release checksums"
  [ "${got}" = "${expected}" ] || die "aqua checksum mismatch: expected ${expected}, got ${got}"

  tar -xzf "${WORK}/aqua.tgz" -C "${WORK}" aqua
  chmod +x "${WORK}/aqua"

  export AQUA_ROOT_DIR="${WORK}/aquaroot"
  export AQUA_GLOBAL_CONFIG="${AGENT_AQUA_CONFIG}"

  # GH_TOKEN is for the gh login step only. aqua shells out to
  # `gh attestation verify`, which picks up GH_TOKEN and fails on a token
  # without the attestations permission, so keep it out of aqua's environment.
  (cd "${REPO_DIR}" && env -u GH_TOKEN "${WORK}/aqua" install -a)
  (cd "${REPO_DIR}" && env -u GH_TOKEN "${WORK}/aqua" cp -a -o "${BIN_DIR}")
  chmod 0755 "${BIN_DIR}"/*
  printf '%s' "${WANT}" > "${BIN_DIR}/.tools-version"

  rm -rf "${WORK}"
  trap - EXIT
  log "installed: $(cd "${BIN_DIR}" && ls | grep -v '^\.' | tr '\n' ' ')"
fi

# ddgs is not shipped in the agent image; install it into the persistent home
# so the web toolset works. The image's own venv has no pip, hence uv from the
# repo's pinned toolchain.
AGENT_PYTHON="/opt/hermes/.venv/bin/python"
if [ -x "${AGENT_PYTHON}" ]; then
  if PYTHONPATH="${PYLIBS}" "${AGENT_PYTHON}" -c 'import ddgs' 2>/dev/null; then
    log "ddgs already importable"
  else
    log "installing ddgs into ${PYLIBS}"
    "${BIN_DIR}/uv" pip install --quiet --python "${AGENT_PYTHON}" --target "${PYLIBS}" ddgs \
      || log "WARNING: ddgs install failed — web search will be unavailable"
  fi
else
  log "WARNING: ${AGENT_PYTHON} not found; skipping ddgs"
fi

new_config_hash="$(file_hash "${CONFIG_SRC}")"
if [ ! -f "${CONFIG_DST}" ] || [ ! -f "${CONFIG_STAMP}" ] || [ "$(cat "${CONFIG_STAMP}")" != "${new_config_hash}" ]; then
  install -m 0640 "${CONFIG_SRC}" "${CONFIG_DST}"
  printf '%s' "${new_config_hash}" > "${CONFIG_STAMP}"
  chown "${OWNER_UID}:${OWNER_GID}" "${CONFIG_DST}" "${CONFIG_STAMP}"
  log "installed config.yaml (${new_config_hash})"
else
  log "config.yaml unchanged since last install"
fi

install -m 0755 "${BOOTSTRAP_DIR}/cluster-brief-collect.py" \
  "${SCRIPTS_DIR}/cluster-brief-collect.py"

[ -x "${AGENT_PYTHON}" ] || die "${AGENT_PYTHON} not found; cannot sync cron jobs"
log "syncing repo-managed cron jobs"
HERMES_HOME="${HERMES_HOME}" PYTHONPATH="/opt/hermes" \
  "${AGENT_PYTHON}" "${BOOTSTRAP_DIR}/sync-cron-jobs.py" \
  "${BOOTSTRAP_DIR}/cluster-brief-job.json"

if [ -d "${REPO_DIR}/.git" ]; then
  git -C "${REPO_DIR}" -c safe.directory="${REPO_DIR}" config core.hooksPath .githooks
  git -C "${REPO_DIR}" -c safe.directory="${REPO_DIR}" config user.name "Alec Minchington"
  git -C "${REPO_DIR}" -c safe.directory="${REPO_DIR}" config user.email "13358430+minchingtonak@users.noreply.github.com"
  # Push over HTTPS using gh's stored token from the tmpfs config dir. The
  # token itself is never placed in .git/config or the remote URL.
  git -C "${REPO_DIR}" -c safe.directory="${REPO_DIR}" config \
    credential.https://github.com.helper '!/opt/data/bin/gh auth git-credential'
  origin_url="$(git -C "${REPO_DIR}" -c safe.directory="${REPO_DIR}" remote get-url origin)"
  if [ "${origin_url}" != "${REPO_URL}" ]; then
    git -C "${REPO_DIR}" -c safe.directory="${REPO_DIR}" remote set-url origin "${REPO_URL}"
  fi
  log "configured repo hooks, commit identity and HTTPS credentials"
fi

[ -n "${GH_TOKEN:-}" ] || die "GH_TOKEN is not set"
rm -f "${GH_DIR}/hosts.yml"
log "authenticating gh into ephemeral config dir"
printf '%s' "${GH_TOKEN}" \
  | env -u GH_TOKEN GH_HOST=github.com GH_CONFIG_DIR="${GH_DIR}" \
    "${BIN_DIR}/gh" auth login --with-token || die "gh auth login failed"

chown -R "${OWNER_UID}:${OWNER_GID}" "${BIN_DIR}" "${PYLIBS}" "${GH_DIR}" \
  "${SCRIPTS_DIR}" "${HERMES_HOME}/cron"
chmod 0700 "${GH_DIR}"
if [ "${CLONED}" = "1" ]; then
  chown -R "${OWNER_UID}:${OWNER_GID}" "${REPO_DIR}"
else
  chown "${OWNER_UID}:${OWNER_GID}" "${REPO_DIR}/.git/config"
fi
chown "${OWNER_UID}:${OWNER_GID}" "${CONFIG_DST}" "${CONFIG_STAMP}" "${AUTH_DIR}"

log "bootstrap complete"
