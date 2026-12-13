# HaC triage addendum

This profile applies to `minchingtonak/HaC`, which uses Pulumi to provision the Proxmox homelab and render Docker Compose
stacks from Handlebars templates. Do not run Pulumi, access Proxmox, read SOPS secrets, or mutate any infrastructure.

## CI and repository-specific checks

- The `pulumi` PR check runs a preview of the `homelab` stack. Inspect its result and preview comment for the exact head
  SHA. The `infra diff` label means Pulumi detected changes; it is not by itself a blocker or proof of safety.
- A successful preview is required before `merge-now` for changes covered by the workflow. Missing or stale preview
  evidence means `read-first`. Preview success does not make a destructive or disruptive replacement routine.
- For `hosts/lxc`, `hosts/pve`, `provisioners`, `src`, `libs`, and Pulumi stack files, look for LXC/VM replacement,
  cloud-init or network changes, changed privileges, storage reattachment, and changes to rendered Compose content.
- For `hosts/stacks/*/compose.hbs.yaml`, inspect both the template change and how the repository renders it. Check
  referenced variables and companion templates rather than treating it as a plain Compose file.
- For Traefik, Pocket ID, Syncthing, Forgejo runners, and Hermes, consider ingress, identity, persistent data, CI, and
  agent availability. These are platform-impacting even when the diff is only an image tag.
- For package and lockfile updates, identify whether the dependency affects Pulumi providers, template rendering, or only
  development tooling. Provider and rendering changes need preview evidence and migration/companion checks.
- Persistent appdata and NAS mounts are not disposable container state. Flag image or configuration changes that can
  rewrite, move, or delete their contents.
