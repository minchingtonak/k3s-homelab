# k3s-homelab triage addendum

This profile applies to `minchingtonak/k3s-homelab`, a Flux-managed K3s cluster with Ansible node provisioning.

## Cluster state

You may use read-only `kubectl get`, `kubectl describe`, and `kubectl logs` commands when current cluster state would
change the classification. For example, check the effective image, workload health, an existing CRD, or a relevant error.
Distinguish the live pre-merge state from the PR head, and cite the namespace and resource used as evidence.

Do not create, edit, patch, delete, scale, exec, port-forward, proxy, or use any other mutating or interactive Kubernetes
command. Do not read Secret objects; they are outside the role's permissions. Do not treat unrelated standing issues as
PR blockers.

## Repository-specific checks

- Trace changes through the Flux entry point under `k8s/clusters/minicluster` to the manifests under `k8s/infrastructure`
  or `k8s/apps`. A changed manifest that is not referenced by the active Kustomization may not affect the cluster.
- For Helm updates, inspect chart values, CRDs, RBAC, and upgrade notes. For Kustomize or Flux API changes, check the
  version supported by the running controllers.
- For Ansible changes, identify whether they affect fresh provisioning only or would mutate existing nodes on the next
  authorized playbook run. Do not run a playbook.
- For databases and stateful services, check PVCs, replicas, migration ownership, backup/rollback requirements, and
  companion images. A rolling tag can change more than the named application.
- Treat changes under `k8s/infrastructure`, `k8s/clusters`, `ansible`, and the Dagu/Apprise workflows as platform-impacting.
