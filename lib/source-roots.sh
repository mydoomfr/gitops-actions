#!/usr/bin/env bash
# Usage: source-roots.sh <source-roots>, from the directory holding pr/ and base/
# Checks the source-roots input of flux-setup, a whitespace-separated list of
# [<namespace>/]<source>=<directory>, and prints it as flate reads FLATE_SOURCE_ROOT: joined
# with colons. flate resolves a relative directory in each of the two trees.
set -euo pipefail

fail() { echo "::error::source-roots: $*" >&2; exit 1; }

entries=() value=
read -r -d '' -a entries <<< "$1" || true
for entry in ${entries[@]+"${entries[@]}"}; do
  # flate also takes a directory alone, to allow references out of the checkout: resolved
  # from the workspace, it would name one tree for both sides
  [[ $entry =~ ^([^/=:]+/)?([^/=:]+)=([^:]+)$ ]] || fail "expected [<namespace>/]<source>=<directory>, got \"$entry\""
  name=${BASH_REMATCH[2]} dir=${BASH_REMATCH[3]}
  [[ $dir != /* && /$dir/ != */../* ]] || fail "\"$dir\" must be relative to the repository root, and inside it"
  for tree in pr base; do
    [[ -d $tree/$dir ]] || fail "directory \"$dir\" not found in $tree/"
  done
  # Only a warning: a template may build the name, and flate tells for sure
  grep -rqwF --include='*.yaml' --include='*.yml' -- "$name" pr base ||
    echo "::warning::source-roots: no YAML file names the source \"$name\", and flate fails on a name that matches no source" >&2
  value+=${value:+:}$entry
done
printf '%s\n' "$value"
