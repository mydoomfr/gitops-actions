#!/usr/bin/env bash
# Usage: check.sh <flux-images output dir>
# Checks the real flate renders of the fixture change, after setup.sh and flux-images:
# every expected image and HelmRelease must be there, since flate may drop a render
# without any warning.
set -euo pipefail

images=$1
here=$(cd "$(dirname "$0")" && pwd)
lib=$here/../../lib
work=$(mktemp -d)
failures=0

check() { # <description> <command...>, its output shown on failure only
  if "${@:2}" > "$work/out" 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"
    cat "$work/out"
    failures=$((failures + 1))
  fi
}

echo "# flux-images"
check "lists the expected image pairs" \
  diff -u <(jq -S . "$here/expected/targets.json") <(jq -S . "$images/targets.json")
check "leaves no note" test ! -s "$images/notes.md"
check "runs its render step again, from the cache" "$here/render.sh" flux-images "$work"
check "renders without error" bash -c '! grep "partial=true" "$0"' "$work/outputs"

echo "# flux-diff"
check "runs its render step" "$here/render.sh" flux-diff "$work"
check "renders without error" bash -c '! grep "partial=true" "$0"' "$work/outputs"
cd "$work/flux-diff"
check "suppresses nothing" jq -e '.suppressed // [] | length == 0' hr.json
for release in traefik podinfo; do
  check "renders the $release Deployment" \
    jq -e --arg r "$release" 'any(.changes[]; .parent.name == $r and .kind == "Deployment")' hr.json
done
# flux-images runs diff all: flate 0.7.3 dropped the traefik HelmRelease (chartRef) from it, without a warning
all=$work/flux-images/all.json
check "diff all suppresses nothing" jq -e '.suppressed // [] | length == 0' "$all"
check "diff all renders the HelmReleases diff hr renders" \
  diff -u <(jq -r '[.changes[] | select(.parent.kind == "HelmRelease") | "\(.parent.name) \(.kind) \(.name)"] | unique[]' hr.json) \
  <(jq -r '[.changes[] | select(.parent.kind == "HelmRelease") | "\(.parent.name) \(.kind) \(.name)"] | unique[]' "$all")
check "renders the file:// subchart of a chart in the repository" \
  jq -e 'any(.changes[]; .parent.name == "umbrella" and .kind == "ConfigMap" and .name == "sub"
    and .old.data.greeting == "hello" and .new.data.greeting == "bonjour")' hr.json
check "renders a valuesFrom read from a SOPS Secret" \
  jq -e 'any(.changes[]; .parent.name == "podinfo" and .kind == "Deployment"
    and any(.new.spec.template.spec.containers[].env[]?; .name == "PODINFO_UI_MESSAGE" and .value == "sops-redacted"))' hr.json
# flate 0.8.1 to 0.8.3 lose every Kustomization of a patched bootstrap, without an error, when
# the pull request edits the cluster path and flate reads it from there (lib/flux-entry.sh)
check "renders a Kustomization added next to a patched bootstrap" \
  jq -e 'any(.changes[]; .parent.name == "added" and .kind == "ConfigMap" and .status == "added")' ks.json
check "substitutes a variable read from a SOPS Secret" \
  jq -e 'any(.changes[]; .parent.name == "whoami" and .kind == "Deployment"
    and .new.spec.template.metadata.labels.env == "sops-redacted")' ks.json
check "previews a second GitRepository on this repository with the pull request's files" \
  jq -e 'any(.changes[]; .parent.name == "selfsrc" and .kind == "ConfigMap"
    and .old.data.release == "one" and .new.data.release == "two")' ks.json
check "renders a remote base in git" \
  jq -e 'any(.changes[]; .parent.name == "remote-git" and .kind == "Deployment"
    and .new.spec.template.spec.containers[0].image == "ghcr.io/stefanprodan/podinfo:6.17.0")' ks.json
check "lists the prune setting of every Kustomization" \
  diff -u <(printf 'flux-system/%s true\n' added crds flux-system podinfo remote remote-git selfsrc static traefik umbrella whoami) \
  <(jq -r 'sort_by(.name)[] | "\(.namespace)/\(.name) \(.prune)"' kustomizations.json)
KS_SCOPE=scope.json KS_PRUNE=kustomizations.json HEAD_SHA=0000000 "$lib/flux-diff-comment.sh" hr.json ks.json
check "comments the chart bump" grep -q '^| `flux-system/podinfo` | `podinfo` 6.16.0 → 6.17.0 |' comment.md
check "diffs a remote resource bump" bash -c 'grep -q "^| \`flux-system/remote\` | remote \`raw.githubusercontent.com/…/6.17.0/kustomize/deployment.yaml\` |" comment.md && grep -q "^+ *image: ghcr.io/stefanprodan/podinfo:6.17.0$" comment.md'
check "diffs a remote base in git" grep -q '^| `flux-system/remote-git` | remote `github.com/…/podinfo//kustomize?ref=6.17.0` |' comment.md
check "summarizes a CRD from a shared base" bash -c 'grep -q "^| \`flux-system/crds\` | shared base or variable |" comment.md && grep -q "^| \`widgets.example.com\` | v1 (storage) | v1: +1 (\`spec.color\`) |$" comment.md'
check "diffs a component added to a kustomization" bash -c 'grep -q "^| \`flux-system/whoami\` | kustomization edited |" comment.md && grep -q "^+ *team: platform$" comment.md'
check "only counts the Kustomizations whose manifests the pull request edits" bash -c '! grep -q "^--- HelmRelease flux-system/podinfo" comment-full.md && grep -q "^_5 more Kustomizations changed exactly as the pull request diff shows._$" comment.md'
check "warns about a PVC a pruning Kustomization deletes" \
  grep -q '^| `PersistentVolumeClaim static/static-data` | `Kustomization flux-system/static` | `removed` | deleted on merge: ' comment.md
check "leaves out the values ConfigMaps of a changed HelmRelease" bash -c '! grep -q "^--- ConfigMap flux-system/traefik-values" comment-full.md'

echo "# SOPS left encrypted"
# What the placeholders prevent: flate drops an encrypted key, with a warning, so a
# valuesFrom loses its value and a substituteFrom variable empties
mkdir "$work/raw" && cd "$work/raw"
SOPS_PATTERN='' "$here/setup.sh"
check "renders with encrypted keys" "$here/render.sh" flux-diff "$work/raw"
check "renders them without error" bash -c '! grep "partial=true" outputs'
check "leaves the encrypted valuesFrom key out of the values" \
  jq -e 'any(.changes[]; .parent.name == "podinfo" and .kind == "Deployment"
    and all(.new.spec.template.spec.containers[].env[]?; .name != "PODINFO_UI_MESSAGE"))' flux-diff/hr.json
check "warns about the encrypted valuesFrom key" grep -rE '\[OmittedValues\].*podinfo' log flux-diff
check "empties a variable read from an encrypted key" \
  jq -e 'any(.changes[]; .parent.name == "whoami" and .kind == "Deployment"
    and (.new.spec.template.metadata.labels.env // "") == "")' flux-diff/ks.json
check "warns about the variable read from an encrypted key" grep -rE '\[UnresolvedSubstitution\].*CLUSTER_ENV' log flux-diff

echo "# Where Flux starts"
# The same fleet with two other layouts of the cluster path, where flate 0.8.1 to 0.8.3 lose
# Kustomizations, without an error, from the cluster path and from the bootstrap folder
layout() { # <name>, after an edit of pr/ and base/: every Kustomization must be there
  check "$1: runs its render step" "$here/render.sh" flux-diff "$PWD"
  check "$1: renders without error" bash -c '! grep "partial=true" outputs'
  check "$1: renders the same releases" diff -u <(changes "$work/flux-diff/hr.json") <(changes flux-diff/hr.json)
  check "$1: renders the same Kustomizations" diff -u <(changes "$work/flux-diff/ks.json") <(changes flux-diff/ks.json)
  check "$1: leaves the checkouts as they were" bash -c '[[ ! -e pr/.flux-entry && ! -e base/.flux-entry ]] && ! grep "flux-entry" pr/.sourceignore base/.sourceignore'
}
changes() { jq -r '.changes[] | "\(.parent.name) \(.kind) \(.name) \(.status)"' "$1" | sort -u; } # <diff.json>
mkdir "$work/patched" && cd "$work/patched"
"$here/setup.sh"
for tree in pr base; do
  yq -i 'del(.patches)' "$tree/clusters/e2e/flux-system/kustomization.yaml"
  # A mirror, for flate another repository, that leaves a file out: it would render nothing
  yq -i '(select(.kind == "GitRepository").spec.url) = "https://git.example.com/mirror/fleet"' "$tree/clusters/e2e/flux-system/gotk-sync.yaml"
  echo /README.md > "$tree/.sourceignore" && echo docs > "$tree/README.md"
  {
    printf 'resources:\n  - flux-system\n'
    (cd "$tree/clusters/e2e" && for file in *.yaml; do echo "  - $file"; done)
    printf '%s\n' 'patches:' '  - target: {kind: Kustomization, name: whoami}' '    patch: |' \
      '      - {op: add, path: /spec/timeout, value: 5m}'
  } > "$work/root.yaml"
  mv "$work/root.yaml" "$tree/clusters/e2e/kustomization.yaml"
done
layout "patched cluster path"
mkdir "$work/nosync" && cd "$work/nosync"
"$here/setup.sh"
# Kustomizations at two levels, one waiting for another of the other level
for tree in pr base; do
  rm -r "$tree/clusters/e2e/flux-system"
  mkdir "$tree/clusters/e2e/more"
  mv "$tree/clusters/e2e/static.yaml" "$tree/clusters/e2e/more/"
  yq -i '.spec.dependsOn = [{"name": "crds"}]' "$tree/clusters/e2e/more/static.yaml"
  # A file Flux does not apply, and a .sourceignore that lists what to keep, without .flux-entry
  echo 'creation_rules: []' > "$tree/clusters/e2e/.sops.yaml"
  (cd "$tree" && printf '/*\n' && printf '!/%s\n' * && echo .sops.yaml) > sourceignore && mv sourceignore "$tree/.sourceignore"
done
layout "no sync in git"
# A bootstrap that only patches its controllers, and a pull request that leaves the cluster path as
# it is: from the bootstrap folder, diff all shows nothing, without an error, when it runs first
mkdir "$work/controllers" && cd "$work/controllers"
"$here/setup.sh"
cp -R base/clusters/e2e/. pr/clusters/e2e/ && rm pr/clusters/e2e/added.yaml
for tree in pr base; do
  yq -i '.patches = [{"target": {"kind": "Deployment"}, "patch": "- {op: add, path: /spec/replicas, value: 2}"}]' \
    "$tree/clusters/e2e/flux-system/kustomization.yaml"
done
# An empty cache: flate gets it right once another command has filled it
check "patched controllers: runs the images step" env FLATE_CACHE_DIR="$PWD/cache" "$here/render.sh" flux-images "$PWD"
check "patched controllers: renders without error" bash -c '! grep "partial=true" outputs'
check "patched controllers: renders the same changes, but the Kustomization no longer added" \
  diff -u <(changes "$all" | grep -v '^added \|^flux-system Kustomization added ') <(changes flux-images/all.json)

echo "# What flate only says on stderr"
# flate does not promise to keep the text flate-notes.sh reads: a reworded warning must fail
# here, since the comment would only lose it
mkdir "$work/notes" && cd "$work/notes"
"$here/setup.sh"
yq -i 'select(.kind == "HelmRelease").spec.values.notRead = 1' pr/apps/umbrella/release.yaml
check "renders a value the chart does not read" "$here/render.sh" flux-diff "$work/notes"
check "tells the value the pull request adds" bash -c '"$1" flux-diff/hr.json flux-diff/ks.json |
  jq -e ".incomplete == [] and any(.added[]; test(\"umbrella: .*: notRead\"))"' _ "$lib/flate-notes.sh"
yq -i '(select(.kind == "GitRepository").spec.ref) = {"tag": "v0.0.0"}' pr/clusters/e2e/flux-system/gotk-sync.yaml
check "renders a cluster pinned to a tag the checkout does not have" "$here/render.sh" flux-diff "$work/notes"
check "tells the tag" bash -c '"$1" flux-diff/hr.json flux-diff/ks.json |
  jq -e ".incomplete | length == 1 and (.[0] | test(\"tag:v0.0.0\"))"' _ "$lib/flate-notes.sh"

echo
if (( failures > 0 )); then echo "$failures failure(s)"; exit 1; fi
echo "all passed"
