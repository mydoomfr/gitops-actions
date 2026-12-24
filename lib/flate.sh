#!/usr/bin/env bash
# Usage: flate.sh <output> <flate argument>...
# Runs flate with a time limit: some trees make it loop forever. Writes <output>.json and
# <output>.err, its stderr, also printed for the job log. flate-notes.sh reads the latter: some
# renders are incomplete, or worth a warning, without any trace in the JSON.
# The latter also gets the names of the Kustomization applying the cluster path and its source.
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
# The Kustomization that applies the cluster path, and its source: when flate cannot read that
# one, nothing is rendered, and only its name tells it from any other
while (( $# > 1 )); do
  if [[ $1 == --path && -f $2/gotk-sync.yaml ]]; then
    yq -r --no-doc 'select(.kind == "Kustomization") | (.metadata.namespace // "flux-system") as $ns
      | "cluster sync: " + $ns + "/" + .metadata.name + " from " + (.spec.sourceRef.namespace // $ns) + "/" + (.spec.sourceRef.name // "")' \
      "$2/gotk-sync.yaml" >> "$out.err" 2> /dev/null || true
  fi
  shift
done
exit "$rc"
