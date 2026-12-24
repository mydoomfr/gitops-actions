#!/usr/bin/env bash
# Usage: flate-notes.sh <diff.json>...
# Reads what `flate diff` only says on stderr, from the .err file flate.sh leaves next to
# each output, and prints {incomplete, added}:
# - incomplete: Markdown sentences, one per reason a render misses changes without an error;
# - added: the warnings on the current side that the orig side does not have.
# flate's wording is not a contract: a line that does not match is left out, never an error.
set -euo pipefail

logs=()
for diff in "$@"; do
  if [[ -f ${diff%.json}.err ]]; then logs+=("${diff%.json}.err"); fi
done
jq -Rn '
  # The categories a reviewer can act on: the others repeat a failure the diff reports, or
  # concern the runner
  ["StaleValues", "OmittedValues", "UnresolvedSubstitution", "ConflictingProducers",
   "MissingCRD", "ExternalSource"] as $shown
  # On one line: Markdown ends the span at a blank one, and a lone carriage return makes a line
  | def code: "`\(gsub("[\u0000-\u001f\u007f]+"; " ") | gsub("`"; "\u0027") | if length > 300 then .[:299] + "…" else . end)`";
  [inputs | gsub("\u001b\\[[0-9;]*m"; "")] as $lines
  # "    [Category] orig snapshot: text (×2)", then an optional line of comma-separated details
  | [range($lines | length) as $i | $lines[$i]
      | capture("^    \\[(?<category>[A-Za-z]+)\\] ((?<side>orig|current) snapshot: )?(?<text>.*?)( \\(×[0-9]+\\))?$")
      | .details = ($lines[$i + 1] // "" | if test("^      \\S") then ltrimstr("      ") | split(", ") else [] end)]
    as $warnings
  # What applies the cluster path, and the source it reads
  | [$lines[] | capture("^cluster sync: (?<id>\\S+) from (?<source>\\S+)$")] as $syncs
  # Without the tag, commit or semver range a GitRepository is pinned to, flate renders nothing
  # of the cluster and still succeeds. It prints the same for another source of this repository
  # pinned this way, which it then fetches. Without a sync in git, such as with a FluxInstance,
  # the source named after its namespace, as Flux Operator does, is taken for the one that counts
  | [$warnings[] | select(.category == "SourceRefUnavailable")
      | . + (.text | capture("^GitRepository (.+: )?(?<id>[^/ ]+/[^/ ]+): "))
      | select(if $syncs == [] then .id | test("^([^/]+)/\\1$") else .id | IN($syncs[].source) end)] as $missing
  | {
      incomplete: (
        [$lines[] | capture("^flate did not finish in (?<limit>[0-9]+) s: (?<command>.+)$")
          | "flate did not finish in \(.limit) s (\(.command | code)): the changes it would list are missing."]
        + ([$lines[] | capture("^flate error: (?<error>.+)$").error] | unique
          | map("flate failed with \(code): changes may be missing."))
        + ($missing | group_by(.id) | map(last
            | (.details | join(", ") | split(", ref unavailable")[0] // "") as $ref
            # A branch is never missing: flate leaves out a source that sets recurseSubmodules
            | if $ref | startswith("branch:")
              then "The GitRepository \(.id | code) cannot be read from the checkout (\($ref | code)), as when it sets `recurseSubmodules`: what the cluster reads from it was not rendered."
              else "The checkout does not have the ref\(if $ref != "" then " \($ref | code)" else "" end) of the GitRepository \(.id | code): what the cluster reads from it was not rendered. Unless it sets `recurseSubmodules`, list it in the `source-roots` input of `flux-setup` to review the pull request."
              end))
        # An OCIRepository on a digest or a semver range has no such warning: flate names the
        # Kustomization reading it
        + ([$warnings[] | select(.category == "ExternalSource").text
            | capture("^Kustomization (.+: )?(?<by>[^/ ]+/[^/ ]+): external source (?<kind>[A-Za-z]+)[^/]*/(?<id>\\S+) ")
            | select((.by | IN($syncs[].id)) and (.id | IN($missing[].id) | not))
            | "The \(.kind) \(.id | code) the cluster is applied from is not read from the pull request, as when it is pinned to a digest or a `semver` range: nothing was rendered."] | unique)
        # Not for the base alone: the pull request may create the cluster
        + ([$warnings[] | select(.category == "EmptyScan" and .side != "orig")
            | "flate found no Kustomization or HelmRelease in the cluster path: nothing was rendered."] | unique)
        # allow-missing-kinds: Secret, for a source with credentials. Printed when the producer changes
        + ([$warnings[] | select(.category == "SourceCredentialsUnavailable").text
            | capture("^(?<producer>(HelmRelease|Kustomization) .+?): (?<reason>.+)$")
            | "\(.producer | code) was not rendered: its source cannot be fetched (\(.reason | code))."] | unique
          # A shared source can stop hundreds of them, and a comment has a maximum size
          | .[:10] + if length > 10 then ["\(length - 10) more were not rendered for the same reason: see the run logs."] else [] end)),
      added: (
        [$warnings[] | select(.category | IN($shown[]))] as $w
        | (reduce ($w[] | select(.side == "orig")) as $o ({}; .["\($o.category) \($o.text)"] += [$o.details])) as $orig
        | [$w[] | select(.side == "current")
            # A warning both sides have only counts for the details the pull request adds to it
            | $orig["\(.category) \(.text)"] as $before
            | if $before then .details -= ($before | add) | select(.details != []) else . end
            # Kustomization.kustomize.toolkit.fluxcd.io/flux-system/apps
            | (.text + (if .details != [] then ": " + (.details | join(", ")) else "" end)
              | gsub("(?<kind>\\b[A-Z][A-Za-z]+)\\.[a-z0-9.-]+/"; "\(.kind) ")) as $text
            | "\(.category | code): \($text | code)"]
        | unique)
    }' ${logs[@]+"${logs[@]}"} < /dev/null || echo '{"incomplete": [], "added": []}'
