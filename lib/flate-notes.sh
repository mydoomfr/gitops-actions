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
  | def code: "`\(gsub("`"; "\u0027") | if length > 300 then .[:299] + "…" else . end)`";
  [inputs | gsub("\u001b\\[[0-9;]*m"; "")] as $lines
  # "    [Category] orig snapshot: text (×2)", then an optional line of comma-separated details
  | [range($lines | length) as $i | $lines[$i]
      | capture("^    \\[(?<category>[A-Za-z]+)\\] ((?<side>orig|current) snapshot: )?(?<text>.*?)( \\(×[0-9]+\\))?$")
      | .details = ($lines[$i + 1] // "" | if test("^      \\S") then ltrimstr("      ") | split(", ") else [] end)]
    as $warnings
  | {
      incomplete: (
        [$lines[] | capture("^flate did not finish in (?<limit>[0-9]+) s: (?<command>.+)$")
          | "flate did not finish in \(.limit) s (\(.command | code)): the changes it would list are missing."]
        + ([$lines[] | capture("^flate error: (?<error>.+)$").error] | unique
          | map("flate failed with \(code): changes may be missing."))
        # Without the tag, commit or semver range the cluster syncs from, flate renders none of
        # it and still succeeds. It prints the same for another source of this repository pinned
        # this way, which it then fetches: only the one flux bootstrap and Flux Operator name
        # after its namespace counts
        + ([$warnings[] | select(.category == "SourceRefUnavailable")
            | . + (.text | capture("^GitRepository (.+: )?(?<id>(?<ns>[^/ ]+)/\\k<ns>): "))]
          | group_by(.id) | map(last
            | (.details | join(", ") | split(", ref unavailable")[0] // "") as $ref
            | "The checkout does not have the ref\(if $ref != "" then " \($ref | code)" else "" end) of the GitRepository \(.id | code): what the cluster reads from it was not rendered."))
        # allow-missing-kinds: Secret, for a source with credentials. Printed when the producer changes
        + ([$warnings[] | select(.category == "SourceCredentialsUnavailable").text
            | capture("^(?<producer>(HelmRelease|Kustomization) .+?): (?<reason>.+)$")
            | "\(.producer | code) was not rendered: its source cannot be fetched (\(.reason | code))."] | unique)),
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
