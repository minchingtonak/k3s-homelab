# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
FROM docker.io/library/node:26.13.1-bookworm@sha256:893ea48106e988a5f91e69629d6472600daa9d0494adf7db87eb0b886ce82255

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ARG KUBECTL_VERSION

RUN test -n "$KUBECTL_VERSION" \
  && apt-get update \
  && apt-get install -y --no-install-recommends jq \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/renovate-triage-runtime
COPY package.json pnpm-lock.yaml ./
RUN PNPM_VERSION="$(node -p 'require("./package.json").packageManager.split("@").pop()')" \
  && npm install --global --ignore-scripts "pnpm@${PNPM_VERSION}" \
  && npm cache clean --force \
  && pnpm install --frozen-lockfile --ignore-scripts \
  && pnpm store prune \
  && rm -rf /root/.local/share/pnpm/store /root/.cache

RUN curl --fail --silent --show-error --location \
      "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
      --output /usr/local/bin/kubectl \
  && curl --fail --silent --show-error --location \
      "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl.sha256" \
      --output /tmp/kubectl.sha256 \
  && printf '%s  /usr/local/bin/kubectl\n' "$(cat /tmp/kubectl.sha256)" | sha256sum --check \
  && chmod 0755 /usr/local/bin/kubectl \
  && rm /tmp/kubectl.sha256

RUN mkdir -p /work/home /work/npm-cache \
  && chown -R 1000:1000 /work /opt/renovate-triage-runtime

ENV HOME=/work/home \
    NPM_CONFIG_CACHE=/work/npm-cache
WORKDIR /work
USER 1000:1000
