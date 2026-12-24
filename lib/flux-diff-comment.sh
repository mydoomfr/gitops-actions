#!/usr/bin/env bash
# Usage: flux-diff-comment.sh <diff.json>...
# Turns `flate diff hr|ks -o json` outputs into comment.md: one summary table per kind of
# producer (HelmRelease, Kustomization), then each producer's changes in a collapsed
# section. CustomResourceDefinitions are summarized (served versions, fields added or
# removed) rather than diffed, and Secret values are never shown. comment-full.md keeps
# every section plus the raw CRD diffs; comment.md replaces the sections overflowing
# MAX_CHARS with a link. When nothing changed and flate rendered all, writes a noop file
# and a short comment.md saying so, with the Kustomizations only counted. When there is
# nothing to list but a render cut short or a warning, writes a note-only file.
# KS_SCOPE: output of kustomization-scope.sh. KS_MODE picks the Kustomizations listed:
# auto (remote,source,shared,edited), all, none, or a comma-separated list of those
# reasons and direct. The others are only counted. An object that changes producer is listed
# when either side is. LINT=false turns off the warnings of
# flux-lint.jq, which read every change, listed or not. KS_PRUNE: output of
# kustomization-prune.sh. REMOVAL_KINDS: kinds warned about when deleted, comma-separated.
# A pull request that only bumps images and versions, all rendered, is labelled routine;
# HR_SKIP_KINDS and SKIP_KINDS name the kinds left out of that comparison.
# The .err file flate.sh leaves next to each <diff.json> tells the renders cut short and the
# warnings the pull request adds, see flate-notes.sh.
set -euo pipefail

: "${HEAD_SHA:=}" "${RUN_URL:=}" "${PARTIAL:=}" "${MAX_CHARS:=60000}" "${MAX_FIELDS:=5}"
: "${KS_SCOPE:=}" "${KS_MODE:=auto}" "${LINT:=true}" "${MAX_LINT:=20}" "${KS_PRUNE:=}" "${MAX_ADDED:=10}"
: "${REMOVAL_KINDS=StatefulSet,PersistentVolumeClaim,Namespace,CustomResourceDefinition,NetworkPolicy}"
: "${HR_SKIP_KINDS=Secret,CustomResourceDefinition}" "${SKIP_KINDS=Secret}"
lib=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)

# Reasons a Kustomization is listed for, as kustomization-scope.sh names them
case $KS_MODE in
  all) reasons=all ;;
  none) reasons=none ;;
  *)
    reasons=
    IFS=', ' read -ra names <<< "${KS_MODE/#auto/remote,source,shared,edited}"
    for name in "${names[@]}"; do
      case $name in
        remote | edited | direct) reason=$name ;;
        source) reason=external ;;
        shared) reason=indirect ;;
        *)
          echo "::error::kustomizations: unknown value '$name', expected auto, all, none or a list of remote, source, shared, edited, direct" >&2
          exit 2
          ;;
      esac
      reasons+=${reasons:+,}$reason
    done
    ;;
esac

jq -s -L "$lib" 'include "flate-diff"; flate_diff' "$@" > "$work/raw.json"

# An incomplete render, or a warning the pull request adds, is neither unchanged nor routine
"$lib/flate-notes.sh" "$@" > "$work/notes.json"
quiet=$(jq '.incomplete + .added == []' "$work/notes.json")

# Before the Kustomizations are filtered: a risk hides in a change the pull request diff shows too
jq --slurpfile ks <(if [[ -n $KS_PRUNE ]]; then cat "$KS_PRUNE"; else echo '[]'; fi) --arg kinds "$REMOVAL_KINDS" \
  '.kustomizations = $ks[0] | .removal_kinds = [$kinds | splits("[,\\s]+") | select(. != "")]' \
  "$work/raw.json" > "$work/lint-input.json"
# Routine only when every producer rendered, Kustomizations included
# with the kinds of producer it covers, to name only their skipped kinds
routine='{"routine": false}'
if [[ -z $PARTIAL && $quiet == true && $KS_MODE != none ]]; then
  # The lint must never cost the diff comment: on an error, no label
  routine=$(jq -c -L "$lib" 'include "flux-lint"; {routine: (.suppressed == [] and routine),
    producers: [.changes[].parent.kind] | unique}' "$work/lint-input.json") || routine='{"routine": false}'
fi
if [[ $LINT == false ]]; then
  echo '[]' > "$work/lint.json"
else
  if ! jq -L "$lib" 'include "flux-lint"; lint' "$work/lint-input.json" > "$work/lint.json"; then
    echo "::warning::the flux-diff lint failed, the comment goes without its warnings: please report it" >&2
    echo '[]' > "$work/lint.json"
  fi
  # Annotations on the run, every warning even when the comment lists only MAX_LINT
  jq -r '.[] | "::warning title=\(.rule)::\(.resource) (\(.parent)): \(.detail)"' "$work/lint.json" >&2
fi

jq --slurpfile scope <(if [[ -n $KS_SCOPE ]]; then cat "$KS_SCOPE"; else echo '{}'; fi) --arg reasons "$reasons" '
  # As kustomization-scope.sh names them
  def key($cluster): (if $cluster != "" then "\($cluster) " else "" end) + "\(.namespace // "")/\(.name)";
  def why($cluster): $scope[0][key($cluster)].why // "";
  # A Kustomization the scope does not know stays listed
  def picked($cluster): .kind != "Kustomization" or $reasons == "all"
    or (why($cluster) | . == "" or IN($reasons | split(",")[]));
  def former: .producerChange.from | objects | select((.kind // "") != "");
  # An object that leaves a listed Kustomization is listed under its new one, whatever its
  # reason: the pull request diff does not show that the first stops rendering it
  def listed: .cluster as $c | (.parent.kind != "Kustomization" or $reasons != "none")
    and ((.parent | picked($c)) or any(former; picked($c)));
  # Secret values never reach the comment: each key only says whether it changed
  def mask:
    (.old // {}) as $o
    | reduce ("data", "stringData", "binaryData") as $f (.;
        (if .old[$f] then .old[$f] |= with_entries(.value = "<redacted>") else . end)
        | (if .new[$f] then .new[$f] |= with_entries(.key as $k | .value = (
            if ($o[$f] // {} | has($k)) and $o[$f][$k] != .value then "<redacted, changed>" else "<redacted>" end))
          else . end));
  # Values ConfigMaps and Secrets of a changed HelmRelease: its rendered diff shows their effect
  ([.changes[] | select(.kind == "HelmRelease") | .namespace as $ns
    | (.old, .new) | objects | .spec.valuesFrom[]? | "\(.kind)/\($ns)/\(.name)"] | unique) as $values
  | .changes |= map(
      select((.parent.kind == "Kustomization" and (.kind == "ConfigMap" or .kind == "Secret")
        and ("\(.kind)/\(.namespace)/\(.name)" | IN($values[]))) | not)
      | if .kind == "Secret" then mask else . end)
  # Kustomizations not listed are only counted: those the pull request diff shows, and the others
  | ([.changes[] | select(listed | not) | .cluster as $c | (.parent, former) | select(.kind == "Kustomization") | {key: key($c), why: why($c)}] | unique) as $left
  | .shown = ($left | map(select(.why == "direct")) | length)
  | .skipped = ($left | map(select(.why != "direct")) | length)
  | {why: "", source: ""} as $unknown
  | .changes |= map(select(listed) | .cluster as $c
      | .why = ($scope[0][.parent | key($c)] // $unknown)
      | .former_why = ([former | $scope[0][key($c)]][0] // $unknown))' "$work/raw.json" > "$work/diff.json"

# Counts the Kustomizations left out: <count> <what>
left() {
  if (( $1 > 0 )); then
    printf '_%s more Kustomization%s %s._\n' "$1" "$([[ $1 == 1 ]] || echo s)" "$2" | tee -a comment-full.md >> comment.md
  fi
}
shown=$(jq .shown "$work/diff.json") skipped=$(jq .skipped "$work/diff.json")

# Warnings of flate the pull request adds, such as a value the chart does not read
added=$(jq -r --arg lint "$LINT" --argjson max "$MAX_ADDED" --arg run "$RUN_URL" '
  .added | if . == [] or $lint == "false" then empty else
    "> [!NOTE]",
    "> **Warnings seen only on the pull request side**, as flate words them:",
    ">",
    (.[:$max][] | "> - \(.)"),
    (if length > $max then "> - _\(length - $max) more in the [run logs](\($run))_" else empty end),
    ""
  end' "$work/notes.json")

# Nothing to review: say so, so that a quiet pull request does not look like a skipped run
nothing=
if [[ $(jq '.changes + .suppressed | length' "$work/diff.json") == 0 && -z $PARTIAL
  && $(jq length "$work/lint.json") == 0 ]]; then
  nothing=true
  if [[ $quiet == false ]]; then echo note-only > note-only; fi
fi
if [[ -n $nothing && $(jq '.incomplete | length' "$work/notes.json") == 0 ]]; then
  # A warning is worth a comment even with comment-when-unchanged: false
  if [[ -z $added ]]; then echo noop > noop; fi
  if (( shown + skipped == 0 )); then
    status="✅ The rendered HelmReleases and Kustomizations are unchanged."
  elif (( skipped == 0 )); then
    status="✅ No rendered change beyond what the pull request diff shows."
  else
    # Kustomizations the input leaves out did change: only the listed ones did not
    status="✅ No rendered change to list."
  fi
  {
    printf '### Rendered Flux diff (%s)\n\n' "${HEAD_SHA::7}"
    if [[ -n $added ]]; then printf '%s\n\n' "$added"; fi
    printf '%s%s\n\n' "$status" "${RUN_URL:+ See the [run]($RUN_URL).}"
  } | tee comment-full.md > comment.md
  left "$shown" "changed exactly as the pull request diff shows"
  left "$skipped" "changed, left out by the \`kustomizations\` input"
  exit 0
fi

jq --argjson maxfields "$MAX_FIELDS" '
  def id: if (.namespace // "") != "" then "\(.namespace)/\(.name)" else .name end;
  def chart: capture("^(?<name>.+?)-(?<version>v?[0-9]+\\..*)$") // {name: ., version: "?"};
  def versions($side): map(.[$side] // "" | select(. != "") | chart);
  # One entry per chart name (main chart first, then subcharts) with base and PR versions
  def charts($main):
    (versions("oldChart") | map(. + {side: "old"})) + (versions("newChart") | map(. + {side: "new"}))
    | group_by(.name) | map({
        name: .[0].name,
        old: map(select(.side == "old") | .version) | unique | join("/"),
        new: map(select(.side == "new") | .version) | unique | join("/")
      })
    | sort_by(.name != $main, .name)
    | map(. + {text: (
        if .old == .new then "`\(.name)` \(.new)"
        elif .old == "" then "`\(.name)` \(.new) (new)"
        elif .new == "" then "`\(.name)` \(.old) (removed)"
        else "`\(.name)` \(.old) → \(.new)" end)})
    # Bumped charts only, or the current versions when none moved
    | (map(select(.old != .new))) as $moved | (if $moved != [] then $moved else . end) | map(.text);
  # Dotted field paths of an OpenAPI schema, such as spec.rules[].matches
  def paths($p):
    (.properties // {} | to_entries[] | ($p + (if $p == "" then "" else "." end) + .key) as $q
      | $q, (.value | paths($q))),
    (.items | objects | paths($p + "[]")),
    (.additionalProperties | objects | paths($p + ".*"));
  def fields: [.schema.openAPIV3Schema // {} | paths("")] | unique;
  # Paths without an ancestor in the same list: a new subtree counts once
  def roots: . as $all | map(. as $p
    | select(any($all[]; . as $a | $a != $p and ($p | startswith($a + ".") or startswith($a + "[]"))) | not));
  def served: [.spec.versions[]? | .name + (if .storage then " (storage)" elif .served == false then " (not served)" else "" end)];
  def crd($o; $n):
    ($o // {}) as $o | ($n // {}) as $n
    | [$n.spec.versions[]? | . as $nv | ($o.spec.versions[]? | select(.name == $nv.name)) as $ov
        | {version: .name, added: (($nv | fields) - ($ov | fields)), removed: (($ov | fields) - ($nv | fields)),
           other: ($nv.schema != $ov.schema)}] as $versions
    | {served_old: ($o | served), served_new: ($n | served),
       fields: ($versions | map(select(.added != [] or .removed != [])) | group_by([.added, .removed])
         | map({versions: map(.version), added: .[0].added, removed: .[0].removed})),
       other: ($versions | any(.other and .added == [] and .removed == [])),
       annotations: [($o.metadata.annotations // {}) as $a | $n.metadata.annotations // {} | to_entries[]
         | select($a[.key] != .value) | "`\(.key)`: \($a[.key] // "∅") → \(.value)"]};
  def list: map("`\(.)`") | .[:$maxfields] + (if length > $maxfields then ["+\(length - $maxfields) more"] else [] end) | join(", ");
  def crdrow:
    (if .status == "added" then "new: \(.s.served_new | join(", "))"
     elif .status == "removed" then "removed"
     elif .s.served_old == .s.served_new then .s.served_new | join(", ")
     else "\(.s.served_old | join(", ")) → \(.s.served_new | join(", "))" end) as $versions
    | (if .status != "changed" then "—"
       else [(.s.fields[] | "\(.versions | join(", ")): "
                + ([(if .added != [] then "+\(.added | length) (\(.added | roots | list))" else empty end),
                    (if .removed != [] then "−\(.removed | length) (\(.removed | roots | list))" else empty end)]
                   | join(" "))),
             (if .s.other then "descriptions or validations" else empty end)]
         | if . == [] then "—" else join("<br>") end end) as $fields
    | "| `\(.name)` | \($versions) | \($fields) |";
  def producer: "\(.kind) \(id)";
  def moved_from: .producerChange.from | select((.kind // "") != "");
  # flate 0.8.1+ prints an object that changes producer once, under the new one: the old
  # one gets an entry too, after its own changes, which give the group its path and reason
  .changes | . + [.[] | .producerChange.to as $to | .former_why as $why | .cluster as $cluster | moved_from
      | {parent: (.path = (.path // "" | if . != "" then . else $why.path // "" end)), $cluster, status: "moved",
         to: ($to | if (.kind // "") != "" then producer else "" end), $why}]
  # The entry path of the cluster is a producer without kind nor name
  | group_by([.parent.kind // "", .cluster, .parent.namespace, .parent.name]) | map({
      kind: (.[0].parent.kind // "" | if . != "" then . else "Entry path" end),
      id: (.[0].cluster as $cluster | .[0].parent
        | if (.kind // "") != "" then id + (if $cluster != "" then " (\($cluster))" else "" end)
          elif (.path // "") != "" then .path else "." end),
      path: (.[0].parent.path // ""),
      why: .[0].why,
      moved_in: map(select(.status == "changed") | moved_from) | length,
      moved_out: map(select(.status == "moved").to) | group_by(.) | map({to: .[0], count: length}),
      added: map(select(.status == "added")) | length,
      changed: map(select(.status == "changed")) | length,
      removed: map(select(.status == "removed")) | length,
      charts: (if .[0].parent.kind == "HelmRelease" then charts(.[0].parent.name) else [] end),
      crds: [.[] | select(.kind == "CustomResourceDefinition") | {name, status, s: crd(.old; .new)} | . + {row: crdrow}],
      changes: map(select(.status != "moved")
        | {label: ("\(.kind) \(id)" + ([moved_from | " (moved from \(producer))"] | add // "")),
           crd: (.kind == "CustomResourceDefinition"), old, new})
    })
  | map(.moves_out = ([.moved_out[].count] | add // 0))
  | sort_by(.kind != "HelmRelease", .kind, .id)' "$work/diff.json" > "$work/groups.json"

# Wraps the given diff files in one fenced block, nothing when all are empty
fence() {
  if [[ -s $1 || -s ${2:-/dev/null} ]]; then printf '`````diff\n'; cat "$@"; printf '`````\n\n'; fi
}

ngroups=$(jq length "$work/groups.json")
for ((g = 0; g < ngroups; g++)); do
  jq -r --argjson g "$g" '.[$g] |
    "<details><summary><code>\(.id)</code>: "
    + ([(if .added > 0 then "\(.added) added" else empty end),
        (if .changed > 0 then "\(.changed) changed" + (if .moved_in > 0 then " (\(.moved_in) moved in)" else "" end) else empty end),
        (if .removed > 0 then "\(.removed) removed" else empty end),
        (if .moves_out > 0 then "\(.moves_out) moved out" else empty end)] | join(", "))
    + "</summary>\n",
    (.moved_out | if . == [] then empty else
      (.[] | "- \(.count) object\(if .count > 1 then "s" else "" end) moved to \(if .to != "" then "`\(.to)`" else "the entry path of the cluster" end)"), "" end),
    (if .crds != [] then
      "| CustomResourceDefinition | Versions | Fields added / removed |", "|---|---|---|",
      (.crds[] | .row),
      ([.crds[] | select(.status == "changed") | .s.annotations[]] | group_by(.) | map("\(.[0]) (\(length) CRD\(if length > 1 then "s" else "" end))")
        | if . == [] then empty else "", "Annotations: \(join("; "))" end),
      ""
    else empty end)' "$work/groups.json" > "$work/head-$g.md"
  : > "$work/diff-$g.md"
  : > "$work/crd-$g.md"
  # Compact JSON never holds a raw tab: one change per line, label and both sides tab-separated
  # shellcheck disable=SC2034 # old and new are read through ${!side}
  jq -r --argjson g "$g" '.[$g].changes[] | [.label, (.crd | tostring), (.old | tojson), (.new | tojson)] | join("\t")' \
    "$work/groups.json" | while IFS=$'\t' read -r label crd old new; do
    # null for an addition or a removal: that side stays an empty file
    for side in old new; do
      if [[ ${!side} != null ]]; then
        yq -P -p json -o yaml <<< "${!side}" > "$work/$side.yaml"
      else
        : > "$work/$side.yaml"
      fi
    done
    # Raw CRD diffs only go to the run summary: the comment shows their summary
    if [[ $crd == true ]]; then out=$work/crd-$g.md; else out=$work/diff-$g.md; fi
    # A move can leave both sides equal: say so rather than show nothing
    if diff -u --label "$label" --label "$label" "$work/old.yaml" "$work/new.yaml" >> "$out"; then
      printf '=== %s: same manifest\n' "$label" >> "$out"
    fi
  done
  { cat "$work/head-$g.md"; fence "$work/diff-$g.md"; printf '</details>\n\n'; } > "$work/section-$g.md"
  { cat "$work/head-$g.md"; fence "$work/diff-$g.md" "$work/crd-$g.md"; printf '</details>\n\n'; } > "$work/full-$g.md"
done

# Before this input, the docs set FLATE_SKIP_KINDS on the job, which flux-diff still honors
if [[ -n ${FLATE_SKIP_KINDS:-} && $HR_SKIP_KINDS == Secret,CustomResourceDefinition ]]; then HR_SKIP_KINDS=$FLATE_SKIP_KINDS; fi
jq -r -L "$lib" --arg sha "${HEAD_SHA::7}" --arg run "$RUN_URL" --arg partial "$PARTIAL" \
  --slurpfile lint "$work/lint.json" --argjson maxlint "$MAX_LINT" --argjson routine "$routine" \
  --slurpfile notes "$work/notes.json" --arg added "$added" \
  --arg hrskip "$HR_SKIP_KINDS" --arg ksskip "$SKIP_KINDS" '
  include "flate-diff";
  def esc: gsub("\\|"; "\\|") | gsub("\n"; " ");
  def side: {orig: "base", current: "PR", both: "both"}[.] // .;
  def id: if (.namespace // "") != "" then "\(.namespace)/\(.name)" else .name end;
  def why: {
    "immutable-field": "the API server refuses to update these fields in place, so the reconciliation fails until the object is deleted and recreated, which Flux does when `force` is enabled",
    "pvc-shrink": "the API server refuses to lower the storage request of a PersistentVolumeClaim, so the reconciliation fails; Flux `force` would recreate the claim, which can delete its data",
    "removed": "Flux deletes what a HelmRelease, a ResourceSet or a pruning Kustomization no longer renders, even an object another one now renders when the old one deletes it first, and deleting these objects takes more with them",
    "not-pruned": "a Kustomization that does not prune, or removed with `deletionPolicy: Orphan`, leaves in the cluster what it no longer renders, and the pull request diff reads as if it were deleted",
    "privileged": "a privileged container gets every capability and the devices of the node, as root on it",
    "replicas-zero": "a workload with no replica runs no pod, a one-line change in the diff",
    "rbac-widened": "a ClusterRoleBinding grants its role in every namespace"
  }[.] // "";
  def kinds: [splits("[,\\s]+") | select(. != "") | "`\(.)`"] | join(", ");
  $lint[0] as $lint | $notes[0].incomplete as $incomplete
  | "### Rendered Flux diff (\($sha))", "",
  (if $lint != [] then
    "> [!CAUTION]",
    "> **To review before merging**",
    "",
    "| Object | Producer | Rule | Change |", "|---|---|---|---|",
    ($lint[:$maxlint][] | "| `\(.resource)` | `\(.parent)` | `\(.rule)` | \(.detail | esc) |"),
    (if ($lint | length) > $maxlint then "", "_\(($lint | length) - $maxlint) more in the [run logs](\($run))._" else empty end),
    "",
    ($lint | map(.rule) | unique[] | "- `\(.)`: \(why)."),
    ""
  else empty end),
  (if $routine.routine then
    "> [!TIP]",
    "> **Routine update**: every rendered change only bumps an image or a version."
      + ([($routine.producers | index("HelmRelease") | select(.) | $hrskip | kinds | select(. != "") | "\(.) in HelmReleases"),
          ($routine.producers | index("Kustomization") | select(.) | $ksskip | kinds | select(. != "") | "\(.) in Kustomizations")]
        | if . != [] then " Not compared: \(join(", "))." else "" end),
    ""
  else empty end),
  (if $partial != "" or .suppressed != [] or $incomplete != [] then
    "> [!WARNING]",
    # A run cut short is partial too: its own sentence says more
    (if .suppressed != [] or $incomplete == [] then
      "> Some HelmReleases or Kustomizations failed to render and their objects are left out of the diff, see the [run logs](\($run))."
    else "> The render is incomplete, see the [run logs](\($run))." end),
    (if $incomplete != [] then ">", ($incomplete[] | "> - \(.)") else empty end),
    "",
    (if .suppressed != [] then
      "| Producer | Side | Objects | Reason |", "|---|---|---|---|",
      (.suppressed[] | "| `\(.parent | id)\(if .cluster != "" then " (\(.cluster))" else "" end)` | \(.side | side) | \(.count) | \(.reason // "" | code_span | esc) |"),
      ""
    else empty end)
  else empty end),
  (if $added != "" then $added, "" else empty end)' "$work/diff.json" > "$work/header.md"

# Summary table of a kind of producer, written before that kind's first section
table() { # <kind>
  jq -r --arg kind "$1" '
    def cell: if . == 0 then "" else tostring end;
    def changed: (.changed | cell) + (if .moved_in > 0 then " (\(.moved_in) moved in)" else "" end);
    def removed: [(.removed | cell | select(. != "")), (.moves_out | select(. > 0) | "\(.) moved out")] | join(", ");
    map(select(.kind == $kind)) |
    if $kind == "HelmRelease" then
      "#### HelmReleases", "",
      "| HelmRelease | Chart | Added | Changed | Removed |", "|---|---|--:|--:|--:|",
      (.[] | "| `\(.id)` | \(if .charts == [] then "—" else .charts[:3] + (if (.charts | length) > 3 then ["+\((.charts | length) - 3) more"] else [] end) | join("<br>") end) | \(.added | cell) | \(changed) | \(removed) |")
    else
      # Long URLs keep their host and last three segments, the version usually among them
      def short: if test("://") then capture("^[a-z+]+://(?<host>[^/]+)/(?<path>.*)$") // {host: ., path: ""}
        | .host + "/…/" + (.path | split("/") | .[-3:] | join("/")) else . end;
      def why: {remote: "remote `\(.source | short)`", external: "source `\(.source)`",
        indirect: "shared base or variable", edited: "kustomization edited", direct: "edited here"}[.why] // "—";
      "#### \($kind)s", "",
      "| \($kind) | Why | Path | Added | Changed | Removed |", "|---|---|---|--:|--:|--:|",
      (.[] | "| `\(.id)` | \(.why | why) | \(if .path != "" then "`\(.path)`" else "—" end) | \(.added | cell) | \(changed) | \(removed) |")
    end, ""' "$work/groups.json"
}

# Keep whole sections only: an overflowing diff is replaced by a link, never cut midway
cp "$work/header.md" comment-full.md
cp "$work/header.md" comment.md
kind=
for ((g = 0; g < ngroups; g++)); do
  this=$(jq -r --argjson g "$g" '.[$g].kind' "$work/groups.json")
  if [[ $this != "$kind" ]]; then
    kind=$this
    table "$kind" | tee -a comment-full.md >> comment.md
  fi
  cat "$work/full-$g.md" >> comment-full.md
  # Leave room for the link line of every section after this one
  reserve=$(( (ngroups - g) * 200 ))
  if (( $(wc -c < comment.md) + $(wc -c < "$work/section-$g.md") + reserve <= MAX_CHARS )); then
    cat "$work/section-$g.md" >> comment.md
  else
    id=$(jq -r --argjson g "$g" '.[$g].id' "$work/groups.json")
    printf -- '- `%s`: diff too long for a comment, see the [run summary](%s).\n' "$id" "$RUN_URL" >> comment.md
  fi
done

left "$shown" "changed exactly as the pull request diff shows"
left "$skipped" "changed, left out by the \`kustomizations\` input"
