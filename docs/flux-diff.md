# Flux diff in detail

How `flux-diff` builds its comment, and how to tune it. Back to the [README](../README.md).

## A diff of what your cluster will run

A chart bump is reviewed by the manifests **your values** produce, not by the chart's
changelog or templates. Each HelmRelease is rendered twice, as Flux's helm-controller
would, with the chart, the inline values and the `valuesFrom` of each side, then the
resulting objects are diffed:

- If your values set `grafana.enabled: false` and the new chart version rewrites its Grafana
  templates, the diff stays empty: nothing changes in your cluster.
- A new chart default you don't override shows up; one you override doesn't.
- A values-only change, with no chart bump, is rendered the same way.

Labels and annotations that change with every chart version (`helm.sh/chart`,
`app.kubernetes.io/version`, `checksum/*`) are ignored as noise. In HelmReleases,
`Secret` and `CustomResourceDefinition` objects are left out by default (the
`helmrelease-skip-kinds` input), see [Charts using CRDs](#charts-using-crds).

## The cluster path

`path` is the directory given to `flux bootstrap --path`, the one holding `flux-system/`.
The render starts where Flux does: at the `Kustomization` of `flux-system/gotk-sync.yaml`,
with the patches of the `kustomization.yaml` next to it, then everything it applies.

- **No `gotk-sync.yaml`**, such as with a `FluxInstance` that lives only in the cluster: the
  render does as if a `Kustomization` named `flux-system/flux-system` applied the path.
- **A `FluxInstance` in the path, or a `path` holding several clusters**: the whole directory
  is read instead.

The render may write a `.flux-entry` directory in `pr/` and `base/`, and a line for it in their
`.sourceignore`, both removed when it ends.

## What the git diff hides in Kustomizations

The pull request diff already shows a manifest edited in place, so the Kustomization
diff only lists the Kustomizations whose change it does not show, and says why:

| Reason | Example | The git diff shows |
|---|---|---|
| `remote` | `resources: [https://…/releases/download/v1.7.0/experimental-install.yaml]`, a `github.com/…//dir?ref=` base | one URL line |
| `source` | a Kustomization reading another `GitRepository`, `OCIRepository`, `Bucket` or an `ArtifactGenerator` output | one commit or tag line |
| `shared` | a `../common` base, a component or a `postBuild.substituteFrom` variable used by several Kustomizations | the shared file only |
| `edited` | a `kustomization.yaml` that adds a component or a patch, renames or relabels | the reference, not its effect |

A Kustomization reads `source` when its `sourceRef` is an `ExternalArtifact` (the output
of an `ArtifactGenerator`) or a source declared in the repository that is not read from the
pull request's files, see [Flux sources](#flux-sources), or when its path is missing from
the repository.

Every other changed Kustomization (an edited manifest, an `images:` tag bump in a
`kustomization.yaml`) is `direct`: the git diff shows its change, so it is only counted
and on its own never opens a comment. A Renovate image or chart bump stays as quiet as
before.

An object that moves from one Kustomization to another is listed when either of them has
one of these reasons, since the git diff may not show that the old one stops rendering it.
A Kustomization that loses objects because the pull request renames it, removes it or points
it at another path counts as `edited`. Between two `direct` ones, the move is only counted.

Pick the reasons with the `kustomizations` input:

```yaml
- uses: mydoomfr/gitops-actions/flux-diff@<sha> # v1.4.0
  with:
    path: clusters/my-cluster
    kustomizations: remote,source # auto (default: remote,source,shared,edited), all, none, or a list with direct
    kustomization-skip-kinds: Secret # the default: CRDs are listed, Secrets left out
```

In the sections listed:

- **CRDs are summarized**, not diffed: served versions and the fields each version adds
  or removes. Their raw diff, often hundreds of kilobytes, goes to the run summary only.
- **Secret values are never shown.** Secrets are left out by default, and when included,
  each key only reads `<redacted>` or `<redacted, changed>`.
- **No duplicates:** the values ConfigMaps and Secrets of a changed HelmRelease are left
  out, their effect is in its rendered diff. The HelmRelease object itself stays, for
  changes no render shows, such as `interval` or `driftDetection`.

## Changes that fail the reconciliation

Some changes read like any other diff but cannot be applied: the API server refuses them,
and the reconciliation fails until the object is deleted and recreated. They are listed
at the top of the comment, and as annotations on the run:

| Rule | Change |
|---|---|
| `immutable-field` | A StatefulSet `spec` field other than `replicas`, `template`, `updateStrategy`, `revisionHistoryLimit`, `persistentVolumeClaimRetentionPolicy`, `minReadySeconds` and `ordinals`, such as `volumeClaimTemplates` |
| | The `selector` of a Deployment, DaemonSet or ReplicaSet |
| | The `selector`, `template`, `completionMode`, `completions` and failure or success policies of a Job, except the template of a suspended Job and a Helm hook that Helm deletes before creating it again (`before-hook-creation`, the default, or `hook-succeeded`) |
| | A PersistentVolumeClaim `spec` field other than the storage request and `volumeAttributesClassName`, such as `storageClassName` or `resources.limits`; a first `volumeName` binds the claim and is allowed |
| | The `roleRef` of a RoleBinding or ClusterRoleBinding |
| | The `clusterIP` of a Service, when both sides set one and neither is `ExternalName` |
| `pvc-shrink` | A lower storage request on a PersistentVolumeClaim |

The rules apply to the Kubernetes API groups only (`apps`, `batch`, core,
`rbac.authorization.k8s.io`): a custom resource reusing a kind name, such as an OpenKruise
StatefulSet, is not checked. Set `lint: false` to turn the warnings off.

The changes of the Kustomizations the comment leaves out are checked too, except with
`kustomizations: none`, which skips the Kustomization render altogether. A producer that
failed to render is not checked: its objects are left out of the diff, as the comment
warns. A warning names the producer, and its cluster when flate reports one.

Some warnings carry a note:

- an object with `kustomize.toolkit.fluxcd.io/force: enabled`, as a label or an
  annotation, in git or on the object in the cluster, under a Kustomization, or
  `fluxcd.controlplane.io/force: enabled` under a ResourceSet, is recreated by Flux;
  recreating a PersistentVolumeClaim can delete its data, and recreating a StatefulSet
  with `whenDeleted: Delete` deletes its claims;
- a Job whose version in the cluster sets `ttlSecondsAfterFinished` fails until it
  finishes and its TTL expires: Flux then creates the new one.

The Kustomization-wide `spec.force` is not read. Labels that flate leaves out of the
diff, such as `helm.sh/chart` in `volumeClaimTemplates`, are not compared either: a
chart bump that only changes them there is not flagged.

## Removed objects

An object the pull request removes reads like any other deletion in the diff, but on
merge Flux either deletes it or leaves it behind. Both are listed with the warnings
above:

| Rule | Removal |
|---|---|
| `removed` | Flux deletes an object of a `removal-kinds` kind: a HelmRelease, a ResourceSet or a pruning Kustomization no longer renders it. An object moving to another producer is flagged too: the old one may delete it before the new one applies it, and in some moves, such as out of a HelmRelease that stays, or to one renamed with the same `releaseName`, even after. So is a Kustomization, HelmRelease or ResourceSet that moves, unless `removal-kinds` is empty: its deletion takes every object it applied |
| `not-pruned` | A Kustomization that does not prune, or removed with `deletionPolicy: Orphan`, leaves the objects it no longer renders in the cluster, unmanaged: one warning per Kustomization, whatever their kind |

By default, `removal-kinds` lists the kinds whose deletion takes more with it:

- a `StatefulSet` stops its pods, and deletes its PersistentVolumeClaims with
  `whenDeleted: Delete`;
- a `PersistentVolumeClaim` can delete its data, depending on the `reclaimPolicy` of
  its volume, which is not in git;
- a `Namespace` deletes every object in it;
- a `CustomResourceDefinition` deletes every custom resource of its kind, unless a chart
  ships it in `crds/`: Helm never deletes those;
- a `NetworkPolicy` can let through traffic it denied.

Set your own list to replace it, or leave it empty to keep only the `not-pruned`
warnings:

```yaml
- uses: mydoomfr/gitops-actions/flux-diff@<sha> # v1.4.0
  with:
    path: clusters/my-cluster
    removal-kinds: StatefulSet,PersistentVolumeClaim,Namespace,Certificate
```

An object that moves is diffed once, under its new producer, `(moved from …)` in the
diff header; the row of the old one says how many objects moved out, and why it is listed.
An object rendered by two Kustomizations that one of them stops rendering may not be listed
at all: flate keeps one producer for each object.

The `prune` setting of each Kustomization is read with an extra `flate get ks`, only
when a Kustomization removes an object or loses it to another producer; for a Kustomization
it cannot list, or the one that applies the cluster path itself, the warning says the
object is deleted only if the Kustomization prunes. Not flagged:

- an object kept by `kustomize.toolkit.fluxcd.io/prune: disabled`, `reconcile: disabled`,
  `ssa: Ignore`, `helm.sh/resource-policy: keep` or, in a ResourceSet,
  `fluxcd.controlplane.io/prune: disabled`, already set on the object in the cluster:
  Flux reads it there, so adding it in the commit that removes the object does not
  protect it;
- a Helm hook a chart drops: Helm leaves it in the cluster;
- a custom resource reusing one of the default kinds, such as an OpenKruise StatefulSet;
- a CRD a chart drops, with the default `helmrelease-skip-kinds`, which leaves CRDs out
  of the HelmRelease diff.

When a whole Kustomization, HelmRelease or ResourceSet is removed, what happens to its
objects depends on whether its own producer deletes it. Deleted, a Kustomization collects
them by its `deletionPolicy` and `prune`, a HelmRelease uninstalls them, a ResourceSet
deletes them; a suspended one leaves them. Left in the cluster, it keeps them, and nothing
is flagged. With `kustomizations: none`, a removed HelmRelease is not in the diff, and its
objects are reported as deleted.

flate can list a removed Kustomization without its objects, for example when its file only
moves out of the cluster path, or to another cluster of the repository. The Kustomization
itself is then flagged `removed`, when deleting it deletes what it applied.

## Risks the pull request adds

Only what the pull request changes is flagged, so a chart bump of an already privileged
DaemonSet, such as a CNI or a CSI driver, stays quiet:

| Rule | Change |
|---|---|
| `privileged` | A container or init container becomes privileged, or is created privileged, in any object with a pod spec: Pod, workload template, CronJob, PodTemplate |
| `replicas-zero` | A Deployment, StatefulSet, ReplicaSet or ReplicationController goes to `replicas: 0`, an unset count being 1, or is created with it |
| `rbac-widened` | A ClusterRoleBinding is created, or gains subjects; one renamed, another with the same role going away, only counts the subjects it adds |

An object that moves to another producer is compared with its previous manifest, not
taken for a new one, here and for the immutable fields above. Not checked: `hostPID`, `hostNetwork`, `hostPath` volumes, added
capabilities, a RoleBinding to a powerful ClusterRole, a ClusterRole whose rules grow.

## Routine updates

A pull request whose every rendered change only bumps an image reference or a version is
labelled **Routine update** at the top of the comment, a hint that it reads quickly:

- the `image` of a container, of Helm values or of a custom resource `spec.image`, to
  another tag or digest of the same repository: another registry or repository is not
  routine;
- an `image.tag` or `image.digest` in Helm values or a custom resource spec;
- the `helm.sh/chart` and `app.kubernetes.io/version` labels;
- the `ref.tag`, `ref.digest` or `ref.semver` of an OCIRepository, the `ref.tag` or
  `ref.semver` of a GitRepository, the chart version or chart `ref` of a HelmRelease.

Anything else keeps the label off: another field, an added or removed object, a list that
grows or shrinks, a warning, an incomplete render, or `kustomizations: none`. A warning
counts even with `lint: false`: a Job image bump, for one, fails the reconciliation. The kinds
left out of the diff (`helmrelease-skip-kinds`, `kustomization-skip-kinds`) are not
compared, and the label names them.

## Incomplete renders and warnings

The comment does not say "unchanged" when flate reports that it could not render something:
it opens with a warning, and is posted even with `comment-when-unchanged: false`. Some
cases flate says nothing about are in [Limits](#limits).

| Cause | The comment lists | The check |
|---|---|---|
| A HelmRelease fails to render | the producer and the reason, except for one the pull request adds, named in the run logs only | fails |
| A Kustomization fails to render | the same | passes |
| flate rejects a setting, such as a `source-roots` name that matches no source | the message of flate | fails |
| flate does not finish within `timeout` seconds | the run cut short: its changes are missing | fails for the HelmReleases, passes for the Kustomizations |
| The `GitRepository` the cluster syncs from is pinned to a tag, a commit or a `semver` range that the checkout does not have | the ref: nothing that reads the source is rendered | passes |
| The `GitRepository` the cluster syncs from sets `recurseSubmodules` | the source: nothing that reads it is rendered, and `source-roots` does not help | passes |
| The `OCIRepository` that `gotk-sync.yaml` syncs from is pinned to a digest or a `semver` range | the source: nothing is rendered, and `source-roots` does not help | passes |
| The `path` holds no Flux object, such as after a move | that nothing was rendered | passes |
| `allow-missing-kinds: Secret` skips a source whose credentials CI lacks | the changed HelmReleases and Kustomizations left out, 10 at most | passes |

`flux-images` puts the same causes in its `notes`, and never fails on them. When the comment
holds nothing but such a cause or a warning, with no change to list, failing to post it, as
on a fork, does not fail the check.

When the Kustomization applying the cluster path fails on one side only, the objects of the
`flux bootstrap` folder are left out: flate would show them all as added or removed.

**Timeout.** flate can loop forever on some trees, such as one where a `GitRepository` on
this same repository is applied by a Kustomization next to the one reading it. Each run is
cut after `timeout` seconds, 120 by default, and there are up to three: HelmReleases,
Kustomizations, and the `prune` settings. A run that only needs more time, as a first one
that downloads every chart may, takes a higher `timeout`. On a runner without the `timeout`
command, such as an older macOS one, flate runs without a limit and a warning says so.

**A cluster pinned to a tag.** Merging changes nothing in such a cluster until the ref moves,
which is why the check passes, and why a checkout that has the tag shows no change. List the
source in `source-roots` to review the pull request anyway, see
[Sources read from the pull request](#sources-read-from-the-pull-request). Any other
source pinned this way is fetched, and rendered when the pull request changes it. Without a
`gotk-sync.yaml`, the one the cluster syncs from is told by its name, the same as its
namespace, as Flux Operator writes it.

**Warnings seen only on the pull request side.** flate renders some mistakes without an
error. Those it prints for the pull request and not for the base are listed at the top of the
comment, even when nothing renders differently; the others are left to the run logs. An older
warning can still be among them, when the pull request adds something that depends on what
its HelmRelease renders: flate then reads that HelmRelease on this side only.

| Warning | Meaning |
|---|---|
| `StaleValues` | Values set on a HelmRelease that its chart does not read, such as a typo or a key a chart bump dropped |
| `OmittedValues` | A `valuesFrom` entry left out of the values, see [Objects that only exist in the cluster](sops.md#objects-that-only-exist-in-the-cluster) |
| `UnresolvedSubstitution` | A `substituteFrom` object that cannot be read: its variables stay as they are, or empty |
| `ConflictingProducers` | Several Kustomizations or HelmReleases apply the same object with different content |
| `MissingCRD` | A ResourceSet depends on a CustomResourceDefinition that nothing in the repository applies |
| `ExternalSource` | A Kustomization reading another repository, not rendered |

They are read from flate's log, so a flate release that rewords one hides it. `lint: false`
turns them off, not the incomplete renders above.

## Flux sources

The Kustomizations of these sources are rendered from the pull request and base trees, so
the diff shows what the pull request changes in them:

- a source that nothing in the repository declares or produces, whatever its kind:
  committing the `flux-system` `GitRepository` is not required, nor a Flux Operator
  `FluxInstance` that lives only in the cluster. The chart source of a HelmRelease must
  still be declared;
- the source the cluster itself is applied from, in `gotk-sync.yaml` or in the `sync` of a
  `FluxInstance`: a `GitRepository` on a branch, whatever its name or URL, an
  `OCIRepository` without `ref` or with a plain tag, a `Bucket`;
- a second `GitRepository` pointing at this repository with only a `branch`, when its URL
  names the same repository as the `origin` remote that `actions/checkout` sets
  (`https://` or `ssh://git@`, with or without `.git`);
- the sources listed in the `source-roots` input of `flux-setup`, see
  [below](#sources-read-from-the-pull-request).

Any other source is outside the pull request: one pinned to a tag, a commit, a semver range
or a digest, one with `recurseSubmodules`, another repository or artifact. Its
Kustomizations are only rendered when the pull request changes the source or the
Kustomization itself, a version bump for example: the source is then fetched, which fails,
and the comment says so, when it needs credentials the job does not have.

- A chart stored in the repository is built with its `file://` dependencies, so a change
  to a subchart shows in the HelmRelease diff.
- `GitRepository` `spec.include` is applied, and `valuesFrom` entries with a `targetPath`
  are merged with `spec.values` in helm-controller's order.

### Sources read from the pull request

A cluster applied from a tag or a semver range shows no change at all, since merging
changes nothing in it until the next release. And nothing tells that an `OCIRepository`
holds a directory of this repository, which your CI pushes. List both in `source-roots`, as
`[<namespace>/]<source>=<directory>`, to review them as if they followed the pull request:

```yaml
- uses: mydoomfr/gitops-actions/flux-setup@<sha> # v1.4.0
  with:
    source-roots: >-
      flux-system/flux-system=.
      apps/manifests=deploy/manifests
```

The directory is what the source holds at its root, relative to the root of the repository.
Each side of the diff reads its own copy, so both need it: `flux-setup` fails when a pull
request adds or removes it.

- A name that matches no source of the cluster, or several (a `GitRepository` and an
  `OCIRepository` of the same name, or two namespaces when you leave it out), is an error:
  the check fails, and the logs say `source root selector "…" did not match a source` or
  `is ambiguous`. In a job per cluster, only give each one its own sources.
- A pinned `GitRepository` must point at this repository, as above, without
  `recurseSubmodules`, and be mapped to `.`. **Otherwise the mapping is ignored**: for the
  source of the cluster itself, the comment says that the checkout does not have the ref, as
  if it was not listed; for any other, nothing says so and its diff stays empty.
- An `OCIRepository` pinned to a digest or a semver range is not read from the pull
  request, even listed.

## Charts using CRDs

Many charts render an object only when the cluster serves its API, such as
`{{ if .Capabilities.APIVersions.Has "monitoring.coreos.com/v1" }}` around a
`ServiceMonitor`. There is no cluster here, so only the APIs listed in the
`api-versions` input of `flux-setup` are known. If an API is missing, its objects
silently drop out of the render.

The default covers Prometheus Operator, Gateway API, cert-manager and VolumeSnapshot.
The input **replaces** that list, so repeat the defaults when you add an API:

```yaml
- uses: mydoomfr/gitops-actions/flux-setup@<sha> # v1.4.0
  with:
    api-versions: >-
      monitoring.coreos.com/v1 monitoring.coreos.com/v1alpha1
      gateway.networking.k8s.io/v1 cert-manager.io/v1 snapshot.storage.k8s.io/v1
      external-secrets.io/v1
```

The CRDs a Kustomization applies are in its diff, summarized. Those a chart ships are
left out of the HelmRelease diff by default. To review them too, summarized the same way,
keep only `Secret` in `helmrelease-skip-kinds` (this replaces the former job-level
`FLATE_SKIP_KINDS` setting, still honored while the input keeps its default):

```yaml
- uses: mydoomfr/gitops-actions/flux-diff@<sha> # v1.4.0
  with:
    path: clusters/my-cluster
    helmrelease-skip-kinds: Secret
```

## Limits

- The render is offline: Helm `lookup` returns nothing, and the cluster capabilities are
  the default Kubernetes version of the [flate](https://github.com/home-operations/flate)
  release pinned in `flux-setup`, plus the `api-versions` input.
- Whether the git diff shows a Kustomization change is inferred from the files the pull
  request changes: an edited manifest under a Kustomization's path counts as shown,
  even when the same pull request also changes a shared base it uses.
- A cluster applied from a parent of the `path` input, by an `OCIRepository`, a `Bucket` or
  a `GitRepository` with another URL than this repository and not named
  `flux-system/flux-system`, has all its changed Kustomizations listed as `source`, those the
  git diff shows included.
- A Kustomization that a ResourceSet or a chart generates is in no file, so its source is
  unknown: with a path that exists in the repository, it counts as reading the pull request,
  even when it reads another repository.
- Under a Kustomization or a HelmRelease with `spec.kubeConfig`, only the objects it
  applies itself are diffed: what a Kustomization or HelmRelease among them deploys to the
  remote cluster is not. Run the action on the path of that cluster to review it.
- Images are read from `image` and `imageName` fields, and from `repository`, `image` and
  `version` set side by side (NVIDIA `ClusterPolicy`, whose driver images fail to scan: the
  operator adds the node OS to their tag). A custom resource that splits an image into
  `repository` and `tag` fields is not scanned.
- The comment can say "unchanged" although nothing was rendered when a `FluxInstance` syncs
  from an `OCIRepository` pinned to a digest (`ref: sha256:…`): flate does not report it.
- When git does not hold what applies the `path`, such as with a `FluxInstance` that lives only
  in the cluster, objects sitting directly in it, next to the Kustomizations, are not compared
  if, in the pull request or in the base, a file there is not a Kubernetes object, two have the
  same kind and name, or a Kustomization applies a subdirectory. Add a `kustomization.yaml`
  listing the files to apply, or commit the `FluxInstance`.
