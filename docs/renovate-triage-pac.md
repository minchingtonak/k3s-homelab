# PaC triage addendum

This profile applies to `minchingtonak/PaC`, which uses Pulumi for the VPS and supporting resources and doco-cd for
Compose stacks. Do not run Pulumi, access the VPS, read SOPS secrets, or mutate any infrastructure.

## CI and repository-specific checks

- The `pulumi` PR check previews the `prod` stack, but the workflow only runs for selected Pulumi, package, workflow, and
  doco-cd paths. Determine whether the changed files actually triggered it.
- Most `stacks/*/compose.yaml` changes do not run the Pulumi workflow. For those changes, absent CI is missing evidence:
  choose `read-first` unless another applicable, successful check exists for the exact head SHA. Never treat no checks as
  green checks.
- For `pulumi`, `Pulumi.prod.yaml`, provider SDKs, and package files, inspect the preview for VPS, network, DNS, firewall,
  or resource replacement. Preview success is necessary but not sufficient for disruptive changes.
- For `stacks/doco-cd/compose.yaml` and `.doco-cd.yml`, inspect deployment ordering, polling/webhook behavior, secrets
  handling, and compatibility with the repository's Compose layout. The deployment orchestrator is platform-impacting.
- For Pangolin and Traefik changes, consider ingress, TLS, authentication, tunnels, and loss of remote access. An image-only
  diff can still affect every routed service.
- For other Compose stacks, inspect volumes, environment placeholders, networks, healthchecks, and companion services.
  Check whether doco-cd will recreate a stateful container and whether the upgrade has a safe rollback.
