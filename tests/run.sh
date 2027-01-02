#!/usr/bin/env bash
# Runs the lib scripts against fixtures, with fake grype and gh binaries.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
lib=$root/lib
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0

check() { # <description> <command...>
  if "${@:2}" > /dev/null; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi
}

# Fake grype: answers from $GRYPE_FIXTURES/<sha1 of source>.json, fails otherwise
mkdir -p "$work/bin"
cat > "$work/bin/grype" << 'EOF'
#!/usr/bin/env bash
[[ $1 == db ]] && exit 0
echo "$*" >> "$GRYPE_LOG"
f=$GRYPE_FIXTURES/$(printf %s "$1" | shasum | cut -c1-12).json
[[ -f $f ]] && cat "$f"
EOF
# Fake gh: lists the comments of $GH_STATE, records PATCH and POST bodies
cat > "$work/bin/gh" << 'EOF'
#!/usr/bin/env bash
shift # api
case $1 in
  --paginate) jq -r "${4}" "$GH_STATE" ;;
  -X) echo "PATCH ${3##*/} $(cat "${5#body=@}")" >> "$GH_LOG" ;;
  *) echo "POST $(cat "${3#body=@}")" >> "$GH_LOG" ;;
esac
EOF
chmod +x "$work/bin/grype" "$work/bin/gh"
export PATH=$work/bin:$PATH GRYPE_FIXTURES=$work/grype GRYPE_LOG=$work/grype.log GH_LOG=$work/gh.log
fixtures=$root/tests/fixtures

# Grype fixtures, keyed like the fake grype reads them
vuln() { # id severity package version fix
  jq -n --arg id "$1" --arg s "$2" --arg p "$3" --arg v "$4" --arg f "$5" \
    '{vulnerability: {id: $id, severity: $s, dataSource: "https://example.com/\($id)", fix: {versions: (if $f == "" then [] else [$f] end)}},
      artifact: {name: $p, version: $v}}'
}
fixture() { mkdir -p "$GRYPE_FIXTURES"; jq -s '{matches: .}' > "$GRYPE_FIXTURES/$(printf %s "$1" | shasum | cut -c1-12).json"; }
{ vuln CVE-1 Critical libssl3 3.0 3.1; vuln CVE-1 Critical libcrypto3 3.0 3.1; vuln CVE-2 High zlib 1.2 1.3; vuln CVE-3 Medium curl 8 ""; } |
  fixture registry:docker.io/traefik@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
{ vuln CVE-2 High zlib 1.2 1.3; vuln CVE-4 High glibc 2.36 ""; vuln CVE-3 Medium curl 8 ""; } |
  fixture registry:docker.io/traefik@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
vuln CVE-5 High musl 1.2 1.3 | fixture registry:quay.io/hedgedoc/hedgedoc:1.12.0-alpine@sha256:2222222222222222222222222222222222222222222222222222222222222222
vuln CVE-6 Low busybox 1.36 "" | fixture docker-archive:/tmp/image.tar

echo "# flux-images"
mkdir "$work/flux" && cd "$work/flux"
MAX_IMAGES=20 "$lib/flux-images.sh" "$fixtures/flate-diff.json"
check "pairs a digest-only bump by repository" \
  jq -e '.[] | select(.name == "docker.io/traefik") | .old_label == "@aaaaaaa" and .new_label == "@bbbbbbb"' targets.json
check "pairs a Kustomization image bump" \
  jq -e '.[] | select(.name == "quay.io/hedgedoc/hedgedoc") | .old_source and .new_label == "1.12.0-alpine@2222222"' targets.json
check "lists a new image without an old one" \
  jq -e '.[] | select(.name == "ghcr.io/example/new") | has("old_source") | not' targets.json
check "ignores image strings outside image fields" jq -e 'map(.name) | index("ghcr.io/example/not-an-image") == null' targets.json
check "reports suppressed renders in the notes" grep -q 'apps/broken' notes.md

mkdir "$work/flux-split" && cd "$work/flux-split"
# hr and ks outputs as separate files, one a multi-cluster array, plus an empty one
jq '[{changes: [.changes[] | select(.parent.kind == "HelmRelease")], suppressed}]' "$fixtures/flate-diff.json" > hr.json
jq '{changes: [.changes[] | select(.parent.kind != "HelmRelease")]}' "$fixtures/flate-diff.json" > ks.json
: > empty.json
"$lib/flux-images.sh" hr.json ks.json empty.json
check "merges several flate outputs" bash -c "diff -q targets.json '$work/flux/targets.json' && diff -q notes.md '$work/flux/notes.md'"

mkdir "$work/flux-noop" && cd "$work/flux-noop"
echo '{"changes": [], "suppressed": []}' > diff.json
: > empty.json
"$lib/flux-images.sh" diff.json empty.json
check "no target nor note when nothing changed" bash -c '[[ $(jq length targets.json) == 0 && ! -s notes.md ]]'

mkdir "$work/flux-cap" && cd "$work/flux-cap"
MAX_IMAGES=1 "$lib/flux-images.sh" "$fixtures/flate-diff.json"
check "caps the targets and counts the rest" bash -c '[[ $(jq length targets.json) == 1 ]] && grep -q "2 more image" notes.md'

mkdir "$work/flux-pairs" && cd "$work/flux-pairs"
# One change per [parent, name, old images, new images]; [] for an added or removed object
jq -n '
  def pod($imgs): if $imgs == [] then null
    else {kind: "Deployment", spec: {template: {spec: {containers: [$imgs[0] | {name: "main", image: .}],
      initContainers: [$imgs[1:][] | {name: "init", image: .}]}}}} end;
  {changes: [
    ["pg-a", "db", ["postgres:15.1"], ["postgres:15.2"]],
    ["pg-b", "db", ["postgres:16.1"], ["postgres:16.2"]],
    ["app", "app", ["ghcr.io/ex/app:1.0", "ghcr.io/ex/app:2.0"], ["ghcr.io/ex/app:1.1", "ghcr.io/ex/app:2.1"]],
    ["svc", "old-name", ["ghcr.io/ex/svc:1.0"], []],
    ["svc", "new-name", [], ["ghcr.io/ex/svc:1.1"]],
    ["side", "side", ["ghcr.io/ex/side:1.0"], ["ghcr.io/ex/side:1.1", "ghcr.io/ex/side:1.2"]],
    ["keep", "keep", ["ghcr.io/ex/keep:1.0", "ghcr.io/ex/keep:2.0"], ["ghcr.io/ex/keep:1.0"]]
  ] | map({parent: {kind: "HelmRelease", namespace: "apps", name: .[0]}, kind: "Deployment", namespace: "apps",
      name: .[1], status: (if .[2] == [] then "added" elif .[3] == [] then "removed" else "changed" end),
      old: pod(.[2]), new: pod(.[3])}), suppressed: []}' > diff.json
"$lib/flux-images.sh" diff.json
label() { jq -r --arg n "$1" --arg l "$2" '.[] | select(.name == $n and .new_label == $l) | .old_label // "none"' targets.json; }
export -f label
check "pairs each object with its own old image" bash -c '[[ $(label postgres 15.2) == 15.1 && $(label postgres 16.2) == 16.1 ]]'
check "leaves a repository changed at several versions in one object without baseline" \
  bash -c '[[ $(label ghcr.io/ex/app 1.1) == none && $(label ghcr.io/ex/app 2.1) == none ]]'
check "pairs an image across a renamed object" bash -c '[[ $(label ghcr.io/ex/svc 1.1) == 1.0 ]]'
check "leaves one old image replaced by two new ones without baseline" \
  bash -c '[[ $(label ghcr.io/ex/side 1.1) == none && $(label ghcr.io/ex/side 1.2) == none ]]'
check "does not scan an image only removed" jq -e 'map(.name) | index("ghcr.io/ex/keep") == null' targets.json
check "explains the images left without baseline" \
  bash -c 'grep -q "ghcr.io/ex/app.: several versions" notes.md && grep -q "ghcr.io/ex/side.: several versions" notes.md && ! grep -q postgres notes.md'

mkdir "$work/flux-joined" && cd "$work/flux-joined"
# An operator CR splitting its images, whose versions change while it moves to another
# producer: one changed entry (flate 0.8.1+), or a removed and an added one
jq -n --arg d "sha256:$(printf 'a%.0s' {1..64})" '
  def cr($v; $digest): {kind: "ClusterPolicy", spec: {
    exporter: {repository: "nvcr.io/nvidia/k8s", image: "dcgm-exporter", version: $v},
    toolkit: {repository: "nvcr.io/nvidia/k8s", image: "container-toolkit", version: $digest},
    full: {repository: "nvcr.io/nvidia", image: "quay.io/ex/full:\($v)", version: "9"},
    untagged: {repository: "nvcr.io/nvidia", image: "quay.io/ex/untagged", version: $v},
    chart: {repository: "oci://ghcr.io/ex/charts", chart: "app", version: $v},
    git: {repository: "github.com/ex/app", version: $v},
    url: {repository: "https://charts.example.com", image: "app", version: $v},
    source: {url: "oci://ghcr.io/ex/app", ref: {tag: $v}}}};
  {parent: {kind: "Kustomization", name: "new"}, kind: "ClusterPolicy", name: "gpu"} as $o
  | cr("4.8.0"; "v1.20.2") as $old | cr("4.9.0"; $d) as $new
  | {changes: [$o + {status: "changed", old: $old, new: $new}]},
    {changes: [$o + {status: "removed", old: $old, new: null}, $o + {status: "added", old: null, new: $new}]}' > both.json
jq -s '.[0]' both.json > moved.json
jq -s '.[1]' both.json > split.json
"$lib/flux-images.sh" split.json
mv targets.json split-targets.json
"$lib/flux-images.sh" moved.json
check "joins an image split over repository, image and version" bash -c \
  '[[ $(label nvcr.io/nvidia/k8s/dcgm-exporter 4.9.0) == 4.8.0 && $(label nvcr.io/nvidia/k8s/container-toolkit @aaaaaaa) == v1.20.2 ]]'
check "keeps the full reference, joins no chart, git or URL" \
  jq -e 'map(.name) == ["nvcr.io/nvidia/k8s/container-toolkit", "nvcr.io/nvidia/k8s/dcgm-exporter", "quay.io/ex/full"]' targets.json
check "pairs a split image across a removed and an added entry" \
  bash -c 'grep -q dcgm-exporter:4.8.0 split-targets.json && diff targets.json split-targets.json'

echo "# cve scan and render"
mkdir "$work/cve" && cd "$work/cve"
OUT_DIR=. "$lib/cve.sh" scan "$work/flux/targets.json"
jq -n '[{name: "app", new_label: "1.0", new_source: "docker-archive:/tmp/image.tar",
  old_label: "app:0.9", old_source: "registry:ghcr.io/example/missing:0.9"}]' > single.json
OUT_DIR=. "$lib/cve.sh" scan single.json
check "names scans after the image" test -f scan-docker.io_traefik-0.json
check "passes the platform to registry sources only" \
  bash -c 'grep -q "^registry:.* --platform linux/amd64" "$GRYPE_LOG" && grep -q "^docker-archive:[^ ]* -o json" "$GRYPE_LOG"'
check "records a failed scan as null" jq -e '.ov == null and .old_label == "app:0.9"' scan-app-0.json
HEAD_SHA=abcdef0123456 RUN_URL=https://example.com/run NOTES='> note' "$lib/cve.sh" render scan-*.json
check "counts a CVE once across its packages" grep -q '| `docker.io/traefik` | `@aaaaaaa` → `@bbbbbbb` | 1 → 0 ✅ | 1 → 2 🔺 | 1 | 0 | 2 → 1 ✅ |' comment.md
check "flags the CVEs the bump adds" grep -q '🆕 \[CVE-4\]' comment.md
check "lists the CVEs the bump fixes" bash -c 'grep -A4 "^\*\*Fixed\*\*" comment.md | grep -q "CVE-1.*\`libcrypto3\` \`libssl3\`"'
check "shows a failed old scan" grep -q 'app:0.9` → `1.0` (old scan failed ⚠️)' comment.md
check "puts the notes under the heading" bash -c 'sed -n 3p comment.md | grep -q "> note"'
MAX_CHARS=500 "$lib/cve.sh" render scan-*.json
check "drops the details over MAX_CHARS" bash -c 'grep -q "too long for a comment" comment.md && ! grep -q "<details>" comment.md && grep -q "<details>" comment-full.md'
MAX_ROWS=1 RUN_URL=https://example.com/run "$lib/cve.sh" render scan-docker.io_traefik-0.json
check "lists added CVEs before the row limit" bash -c 'grep -A2 "^| CVE" comment.md | grep -q "🆕 \[CVE-4\]"'
check "links the run summary past the row limit" grep -q '^…and 1 more, see the \[run summary\](https://example.com/run)\.$' comment.md
check "keeps every row in the summary" bash -c 'grep -q "\[CVE-2\]" comment-full.md && grep -q "\[CVE-4\]" comment-full.md && ! grep -q "…and" comment-full.md'
SEVERITIES=critical "$lib/cve.sh" render scan-docker.io_traefik-0.json
check "counts fixable CVEs of the chosen severities" grep -q '| 1 → 2 🔺 | 1 | 0 | 1 → 0 ✅ |$' comment.md
check "lists only the chosen severities" bash -c 'grep -q "0 Critical, 0 fixable, 0 added, 1 fixed" comment.md && grep -q "^No Critical vulnerability\.$" comment.md'
SEVERITIES='High medium' "$lib/cve.sh" render scan-docker.io_traefik-0.json
check "lists several chosen severities" bash -c 'grep -q "3 High/Medium," comment.md && grep -q "\[CVE-3\]" comment.md'
check "rejects an unknown severity" bash -c '! SEVERITIES=urgent "$1" render scan-docker.io_traefik-0.json' _ "$lib/cve.sh"
NOTES='> warning' "$lib/cve.sh" render
check "renders notes without any scan" bash -c 'grep -q "> warning" comment.md && ! grep -q "^| Image" comment.md'
HEAD_SHA=abcdef0123456 RUN_URL=https://example.com/run "$lib/cve.sh" noop
check "says no image changed, with a link to the run" bash -c '[[ $(cat comment.md) == "### Image CVEs (abcdef0)"$'"'"'\n\n'"'"'"✅ No container image changed. See the [run](https://example.com/run)." ]]'
HEAD_SHA=abcdef0123456 TITLE=App NOOP_MESSAGE='Nothing as of {sha}.' "$lib/cve.sh" noop
check "takes a custom message and title" bash -c 'grep -q "^### App (abcdef0)$" comment.md && grep -q "^Nothing as of abcdef0\.$" comment.md'
SEVERITIES=urgent "$lib/cve.sh" noop
check "a no-op does not fail on invalid severities" grep -q '^✅ No container image changed\.$' comment.md
NOOP_MESSAGE='' RUN_URL=https://example.com/run "$lib/cve.sh" noop
check "starts an empty message with the run link" grep -q '^See the \[run\](https://example.com/run)\.$' comment.md

echo "# pr-comment"
cd "$work"
echo body > body.md
export GH_REPO=o/r PR=1 GH_STATE=$work/comments.json
echo '[{"id": 7, "user": {"login": "github-actions[bot]"}, "body": "<!-- other -->\nx"},
  {"id": 8, "user": {"login": "someone"}, "body": "<!-- cves -->\nx"}]' > comments.json
"$lib/pr-comment.sh" cves body.md --update-only
check "update-only creates nothing" test ! -s "$GH_LOG"
"$lib/pr-comment.sh" cves body.md
check "creates the comment with its marker" grep -q '^POST <!-- cves -->' "$GH_LOG"
: > "$GH_LOG"
echo '[{"id": 9, "user": {"login": "github-actions[bot]"}, "body": "<!-- cves -->\nold"}]' > comments.json
"$lib/pr-comment.sh" cves body.md
check "edits the comment carrying the marker" grep -q '^PATCH 9 <!-- cves -->' "$GH_LOG"

echo "# flux-diff"
mkdir "$work/flux-diff" && cd "$work/flux-diff"
HEAD_SHA=abcdef0123456 "$lib/flux-diff-comment.sh" "$fixtures/flate-diff.json"
check "one row per producer" bash -c 'grep -q "^| \`flux-system/traefik\` | \`traefik\` 42.3.2 |  | 1 |  |" comment.md'
check "a unified diff per producer" grep -q '^+          image: docker.io/traefik@sha256:b' comment.md
check "warns about suppressed renders" grep -q '| `apps/broken` | PR | 3 |' comment.md
echo '{"changes": [], "suppressed": []}' > empty.json
HEAD_SHA=abcdef0123456 RUN_URL=https://example.com/run "$lib/flux-diff-comment.sh" empty.json
check "writes noop when nothing changed" test -f noop
check "says the render ran and found no change" bash -c 'grep -q "^### Rendered Flux diff (abcdef0)$" comment.md && grep -q "^✅ The rendered HelmReleases and Kustomizations are unchanged\. See the \[run\](https://example.com/run)\.$" comment.md'

echo "# flux-diff with Kustomizations"
mkdir "$work/ks-diff" && cd "$work/ks-diff"
: > hr.json
HEAD_SHA=abcdef0123456 RUN_URL=https://example.com/run "$lib/flux-diff-comment.sh" hr.json "$fixtures/flate-diff-ks.json"
check "one row per Kustomization with its path" grep -q '^| `flux-system/gateway-api-crds` | — | `config/crd/experimental` | 1 | 2 |  |$' comment.md
check "diffs plain manifests" grep -q '^+          image: traefik/whoami:v1.11.0$' comment.md
check "summarizes a CRD change" grep -q '^| `httproutes.gateway.networking.k8s.io` | v1 (storage) → v1 (storage), v1beta1 | v1: +3 (`spec.rules\[\].cors`) −1 (`spec.rules\[\].legacy`) |$' comment.md
check "summarizes a new CRD" grep -q '^| `xtelemetrypolicies.gateway.networking.x-k8s.io` | new: v1alpha1 (storage) | — |$' comment.md
check "keeps raw CRD diffs out of the comment" bash -c '! grep -q "^--- CustomResourceDefinition" comment.md && grep -q "^--- CustomResourceDefinition" comment-full.md'
check "never shows a Secret value" bash -c '! grep -E "b2xkLXNlY3JldA|bmV3LXNlY3JldA|YWRtaW4|YWRkZWQta2V5|plain-token" comment-full.md'
check "flags the Secret keys that changed" bash -c 'grep -q "^+  password: <redacted, changed>$" comment.md && grep -q "^ *user: <redacted>$" comment.md && grep -q "^+  apikey: <redacted>$" comment.md'
check "leaves out the values ConfigMaps of a changed HelmRelease" bash -c '! grep -q "ConfigMap flux-system/traefik-values" comment-full.md && grep -q "^--- HelmRelease flux-system/traefik$" comment.md'
"$lib/flux-diff-comment.sh" "$work/flux-diff/empty.json" hr.json
check "writes noop when neither render changed" test -f noop
rm -f noop
MAX_CHARS=1500 RUN_URL=https://example.com/run "$lib/flux-diff-comment.sh" hr.json "$fixtures/flate-diff-ks.json"
check "links the run summary for a section over MAX_CHARS" bash -c 'grep -q "^- \`flux-system/gateway-api-crds\`: diff too long for a comment, see the \[run summary\](https://example.com/run)\.$" comment.md && grep -q "httproutes" comment-full.md'

echo "# flux-lint cases"
# tests/lint/cases.yaml: each case against the complete output of lint, so that a warning
# too many fails as well as one missing
mkdir "$work/lint" && cd "$work/lint"
yq -o json "$root/tests/lint/cases.yaml" > cases.json
# Bounded: a rule that loops on a cycle of producers must fail the suite, not hang it
if ! (ulimit -t 20; jq --unbuffered -L "$lib" -L "$root/tests/lint" -c 'include "flux-lint"; include "case";
  .[] | {name,
    got: ([case_input | lint[] | case_line] + if has("routine") then ["routine: \(case_input | routine)"] else [] end | sort),
    expect: (.expect + if has("routine") then ["routine: \(.routine)"] else [] end | sort)}' cases.json) > results.json; then
  echo "FAIL the lint stops on the case after $(tail -n 1 results.json | jq -c .name)"
  failures=$((failures + 1))
fi
while read -r result; do
  name=$(jq -r .name <<< "$result")
  if jq -e '.got == .expect' <<< "$result" > /dev/null; then
    echo "ok   $name"
  else
    echo "FAIL $name"
    diff <(jq -r '.expect[]' <<< "$result") <(jq -r '.got[]' <<< "$result") | sed 's/^/     /' || true
    failures=$((failures + 1))
  fi
done < results.json
# Every row of SEMANTICS.md is checked by a case, and every case points at a row
semantics=$(grep -oE '^\| [A-Z][0-9]+ \|' "$root/tests/lint/SEMANTICS.md" | tr -d '| ' | sort -u)
refs=$(jq -r '.[].refs[]' cases.json | sort -u)
check "checks every behavior SEMANTICS.md lists" diff <(echo "$semantics") <(echo "$refs")

echo "# flux-diff lint wiring"
# How flux-diff-comment.sh feeds the lint and shows its warnings; what each rule flags is in
# the cases above
jq -n -L "$root/tests/lint" 'include "case"; {changes: [
    {kind: "StatefulSet", name: "vct", old: {spec: {volumeClaimTemplates: [1]}}, new: {spec: {volumeClaimTemplates: [2]}}},
    {kind: "PersistentVolumeClaim", name: "shrink", old: {spec: {resources: {requests: {storage: "2Gi"}}}},
      new: {spec: {resources: {requests: {storage: "1Gi"}}}}},
    {kind: "PersistentVolumeClaim", name: "data", old: {}},
    {kind: "ConfigMap", name: "cm", old: {}},
    {kind: "ConfigMap", name: "a", parent: "Kustomization/legacy", old: {}}
  ] | map(case_change | del(.cluster)), suppressed: []}' > lint.json
jq -n '[["apps", true], ["legacy", false]] | map({cluster: "", namespace: "flux-system", name: .[0], prune: .[1]})' > prune.json
HEAD_SHA=abcdef0123456 RUN_URL=https://example.com/run KS_PRUNE=prune.json "$lib/flux-diff-comment.sh" lint.json 2> annotations.txt
check "lists the warnings at the top of the comment" bash -c \
  'grep -q "^> \[!CAUTION\]$" comment.md && [[ $(grep -c "^| \`.*\` | \`Kustomization flux-system/.*\` | \`[a-z-]*\` | " comment.md) == 4 ]] &&
  grep -qF "| \`PersistentVolumeClaim apps/shrink\` | \`Kustomization flux-system/apps\` | \`pvc-shrink\` | storage request \`2Gi\` → \`1Gi\`: a PersistentVolumeClaim can only grow |" comment.md'
check "explains each rule found once" bash -c \
  'for rule in immutable-field pvc-shrink removed not-pruned; do [[ $(grep -c "^- \`$rule\`: [a-zA-Z]" comment.md) == 1 ]] || exit 1; done'
check "annotates the run with every warning" bash -c \
  '[[ $(grep -c "^::warning title=" annotations.txt) == 4 ]] &&
  grep -qF "::warning title=not-pruned::ConfigMap apps/a (Kustomization flux-system/legacy): removed from git" annotations.txt'
mkdir broken-lib && cp "$lib"/* broken-lib/
echo 'def lint: error("broken"); def routine: error("broken");' > broken-lib/flux-lint.jq
check "a failing lint only warns and leaves the comment" bash -c \
  'KS_PRUNE=prune.json broken-lib/flux-diff-comment.sh lint.json 2> broken.txt &&
  grep -q "^::warning::the flux-diff lint failed" broken.txt && ! grep -q "CAUTION\|Routine update" comment.md &&
  grep -q "ConfigMap" comment.md'
MAX_LINT=2 RUN_URL=https://example.com/run KS_PRUNE=prune.json "$lib/flux-diff-comment.sh" lint.json 2> /dev/null
check "caps the warnings and links the rest" bash -c \
  '[[ $(grep -c "^| \`.*\` | \`Kustomization flux-system/.*\` | \`" comment.md) == 2 ]] && grep -q "^_2 more in the \[run logs\](https://example.com/run)\._$" comment.md'
"$lib/flux-diff-comment.sh" lint.json 2> /dev/null
check "hedges the removals without the prune settings" bash -c \
  'grep -qF "| \`removed\` | deleted on merge if the Kustomization prunes: " comment.md && ! grep -q "\`not-pruned\`" comment.md'
KS_PRUNE=prune.json REMOVAL_KINDS=$' Secret,\n ConfigMap\n' "$lib/flux-diff-comment.sh" lint.json 2> /dev/null
check "reads removal-kinds split on commas, spaces and newlines" bash -c \
  'grep -qF "| \`ConfigMap apps/cm\` | \`Kustomization flux-system/apps\` | \`removed\` | deleted on merge |" comment.md && ! grep -q "apps/data\`" comment.md'
KS_PRUNE=prune.json REMOVAL_KINDS='' "$lib/flux-diff-comment.sh" lint.json 2> /dev/null
check "keeps the objects left behind with an empty removal-kinds" bash -c '! grep -q "\`removed\`" comment.md && grep -q "\`not-pruned\`" comment.md'
# The pull request diff shows the edited manifest, so the Kustomization is only counted
jq -n '{"flux-system/apps": {why: "direct", source: ""}}' > direct.json
KS_SCOPE=direct.json "$lib/flux-diff-comment.sh" lint.json 2> /dev/null
check "warns about a Kustomization the comment leaves out" bash -c \
  '[[ ! -f noop ]] && grep -q "^> \[!CAUTION\]$" comment.md && grep -q "apps/vct" comment.md && ! grep -q "^--- StatefulSet" comment.md'
# flate prints the cluster on each group: the same object in two clusters keeps a row per cluster
jq '[{cluster: "staging"}, {cluster: "prod"}] | map(. + {changes: [$d[0].changes[0]], suppressed: []})' \
  --slurpfile d lint.json -n > multi-cluster.json
"$lib/flux-diff-comment.sh" multi-cluster.json 2> /dev/null
check "keeps a warning per cluster" bash -c \
  'grep -q "| \`Kustomization flux-system/apps (staging)\` |" comment.md && grep -q "| \`Kustomization flux-system/apps (prod)\` |" comment.md'
LINT=false "$lib/flux-diff-comment.sh" lint.json 2> annotations.txt
check "turns the warnings off" bash -c '! grep -q CAUTION comment.md && [[ ! -s annotations.txt ]]'
# The routine label: which changes are routine is in the cases above
jq -n -L "$root/tests/lint" 'include "case"; {changes: [
    {kind: "Deployment", old: {spec: {template: {spec: {containers: [{image: "a:1"}]}}}}, new: {spec: {template: {spec: {containers: [{image: "a:2"}]}}}}},
    {kind: "Deployment", name: "chart", parent: "HelmRelease/chart",
      old: {spec: {template: {spec: {containers: [{image: "c:1"}]}}}}, new: {spec: {template: {spec: {containers: [{image: "c:2"}]}}}}}
  ] | map(case_change | del(.cluster)), suppressed: []}' > routine.json
"$lib/flux-diff-comment.sh" routine.json 2> /dev/null
check "labels a routine update and names the kinds not compared" grep -qxF \
  '> **Routine update**: every rendered change only bumps an image or a version. Not compared: `Secret`, `CustomResourceDefinition` in HelmReleases, `Secret` in Kustomizations.' comment.md
HR_SKIP_KINDS='' SKIP_KINDS='' "$lib/flux-diff-comment.sh" routine.json 2> /dev/null
check "leaves out the kinds sentence when every kind is compared" \
  grep -qxF '> **Routine update**: every rendered change only bumps an image or a version.' comment.md
jq '.changes |= map(select(.parent.kind == "Kustomization"))' routine.json > routine-ks.json
"$lib/flux-diff-comment.sh" routine-ks.json 2> /dev/null
check "names only the kinds of the producers that changed" grep -qxF \
  '> **Routine update**: every rendered change only bumps an image or a version. Not compared: `Secret` in Kustomizations.' comment.md
check "does not label an incomplete render routine" bash -c \
  'PARTIAL=true "$1" routine.json 2> /dev/null && ! grep -q "Routine update" comment.md &&
  KS_MODE=none "$1" routine.json 2> /dev/null && ! grep -q "Routine update" comment.md &&
  jq ".suppressed = [{parent: {kind: \"HelmRelease\", name: \"a\"}, side: \"current\", count: 1, reason: \"x\"}]" routine.json > suppressed.json &&
  "$1" suppressed.json 2> /dev/null && ! grep -q "Routine update" comment.md' _ "$lib/flux-diff-comment.sh"

# kustomization-prune.sh: flate only runs when a Kustomization removes an object
cat > "$work/bin/flate" << 'EOF2'
#!/usr/bin/env bash
echo "$*" >> "$FLATE_LOG"
if [[ -n ${FLATE_OUT:-} ]]; then cat "$FLATE_OUT"; fi
exit "${FLATE_RC:-0}"
EOF2
chmod +x "$work/bin/flate"
export FLATE_LOG=$PWD/flate.log
jq '.changes |= map(select(.parent.kind == "HelmRelease"))' lint.json > hr-only.json
check "skips the listing without a Kustomization removal" bash -c \
  '[[ $("$1" hr-only.json pr/clusters/a) == "[]" && ! -s flate.log ]]' _ "$lib/kustomization-prune.sh"
jq -n '[{kind: "Kustomization", namespace: "flux-system", name: "apps", path: "./apps", prune: true}]' > single.json
check "lists the prune setting of a single cluster" bash -c \
  '[[ $(FLATE_OUT=single.json FLATE_BASE=base "$1" lint.json pr/clusters/a --allow-missing-kinds X) == "[{\"cluster\":\"\",\"namespace\":\"flux-system\",\"name\":\"apps\",\"prune\":true}]" ]] &&
  grep -qx "get ks --allow-missing-kinds X --path pr/clusters/a -o json" flate.log' _ "$lib/kustomization-prune.sh"
jq -n '[{cluster: "prod", documents: [{kind: "Kustomization", name: "apps", namespace: "flux-system", prune: false}]}]' > multi.json
check "lists the prune setting of each cluster" bash -c \
  '[[ $(FLATE_OUT=multi.json "$1" lint.json pr) == "[{\"cluster\":\"prod\",\"namespace\":\"flux-system\",\"name\":\"apps\",\"prune\":false}]" ]]' _ "$lib/kustomization-prune.sh"
check "keeps what flate lists when a Kustomization fails" bash -c \
  '[[ $(FLATE_OUT=single.json FLATE_RC=1 "$1" lint.json pr 2> err.txt) == *"\"name\":\"apps\""* ]] && grep -q "^::warning::flate could not list every" err.txt' _ "$lib/kustomization-prune.sh"
check "falls back to an empty list when flate fails" bash -c \
  '[[ $(FLATE_OUT=/dev/null "$1" lint.json pr 2> err.txt) == "[]" ]] && grep -q "^::warning::" err.txt' _ "$lib/kustomization-prune.sh"
# flate 0.8.1+: a move is one changed entry, its old producer in producerChange
jq -n -L "$root/tests/lint" 'include "case"; {changes: [
    {kind: "PersistentVolumeClaim", name: "same", parent: "Kustomization/new", from: "Kustomization/apps", old: {spec: {}}, new: {spec: {}}},
    {kind: "ConfigMap", name: "edited", parent: "Kustomization/new", from: "Kustomization/apps", old: {data: {a: "1"}}, new: {data: {a: "2"}}},
    {kind: "ConfigMap", name: "entry", from: "", old: {data: {a: "1"}}, new: {data: {a: "2"}}},
    {kind: "ConfigMap", name: "other", parent: "Kustomization/new", new: {data: {a: "1"}}}
  ] | map(case_change | del(.cluster)), suppressed: []}' > moves.json
check "lists the prune settings for a move" bash -c \
  '[[ $(FLATE_OUT=single.json "$1" moves.json pr) == *"\"name\":\"apps\""* ]]' _ "$lib/kustomization-prune.sh"
jq '.changes |= map(select(.name == "entry"))' moves.json > entry.json
: > flate.log
check "skips the listing for a move from the entry path" bash -c \
  '[[ $("$1" entry.json pr) == "[]" && ! -s flate.log ]]' _ "$lib/kustomization-prune.sh"
KS_PRUNE=prune.json "$lib/flux-diff-comment.sh" moves.json 2> /dev/null
check "counts a move in both producers" bash -c \
  'grep -qxF "| \`flux-system/new\` | — | — | 1 | 2 (2 moved in) |  |" comment.md &&
  grep -qxF "| \`flux-system/apps\` | — | — |  | 1 | 2 moved out |" comment.md &&
  grep -qF "<code>flux-system/new</code>: 1 added, 2 changed (2 moved in)</summary>" comment.md &&
  grep -qxF -- "- 2 objects moved to \`Kustomization flux-system/new\`" comment.md'
check "shows what a move changes, or that it changes nothing" bash -c \
  'grep -qxF -- "--- ConfigMap apps/edited (moved from Kustomization flux-system/apps)" comment.md &&
  grep -qxF -- "=== PersistentVolumeClaim apps/same (moved from Kustomization flux-system/apps): same manifest" comment.md'
check "warns about a move flate pairs" grep -qF \
  '| `PersistentVolumeClaim apps/same` | `Kustomization flux-system/apps` | `removed` | moves to `Kustomization flux-system/new`, deleted and recreated if `Kustomization flux-system/apps` reconciles first: ' comment.md
# Plain objects wrapped in a ResourceSet: flate names the Kustomization around it as the parent
jq -n -L "$root/tests/lint" 'include "case"; {changes: [
    {kind: "ResourceSet", name: "tenants", new: {spec: {}}},
    {kind: "ConfigMap", name: "a", from: "Kustomization/apps", to: "ResourceSet/tenants", old: {data: {a: "1"}}, new: {data: {a: "1"}}},
    {kind: "PersistentVolumeClaim", name: "b", from: "Kustomization/apps", to: "ResourceSet/tenants", old: {spec: {}}, new: {spec: {}}}
  ] | map(case_change | del(.cluster)), suppressed: []}' > wrapped.json
KS_PRUNE=prune.json "$lib/flux-diff-comment.sh" wrapped.json 2> /dev/null
check "shows a conversion to a ResourceSet in the row of its Kustomization" bash -c \
  'grep -qxF "| \`flux-system/apps\` | — | — | 1 | 2 (2 moved in) | 2 moved out |" comment.md &&
  grep -qxF -- "- 2 objects moved to \`ResourceSet flux-system/tenants\`" comment.md &&
  grep -qF "| \`Kustomization flux-system/apps\` | \`removed\` | moves to \`ResourceSet flux-system/tenants\`, " comment.md && ! grep -q "^#### ResourceSets" comment.md'
# The entry path of the cluster has neither kind nor name
jq -n -L "$root/tests/lint" 'include "case"; {changes: [
    {kind: "ConfigMap", name: "a", parent: "", old: {data: {a: "1"}}, new: {data: {a: "2"}}},
    {kind: "Deployment", parent: "HelmRelease/chart", new: {spec: {}}}
  ] | map(case_change | del(.cluster)), suppressed: []}' > entry-path.json
"$lib/flux-diff-comment.sh" entry-path.json 2> /dev/null
check "names the entry path of the cluster" bash -c \
  'grep -qx "#### Entry paths" comment.md && grep -qxF "| \`clusters/a\` | — | \`clusters/a\` |  | 1 |  |" comment.md &&
  grep -qF "<code>clusters/a</code>: 1 changed</summary>" comment.md'
rm "$work/bin/flate"
unset FLATE_LOG

echo "# Flux entry"
mkdir "$work/entry" && cd "$work/entry"
bootstrap() { # <folder> <spec.path>: what flux bootstrap writes
  mkdir -p "$1"
  printf 'resources: [gotk-components.yaml, gotk-sync.yaml]\n' > "$1/kustomization.yaml"
  printf '%s\n' 'kind: GitRepository' 'metadata: {name: flux-system}' '---' \
    'kind: Kustomization' 'metadata: {name: flux-system}' "spec: {path: \"$2\"}" > "$1/gotk-sync.yaml"
}
entry() { "$lib/flux-entry.sh" pr "$1"; }
n=0
for path in ./clusters/a clusters/a/ /clusters/a ./clusters ./ . ""; do
  n=$((n + 1))
  bootstrap "$n/clusters/a/flux-system" "$path"
  check "enters the bootstrap folder whose sync path is '$path'" \
    test "$("$lib/flux-entry.sh" "$n" clusters/a)" = "$n/clusters/a/flux-system"
done
for path in ./clusters/b ./clusters/ab ./clusters/a/flux-system; do
  n=$((n + 1))
  bootstrap "$n/clusters/a/flux-system" "$path"
  check "keeps the cluster path when the sync applies $path" test "$("$lib/flux-entry.sh" "$n" clusters/a)" = "$n/clusters/a"
done
bootstrap pr/clusters/a/flux-system ./clusters/a
check "reads the cluster path however it is written" \
  test "$(entry ./clusters/a/) $(entry clusters/a)" = "pr/clusters/a/flux-system pr/clusters/a/flux-system"
check "keeps the bootstrap folder given as the path" test "$(entry clusters/a/flux-system)" = pr/clusters/a/flux-system
check "keeps a directory of several clusters" test "$(entry clusters)" = pr/clusters
check "keeps a path without a bootstrap" test "$(entry clusters/none)" = pr/clusters/none
bootstrap pr/clusters/ns/gitops ./clusters/ns
check "enters the folder of another bootstrap namespace" test "$(entry clusters/ns)" = pr/clusters/ns/gitops
bootstrap pr/clusters/unlisted/flux-system ./clusters/unlisted
printf 'resources: [gotk-components.yaml]\n' > pr/clusters/unlisted/flux-system/kustomization.yaml
check "keeps the cluster path when the bootstrap folder leaves its sync out" test "$(entry clusters/unlisted)" = pr/clusters/unlisted
bootstrap pr/clusters/plain/flux-system ./clusters/plain
rm pr/clusters/plain/flux-system/kustomization.yaml
check "enters a bootstrap folder without a kustomization.yaml" test "$(entry clusters/plain)" = pr/clusters/plain/flux-system
bootstrap pr/flux-system ./
check "enters the bootstrap folder of a cluster at the root" test "$(entry .)" = pr/flux-system
for file in kustomization.yml Kustomization; do
  bootstrap "$file/clusters/a/flux-system" ./clusters/a
  mv "$file/clusters/a/flux-system/kustomization.yaml" "$file/clusters/a/flux-system/$file"
  sed -i.bak 's|gotk-sync|./gotk-sync|' "$file/clusters/a/flux-system/$file"
  check "enters a folder whose $file lists ./gotk-sync.yaml" \
    test "$("$lib/flux-entry.sh" "$file" clusters/a)" = "$file/clusters/a/flux-system"
  sed -i.bak 's|, ./gotk-sync.yaml||' "$file/clusters/a/flux-system/$file"
  check "keeps the cluster path when its $file leaves the sync out" \
    test "$("$lib/flux-entry.sh" "$file" clusters/a)" = "$file/clusters/a"
done
bootstrap nopath/clusters/a/flux-system x
sed -i.bak 's/^spec:.*/spec: {interval: 1h}/' nopath/clusters/a/flux-system/gotk-sync.yaml
check "takes a sync without a path for the root" test "$("$lib/flux-entry.sh" nopath clusters/a)" = nopath/clusters/a/flux-system
bootstrap two/clusters/a/a-tenant ./clusters/a/tenant
bootstrap two/clusters/a/flux-system ./clusters/a
check "prefers the folder that applies the whole cluster path" \
  test "$("$lib/flux-entry.sh" two clusters/a)" = two/clusters/a/flux-system

# A folder of its own, outside the cluster path
own() { # <description> <tree>
  check "$1" test "$("$lib/flux-entry.sh" "$2" clusters/a)" = "$2/.flux-entry"
}
patches='patches: [{path: p.yaml}]'
bootstrap own/clusters/a/flux-system ./clusters/a
printf '%s\r\n' 'resources: [flux-system]' "$patches" > own/clusters/a/kustomization.yaml
own "copies the sync out of a patched cluster path" own
check "copies it as it is" cmp own/.flux-entry/gotk-sync.yaml own/clusters/a/flux-system/gotk-sync.yaml
own "copies it again on the next call" own
for field in 'images: [{name: a, newTag: b}]' 'imageTags: [{name: a, newTag: b}]' 'replacements: [{path: r.yaml}]' 'labels: [{pairs: {a: b}, fields: [{path: spec/x}]}]'; do
  printf '%s\n' 'resources: [flux-system]' "$field" > own/clusters/a/kustomization.yaml
  own "takes ${field%%:*} for patches" own
done
printf '%s\n' 'resources: [flux-system]' 'labels: [{pairs: {a: b}}]' > own/clusters/a/kustomization.yaml
check "enters the folder of a cluster path that only adds labels" \
  test "$("$lib/flux-entry.sh" own clusters/a)" = own/clusters/a/flux-system
check "removes the copy of an earlier call" test ! -e own/.flux-entry
printf '%s\n' 'resources: [flux-system]' "$patches" | tee own/clusters/a/kustomization.yaml > /dev/null
echo "$patches" >> own/clusters/a/flux-system/kustomization.yaml
check "enters a patched folder, whose patches may be on the sync" \
  test "$("$lib/flux-entry.sh" own clusters/a)" = own/clusters/a/flux-system
# A patched folder: a copy of the sync when nothing is lost with it
folder() { # <expected entry> <description> <patches> [edit of the other tree]
  rm -rf ours theirs
  bootstrap ours/clusters/a/flux-system ./clusters/a
  printf '%s\n' "$3" >> ours/clusters/a/flux-system/kustomization.yaml
  printf '%s\n' 'kind: Deployment' 'metadata: {name: a}' > ours/clusters/a/flux-system/controller.yaml
  printf '%s\n' 'kind: Deployment' '---' "kind: 'Kustomization'" > ours/clusters/a/flux-system/sync.yaml
  cp -R ours theirs
  (cd theirs/clusters/a && eval "${4:-}")
  check "$2" test "$("$lib/flux-entry.sh" ours clusters/a theirs)" = "ours/$1"
}
copy() { folder .flux-entry "$@"; }
stay() { folder clusters/a/flux-system "$@"; }
controllers='patches: [{target: {kind: Deployment}, path: controller.yaml}]'
copy "copies the sync of a folder that patches its controllers" "$controllers"
copy "takes the kind of a target for a regular expression" 'patches: [{target: {kind: "Deployment|Service"}, patch: a}]'
copy "reads the kind of an inline patch" $'patches:\n  - patch: |\n      kind: Deployment\n      metadata: {name: a}'
copy "reads the kind of a patch file" 'patches: [{path: controller.yaml}]'
copy "reads the kind of a strategic merge patch" 'patchesStrategicMerge: [controller.yaml]'
copy "copies the sync of a folder that mirrors its images" 'images: [{name: a, newName: b}]'
copy "copies it when the cluster path changes next to the folder" "$controllers" 'echo "a: b" > app.yaml'
copy "copies it when the controllers change" "$controllers" 'echo "a: b" > flux-system/gotk-components.yaml'
stay "keeps the patches on the sync" 'patches: [{target: {kind: Deployment}, patch: a}, {target: {kind: Kustomization}, patch: a}]'
stay "keeps a patch whose expression matches the sync" 'patches: [{target: {kind: ".*"}, patch: a}]'
stay "keeps a patch on any kind" 'patches: [{target: {name: flux-system}, patch: a}]'
stay "keeps a patch on the source of the sync" 'patchesJson6902: [{target: {kind: GitRepository, name: a}, path: a}]'
stay "keeps a patch file with the sync in a second document" 'patches: [{path: sync.yaml}]'
stay "keeps a patch it cannot read" 'patches: [{path: ../none.yaml}]'
stay "keeps a folder with a component" "$controllers"$'\ncomponents: [../a]'
stay "enters the folder whose patches differ" "$controllers" 'echo "# a" >> flux-system/kustomization.yaml'
stay "enters the folder whose patch file differs" "$controllers" 'echo "# a" >> flux-system/controller.yaml'
stay "enters the folder when the kustomization.yaml above differs" "$controllers" 'echo "resources: [flux-system]" > kustomization.yaml'
stay "enters the folder when the other tree has no cluster" "$controllers" 'rm -r flux-system'
bootstrap parent/clusters/a/flux-system ./clusters
printf '%s\n' 'resources: [a]' "$patches" > parent/clusters/kustomization.yaml
own "sees the patches of the parent directory the sync applies" parent
bootstrap below/clusters/a/flux-system ./clusters/a/apps
own "copies a sync that applies a directory below" below

# No sync in git
ks() { # <file> <name> <spec.path>
  mkdir -p "${1%/*}"
  printf '%s\n' 'apiVersion: kustomize.toolkit.fluxcd.io/v1' 'kind: Kustomization' "metadata: {name: $2, namespace: flux-system}" \
    "spec: {path: $3, sourceRef: {kind: GitRepository, name: flux-system}}" > "$1"
}
keeps() { # <description>: the same tree, after an edit
  check "$1" test "$("$lib/flux-entry.sh" nosync clusters/a)" = nosync/clusters/a
}
ks nosync/clusters/a/web.yaml web ./apps/web
ks nosync/clusters/a/infra/db.yaml db ./apps/db
mkdir nosync/clusters/a/chart
printf 'resources: [web.yaml]\n' > nosync/clusters/a/chart/kustomization.yaml
ks nosync/clusters/a/chart/web.yaml web ./apps/web
mkdir nosync/clusters/a/chart/values && echo 'a: 1' > nosync/clusters/a/chart/values/values.yaml
# What a bootstrap folder keeps when git only drops the sync
mkdir nosync/clusters/a/flux-system
printf '%s\n' 'apiVersion: kustomize.config.k8s.io/v1beta1' 'kind: Kustomization' 'resources: [alerts.yaml]' \
  'commonAnnotations: {kustomize.toolkit.fluxcd.io/prune: disabled}' > nosync/clusters/a/flux-system/kustomization.yaml
printf '%s\n' 'apiVersion: notification.toolkit.fluxcd.io/v1beta3' 'kind: Alert' 'metadata: {name: flux-system}' > nosync/clusters/a/flux-system/alerts.yaml
own "makes a sync up when git holds none" nosync
check "applies the cluster path with it" bash -c '
  [[ $(yq "[.metadata.namespace, .metadata.name, .spec.path] | join(\" \")" nosync/.flux-entry/gotk-sync.yaml) == "flux-system flux-system ./clusters/a" ]]'
echo 'a: 1' > nosync/clusters/a/values.yaml
keeps "keeps a cluster path with a file Flux cannot apply"
ks nosync/clusters/a/values.yaml web ./apps/other
keeps "keeps a directory where names repeat, such as the parent of several clusters"
ks nosync/clusters/a/values.yaml self clusters/a/
keeps "keeps a cluster path one of its Kustomizations applies"
ks nosync/clusters/a/values.yaml all ./clusters
keeps "keeps a cluster path one of its Kustomizations applies a parent of"
ks nosync/clusters/a/values.yaml infra ./clusters/a/infra
keeps "keeps a cluster path one of its Kustomizations applies a part of"
ks nosync/clusters/a/values.yaml flux-system ./apps/other
keeps "keeps a cluster path with another flux-system"
printf '%s\n' 'apiVersion: source.toolkit.fluxcd.io/v1' 'kind: GitRepository' 'metadata: {name: flux-system}' > nosync/clusters/a/values.yaml
keeps "keeps a cluster path that declares its source"
printf '%s\n' 'apiVersion: fluxcd.controlplane.io/v1' 'kind: FluxInstance' 'metadata: {name: flux}' > nosync/clusters/a/values.yaml
keeps "keeps a cluster path with a FluxInstance"
echo 'a: 1' > nosync/clusters/a/values.yaml
printf '%s\n' 'resources: [web.yaml]' > nosync/clusters/a/kustomization.yaml
own "makes a sync up for a kustomization.yaml, which picks the files Flux applies" nosync
rm nosync/clusters/a/kustomization.yaml nosync/clusters/a/values.yaml
mkdir nosync/clusters/a/.github
printf 'creation_rules: []\n' | tee nosync/clusters/a/.sops.yaml > nosync/clusters/a/.github/fluxcd.io.yaml
own "makes a sync up next to files Flux ignores, such as .sops.yaml" nosync
# A source that lists what to keep: flate has to read .flux-entry too
printf '/*\n!/clusters' > nosync/.sourceignore
own "makes a sync up where .sourceignore lists what to keep" nosync
own "does it again on the next call" nosync
check "lets it through once" bash -c '[[ $(grep -c "" nosync/.sourceignore) == 3 && $(tail -n 1 nosync/.sourceignore) == "!/.flux-entry" ]]'
"$lib/flux-entry.sh" nosync
check "puts .sourceignore back" test "$(cat nosync/.sourceignore)" = $'/*\n!/clusters'
# The two trees start from the same place: against a made-up sync, one read by subdirectory would
# seem to delete every object next to the Kustomizations
against() { # <description> <other tree> <entry>
  check "$1" test "$("$lib/flux-entry.sh" nosync clusters/a "$2")" = "nosync/$3"
}
against "makes a sync up when the other tree has no cluster yet" none .flux-entry
cp -R nosync other
against "makes a sync up when the other tree gets one too" other .flux-entry
ks other/clusters/a/part.yaml infra ./clusters/a/infra
against "keeps the cluster path when the other tree has to keep it" other clusters/a
rm other/clusters/a/part.yaml
bootstrap other/clusters/a/flux-system ./clusters/a
against "makes a sync up when the other tree has a bootstrap" other .flux-entry
rm -r other/clusters/a/flux-system
printf '%s\n' 'apiVersion: fluxcd.controlplane.io/v1' 'kind: FluxInstance' 'metadata: {name: flux}' > other/clusters/a/flux.yaml
against "makes a sync up when the other tree has a FluxInstance" other .flux-entry
"$lib/flux-entry.sh" nosync

# In a repository whose .gitignore lists what to keep, flate only reads the files of the index
git -C own init -q
printf '%s\n' '/*' '!/clusters' > own/.gitignore
bootstrap own/clusters/a/flux-system ./clusters/a
own "copies the sync where git ignores it" own
check "makes flate see it" test "$(git -C own ls-files .flux-entry)" = .flux-entry/gotk-sync.yaml
"$lib/flux-entry.sh" own
check "leaves the checkout as it was" bash -c '[[ ! -e own/.flux-entry && -z $(git -C own ls-files) ]]'
# The render steps with a fake flate, on trees with a different entry
bootstrap pr/clusters/e2e/flux-system ./clusters/e2e
mkdir "$work/flate"
cat > "$work/flate/flate" << 'EOS'
#!/usr/bin/env bash
line="$1 $2"
while (( $# )); do
  case $1 in --path | --path-orig) line+=" $2" ;; esac
  shift
done
echo "$line" >> "$FLATE_LOG"
echo '{"changes": [{"status": "removed", "parent": {"kind": "Kustomization", "name": "a", "path": "a"}}]}'
EOS
chmod +x "$work/flate/flate"
# The cluster path of the base is patched: its entry is a copy
bootstrap base/clusters/e2e/flux-system ./clusters/e2e
printf '%s\n' 'resources: [flux-system]' "$patches" > base/clusters/e2e/kustomization.yaml
for action in flux-diff flux-images; do
  PATH=$work/flate:$PATH FLATE_LOG=$PWD/$action.log "$root/tests/e2e/render.sh" "$action" "$PWD/out" > /dev/null
done
check "flux-diff hands flate the entry of each tree" diff flux-diff.log - << 'EOS'
diff hr pr/clusters/e2e/flux-system base/.flux-entry
diff ks pr/clusters/e2e/flux-system base/.flux-entry
get ks pr/clusters/e2e/flux-system
EOS
check "flux-images hands flate the entry of each tree" diff flux-images.log - << 'EOS'
diff all pr/clusters/e2e/flux-system base/.flux-entry
EOS

check "the actions leave no entry in the checkouts" bash -c '[[ ! -e pr/.flux-entry && ! -e base/.flux-entry ]]'

echo "# flate runs"
mkdir "$work/flate-run" && cd "$work/flate-run"
cat > "$work/bin/flate" << 'EOF2'
#!/usr/bin/env bash
echo "$* base=${FLATE_BASE:-}" > args.txt
echo "${FLATE_SOURCE_ROOT:-}" > roots.txt
echo '{"changes": ['
echo "  [Some] warning" >&2
sleep "${FLATE_SLEEP:-0}"
echo ']}'
exit "${FLATE_RC:-0}"
EOF2
chmod +x "$work/bin/flate"
FLATE_BASE=base "$lib/flate.sh" hr diff hr --path a 2> log.txt
check "keeps the output and the stderr of flate, shown in the log too" bash -c \
  'jq -e ".changes == []" hr.json && grep -q "Some" hr.err && grep -q "Some" log.txt && [[ $(cat args.txt) == "diff hr --path a -o json base=" ]]'
check "exits as flate does" bash -c '
  FLATE_RC=1 "$1" hr diff hr 2> log.txt; [[ $? == 1 ]] && ! grep -q "::error::" log.txt && jq -e ".changes == []" hr.json' _ "$lib/flate.sh"
check "cuts a run short, without a truncated output" bash -c '
  FLATE_SLEEP=20 RENDER_TIMEOUT=1 "$1" ks diff ks 2> log.txt; [[ $? == 124 ]] &&
  grep -q "^::error::flate did not finish in 1 s (diff ks)" log.txt && grep -q "Some" log.txt &&
  [[ ! -s ks.json && $(cat ks.err) == "flate did not finish in 1 s: diff ks" ]]' _ "$lib/flate.sh"
mkdir sync
printf '%s\n' 'kind: GitRepository' 'metadata: {name: fleet, namespace: apps}' '---' 'kind: Kustomization' \
  'metadata: {name: sync, namespace: apps}' 'spec: {sourceRef: {kind: GitRepository, name: fleet}}' > sync/gotk-sync.yaml
"$lib/flate.sh" ks diff ks --path sync --path-orig sync 2> log.txt
check "leaves the name of the cluster source to flate-notes.sh, once" bash -c '[[ $(tail -1 ks.err) == "cluster source: GitRepository apps/fleet" && $(grep -c "^cluster source" ks.err) == 1 ]]'
# A mirror, for flate another repository than this one
git init -q mirror && git -C mirror remote add origin https://github.com/o/r
from_url() { # <url> <FLATE_SOURCE_ROOT> <expected>
  printf '%s\n' 'kind: GitRepository' 'metadata: {name: fleet, namespace: apps}' "spec: {url: '$1'}" '---' 'kind: Kustomization' \
    'metadata: {name: sync, namespace: apps}' 'spec: {sourceRef: {kind: GitRepository, name: fleet}}' > mirror/gotk-sync.yaml
  FLATE_SOURCE_ROOT=$2 "$lib/flate.sh" ks diff ks --path mirror --path-orig mirror 2> log.txt && [[ $(cat roots.txt) == "$3" ]]
}
check "tells flate that the source of the cluster is the checkout when its URL is another one" \
  from_url ssh://git@ssh.github.com:443/o/r '' apps/fleet=.
check "next to the source-roots input" from_url https://git.example.com/o/r other=dir other=dir:apps/fleet=.
check "unless the input has it" from_url https://git.example.com/o/r other=dir:fleet=x other=dir:fleet=x
check "or its URL is that of the checkout" from_url ssh://git@github.com/O/r.git '' ''
mkdir broken && printf '%s\n' '#!/usr/bin/env bash' "echo 'flate error: no such source' >&2; exit 1" > broken/flate && chmod +x broken/flate
check "annotates the error of flate" bash -c \
  'PATH=$PWD/broken:$PATH "$1" hr diff hr 2> log.txt; [[ $? == 1 ]] && grep -qx "::error::flate: no such source" log.txt' _ "$lib/flate.sh"
check "does not take a killed run for a timeout" bash -c \
  'FLATE_RC=137 "$1" hr diff hr 2> log.txt; [[ $? == 137 ]] && ! grep -q "did not finish" log.txt hr.err' _ "$lib/flate.sh"
check "rejects a timeout that is not a number of seconds" bash -c \
  '! RENDER_TIMEOUT=2m "$1" hr diff hr 2> log.txt && grep -q "^::error::timeout: .2m. is not" log.txt' _ "$lib/flate.sh"
mkdir bare && for tool in bash cat sed sleep; do ln -s "$(command -v "$tool")" "bare/$tool"; done
ln -s "$work/bin/flate" bare/flate
check "runs without a limit, with a warning, when timeout is missing" bash -c \
  'PATH=$PWD/bare "$BASH" "$1" hr diff hr 2> log.txt && grep -q "^::warning::no timeout command" log.txt && jq -e ".changes == []" hr.json' _ "$lib/flate.sh"
check "bounds the prune listing, which then falls back to an empty list" bash -c \
  '[[ $(FLATE_SLEEP=20 RENDER_TIMEOUT=1 "$1" "$2" pr 2> log.txt) == "[]" ]] && grep -q "did not finish in 1 s (get ks)" log.txt' _ \
  "$lib/kustomization-prune.sh" "$work/lint/lint.json"
check "every flate run of the actions has the limit" bash -c '
  ! grep -nE "^[^#]*(^|[ (!])flate (diff|get|build|test) " "$1"/*/action.yml $(ls "$1"/lib/*.sh | grep -v "/flate.sh$") &&
  [[ $(grep -c "RENDER_TIMEOUT: \${{ inputs.timeout }}" "$1/flux-diff/action.yml" "$1/flux-images/action.yml" | grep -c ":1$") == 2 ]]' _ "$root"

echo "# flate warnings"
mkdir "$work/notes" && cd "$work/notes"
echo '{"changes": [], "suppressed": []}' | tee hr.json ks.json pin.json branch.json oci.json empty.json creds.json many.json error.json > late.json
cp "$fixtures/flate-stderr.txt" ks.err
"$lib/flate-notes.sh" hr.json ks.json > notes.json
check "keeps only the warnings the pull request adds" diff <(jq -r '.added[]' notes.json) - << 'EOF2'
`ConflictingProducers`: `ConfigMap default/web: conflicting producers; using Kustomization flux-system/web: Kustomization flux-system/dup, Kustomization flux-system/web`
`MissingCRD`: `CustomResourceDefinition widgets.example.com: CRD CustomResourceDefinition widgets.example.com absent from offline inputs; accepted for ResourceSet default/rs`
`OmittedValues`: `HelmRelease default/app: required valuesFrom Secret/default/gone omitted from offline render`
`StaleValues`: `HelmRelease flux-system/loki: values not used by the chart: replcas`
EOF2
check "a second source pinned to a ref flate fetches is not an incomplete render" jq -e '.incomplete == []' notes.json
cat > pin.err << 'EOF2'
  ⚠ warnings (2)
    [SourceRefUnavailable] orig snapshot: GitRepository flux-system/flux-system: declared source ref cannot be satisfied locally; using normal source fetch
      semver:>=0.9.0, ref unavailable in this tree's repository or checkout options require fetching
    [SourceRefUnavailable] current snapshot: GitRepository clusters/a: flux-system/flux-system: declared source ref cannot be satisfied locally; using normal source fetch
      semver:>=1.0.0, <2.0.0, ref unavailable in this tree's repository or checkout options require fetching
EOF2
printf '%s\n' '    [SourceCredentialsUnavailable] orig snapshot: HelmRelease default/c: secret default/creds not found' \
  '    [SourceCredentialsUnavailable] current snapshot: HelmRelease default/c: secret default/creds not found' \
  '    [SourceCredentialsUnavailable] current snapshot: Kustomization default/k: secret default/creds not found' > creds.err
sed 's/semver:>=1.0.0, <2.0.0/branch:main/' pin.err > branch.err
external='external source OCIRepository.source.toolkit.fluxcd.io'
printf '%s\n' "    [ExternalSource] orig snapshot: Kustomization flux-system/flux-system: $external/flux-system/manifests is outside the local tree; not rendered" \
  "    [ExternalSource] current snapshot: Kustomization flux-system/flux-system: $external/flux-system/manifests is outside the local tree; not rendered" \
  "    [ExternalSource] orig snapshot: Kustomization podinfo/podinfo: $external/podinfo/podinfo is outside the local tree; not rendered" \
  "    [ExternalSource] current snapshot: Kustomization podinfo/podinfo: $external/podinfo/podinfo is outside the local tree; not rendered" \
  'cluster source: OCIRepository flux-system/manifests' > oci.err
printf '    [EmptyScan] %s snapshot: no Flux Kustomization or HelmRelease objects found under the input path\n' orig current > empty.err
for i in $(seq 100 111); do echo "    [SourceCredentialsUnavailable] current snapshot: HelmRelease default/r$i: secret default/creds not found"; done > many.err
echo 'flate did not finish in 120 s: diff hr' > late.err
echo 'flate error: source root selector "a=." did not match a source' > error.err
check "says why a render misses changes without an error" diff \
  <("$lib/flate-notes.sh" pin.json empty.json creds.json error.json late.json | jq -r '.incomplete[]') - << 'EOF2'
flate did not finish in 120 s (`diff hr`): the changes it would list are missing.
flate failed with `source root selector "a=." did not match a source`: changes may be missing.
The checkout does not have the ref `semver:>=1.0.0, <2.0.0` of the GitRepository `flux-system/flux-system`: what the cluster reads from it was not rendered. Unless it sets `recurseSubmodules`, list it in the `source-roots` input of `flux-setup` to review the pull request.
flate found no Kustomization or HelmRelease in the cluster path: nothing was rendered.
`HelmRelease default/c` was not rendered: its source cannot be fetched (`secret default/creds not found`).
`Kustomization default/k` was not rendered: its source cannot be fetched (`secret default/creds not found`).
EOF2
check "says that the OCIRepository of the cluster was not read, not that of a Kustomization" \
  test "$("$lib/flate-notes.sh" oci.json | jq -r '.incomplete[]')" = \
  "The OCIRepository \`flux-system/manifests\` the cluster is applied from is not read from the pull request, as when it is pinned to a digest or a \`semver\` range: nothing was rendered."
check "does not promise source-roots for a branch, which only submodules keep out" bash -c '
  "$1" branch.json | jq -e ".incomplete | length == 1 and (.[0] | contains(\"(\`branch:main\`), as when it sets \`recurseSubmodules\`\") and (contains(\"source-roots\") | not))"' _ "$lib/flate-notes.sh"
printf '    [EmptyScan] orig snapshot: no Flux Kustomization or HelmRelease objects found under the input path\n' > empty.err
check "a cluster the pull request creates is not an empty one" bash -c '"$1" empty.json | jq -e ".incomplete == []"' _ "$lib/flate-notes.sh"
sed 's|/flux-system: declared|/fleet: declared|' pin.err > named.err
echo '{}' > named.json
check "leaves out a pinned source that is not the one of the cluster" bash -c '"$1" named.json | jq -e ".incomplete == []"' _ "$lib/flate-notes.sh"
printf '%s\n' '    [ExternalSource] current snapshot: Kustomization flux-system/sync: external source GitRepository.source.toolkit.fluxcd.io/flux-system/fleet is outside the local tree; not rendered' \
  '    [SourceRefUnavailable] current snapshot: GitRepository podinfo/podinfo: declared source ref cannot be satisfied locally; using normal source fetch' \
  'cluster source: GitRepository flux-system/fleet' >> named.err
check "tells the ref of a cluster source with another name, once" bash -c '"$1" named.json |
  jq -e ".incomplete | length == 1 and (.[0] | contains(\"of the GitRepository \`flux-system/fleet\`\"))"' _ "$lib/flate-notes.sh"
printf '%s\n' "    [ExternalSource] current snapshot: Kustomization kustomize/flux-system: ${external/OCI/Git}/flux-system/flux-system is outside the local tree; not rendered" \
  "    [ExternalSource] current snapshot: Kustomization flux-system/app: $external/flux-system/flux-system is outside the local tree; not rendered" \
  'cluster source: GitRepository flux-system/flux-system' > folder.err
echo '{}' > folder.json
check "says that the source of the cluster was not read when flate names the folder of its sync" bash -c '"$1" folder.json |
  jq -e ".incomplete | length == 1 and (.[0] | startswith(\"The GitRepository \`flux-system/flux-system\` the cluster is applied from is not read\"))"' _ "$lib/flate-notes.sh"
check "caps the producers not rendered" bash -c '"$1" many.json |
  jq -e ".incomplete | length == 11 and (.[9] | contains(\"r109\")) and (.[10] | startswith(\"2 more \"))"' _ "$lib/flate-notes.sh"
: > odd.json
printf '    [StaleValues] current snapshot: `<b>@me` %0400d\n    [StaleValues]\n    [SourceRefUnavailable] reworded\n    []\n\xff\n' 0 > odd.err
printf '    [\033[33mStaleValues\033[0m] current snapshot: HelmRelease a/b: values not used by the chart\n      x\r\r# y\r\n' > cr.err
: > cr.json
check "keeps a warning on one line, without its colors" bash -c \
  '[[ $("$1" cr.json | jq -r ".added[]") == "\`StaleValues\`: \`HelmRelease a/b: values not used by the chart: x # y \`" ]]' _ "$lib/flate-notes.sh"
printf '    [%s] current snapshot: text\n' StaleValues OmittedValues UnresolvedSubstitution ConflictingProducers MissingCRD ExternalSource EmptyScan BootstrapAliases > cr.err
check "lists the categories a reviewer can act on" bash -c \
  '[[ $("$1" cr.json | jq -r "[.added[] | split(\"\`\")[1]] | join(\" \")") == "ConflictingProducers ExternalSource MissingCRD OmittedValues StaleValues UnresolvedSubstitution" ]]' _ "$lib/flate-notes.sh"
check "escapes and shortens a warning, and ignores the text it does not know" bash -c \
  '"$1" odd.json | jq -e ".incomplete == [] and (.added | length) == 1 and (.added[0] | length < 330 and startswith(\"\`StaleValues\`: \`\u0027<b>@me\u0027 000\"))"' _ "$lib/flate-notes.sh"
check "reads outputs without a stderr file" bash -c '[[ $("$1" "$2" | jq -c .) == "{\"incomplete\":[],\"added\":[]}" ]]' _ "$lib/flate-notes.sh" hr.json

RUN_URL=https://example.com/run "$lib/flux-diff-comment.sh" hr.json pin.json
check "never calls a cluster flate did not render unchanged" bash -c \
  '[[ ! -f noop ]] && ! grep -q "✅" comment.md && grep -q "^> \[!WARNING\]$" comment.md && grep -q "^> - The checkout does not have the ref" comment.md'
check "tells a comment without a change from the others" test -f note-only
rm -f note-only
PARTIAL=true RUN_URL=https://example.com/run "$lib/flux-diff-comment.sh" late.json hr.json
check "says a run was cut short rather than a producer failed" bash -c \
  'grep -q "^> - flate did not finish in 120 s (\`diff hr\`)" comment.md && ! grep -q "failed to render" comment.md'
check "a run cut short is not a comment without a change" test ! -f note-only
HEAD_SHA=abcdef0123456 RUN_URL=https://example.com/run "$lib/flux-diff-comment.sh" hr.json ks.json
check "names the added warnings by the side that has them" bash -c '[[ -f note-only ]] && grep -q "^> \*\*Warnings seen only on the pull request side\*\*" comment.md'
rm -f note-only
check "comments the added warnings even when nothing renders differently" bash -c \
  '[[ ! -f noop ]] && grep -q "^### Rendered Flux diff (abcdef0)$" comment.md && grep -q "^> - \`StaleValues\`: .*: replcas\`$" comment.md &&
  grep -q "^✅ The rendered HelmReleases and Kustomizations are unchanged\." comment.md && diff -q comment.md comment-full.md'
MAX_ADDED=1 RUN_URL=https://example.com/run "$lib/flux-diff-comment.sh" hr.json ks.json
check "caps the added warnings and links the rest" bash -c \
  '[[ $(grep -c "^> - \`" comment.md) == 1 ]] && grep -q "^> - _3 more in the \[run logs\](https://example.com/run)_$" comment.md'
LINT=false "$lib/flux-diff-comment.sh" hr.json ks.json
check "lint: false leaves the added warnings out" bash -c '[[ -f noop ]] && ! grep -q StaleValues comment.md'
rm -f noop
cp "$work/lint/routine.json" routine.json
"$lib/flux-diff-comment.sh" routine.json 2> /dev/null
check "labels the update routine without a warning" grep -q "Routine update" comment.md
cp ks.err routine.err
rm -f note-only
"$lib/flux-diff-comment.sh" routine.json 2> /dev/null
check "an added warning is not routine, and goes above the diff" bash -c \
  '! grep -q "Routine update" comment.md && grep -A20 "^> \[!NOTE\]$" comment.md | grep -q "^#### HelmReleases$"'
check "nor is it a comment without a change" test ! -f note-only
LINT=false "$lib/flux-diff-comment.sh" routine.json 2> /dev/null
check "nor is it routine with lint: false" bash -c '! grep -q "Routine update\|StaleValues" comment.md'
cp pin.err routine.err
"$lib/flux-diff-comment.sh" routine.json 2> /dev/null
check "nor is a cluster flate did not render" bash -c '! grep -q "Routine update" comment.md'
mkdir images && cd images
RUN_URL=https://example.com/run "$lib/flux-images.sh" ../late.json ../pin.json
check "flux-images notes a run cut short and a cluster not rendered" bash -c \
  'grep -q "^> \[!WARNING\]$" notes.md && [[ $(grep -c "^> - flate did not finish in 120 s\|^> - The checkout does not have the ref" notes.md) == 2 ]]'
"$lib/flux-images.sh" ../ks.json
check "flux-images notes no added warning" test ! -s notes.md
rm "$work/bin/flate"

echo "# Kustomization scope"
mkdir "$work/scope" && cd "$work/scope"
git init -q -b main pr
commit() { git -C pr add -A && git -C pr -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -qm "$1"; }
kustomization() { # <dir> <resource>...
  mkdir -p "pr/$1"
  { echo "resources:"; printf '  - %s\n' "${@:2}"; } > "pr/$1/kustomization.yaml"
}
mkdir -p pr/apps/whoami pr/apps/shared pr/clusters/test
echo "image: whoami:1" > pr/apps/whoami/deployment.yaml
echo "data: 1" > pr/apps/shared/configmap.yaml
kustomization apps/overlay ../shared
kustomization infra/gw https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.3/experimental-install.yaml
kustomization infra/nested github.com/example/deploy//base?ref=v1
kustomization infra/remote-base ../nested
kustomization apps/comp deployment.yaml
mkdir -p pr/infra/ssh && printf 'resources:\n  - git@github.com:example/deploy.git//base?ref=v1\n' > pr/infra/ssh/Kustomization
mkdir -p pr/apps/my.app pr/apps/myXapp && echo "a: 1" > pr/apps/my.app/cm.yaml && echo "a: 1" > pr/apps/myXapp/cm.yaml
kustomization apps/img deployment.yaml
printf 'images:\n  - name: app\n    newTag: "1"\n' >> pr/apps/img/kustomization.yaml
printf 'apiVersion: kustomize.toolkit.fluxcd.io/v1\nkind: Kustomization\nmetadata:\n  name: crds\n  namespace: flux-system\nspec:\n  path: ./config/crd\n  sourceRef:\n    kind: GitRepository\n    name: gateway-api\n' > pr/clusters/test/crds.yaml
# Kustomizations reading an OCIRepository: declared in the tree and not the source of the
# cluster path itself, it is fetched whatever the local files; undeclared, flate reads the
# working tree
cat > pr/clusters/test/oci.yaml << 'EOF2'
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata:
  name: app-artifact
  namespace: flux-system
spec:
  url: oci://ghcr.io/example/app-manifests
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: oci-app
  namespace: flux-system
spec:
  path: ./apps/whoami
  sourceRef:
    kind: OCIRepository
    name: app-artifact
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: oci-root
  namespace: flux-system
spec:
  path: ./
  sourceRef:
    kind: OCIRepository
    name: app-artifact
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: oci-undeclared
  namespace: flux-system
spec:
  path: ./apps/whoami
  sourceRef:
    kind: OCIRepository
    name: flux-system
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: oci-nons
spec:
  path: ./apps/whoami
  sourceRef:
    kind: OCIRepository
    name: app-artifact
    namespace: flux-system
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: generated
  namespace: flux-system
spec:
  path: ./
  sourceRef:
    kind: ExternalArtifact
    name: app-bundle
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: fleet-app
  namespace: flux-system
spec:
  path: ./apps/whoami
  sourceRef:
    kind: OCIRepository
    name: fleet
EOF2
# Another cluster of the repository declares the OCIRepository fleet-app reads
mkdir -p pr/clusters/prod
printf 'apiVersion: source.toolkit.fluxcd.io/v1\nkind: OCIRepository\nmetadata:\n  name: fleet\n  namespace: flux-system\nspec:\n  url: oci://ghcr.io/example/fleet\n' \
  > pr/clusters/prod/fleet.yaml
# A cluster that reads its source through a file a kustomization.yaml lists, and one whose
# Kustomization without spec.path reads the whole repository
mkdir -p pr/infra/sources pr/clusters/files pr/clusters/nopath
printf 'apiVersion: source.toolkit.fluxcd.io/v1\nkind: OCIRepository\nmetadata:\n  name: fleet-file\n  namespace: flux-system\nspec:\n  url: oci://ghcr.io/example/file\n' \
  > pr/infra/sources/oci.yaml
oci_ks() { # <name>
  printf 'apiVersion: kustomize.toolkit.fluxcd.io/v1\nkind: Kustomization\nmetadata:\n  name: %s\n  namespace: flux-system\nspec:\n  path: ./apps/whoami\n  sourceRef:\n    kind: OCIRepository\n    name: fleet-file\n' "$1"
}
oci_ks file-app > pr/clusters/files/apps.yaml
printf 'resources:\n  - ../../infra/sources/oci.yaml\n  - apps.yaml\n' > pr/clusters/files/kustomization.yaml
oci_ks root-app > pr/clusters/nopath/apps.yaml
printf 'apiVersion: kustomize.toolkit.fluxcd.io/v1\nkind: Kustomization\nmetadata:\n  name: whole\n  namespace: flux-system\nspec:\n  sourceRef:\n    kind: GitRepository\n    name: flux-system\n' \
  > pr/clusters/nopath/whole.yaml
# Two clusters declare a Kustomization of the same name: only the path tells them apart
mkdir -p pr/clusters/edge
printf 'apiVersion: kustomize.toolkit.fluxcd.io/v1\nkind: Kustomization\nmetadata:\n  name: twin\n  namespace: flux-system\nspec:\n  path: ./apps/edge\n  sourceRef:\n    kind: OCIRepository\n    name: app-artifact\n' \
  > pr/clusters/edge/twin.yaml
printf 'apiVersion: kustomize.toolkit.fluxcd.io/v1\nkind: Kustomization\nmetadata:\n  name: twin\n  namespace: flux-system\nspec:\n  path: ./apps/whoami/\n  sourceRef:\n    kind: GitRepository\n    name: flux-system\n' \
  > pr/clusters/nopath/twin.yaml
commit base
echo "image: whoami:2" > pr/apps/whoami/deployment.yaml
echo "data: 2" > pr/apps/shared/configmap.yaml
sed -i.bak 's/v1.6.3/v1.7.0/' pr/infra/gw/kustomization.yaml && rm pr/infra/gw/kustomization.yaml.bak
printf 'components:\n  - ../../components/common\n' >> pr/apps/comp/kustomization.yaml
echo "a: 2" > pr/apps/myXapp/cm.yaml
sed -i.bak 's/newTag: "1"/newTag: "2"/' pr/apps/img/kustomization.yaml && rm pr/apps/img/kustomization.yaml.bak
commit pr
git -C pr worktree add -q ../base HEAD^1
jq -n '{changes: [
  ["whoami", "apps/whoami"], ["overlay", "./apps/overlay"], ["gw", "infra/gw"],
  ["remote-base", "infra/remote-base"], ["crds", "config/crd"], ["comp", "apps/comp"], ["img", "apps/img"],
  ["ssh", "infra/ssh"], ["dotted", "apps/my.app"], ["lookalike", "apps/myXapp"], ["root", "."],
  ["oci-app", "apps/whoami"], ["oci-root", "."], ["oci-undeclared", "apps/whoami"],
  ["oci-nons", "apps/whoami"], ["generated", "."], ["fleet-app", "apps/whoami"],
  ["file-app", "apps/whoami"], ["root-app", "apps/whoami"], ["twin", "apps/whoami"]
  ] | map({kind: "ConfigMap", name: "x", parent: {kind: "Kustomization", namespace: "flux-system", name: .[0], path: .[1]}})}' > ks.json
"$lib/kustomization-scope.sh" ks.json "$PWD/pr" "$PWD/base" > scope.json
scope() { jq -e --arg k "flux-system/$1" --arg why "$2" '.[$k].why == $why' scope.json; }
check "a Kustomization the pull request edits is direct" scope whoami direct
check "a shared base change is indirect" scope overlay indirect
check "a remote resource bump is remote" bash -c 'jq -e ".[\"flux-system/gw\"] | .why == \"remote\" and (.source | test(\"v1.7.0\"))" scope.json'
check "a remote base behind a local one is remote" scope remote-base remote
check "a component added to a kustomization is edited" scope comp edited
check "an images-only kustomization bump is direct" scope img direct
check "a git@ base in a Kustomization file is remote" scope ssh remote
check "a dot in a path only matches itself" bash -c 'jq -e ".[\"flux-system/dotted\"].why == \"indirect\" and .[\"flux-system/lookalike\"].why == \"direct\"" scope.json'
check "a root path sees every kustomization file the pull request edits" scope root edited
check "a path in another Flux source is external" bash -c 'jq -e ".[\"flux-system/crds\"] == {why: \"external\", source: \"gateway-api\", path: \"config/crd\"}" scope.json'
check "a declared OCIRepository is external even where its path exists locally" \
  bash -c 'jq -e ".[\"flux-system/oci-app\"] == {why: \"external\", source: \"app-artifact\", path: \"apps/whoami\"} and .[\"flux-system/oci-root\"].why == \"external\"" scope.json'
check "an undeclared source is the working tree" scope oci-undeclared direct
check "a Kustomization without a namespace in its file is matched" scope oci-nons external
check "an ExternalArtifact is external without a declaration" scope generated external
mkdir -p empty/pr && echo '{}' > empty.json
check "without a cluster path, a source any cluster declares counts" scope fleet-app external
"$lib/kustomization-scope.sh" ks.json "$PWD/pr" "$PWD/base" clusters/test > scope-test.json
check "with a cluster path, only that cluster's declarations count" \
  jq -e '.["flux-system/fleet-app"].why == "direct" and .["flux-system/oci-app"].why == "external" and .["flux-system/crds"].why == "external"' scope-test.json
"$lib/kustomization-scope.sh" ks.json "$PWD/pr" "$PWD/base" clusters/files > scope-files.json
check "follows a file a kustomization.yaml lists" jq -e '.["flux-system/file-app"].why == "external"' scope-files.json
"$lib/kustomization-scope.sh" ks.json "$PWD/pr" "$PWD/base" clusters/nopath > scope-nopath.json
check "follows a Kustomization without spec.path to the repository root" jq -e '.["flux-system/root-app"].why == "external"' scope-nopath.json
check "of two Kustomizations with the same name, the one with the same path counts" \
  jq -e '.["flux-system/twin"].why == "direct"' scope-nopath.json
"$lib/kustomization-scope.sh" ks.json "$PWD/pr" "$PWD/base" clusters/nope > scope-nope.json 2> nope.err
check "reads the whole tree, with a warning, for a missing cluster path" \
  bash -c 'grep -q "::warning::.*clusters/nope" nope.err && diff -q scope.json scope-nope.json'
check "a tree without Flux objects gives an empty scope" bash -c '[[ $("$0" empty.json "$PWD/empty/pr" "$PWD/empty/pr") == "{}" ]]' "$lib/kustomization-scope.sh"

# What flate 0.8.3 reads for own-app, whose files the pull request edits: the two trees
# (direct), or something the git diff does not show (external)
git -C pr remote add origin https://github.com/example/fleet
mkdir -p pr/clusters/own base/clusters/own
jq -n '{changes: [{parent: {kind: "Kustomization", namespace: "flux-system", name: "own-app", path: "apps/whoami"}}]}' > own.json
own_source() { # <kind> <spec> <path applied from the source> <path of own-app>
  printf 'apiVersion: source.toolkit.fluxcd.io/v1\nkind: %s\nmetadata:\n  name: own\n  namespace: flux-system\nspec: {%s}\n' "$1" "$2"
  printf -- '---\napiVersion: kustomize.toolkit.fluxcd.io/v1\nkind: Kustomization\nmetadata:\n  name: %s\n  namespace: flux-system\nspec:\n  path: %s\n  sourceRef:\n    kind: %s\n    name: own\n' \
    own-sync "$3" "$1" own-app "$4" "$1"
}
own() { # <why> <kind> <spec> [<spec in base>], APPLIED and APP_PATH overriding the paths
  own_source "$2" "$3" "${APPLIED-./clusters/own}" "${APP_PATH-./apps/whoami}" > pr/clusters/own/sync.yaml
  own_source "$2" "${4-$3}" "${APPLIED-./clusters/own}" "${APP_PATH-./apps/whoami}" > base/clusters/own/sync.yaml
  "$lib/kustomization-scope.sh" "${KS-own.json}" "$PWD/pr" "$PWD/base" clusters/own | jq -e --arg why "$1" '.["flux-system/own-app"].why == $why'
}
# The same with the cluster path applied from elsewhere, with the root of the source applied,
# and with FLATE_SOURCE_ROOT
second() { APPLIED=./infra own "$@"; }
at_root() { APPLIED=./ own "$@"; }
mapped() { FLATE_SOURCE_ROOT=$1 second "${@:2}"; }
fleet='url: https://github.com/example/fleet.git' other='url: https://github.com/example/other' oci='url: oci://ghcr.io/example/fleet'
bucket='endpoint: s3.example.com, bucketName'
check "the OCIRepository applying the cluster path is the working tree" own direct OCIRepository "$oci"
check "so is one with a plain tag" own direct OCIRepository "$oci, ref: {tag: latest}"
check "a semver OCIRepository is external" own external OCIRepository "$oci, ref: {semver: 1.x}"
check "a digest OCIRepository is external" own external OCIRepository "$oci, ref: {tag: latest, digest: 'sha256:aaaa'}"
check "the Bucket applying the cluster path is the working tree" own direct Bucket "$bucket: fleet"
check "a Bucket with a slash in its name is external" own external Bucket "$bucket: fleet/prod"
check "the GitRepository applying the cluster path is the working tree, whatever its URL" own direct GitRepository "$other, ref: {branch: main}"
check "a GitRepository pinned to a tag is external" own external GitRepository "$fleet, ref: {tag: v1}"
check "a GitRepository pinned to a commit is external" own external GitRepository "$fleet, ref: {branch: main, commit: abcd}"
check "a GitRepository with submodules is external" own external GitRepository "$fleet, recurseSubmodules: true"
check "a source pinned on the base side only is external" own external GitRepository "$fleet, ref: {branch: main}" "$fleet, ref: {tag: v1}"
check "a second GitRepository on this repository is the working tree" second direct GitRepository "url: 'ssh://git@github.com/Example/fleet', ref: {branch: main}"
check "so is one with a scp URL" second direct GitRepository "url: 'git@github.com:example/fleet.git', ref: {name: refs/heads/main}"
check "a GitRepository on another repository is external, even where its path exists locally" second external GitRepository "$other, ref: {branch: main}"
check "a second OCIRepository is external" second external OCIRepository "$oci"
check "an OCIRepository whose root is applied is external" at_root external OCIRepository "$oci"
check "a mapped OCIRepository is the working tree" mapped flux-system/own=. direct OCIRepository "$oci"
check "a mapping of another namespace does not count" mapped apps/own=. external OCIRepository "$oci"
check "a mapped GitRepository is the working tree, even pinned" mapped x=y:own=. direct GitRepository "$fleet, ref: {tag: v1}"
check "a mapped pinned GitRepository on another repository is external" mapped own=. external GitRepository "$other, ref: {tag: v1}"
check "a pinned GitRepository mapped to a directory is external" mapped own=apps external GitRepository "$fleet, ref: {tag: v1}"
jq '.changes[].parent.path = "whoami"' own.json > own-dir.json
in_directory() { KS=own-dir.json APP_PATH=./whoami mapped own=./apps/ "$@"; }
check "a path is looked up in the mapped directory" in_directory direct OCIRepository "$oci"
own_source GitRepository "$fleet" ./clusters/own ./apps/whoami | yq 'select(.metadata.name == "own-sync") | .metadata.name = "other"' \
  > pr/clusters/own/other.yaml
check "of two sources applying the cluster path, neither is taken for the working tree" own external OCIRepository "$oci"
rm pr/clusters/own/other.yaml
flux_instance() { # <why> <ref> <ref in base> [<kind> <url>]
  local tree ref=$2 kind=${4:-GitRepository} url=${5:-https://github.com/example/fleet}
  for tree in pr base; do
    printf 'apiVersion: fluxcd.controlplane.io/v1\nkind: FluxInstance\nmetadata:\n  name: flux\n  namespace: flux-system\nspec:\n  sync: {kind: %s, name: own, url: "%s", ref: "%s", path: clusters/own}\n' "$kind" "$url" "$ref" \
      > "$tree/clusters/own/instance.yaml"
    own_source "$kind" "$fleet" ./clusters/own ./apps/whoami | sed '1,/^---/d' > "$tree/clusters/own/sync.yaml"
    ref=$3
  done
  "$lib/kustomization-scope.sh" own.json "$PWD/pr" "$PWD/base" clusters/own | jq -e --arg why "$1" '.["flux-system/own-app"].why == $why'
}
check "the sync of a FluxInstance on a branch is the working tree" flux_instance direct refs/heads/main refs/heads/main
check "the sync of a FluxInstance on a tag is external" flux_instance external refs/tags/v2 refs/tags/v1
check "the sync of a FluxInstance on an artifact tag is the working tree" flux_instance direct latest latest OCIRepository oci://ghcr.io/example/fleet
check "the sync of a FluxInstance on a digest is external" flux_instance external sha256:0b sha256:0a OCIRepository oci://ghcr.io/example/fleet
check "a semver GitRepository is external" own external GitRepository "$fleet, ref: {semver: 1.x}"
rm pr/clusters/own/instance.yaml base/clusters/own/instance.yaml
# The bootstrap is not committed: flate takes GitRepository flux-system/flux-system for the working tree
main_source() { # <why> <spec>
  local tree
  for tree in pr base; do
    own_source GitRepository "$2" ./infra ./apps/whoami | sed 's/name: own$/name: flux-system/' > "$tree/clusters/own/sync.yaml"
  done
  "$lib/kustomization-scope.sh" own.json "$PWD/pr" "$PWD/base" clusters/own | jq -e --arg why "$1" '.["flux-system/own-app"].why == $why'
}
check "GitRepository flux-system is the working tree, even when nothing applies the cluster path" main_source direct "$other, ref: {branch: main}"
check "unless it is pinned" main_source external "$other, ref: {tag: v1}"

# The Kustomizations objects leave, whose path flate does not give
left() { # <jq filter> [<path of own-app in the pull request>], its base path being ./apps/shared, left by an object now in whoami
  local tree path=${2-./apps/shared}
  for tree in pr base; do
    own_source GitRepository "$fleet" ./clusters/own "$path" > "$tree/clusters/own/sync.yaml"
    path=./apps/shared
  done
  "$lib/kustomization-scope.sh" left.json "$PWD/pr" "$PWD/base" clusters/own | jq -e "$1"
}
jq -n '{namespace: "flux-system", kind: "Kustomization"} as $ks | {changes: [
  {parent: ($ks + {name: "whoami", path: "apps/whoami"}), producerChange: {from: ($ks + {name: "own-app", path: ""}), to: ($ks + {name: "whoami", path: ""})}},
  {parent: ($ks + {name: "whoami", path: "apps/whoami"}), producerChange: {from: {kind: "HelmRelease", namespace: "flux-system", name: "chart"}, to: $ks}}]}' > left.json
check "a Kustomization an object leaves has its path and reason" left '. == {
  "flux-system/own-app": {why: "direct", source: "", path: "apps/shared"}, "flux-system/whoami": {why: "direct", source: "", path: "apps/whoami"}}'
check "one the pull request points elsewhere is edited, at its path of the base" left \
  '.["flux-system/own-app"] == {why: "edited", source: "", path: "apps/shared"}' ./apps/whoami
own_source GitRepository "$fleet" ./clusters/own ./apps/shared > base/clusters/own/sync.yaml
rm pr/clusters/own/sync.yaml
check "so is one the pull request removes" bash -c '"$1" left.json "$PWD/pr" "$PWD/base" clusters/own | jq -e ".[\"flux-system/own-app\"].why == \"edited\""' _ "$lib/kustomization-scope.sh"
# Generated by a ResourceSet or a chart: no file says what it applies
mkdir -p made-up/pr/clusters/a && git init -q -b main made-up/pr
for value in 1 2; do
  echo "a: $value" > made-up/pr/clusters/a/cm.yaml
  git -C made-up/pr add -A && git -C made-up/pr -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -qm "$value"
done
git -C made-up/pr worktree add -q ../base HEAD^1
jq '.changes[].parent.path = ""' own.json > made-up.json
check "a Kustomization no file declares, without a path, is not direct" bash -c \
  '"$1" made-up.json "$PWD/made-up/pr" "$PWD/made-up/base" clusters/a | jq -e ".[\"flux-system/own-app\"].why == \"indirect\""' _ "$lib/kustomization-scope.sh"
jq -n '[["clusters/test", "oci-app"], ["clusters/nopath", "twin"]] | map({cluster: .[0], changes: [{parent: {kind: "Kustomization",
  namespace: "flux-system", name: .[1], path: "apps/whoami"}}]})' > clusters.json
check "names the cluster of each Kustomization of several clusters" bash -c \
  '"$1" clusters.json "$PWD/pr" "$PWD/base" clusters | jq -e "keys == [\"clusters/nopath flux-system/twin\", \"clusters/test flux-system/oci-app\"]"' _ "$lib/kustomization-scope.sh"

echo "# Source roots"
mkdir -p "$work/roots/pr/apps" "$work/roots/base/apps" && cd "$work/roots"
printf 'kind: OCIRepository\nmetadata:\n  name: fleet\n' > pr/apps/source.yaml
roots() { "$lib/source-roots.sh" "$1" 2> err.txt; }
check "prints nothing by default" bash -c '[[ -z $("$1" "") ]]' _ "$lib/source-roots.sh"
check "joins the source roots with colons" bash -c '[[ $("$1" "$2" 2> err.txt) == flux-system/fleet=.:fleet=apps ]] && [[ ! -s err.txt ]]' _ \
  "$lib/source-roots.sh" $'flux-system/fleet=.\n  fleet=apps\n'
refused() { ! roots "$1" && grep -q "^::error::source-roots: .*$2" err.txt; }
check "refuses a directory without a source" refused apps 'got "apps"'
check "refuses a colon-separated list" refused fleet=.:other=apps 'got "fleet=.:other=apps"'
check "refuses an absolute directory" refused fleet=/apps 'relative to the repository root'
check "refuses a directory outside the repository" refused fleet=../base 'relative to the repository root'
mkdir pr/new base/old
check "refuses a directory one side does not have" refused fleet=new 'not found in base/'
check "whichever side it is" refused fleet=old 'not found in pr/'
check "warns about a source no file names" bash -c '[[ $("$1" flet=. 2> err.txt) == flet=. ]] && grep -q "^::warning::.*\"flet\"" err.txt' _ "$lib/source-roots.sh"

echo "# flux-diff with the Kustomization scope"
mkdir "$work/ks-scope" && cd "$work/ks-scope"
: > hr.json
jq -n '{"flux-system/gateway-api-crds": {why: "external", source: "gateway-api"}, "flux-system/app": {why: "indirect", source: ""},
  "flux-system/flux-system": {why: "direct", source: ""}, "flux-system/traefik": {why: "direct", source: ""},
  "flux-system/whoami": {why: "direct", source: ""}}' > scope.json
KS_SCOPE=scope.json "$lib/flux-diff-comment.sh" hr.json "$fixtures/flate-diff-ks.json"
check "says why a Kustomization is shown" bash -c 'grep -q "^| \`flux-system/gateway-api-crds\` | source \`gateway-api\` |" comment.md && grep -q "^| \`flux-system/app\` | shared base or variable |" comment.md'
check "only counts what the pull request diff shows" bash -c '! grep -q "whoami" comment-full.md && grep -q "^_3 more Kustomizations changed exactly as the pull request diff shows._$" comment.md'
KS_SCOPE=scope.json KS_MODE=all "$lib/flux-diff-comment.sh" hr.json "$fixtures/flate-diff-ks.json"
check "shows every Kustomization in all mode" bash -c 'grep -q "^| \`flux-system/whoami\` | edited here |" comment.md && ! grep -q "more Kustomization" comment.md'
KS_SCOPE=scope.json KS_MODE=remote,source "$lib/flux-diff-comment.sh" hr.json "$fixtures/flate-diff-ks.json"
check "lists only the chosen reasons" bash -c 'grep -q "^| \`flux-system/gateway-api-crds\` |" comment.md && ! grep -q "^| \`flux-system/app\` |" comment.md'
check "counts the Kustomizations a reason list leaves out" bash -c 'grep -q "^_1 more Kustomization changed, left out by the \`kustomizations\` input._$" comment.md && grep -q "^_3 more Kustomizations changed exactly as the pull request diff shows._$" comment.md'
check "rejects an unknown kustomizations value" bash -c '! KS_SCOPE=scope.json KS_MODE=remote,bogus "$1" hr.json "$2" 2> err.txt && grep -q "unknown value .bogus." err.txt' _ "$lib/flux-diff-comment.sh" "$fixtures/flate-diff-ks.json"
rm -f noop
KS_SCOPE=scope.json KS_MODE=none "$lib/flux-diff-comment.sh" "$fixtures/flate-diff.json" "$fixtures/flate-diff-ks.json"
check "lists no Kustomization with none" bash -c '! grep -q "^#### Kustomizations" comment.md && grep -q "^#### HelmReleases" comment.md'
jq '.changes |= map(if .name == "xtelemetrypolicies.gateway.networking.x-k8s.io" then .status = "removed" | .old = .new | .new = null
    elif .kind == "Secret" then .status = "added" | .old = null else . end)' "$fixtures/flate-diff-ks.json" > removed.json
"$lib/flux-diff-comment.sh" hr.json removed.json
check "summarizes a removed CRD" grep -q '^| `xtelemetrypolicies.gateway.networking.x-k8s.io` | removed | — |$' comment.md
check "never shows the values of an added Secret" bash -c '! grep -E "bmV3LXNlY3JldA|YWRtaW4|YWRkZWQta2V5|new-plain-token" comment-full.md && grep -q "^+  password: <redacted>$" comment.md'
# flate >= 0.8 pairs a generator-renamed object into one change named after the new
# object, the old name only in .old.metadata.name
jq '(.changes | map(select(.name == "traefik-values-aaaa")) | first) as $old
  | .changes |= (map(select(.name != "traefik-values-aaaa")
      | if .name == "traefik-values-bbbb" then .status = "changed" | .old = $old.old else . end)
    + [{kind: "Secret", namespace: "app", name: "app-env-bbbb", status: "changed",
        parent: {kind: "Kustomization", namespace: "flux-system", name: "env", path: "apps/env"},
        old: {apiVersion: "v1", kind: "Secret", metadata: {name: "app-env-aaaa", namespace: "app"},
          data: {TOKEN: "b2xkLXRva2Vu", USER: "dXNlcg=="}},
        new: {apiVersion: "v1", kind: "Secret", metadata: {name: "app-env-bbbb", namespace: "app"},
          data: {TOKEN: "bmV3LXRva2Vu", USER: "dXNlcg=="}}}])' "$fixtures/flate-diff-ks.json" > paired.json
"$lib/flux-diff-comment.sh" hr.json paired.json
check "leaves out a paired values ConfigMap of a changed HelmRelease" bash -c '! grep -q "ConfigMap flux-system/traefik-values" comment-full.md && grep -q "^| \`flux-system/traefik\` | — | \`infra/traefik\` |  | 1 |  |$" comment.md'
check "counts a paired generated Secret as one change" grep -q '^| `flux-system/env` | — | `apps/env` |  | 1 |  |$' comment.md
check "flags the keys of a paired generated Secret that changed" bash -c 'grep -q "^+  TOKEN: <redacted, changed>$" comment.md && grep -q "^ *USER: <redacted>$" comment.md && grep -q "^+  name: app-env-bbbb$" comment.md && ! grep -E "b2xkLXRva2Vu|bmV3LXRva2Vu|dXNlcg" comment-full.md'
jq '[., {changes: [.changes[] | select(.kind == "Deployment") | .parent.name = "whoami-prod"]}]' "$fixtures/flate-diff-ks.json" > multi.json
"$lib/flux-diff-comment.sh" hr.json multi.json
check "merges multi-cluster Kustomization outputs" bash -c 'grep -q "^| \`flux-system/whoami\` |" comment.md && grep -q "^| \`flux-system/whoami-prod\` |" comment.md'
jq '.suppressed = [{parent: {kind: "Kustomization", namespace: "flux-system", name: "broken"}, side: "current", count: 2, reason: "remote resource unreachable"}]' \
  "$fixtures/flate-diff-ks.json" > suppressed.json
PARTIAL=true RUN_URL=https://example.com/run "$lib/flux-diff-comment.sh" hr.json suppressed.json
check "warns about a Kustomization that failed to render" bash -c 'grep -q "^> Some HelmReleases or Kustomizations failed to render" comment.md && grep -q "^| \`flux-system/broken\` | PR | 2 | \`remote resource unreachable\` |$" comment.md'
jq 'with_entries(.value.why = "direct")' scope.json > direct.json
KS_SCOPE=direct.json "$lib/flux-diff-comment.sh" hr.json "$fixtures/flate-diff-ks.json"
check "writes noop when the pull request diff shows everything" test -f noop
check "says what the pull request diff already shows" bash -c 'grep -q "^✅ No rendered change beyond what the pull request diff shows\.$" comment.md && grep -q "^_5 more Kustomizations changed exactly as the pull request diff shows\._$" comment.md'
KS_SCOPE=scope.json KS_MODE=none "$lib/flux-diff-comment.sh" hr.json "$fixtures/flate-diff-ks.json"
check "never calls changes the input leaves out unchanged" bash -c 'grep -q "^✅ No rendered change to list\.$" comment.md && grep -q "left out by the \`kustomizations\` input" comment.md'

# An object that leaves a Kustomization for another one: the pull request diff does not
# show that the first stops rendering it, unless both are direct
move() { # <why of the old producer> <why of the new one> [VAR=value]...
  rm -f noop
  jq -n --arg from "$1" --arg to "$2" '{"flux-system/a": {why: $from, source: "", path: "apps/a"}, "flux-system/b": {why: $to, source: "", path: "apps/b"}}' > move-scope.json
  env KS_SCOPE=move-scope.json "${@:3}" "$lib/flux-diff-comment.sh" move.json
}
jq -n '{apiVersion: "v1", kind: "Service", metadata: {name: "web", namespace: "apps"}} as $object
  | {kind: "Kustomization", namespace: "flux-system", name: "a", path: ""} as $a | {kind: "Kustomization", namespace: "flux-system", name: "b", path: "apps/b"} as $b
  | {changes: [{kind: "Service", namespace: "apps", name: "web", status: "changed", parent: $b,
      producerChange: {from: $a, to: ($b + {path: ""})}, old: ($object + {spec: {type: "LoadBalancer"}}), new: ($object + {spec: {type: "ClusterIP"}})}]}' > move.json
move indirect direct
check "lists an object a listed Kustomization loses to a direct one, with the reason and path of both" bash -c \
  '[[ ! -f noop ]] && grep -q "^| \`flux-system/a\` | shared base or variable | \`apps/a\` |  |  | 1 moved out |$" comment.md &&
  grep -q "^| \`flux-system/b\` | edited here | \`apps/b\` |  | 1 (1 moved in) |  |$" comment.md && ! grep -q "more Kustomization" comment.md'
move direct edited
check "lists an object a listed Kustomization takes from a direct one" bash -c \
  '[[ ! -f noop ]] && grep -q "^| \`flux-system/a\` | edited here | \`apps/a\` |  |  | 1 moved out |$" comment.md'
move direct direct
check "only counts a move the pull request diff shows on both sides" bash -c \
  '[[ -f noop ]] && grep -q "^_2 more Kustomizations changed exactly as the pull request diff shows._$" comment.md'
move indirect indirect KS_MODE=none
check "lists no move with none" test -f noop
rm -f noop

# Two clusters with the same Kustomization
jq '.changes[0] as $change | ["clusters/prod", "clusters/staging"] | map({cluster: ., changes: [$change | del(.producerChange)],
  suppressed: [{parent: {kind: "Kustomization", namespace: "flux-system", name: "c"}, side: "current", count: 1, reason: "x"}]})' move.json > two-clusters.json
echo '{"clusters/prod flux-system/b": {"why": "indirect", "source": "", "path": "apps/b"}, "clusters/staging flux-system/b": {"why": "direct", "source": "", "path": "apps/b"}}' > two-scope.json
KS_SCOPE=two-scope.json KS_MODE=all "$lib/flux-diff-comment.sh" two-clusters.json
check "gives each cluster its row" bash -c \
  'grep -q "^| \`flux-system/b (clusters/prod)\` | shared base or variable |" comment.md && grep -q "^| \`flux-system/b (clusters/staging)\` | edited here |" comment.md &&
  grep -q "^| \`flux-system/c (clusters/prod)\` | PR |" comment.md'

# The Kustomization applying clusters/a fails on one side: flate credits the bootstrap
# folder to the entry path on that side
failed_entry() { # <side> <status> <path of the failed Kustomization> <path of the entry>
  jq -n --arg side "$1" --arg status "$2" --arg path "$3" --arg entry "$4" '
    {apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: {name: "crb"},
      roleRef: {kind: "ClusterRole", name: "cluster-admin"}, subjects: [{kind: "User", name: "eve"}]} as $crb
    | {apiVersion: "apps/v1", kind: "Deployment", metadata: {name: "d"}, spec: {template: {spec: {containers: [{name: "c", image: "ghcr.io/ex/c:1"}]}}}} as $deployment
    | {changes: ([$crb, $deployment] | map({kind, name: .metadata.name, status: $status, parent: {kind: "", name: "", path: $entry}}
        + (if $status == "added" then {old: null, new: .} else {old: ., new: null} end))),
      suppressed: [{parent: {kind: "Kustomization", namespace: "flux-system", name: "flux-system", path: $path}, side: $side, count: 9,
        reason: "kustomize build: `x`\r\na|b"}]}' > failed.json
  "$lib/flux-diff-comment.sh" failed.json 2> /dev/null
  "$lib/flux-images.sh" failed.json
}
listed_entry() { grep -q "ClusterRoleBinding" comment.md && jq -e 'length == '"$1" targets.json; }
hidden_entry() { ! grep -q "ClusterRoleBinding\|rbac-widened" comment.md && jq -e '. == []' targets.json; }
failed_entry current added clusters/a clusters/a/flux-system
check "leaves out the bootstrap objects a failed cluster path seems to add" hidden_entry
check "keeps the reason of a failure in a code span" bash -c \
  'grep -qF "| \`kustomize build: '"'x'"' a\\|b\` |" comment.md && grep -qF -- "\`flux-system/flux-system\`: \`kustomize build: '"'x'"' a|b\`" notes.md'
failed_entry orig removed ./clusters/a clusters/a/flux-system
check "or to remove" bash -c '! grep -q ClusterRoleBinding comment.md'
failed_entry current added clusters/a clusters/a
check "keeps the objects of the cluster path itself" listed_entry 1
failed_entry current added apps/b clusters/a/flux-system
check "keeps them when another Kustomization fails" listed_entry 1
failed_entry orig added clusters/a clusters/a/flux-system
check "keeps them when the other side fails" listed_entry 1
failed_entry current added "" clusters/a/flux-system
check "keeps them when flate does not tell the path that fails" listed_entry 1

echo "# flux-diff steps"
mkdir -p "$work/steps/bin" && cd "$work/steps"
mkdir -p pr/clusters/a base/clusters/a
# flate leaves a warning of the pull request side in the ks run, and gh cannot comment
cat > bin/flate << 'EOF2'
#!/usr/bin/env bash
echo '{"changes": [], "suppressed": []}'
if [[ $2 == ks ]]; then echo '    [StaleValues] current snapshot: HelmRelease a/b: values not used by the chart: c' >&2; fi
EOF2
printf '%s\n' '#!/usr/bin/env bash' 'exit 1' > bin/gh
chmod +x bin/flate bin/gh
step() { # <index> <dir> [VAR=value]...
  yq ".runs.steps[$1].run" "$root/flux-diff/action.yml" > step.sh
  (cd "$2" && env PATH="$work/steps/bin:$PATH" RUNNER_TEMP="$work/steps" GITHUB_ACTION_PATH="$root/flux-diff" GITHUB_OUTPUT="$work/steps/output" \
    GITHUB_STEP_SUMMARY="$work/steps/summary.md" CLUSTER_PATH=clusters/a SKIP_KINDS=Secret HR_SKIP_KINDS=Secret ALLOW_MISSING_KINDS='' \
    GH_REPO=o/r PR=1 MARKER=m COMMENT_WHEN_UNCHANGED=true "${@:3}" bash --noprofile --norc -eo pipefail "$work/steps/step.sh") > log.txt 2>&1
}
step 0 . KUSTOMIZATIONS=auto
check "a warning alone does not fail the check of a fork that cannot comment" step 1 flux-diff
check "but says the comment is missing" grep -q "^::warning::could not post the Flux diff comment" log.txt
touch flux-diff/noop
step 0 . KUSTOMIZATIONS=none
check "a second cluster of the job starts without the warnings of the first" bash -c '[[ ! -e flux-diff/ks.err && ! -e flux-diff/note-only && ! -e flux-diff/noop ]]'
cp "$fixtures/flate-diff.json" flux-diff/hr.json
check "a change that cannot be posted fails the step" test "$(step 1 flux-diff && echo passed || echo failed)" = failed

echo "# SOPS placeholders"
# Fixtures encrypted with a throwaway age key, discarded: no test can decrypt them
mkdir -p "$work"/sops/{apps,off,narrow,edge,tpl}
for dir in apps off narrow; do cp "$fixtures/sops/secrets.sops.yaml" "$fixtures/sops/values.enc.yaml" "$work/sops/$dir/"; done
cp "$fixtures/sops/edge.sops.yaml" "$work/sops/edge/"
cp "$fixtures/sops/template.sops.tpl" "$fixtures/sops/values.enc.yaml" "$work/sops/tpl/"
placeholders() { "$lib/sops-placeholders.sh" "$@" 2>&1 || echo "exit $?"; } # <pattern> <dir>...
out=$(placeholders "*.y*ml" "$work/sops/apps")
placeholders "" "$work/sops/off" > /dev/null
placeholders "*values.enc.yaml" "$work/sops/narrow" > /dev/null
placeholders "*.y*ml" "$work/sops/edge" > /dev/null
tpl=$(placeholders "*" "$work/sops/tpl")
yqj() { yq -o json -I0 "$1" "$work/sops/apps/$2"; }
check "drops the sops metadata" bash -c '! grep -q "^sops:\|ENC\[" "$0"/*.yaml' "$work/sops/apps"
check "warns about nothing it can parse" test -z "$out"
check "leaves SOPS files alone with an empty pattern" bash -c 'cmp -s "$0/secrets.sops.yaml" "$1/secrets.sops.yaml" && cmp -s "$0/values.enc.yaml" "$1/values.enc.yaml"' "$fixtures/sops" "$work/sops/off"
check "only touches the files the pattern names" bash -c 'cmp -s "$0/secrets.sops.yaml" "$1/secrets.sops.yaml" && ! grep -q "ENC\[" "$1/values.enc.yaml"' "$fixtures/sops" "$work/sops/narrow"
check "keeps plaintext keys" test "$(yqj 'select(.metadata.name == "cnpg-values").stringData.plain' secrets.sops.yaml)" = '"kept"'
check "gives a Secret stringData key a variable-safe placeholder" \
  test "$(yqj 'select(.metadata.name == "cnpg-values").stringData.s3-secret-key' secrets.sops.yaml)" = '"sops-redacted"'
check "gives a whole values key an empty YAML document" \
  test "$(yqj 'select(.metadata.name == "cnpg-values").stringData."values.yaml"' secrets.sops.yaml)" = '"# sops-redacted"'
check "base64-encodes the placeholder in Secret data" \
  test "$(yqj 'select(.metadata.name == "cluster-secrets").data | .PLAIN + "," + .DOMAIN | split(",") | map(@base64d) | join(",")' secrets.sops.yaml)" = '"kept,sops-redacted"'
check "gives ConfigMap data a plain placeholder" \
  test "$(yqj 'select(.kind == "ConfigMap").data.TIMEZONE' secrets.sops.yaml)" = '"sops-redacted"'
check "adds no field" test "$(yqj 'select(.kind == "ConfigMap" or .metadata.name == "cluster-secrets") | (has("stringData") or has("binaryData"))' secrets.sops.yaml | sort -u)" = false
check "types the placeholders of a values file" \
  test "$(yqj '.' values.enc.yaml)" = '{"auth":{"password":"# sops-redacted","existingSecretName":"sops-redacted"},"replicas":1,"enabled":true}'
edge() { yq -o json -I0 "$1" "$work/sops/edge/edge.sops.yaml"; }
check "base64-encodes the placeholder in ConfigMap binaryData" \
  test "$(edge 'select(document_index == 0) | (.data.T == "sops-redacted" and (.binaryData.B | @base64d) == "sops-redacted" and (has("sops") | not))')" = true
check "leaves a manifest encrypted without encrypted_regex to flate" \
  test "$(edge 'select(document_index == 1) | ((.kind | test("^ENC\\[")) and has("sops"))')" = true
check "keeps the sops key of a plaintext document" test "$(edge 'select(document_index == 2).sops.enabled')" = true
check "gives placeholders to values encrypted whole, root kind included" \
  test "$(edge 'select(document_index == 3)')" = '{"kind":"# sops-redacted","pw":"# sops-redacted"}'
check "keeps every document of a mixed file, list root included" test "$(edge 'document_index' | wc -l | tr -d ' ')" = 5
check "warns about a file it cannot parse, and goes on" bash -c '[[ $0 == *"::warning file="* && $0 != *"exit "* ]] && cmp -s "$1/template.sops.tpl" "$2/template.sops.tpl" && ! grep -q "ENC\[" "$2/values.enc.yaml"' "$tpl" "$fixtures/sops" "$work/sops/tpl"

echo "# helm-diff alias"
check "helm-diff stays a copy of flux-diff" diff \
  <(yq -o json 'del(.name, .description)' "$root/flux-diff/action.yml") \
  <(yq -o json 'del(.name, .description)' "$root/helm-diff/action.yml")

echo
if (( failures > 0 )); then echo "$failures failure(s)"; exit 1; fi
echo "all passed"
