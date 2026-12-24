#!/usr/bin/env bash
# Usage: flux-entry.sh <tree> <cluster-path>
# Prints the directory of <tree> to hand to flate: the folder where `flux bootstrap` writes
# gotk-sync.yaml (flux-system, or another --namespace) when it leads to the cluster path, the
# cluster path itself otherwise. Given the cluster path, flate 0.8.1+ loses the
# Kustomizations, without an error, when that folder's kustomization.yaml has patches, and
# may loop forever even without patches. Before 0.8.1, flate given the folder loses the
# changes: change both together.
# Called for each tree, as a pull request may add or remove the bootstrap.
set -euo pipefail

normalize() { # <path>, as Flux writes it: ./clusters/a, clusters/a/, ., empty for the root
  local path=$1
  while [[ $path == ./* || $path == /* ]]; do path=${path#.}; path=${path#/}; done
  while [[ $path == */ ]]; do path=${path%/}; done
  if [[ $path == . ]]; then path=; fi
  printf '%s\n' "$path"
}

# Whether flate reads <folder>/gotk-sync.yaml: a kustomization.yaml may leave it out
listed() { # <folder>
  local file
  for file in "$1"/{kustomization.yaml,kustomization.yml,Kustomization}; do
    [[ -f $file ]] || continue
    yq -e '.resources[] | select(. == "gotk-sync.yaml" or . == "./gotk-sync.yaml")' "$file" > /dev/null 2>&1
    return
  done
}

# Whether a Kustomization of <folder>/gotk-sync.yaml applies <path>, a parent or a directory
# below. One that applies another cluster, or nothing but its own folder, would hide <path>
applies() { # <tree> <folder> <path>
  local sync
  while read -r sync; do
    sync=$(normalize "$sync")
    [[ $sync/ != "$2"/* ]] || continue
    if [[ -z $3 || -z $sync || $3/ == "$sync"/* || $sync/ == "$3"/* ]]; then return 0; fi
  done < <(yq -r --no-doc 'select(.kind == "Kustomization") | .spec.path // "."' "$1/$2/gotk-sync.yaml" 2> /dev/null)
  return 1
}

tree=$1 cluster=$(normalize "$2")
entry=$tree${cluster:+/$cluster}
for sync in "$entry"/*/gotk-sync.yaml; do
  [[ -f $sync ]] || continue
  folder=${sync%/*}
  if listed "$folder" && applies "$tree" "${folder#"$tree"/}" "$cluster"; then
    entry=$folder
    break
  fi
done
printf '%s\n' "$entry"
