#!/usr/bin/env bash
# Usage: flux-entry.sh <cluster-path>, from the directory holding pr/ and base/
# Prints the directory to hand to flate: the flux-system folder of a `flux bootstrap`
# layout, the cluster path itself otherwise. From 0.8.1, flate given the cluster path loses
# the Kustomizations when flux-system/kustomization.yaml has patches, without an error; before
# 0.8.1, flate given the flux-system folder loses the changes. Change both together.
set -euo pipefail
path=${1%/}
if [[ -f pr/$path/flux-system/gotk-sync.yaml && -f base/$path/flux-system/gotk-sync.yaml ]]; then
  path=$path/flux-system
fi
printf '%s\n' "$path"
