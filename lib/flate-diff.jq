# Reading of `flate diff -o json`, shared by flux-diff-comment.sh and flux-images.sh.

# When the Kustomization applying the cluster path fails on one side, flate 0.8.1+ credits the
# objects of the bootstrap folder to the entry path on that side only, as if the pull request
# deleted or created them. Only below the path that failed: an object of the cluster path
# itself, without a bootstrap, is a real change
def without_failed_entry:
  def norm: ltrimstr("./") | rtrimstr("/") | if . == "." then "" else . end;
  # Without a path, flate does not know what the Kustomization applies
  [.suppressed[] | select(.parent.kind == "Kustomization" and (.parent.path // "") != "")
    | {below: (.parent.path | norm | if . == "" then . else . + "/" end),
       status: {orig: "removed", current: "added"}[.side // ""]}] as $failed
  | .changes |= map(select(
      .status as $status | (.parent.path // "" | norm) as $path
      | (.parent.kind // "") == "" and $path != ""
        and any($failed[]; .status == $status and (.below as $below | $path | startswith($below)))
      | not));

# Outputs read with jq -s, as {changes, suppressed}, each entry with its cluster, "" for a
# single one. A file is empty when flate short-circuits identical trees, an array for several
# clusters
def flate_diff:
  map(if type == "array" then .[] else . end
    | (.cluster // "") as $cluster
    | {changes: (.changes // []), suppressed: (.suppressed // [])} | without_failed_entry
    | map_values(map(. + {cluster: $cluster})))
  | {changes: map(.changes[]), suppressed: map(.suppressed[])};

# Text of flate as a code span: a chart of the pull request can write any Markdown in it
def code_span: gsub("`"; "'") | gsub("[\\r\\n]+"; " ") | if test("^ *$") then "—" else "`\(.)`" end;
