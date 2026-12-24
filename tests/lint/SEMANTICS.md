# What the lint relies on

Each behavior `lib/flux-lint.jq` assumes, checked in the upstream source. Write the row,
with its source, before the rule. Every case of [cases.yaml](cases.yaml) names the rows
it checks in `refs`, and `tests/run.sh` fails when a row has no case.

Read at Kubernetes v1.37.3, kustomize-controller v1.10.3 (fluxcd/pkg ssa v0.83.1),
helm-controller v1.7.3, source-controller v1.10.3, flux-operator v0.65.0, Helm v4.3.3 and
flate v0.8.3.

## Kubernetes

| Id | Behavior | In the lint | Source |
|---|---|---|---|
| K1 | A StatefulSet update may only change `replicas`, `ordinals`, `template`, `updateStrategy`, `revisionHistoryLimit`, `persistentVolumeClaimRetentionPolicy` and `minReadySeconds`. Since v1.37 the refusal reads `field is immutable` per field instead of one `Forbidden` on `spec` | `immutable-field`, `apps` group only | [validation.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/apps/validation/validation.go#L261-L264) |
| K2 | The `selector` of a Deployment, DaemonSet or ReplicaSet (`apps/v1`) is immutable | `immutable-field` | [validation.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/apps/validation/validation.go#L704-L708) |
| K3 | A Job `selector`, `completionMode`, `podFailurePolicy`, `backoffLimitPerIndex`, `managedBy` and `successPolicy` are immutable; `completions` too, unless Indexed and equal to the new `parallelism`. `template` is immutable unless the Job is suspended and has not started (some fields only, behind gates) | `immutable-field`; the template of a Job suspended in the cluster passes | [validation.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/batch/validation/validation.go#L638-L652) |
| K4 | A PVC `spec` is immutable, except `resources.requests.storage` and `volumeAttributesClassName` while Bound; `volumeName` may be set once while empty. `resources.limits` and other request keys never change | `immutable-field`; a Pending claim is not told apart | [validation.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/core/validation/validation.go#L2565-L2611) |
| K5 | `resources.requests.storage` cannot go below the previous value; since v1.34 (RecoverVolumeExpansionFailure) it may, while above `status.capacity`, to retry a failed expansion | `pvc-shrink`, against the previous request: the capacity is not in git | [validation.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/core/validation/validation.go#L2612-L2622) |
| K6 | The `roleRef` of a RoleBinding or ClusterRoleBinding is immutable | `immutable-field` | [validation.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/rbac/validation/validation.go#L161-L168) |
| K7 | A set `clusterIP` cannot change; an unset one is allocated, or kept on update; a switch to or from `ExternalName` releases or allocates it | `immutable-field` when both sides set different values, neither `ExternalName` | [validation.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/core/validation/validation.go#L9519-L9556) |
| K8 | A StatefulSet with `whenDeleted: Delete` owns its claims, which the garbage collector deletes with it; the default `Retain` keeps them | detail of `removed` and of the `force` note | [stateful_set_utils.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/controller/statefulset/stateful_set_utils.go#L333-L357) |
| K9 | The TTL controller deletes a finished Job `ttlSecondsAfterFinished` seconds after it finished | note on a Job `immutable-field`, read on the Job in the cluster | [ttlafterfinished_controller.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/controller/ttlafterfinished/ttlafterfinished_controller.go#L287-L302) |
| K10 | Deleting a CRD deletes all its custom resources; deleting a Namespace deletes every namespaced object in it | detail of `removed` | [crd_finalizer.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/staging/src/k8s.io/apiextensions-apiserver/pkg/controller/finalizer/crd_finalizer.go#L181-L237) |
| K11 | Before it validates an update, the API server fills defaults: a StatefulSet `podManagementPolicy` `OrderedReady`; a PVC `volumeMode` `Filesystem`, in a StatefulSet claim template too; a Job `completionMode` `NonIndexed`, `parallelism` 1, `completions` 1 when neither is set | `immutable-field` compares both sides with these defaults: writing one out, or dropping it, passes. They apply to the object as applied, where a field no manifest set keeps the value the server gave it: a Job created with neither keeps `completions: 1` when `parallelism` is set later | [apps defaults.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/apps/v1/defaults.go#L100-L103), [zz_generated.defaults.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/apps/v1/zz_generated.defaults.go#L1345-L1348), [core defaults.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/core/v1/defaults.go#L341-L346), [batch defaults.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/batch/v1/defaults.go#L32-L56) |
| S1 | `securityContext.privileged: true` runs a container "essentially equivalent to root on the host"; Pod Security disallows it from the baseline level | `privileged`, on a transition only | [types.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/staging/src/k8s.io/api/core/v1/types.go#L8625-L8630) |
| S2 | Containers and init containers carry a `securityContext`; ephemeral containers do too, but cannot be set on create nor in a pod template, only through the `ephemeralcontainers` subresource | `privileged` reads containers and init containers, in a Pod, a workload template or a CronJob job template | [validation.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/core/validation/validation.go#L5768-L5771) |
| S3 | `spec.replicas` defaults to 1 for Deployment, StatefulSet, ReplicaSet and ReplicationController; 0 is valid | `replicas-zero`, an unset count being 1 | [defaults.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/apis/apps/v1/defaults.go#L38-L42) |
| S4 | A ClusterRoleBinding grants its ClusterRole to every request, whatever its namespace, cluster-scoped resources included; a RoleBinding only in its namespace | `rbac-widened` on a ClusterRoleBinding created or gaining subjects | [rule.go](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/registry/rbac/validation/rule.go#L179-L221) |

## Flux

| Id | Behavior | In the lint | Source |
|---|---|---|---|
| F1 | `kustomize.toolkit.fluxcd.io/force: enabled`, as a label or an annotation, on the manifest or the object in the cluster, value in any case, makes kustomize-controller delete and recreate an object it cannot apply (any 409 or 422, not only immutable fields). `spec.force` forces every object | `force` note, under a Kustomization; `spec.force` is not read | [manager_apply.go](https://github.com/fluxcd/pkg/blob/ssa/v0.83.1/ssa/manager_apply.go#L667-L678) |
| F2 | helm-controller does not read that annotation; its `spec.upgrade.force` replaces objects under client-side apply, it does not recreate them | no `force` note under a HelmRelease | [upgrade.go](https://github.com/fluxcd/helm-controller/blob/v1.7.3/internal/action/upgrade.go#L77-L78) |
| F3 | `prune: disabled`, `reconcile: disabled` and `ssa: Ignore` (`kustomize.toolkit.fluxcd.io/`, label or annotation) exclude an object from deletion, read on the object in the cluster: adding one in the commit that removes the object protects nothing | removal kept, read on the old side | [kustomization_controller.go](https://github.com/fluxcd/kustomize-controller/blob/v1.10.3/internal/controller/kustomization_controller.go#L1505-L1521) |
| F4 | `prune: true` deletes what the source no longer renders; `prune: false` deletes nothing. Nothing is deleted while the Kustomization is suspended | `removed` or `not-pruned`; suspension is not read | [kustomization_controller.go](https://github.com/fluxcd/kustomize-controller/blob/v1.10.3/internal/controller/kustomization_controller.go#L1192-L1194) |
| F5 | A deleted Kustomization collects its objects by `deletionPolicy`: `MirrorPrune` (default) follows `prune`, `Delete` and `WaitForTermination` delete, `Orphan` keeps | fate of a removed Kustomization | [kustomization_controller.go](https://github.com/fluxcd/kustomize-controller/blob/v1.10.3/internal/controller/kustomization_controller.go#L1248-L1267) |
| F6 | Garbage collection deletes only objects whose `kustomize.toolkit.fluxcd.io/name` and `/namespace` labels still name the Kustomization | a moved object is deleted if the old producer reconciles first; Helm, with server-side apply, adds its own metadata and leaves these labels, so the old one still deletes it afterwards | [manager_delete.go](https://github.com/fluxcd/pkg/blob/ssa/v0.83.1/ssa/manager_delete.go#L77-L89) |
| F7 | Deleting a HelmRelease uninstalls the release, unless it is suspended | fate of a removed HelmRelease | [helmrelease_controller.go](https://github.com/fluxcd/helm-controller/blob/v1.7.3/internal/controller/helmrelease_controller.go#L467-L478) |
| F8 | A Kustomization takes over an object another one applied, by relabelling it, with no check of the previous owner | a move is a removal only if the old producer wins the race | [kustomization_controller.go](https://github.com/fluxcd/kustomize-controller/blob/v1.10.3/internal/controller/kustomization_controller.go#L494-L498) |
| F9 | A ResourceSet deletes, after its steps are applied, the objects of its inventory it no longer renders, and all of them when it is deleted, except those with `fluxcd.controlplane.io/prune: disabled`; it has no `prune` setting. It checks its own labels, which kustomize-controller and Helm leave in place, and removes theirs from what it applies. `fluxcd.controlplane.io/force: enabled` recreates an object | fate of an object whose old producer is a ResourceSet, `force` note. An object moving out of a ResourceSet is deleted in any order, one moving in only if the old producer wins the race; `reconcile: disabled` on the ResourceSet is not read | [resourceset_controller.go](https://github.com/controlplaneio-fluxcd/flux-operator/blob/v0.65.0/internal/controller/resourceset_controller.go#L693-L718), [cleanup](https://github.com/controlplaneio-fluxcd/flux-operator/blob/v0.65.0/internal/controller/resourceset_controller.go#L581-L605) |

## Helm

| Id | Behavior | In the lint | Source |
|---|---|---|---|
| H1 | An upgrade deletes the objects of the previous manifest the new one lacks, without checking their ownership | `removed` under a HelmRelease; a moved object is deleted in any order | [client.go](https://github.com/helm/helm/blob/v4.3.3/pkg/kube/client.go#L657-L699) |
| H2 | `helm.sh/resource-policy: keep` spares an object on upgrade (read on the object in the cluster, exact value) and on uninstall (read in the stored manifest); not a hook | removal kept, read on the old side | [client.go](https://github.com/helm/helm/blob/v4.3.3/pkg/kube/client.go#L680-L683) |
| H3 | The CRDs of `crds/` are never in the release manifest: never upgraded nor deleted. CRDs of `templates/` are deleted like any object | detail of `removed` for a CRD under a HelmRelease | [install.go](https://github.com/helm/helm/blob/v4.3.3/pkg/action/install.go#L331-L337) |
| H4 | Hooks are created, never updated; the delete policy, `before-hook-creation` by default, deletes the previous one first. With a policy without it nor `hook-succeeded`, the previous Job stays and the new one fails. A hook is not in the release manifest, which an upgrade compares and an uninstall reads: neither deletes one the chart drops | hook Jobs pass unless their policy keeps the previous one; a removed hook is kept | [hooks.go](https://github.com/helm/helm/blob/v4.3.3/pkg/action/hooks.go#L76-L107), [manifest_sorter.go](https://github.com/helm/helm/blob/v4.3.3/pkg/release/v1/util/manifest_sorter.go#L164-L172), [upgrade.go](https://github.com/helm/helm/blob/v4.3.3/pkg/action/upgrade.go#L345-L356), [uninstall.go](https://github.com/helm/helm/blob/v4.3.3/pkg/action/uninstall.go#L323-L333) |
| H5 | An uninstall deletes only the objects whose `meta.helm.sh/release-name` and `release-namespace` annotations name the release. helm-controller rewrites them on what a release takes over, unless `disableTakeOwnership` is set; kustomize-controller leaves them | a move out of a removed HelmRelease is a race with another HelmRelease or a ResourceSet, and a deletion in any order with a Kustomization | [validate.go](https://github.com/helm/helm/blob/v4.3.3/pkg/action/validate.go#L123-L168), [upgrade.go](https://github.com/fluxcd/helm-controller/blob/v1.7.3/internal/action/upgrade.go#L114) |

## Versions

| Id | Behavior | In the lint | Source |
|---|---|---|---|
| R1 | An OCIRepository selects its artifact with `ref.digest`, `ref.semver` (narrowed by `semverFilter`) or `ref.tag`; a GitRepository with `ref.commit`, `name`, `semver`, `tag` or `branch` | routine: a tag, digest or semver range; not a branch, a commit or a filter | [ocirepository_types.go](https://github.com/fluxcd/source-controller/blob/v1.10.3/api/v1/ocirepository_types.go#L152-L170) |
| R2 | A HelmRelease selects its chart version with `spec.chart.spec.version`, or `spec.chart.spec.ref` for an inline OCIRepository; with `chartRef`, from the referenced object | routine: those fields | [helmrelease_types.go](https://github.com/fluxcd/helm-controller/blob/v1.7.3/api/v2/helmrelease_types.go#L372-L437) |
| R3 | flate leaves out of its diff `helm.sh/chart`, `app.kubernetes.io/version`, `chart` and `checksum/*`, in the labels and annotations of the object, its pod templates and its claim templates | routine: those labels pass, should a render keep them | [strip.go](https://github.com/home-operations/flate/blob/v0.8.3/internal/engine/diff/strip.go#L10-L15) |

## flate

| Id | Behavior | In the lint | Source |
|---|---|---|---|
| D1 | Since 0.8.1, an object that changes producer is one `changed` entry whose `producerChange` names both producers, their ownership labels left out of both manifests; an object the entry path applies has a producer without a kind. 0.8.0 prints a `removed` and an `added` entry. Two runs (`diff hr` and `diff ks`) are never paired: a move between a Kustomization and a HelmRelease keeps the 0.8.0 shape | split back into both entries, never routine. A Kustomization flate does not see applies the entry path: its `prune` setting is unknown. When the pull request adds a Kustomization with this very path, nothing moves: what applied the path still does | [prepare_pair.go](https://github.com/home-operations/flate/blob/v0.8.3/internal/engine/diff/prepare_pair.go#L53-L67) |
| D2 | A diff can hold a removed Kustomization without the objects it applied: its file moves, unchanged, out of the cluster path but stays in the repository (0.8.0 to 0.8.3); it has a `kubeConfig` and is itself applied to that remote cluster (0.8.3); or it reads a source flate does not render | `removed` on the Kustomization itself, once, when it deletes what it applied and none of it is listed | observed with the flate binaries, no row in its documentation |
| D3 | The `parent` of an object a ResourceSet applies is the Kustomization around the ResourceSet, not the ResourceSet, which only its `resourceset.fluxcd.controlplane.io/name` and `/namespace` labels name | the producer is read from these labels | [prepare_docs.go](https://github.com/home-operations/flate/blob/v0.8.3/internal/engine/diff/prepare_docs.go#L12-L25) |

## Not checked

- flate keeps one producer per side: an object rendered by two Kustomizations that one of
  them stops rendering may leave no entry, although the one that stops can delete it (F6).
  When the other one does not change, it is not rendered, and the entry is a plain `removed`.
- With `disableTakeOwnership`, Helm refuses to adopt an existing object without its ownership
  metadata ([validate.go](https://github.com/helm/helm/blob/v4.3.3/pkg/action/validate.go#L170-L195)):
  an object moving from a Kustomization to a HelmRelease fails the HelmRelease until the
  Kustomization deletes it.
- A suspended Kustomization or HelmRelease that stays applies and deletes nothing (F4, F7).
- A Pending PVC refuses a new storage request too (K4); a `storageClassName` set from nil
  to the value of its beta annotation is allowed.
- Pod Security admits a Deployment whose template is privileged, with a warning, and
  rejects its Pods: the reconciliation succeeds and the Pods never start (S1).
- An HPA, or any controller, may set `spec.replicas` again after a scale to zero (S3).
- Other ways to the node than a privileged container: `hostPID`, `hostNetwork`,
  `hostPath` volumes, added capabilities such as `SYS_ADMIN` (S1). Other grants than a
  ClusterRoleBinding: a RoleBinding to `cluster-admin`, a ClusterRole whose rules grow (S4).
