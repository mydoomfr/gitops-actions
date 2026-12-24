#!/usr/bin/env bash
# Usage: render.sh <action> <dir>, from the directory holding pr/ and base/
# Runs the render step (id: diff) of an action as the runner does, on the clusters/e2e path
# and the default of its other inputs. Its files go to <dir>/<action>, its outputs to
# <dir>/outputs, and what it prints to <dir>/log too.
set -euo pipefail

action=$(cd "$(dirname "$0")/../../$1" && pwd) dir=$2
mkdir -p "$dir"
: > "$dir/outputs"
yq '.runs.steps[] | select(.id == "diff") | .run' "$action/action.yml" > "$dir/step.sh"
env=(RUNNER_TEMP="$dir" GITHUB_OUTPUT="$dir/outputs" GITHUB_ACTION_PATH="$action")
while read -r line; do env+=("$line"); done < <(yq -o json . "$action/action.yml" | jq -r '
  (.inputs | map_values(.default // "" | tostring) | .path = "clusters/e2e") as $inputs
  | .runs.steps[] | select(.id == "diff").env | to_entries[]
  | "\(.key)=\(.value | tostring | gsub("\\$\\{\\{ *inputs\\.(?<name>[a-z0-9-]+) *\\}\\}"; $inputs[.name]))"')
env "${env[@]}" bash --noprofile --norc -eo pipefail "$dir/step.sh" 2>&1 | tee "$dir/log"
