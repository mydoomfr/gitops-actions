#!/usr/bin/env bash
# Usage: flux-entry.sh <tree> [<cluster-path> [<other tree>]]
# Prints the directory of <tree> to hand to flate for the cluster path. Without one, only
# removes what an earlier call wrote. The other tree is the one flate compares it with.
# flate starts where Flux does: the folder of the gotk-sync.yaml `flux bootstrap` writes
# (flux-system, or another --namespace), when it applies the cluster path. Given the cluster
# path, flate 0.8.1+ loses the Kustomizations, without an error, when that folder's
# kustomization.yaml has patches, may loop forever, and takes subdirectories for other
# clusters. Before 0.8.1, flate given the folder loses the changes: change both together.
# Four layouts need a gotk-sync.yaml outside the cluster path, in <tree>/.flux-entry:
# - the folder's kustomization.yaml has patches, none on the sync: from the folder, `flate diff all`
#   shows nothing when the pull request leaves the cluster path as it is. But when it edits these
#   patches, or a kustomization.yaml above, the folder is right: from the copy, charts go missing
#   or objects look added;
# - the kustomization.yaml of the cluster path has patches, that of the folder has none: flate
#   loses the Kustomizations from either;
# - the sync only applies a directory below: the same, when the folder has patches;
# - git holds no sync, such as with a FluxInstance that only lives in the cluster: a sync made
#   up here keeps the cluster in one piece. Not when the other tree has to be read by
#   subdirectory: every object next to the Kustomizations would look deleted.
# The cluster path remains for the others.
# Called for each tree, as a pull request may add or remove the bootstrap.
set -euo pipefail

normalize() { # <path>, as Flux writes it: ./clusters/a, clusters/a/, ., empty for the root
  local path=$1
  while [[ $path == ./* || $path == /* ]]; do path=${path#.}; path=${path#/}; done
  while [[ $path == */ ]]; do path=${path%/}; done
  if [[ $path == . ]]; then path=; fi
  printf '%s\n' "$path"
}

kustomization() { # <dir>, prints its kustomization file, if any
  local file
  for file in "$1"/{kustomization.yaml,kustomization.yml,Kustomization}; do
    if [[ -f $file ]]; then printf '%s\n' "$file"; return; fi
  done
}

# Whether flate reads <folder>/gotk-sync.yaml: a kustomization.yaml may leave it out
listed() { # <folder>
  local file
  file=$(kustomization "$1")
  [[ -z $file ]] ||
    yq -e '.resources[] | select(. == "gotk-sync.yaml" or . == "./gotk-sync.yaml")' "$file" > /dev/null 2>&1
}

# Whether the kustomization file of <dir> has a field that keeps flate from telling which file
# declares an object
patched() { # <dir>
  local file
  file=$(kustomization "$1")
  [[ -n $file ]] && yq -e '[.patches, .patchesStrategicMerge, .patchesJson6902, .replacements, .images, .imageTags, .replicas,
    .vars, .crds, .configurations, .transformers, .labels[].fields] | .[] | select(length > 0)' "$file" > /dev/null 2>&1
}

# How a Kustomization of <folder>/gotk-sync.yaml applies <path>: "whole", itself or through a
# parent directory, or "part", a directory below. Nothing when it applies another cluster, or
# only its own folder: that would hide <path>
applies() { # <tree> <folder> <path>
  local sync how=
  while read -r sync; do
    sync=$(normalize "$sync")
    if [[ $sync/ == "$2"/* ]]; then
      continue
    elif [[ -z $sync || $3/ == "$sync"/* ]]; then
      how=whole
      break
    elif [[ -z $3 || $sync/ == "$3"/* ]]; then
      how=part
    fi
  done < <(yq -r --no-doc 'select(.kind == "Kustomization") | .spec.path // "."' "$1/$2/gotk-sync.yaml" 2> /dev/null)
  printf '%s\n' "$how"
}

json() { yq -o json -I0 --no-doc '.' "$@" 2> /dev/null; } # <file>..., one object per document

# Whether git holds a cluster at <dir> but not what applies it: some Flux objects, none of them
# applying <dir> or a part of it, nor named like the sync and its source. Not for a directory
# flate would refuse to apply whole, such as the parent of several clusters, where names repeat
unsynced() { # <dir> <path>
  local file flux=() loose=()
  [[ -d $1 ]] || return 1
  # Neither Flux nor flate applies .sops.yaml or .github: dot files are left out of both lists
  while read -r file; do flux+=("$file"); done < \
    <(grep -rlE --include='*.yaml' --include='*.yml' --exclude='.*' --exclude-dir='.*' 'fluxcd\.(controlplane\.)?io/' "$1")
  (( ${#flux[@]} )) && json "${flux[@]}" | jq -se --arg path "$2" '
    def norm: ltrimstr("./") | rtrimstr("/") | if . == "." then "" else . end;
    def within($dir): $dir == "" or . == $dir or startswith($dir + "/");
    map(select(.apiVersion // "" | contains("fluxcd.")))
    | any(.[]; .kind | IN("Kustomization", "HelmRelease", "ResourceSet"))
    and all(.[]; .kind != "FluxInstance"
      and (.metadata.name != "flux-system" or .kind != "Kustomization" and (.apiVersion | startswith("source.") | not)))
    and all(.[] | select(.kind == "Kustomization") | .spec.path // "" | norm; . as $dir | (within($path) or ($path | within($dir))) | not)' \
    > /dev/null 2>&1 || return 1
  # Flux applies a directory with a kustomization file as one resource, and any other file as is
  while read -r file; do loose+=("$file"); done < <(find "$1" -name '.*' ! -path "$1" -prune -o -type d \( -exec test -f {}/kustomization.yaml \; \
    -o -exec test -f {}/kustomization.yml \; -o -exec test -f {}/Kustomization \; \) -prune \
    -o -type f \( -name '*.yaml' -o -name '*.yml' \) -print)
  (( ${#loose[@]} == 0 )) || json "${loose[@]}" | jq -se '
    map(select(. != null) | [.apiVersion, .kind, .metadata.namespace // "", .metadata.name])
    | all(.[]; all(.[]; type == "string")) and length == (unique | length)' > /dev/null 2>&1
}

# Whether the kustomization files of <folder> and of the directories above, with the patches they
# read, are the same in the other tree
unchanged() { # <folder> <other tree>
  local dir=$1 file other patch
  [[ -n $2 ]] || return 1
  while :; do
    file=$(kustomization "$dir") other=$(kustomization "$2${dir#"$tree"}")
    [[ ${file#"$tree"} == "${other#"$2"}" ]] && { [[ -z $file ]] || cmp -s "$file" "$other"; } || return 1
    while read -r patch; do
      [[ ! -f $dir/$patch ]] || cmp -s "$dir/$patch" "$2${dir#"$tree"}/$patch" || return 1
    done < <([[ -z $file ]] || json "$file" | jq -r '(.patches[]?, .patchesJson6902[]? | .path // empty), .patchesStrategicMerge[]?')
    [[ $dir != "$tree" ]] || return 0
    dir=${dir%/*}
  done
}

# Whether the patches of <folder> leave its sync as it is, such as those on the controllers: a
# copy would lose the others, a postBuild for one. False when in doubt
spares_sync() { # <folder>
  local file patch
  file=$(kustomization "$1")
  json "$file" | jq -e 'all(.components, .replacements, .vars, .crds, .configurations, .transformers, .namespace,
    .namePrefix, .nameSuffix, [.labels[]?.fields // []][]; . // [] | length == 0)' > /dev/null 2>&1 || return 1
  {
    json "$file" | jq -c '(.patches[]? | select(.target)), .patchesJson6902[]? | .target.kind // ""'
    # Without a target, a patch names its object itself, inline or in a file
    while read -r patch; do
      patch=$(jq -r . <<< "$patch")
      if [[ -f $1/$patch ]]; then patch=$(< "$1/$patch"); fi
      yq -o json -I0 --no-doc '.kind // ""' <<< "$patch" 2> /dev/null | grep . || echo '""'
    done < <(json "$file" | jq -c '(.patches[]? | select(.target | not) | .path // .patch // ""), .patchesStrategicMerge[]?')
  } | jq -se '
    # kustomize matches the kind of a target as a whole regular expression, and any kind without one
    all(.[]; . as $kind | $kind != "" and all("Kustomization", "GitRepository", "OCIRepository", "Bucket";
      test("^(?:\($kind))$") | not))' > /dev/null 2>&1
}

# Sets whole and part, the first folders of <tree> whose sync applies the cluster path as such
find_sync() { # <tree>
  local sync folder
  whole='' part=''
  for sync in "$1${cluster:+/$cluster}"/*/gotk-sync.yaml; do
    [[ -f $sync ]] || continue
    folder=${sync%/*}
    listed "$folder" || continue
    case $(applies "$1" "${folder#"$1"/}" "$cluster") in
      whole) whole=${whole:-$folder} ;;
      part) part=${part:-$folder} ;;
    esac
  done
}

# Whether the cluster of <tree> can be read in one piece too: from a sync, made up or not, or from
# the one flate makes of a FluxInstance. One that is not there at all has nothing to compare
in_one_piece() { # <tree>
  local dir=$1${cluster:+/$cluster}
  find_sync "$1"
  [[ -n $whole$part || ! -d $dir ]] || unsynced "$dir" "$cluster" ||
    grep -rqE --include='*.yaml' --include='*.yml' --exclude-dir='.*' '^kind: *FluxInstance' "$dir"
}

# What an earlier call for <tree> wrote
clean() {
  if [[ -f $tree/.flux-entry/sourceignore ]]; then mv "$tree/.flux-entry/sourceignore" "$tree/.sourceignore"; fi
  git -C "$tree" rm -rqf --cached --ignore-unmatch .flux-entry > /dev/null 2>&1 || true
  rm -rf "$tree/.flux-entry"
}

# Writes stdin as the gotk-sync.yaml of <tree>/.flux-entry
own_entry() {
  mkdir "$tree/.flux-entry"
  cat > "$tree/.flux-entry/gotk-sync.yaml"
  # flate does not read a file git ignores, such as with a .gitignore that lists what to keep,
  # unless it is in the index
  if git -C "$tree" check-ignore -q .flux-entry/gotk-sync.yaml 2> /dev/null; then
    git -C "$tree" add -fN .flux-entry/gotk-sync.yaml
  fi
  entry=$tree/.flux-entry
}

tree=$1
clean
if (( $# == 1 )); then exit; fi
cluster=$(normalize "$2")
entry=$tree${cluster:+/$cluster}
find_sync "$tree"
if [[ -n $whole ]]; then
  # From the cluster path up: the sync may apply a parent directory
  dir=$entry
  until patched "$dir" || [[ $dir == "$tree" ]]; do dir=${dir%/*}; done
  if patched "$whole"; then
    if unchanged "$whole" "${3:-}" && spares_sync "$whole"; then own_entry < "$whole/gotk-sync.yaml"; else entry=$whole; fi
  elif patched "$dir"; then
    own_entry < "$whole/gotk-sync.yaml"
  else
    entry=$whole
  fi
elif [[ -n $part ]]; then
  own_entry < "$part/gotk-sync.yaml"
elif unsynced "$entry" "$cluster" && { [[ -z ${3:-} ]] || in_one_piece "$3"; }; then
  # A source no file declares is the working tree to flate. Its own name: flate mixes it up with
  # the flux-system the other tree may declare
  own_entry << EOF
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: flux-system
  namespace: flux-system
spec:
  interval: 10m
  path: "./$cluster"
  prune: true
  sourceRef:
    kind: GitRepository
    name: flux-entry
EOF
  # Nor does flate read a file the .sourceignore leaves out, such as one that lists what to keep
  if [[ -f $tree/.sourceignore && ! -L $tree/.sourceignore ]]; then
    cp -p "$tree/.sourceignore" "$entry/sourceignore"
    printf '\n!/.flux-entry\n' >> "$tree/.sourceignore"
  fi
fi
printf '%s\n' "$entry"
