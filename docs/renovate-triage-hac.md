# HaC triage addendum

This profile applies to `minchingtonak/HaC`. Pulumi provisions the Proxmox LXCs, and doco-cd deploys the shared Compose
stacks according to each `hosts/*/.doco-cd.yml` configuration. Pulumi is run manually from the LAN; merges to `main` deploy
through doco-cd. Do not run Pulumi, access Proxmox, read SOPS secrets, or mutate any infrastructure.

## CI and repository-specific checks

- The `validate` PR check runs typechecking, linting, `scripts/validate-stacks.mts`, and secret scanning. Inspect its
  result for the exact head SHA. A successful applicable `validate` check is required before `merge-now`; missing, stale,
  or failed validation means `read-first`.
- Stack validation renders every `hosts/*/.doco-cd.yml` deployment and checks that SOPS files are encrypted. It does not
  exercise container startup, database migrations, self-updates, or rollback. Green validation is necessary but not
  sufficient for those risks.
- For `pulumi`, Pulumi stack files, and `pulumi/doco-cd.ts`, look for LXC replacement, cloud-init/network/firewall
  changes, storage reattachment, and bootstrap changes. The Pulumi bootstrap reads doco-cd's image, repository, and
  reference from `stacks/doco-cd/compose.yaml`, so companion changes must remain consistent.
- For `hosts/*/.doco-cd.yml`, check the target host, working directory, dependencies, environment, and encrypted env-file
  references. A valid render can still deploy to the wrong LXC or in the wrong order.
- For `stacks/doco-cd/compose.yaml` and host doco-cd configuration, consider the self-update path and the fact that this
  orchestrator deploys every stack. The deployment orchestrator is platform-impacting even when its diff is image-only.
- For other `stacks/*/compose.yaml`, inspect volumes, environment placeholders, networks, healthchecks, and companion
  services. Check whether doco-cd will recreate a stateful container and whether the upgrade has a safe rollback.
- For Traefik, Pocket ID, Syncthing, and Forgejo runners, consider ingress, identity, persistent data, and CI availability.
  These are platform-impacting when the image tag/version or configuration changes. A same-tag digest refresh that changes
  nothing else can be `merge-now` when CI passes and base-vs-target inspection finds no security regression.
- For package and lockfile updates, identify whether the dependency affects Pulumi providers, deployment/bootstrap code,
  or only validation/development tooling. Provider and deployment changes need migration and companion checks.
- Persistent appdata and NAS mounts are not disposable container state. Flag image or configuration changes that can
  rewrite, move, or delete their contents.
- For a pre-migration diff under `hosts/lxc`, `hosts/pve`, `provisioners`, `src`, `libs`, or
  `hosts/stacks/*/compose.hbs.yaml`, inspect the legacy Pulumi/Handlebars rendering path represented by that diff. Do not
  apply current doco-cd behavior retroactively or treat the historical `infra diff` label as current CI evidence.
