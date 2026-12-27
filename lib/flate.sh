#!/usr/bin/env bash
# Usage: flate.sh <output> <flate argument>...
# Runs flate with a time limit: some trees make it loop forever. Writes <output>.json and
# <output>.err, its stderr, also printed for the job log. flate-notes.sh reads the latter: some
# renders are incomplete, or worth a warning, without any trace in the JSON.
# The latter also gets the name of the source the cluster is applied from.
# Exits as flate does; a run cut short leaves an empty JSON and says so in both logs.
# RENDER_TIMEOUT: seconds, not FLATE_TIMEOUT as flate reads every FLATE_* variable.
set -euo pipefail

out=$1
shift
: "${RENDER_TIMEOUT:=120}"
if [[ ! $RENDER_TIMEOUT =~ ^[1-9][0-9]*$ ]]; then
  echo "::error::timeout: '$RENDER_TIMEOUT' is not a number of seconds" >&2
  exit 2
fi
unset FLATE_BASE # exported by the flate action, mutually exclusive with --path-orig

# The sources the cluster is applied from, in the gotk-sync.yaml of <folder>, one per line:
# <kind> <namespace>/<name>, then "elsewhere" for a git URL that is not the one of `origin`
sync_sources() { # <folder>
  [[ -f $1/gotk-sync.yaml ]] || return 0
  yq -o json -I0 --no-doc '.' "$1/gotk-sync.yaml" 2> /dev/null |
    jq -rs -L "${BASH_SOURCE[0]%/*}" --arg origin "$(git -C "$1" remote get-url origin 2> /dev/null || true)" '
      include "git-url";
      . as $all | .[] | select(.kind == "Kustomization") | (.metadata.namespace // "flux-system") as $ns | .spec.sourceRef
      | (.kind // "GitRepository") as $kind | (.name // "") as $name
      | any($all[]; $kind == "GitRepository" and .kind == $kind and .metadata.name == $name
          and (.spec.url // "" | repository) != ($origin | repository)) as $elsewhere
      | "\($kind) \(.namespace // $ns)/\($name)" + if $elsewhere then " elsewhere" else "" end' 2> /dev/null || true
}

# flate takes that source for the checkout, unless its URL is another one, such as a mirror, and
# it leaves a file out (.sourceignore, spec.ignore, sparseCheckout): nothing is rendered then.
# Declared here as the source-roots input does. flate ignores it for a source on a tag or a commit
sources=() option=
for arg; do
  if [[ $option == --path || $option == --path-orig ]]; then
    while read -r kind id elsewhere; do
      if [[ $option == --path ]]; then sources+=("$kind $id"); fi
      if [[ -n $elsewhere && :${FLATE_SOURCE_ROOT:-} != *:"$id"=* && :${FLATE_SOURCE_ROOT:-} != *:"${id#*/}"=* ]]; then
        export FLATE_SOURCE_ROOT=${FLATE_SOURCE_ROOT:+$FLATE_SOURCE_ROOT:}$id=.
      fi
    done < <(sync_sources "$arg")
  fi
  option=$arg
done

limit=(timeout -k 10 "$RENDER_TIMEOUT")
if ! command -v timeout > /dev/null; then
  echo "::warning::no timeout command on this runner: flate runs without a time limit" >&2
  limit=()
fi
rc=0 start=$SECONDS
${limit[@]+"${limit[@]}"} flate "$@" -o json > "$out.json" 2> "$out.err" || rc=$?
cat "$out.err" >&2
# 137 is also what a runner out of memory leaves, well before the limit
if (( (rc == 124 || rc == 137) && SECONDS - start >= RENDER_TIMEOUT )); then
  : > "$out.json"
  # Alone: what flate prints when interrupted reads like another failure
  echo "flate did not finish in $RENDER_TIMEOUT s: $1 $2" > "$out.err"
  echo "::error::flate did not finish in $RENDER_TIMEOUT s ($1 $2), see the timeout input" >&2
else
  # Not a render failure but, for one, a source root no source matches
  sed -n 's/^flate error: /::error::flate: /p' "$out.err" >&2
fi
# When flate cannot read this source, nothing is rendered, and only its name tells it from any other
for source in ${sources[@]+"${sources[@]}"}; do echo "cluster source: $source" >> "$out.err"; done
exit "$rc"
