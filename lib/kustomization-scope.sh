#!/usr/bin/env bash
# Usage: kustomization-scope.sh <ks.json> <pr-dir> <base-dir> [<cluster-path>]
# Tells whether the pull request diff shows the rendered change of each Kustomization in
# `flate diff ks -o json`, and of each one an object leaves for another producer. Prints
# {"<namespace>/<name>": {why, source, path}}, the key starting with "<cluster> " when flate
# reports several, why being:
#   remote    it pulls a remote resource, component or base (URL, git remote)
#   external  it reads another Flux source than the files of the pull request (see
#             `checkout` below), or a path missing from the tree
#   indirect  the pull request changes no file under its path (shared base, variable)
#   edited    the pull request edits a kustomization file under its path beyond
#             `images:` (components, patches, generators...), whose effect its diff hides,
#             or it no longer declares, at the same path, one an object leaves
#   direct    the pull request only edits manifests or `images:` under its path, so its
#             diff shows the change
# The first that matches wins: a remote URL bump edits a file under the path too.
# With <cluster-path>, Flux declarations are read only where that cluster's render goes,
# so that a source another cluster of the repository declares does not count. The source
# applying that path is the pull request's files to flate; without it, only the
# GitRepository flux-system/flux-system is known to be.
# FLATE_SOURCE_ROOT is read as flate does.
set -euo pipefail

ks=$1 pr=$2 base=$3 cluster=${4:-}
changed=$(git -C "$pr" diff --name-only HEAD^1 HEAD 2> /dev/null || true)

# Prints the remote entries of the kustomization in <dir>, following local directories
remotes() { # <root> <dir> <depth>
  local root=$1 dir=$2 depth=$3 file entry
  (( depth <= 8 )) || return 0
  for file in "$root/$dir"/{kustomization.yaml,kustomization.yml,Kustomization}; do
    [[ -f $file ]] || continue
    yq -r '[.resources, .components, .bases] | .[] | select(. != null) | .[] | select(tag == "!!str")' "$file" 2> /dev/null |
      while read -r entry; do
        if [[ $entry == *://* || $entry == git@* || $entry == *\?ref=* || $entry == *.git//* ]]; then
          echo "$entry"
        elif [[ -d $root/$dir/$entry ]]; then
          remotes "$root" "$dir/$entry" $((depth + 1))
        fi
      done
  done
}

# Flux files under the given directories of the pull request tree. No match is no file:
# grep exits 1, which pipefail would turn into a failure
flux_files() { # <dir>...
  { grep -rlE --include='*.yaml' --include='*.yml' \
    '^kind: (Kustomization|GitRepository|OCIRepository|Bucket|ExternalArtifact|FluxInstance)\b' "$@" 2> /dev/null || true; } | sort -u
}

# yq over many files at once, file by file when one does not parse: a whole batch would
# otherwise be lost, and stop the script under errexit
yq_all() { # <expression> <file>..., evaluated per document
  local expr=$1 out file
  shift
  (( $# )) || return 0
  if out=$(yq e -r --no-doc "$expr" "$@" 2> /dev/null); then
    [[ -z $out ]] || printf '%s\n' "$out"
  else
    for file; do yq e -r --no-doc "$expr" "$file" 2> /dev/null || true; done
  fi
}

# Absolute path of an existing file or directory, symlinks resolved; nothing otherwise
resolve() { # <path>
  if [[ -d $1 ]]; then
    (cd "$1" && pwd -P)
  elif [[ -f $1 ]]; then
    (cd "${1%/*}" && printf '%s/%s\n' "$(pwd -P)" "${1##*/}")
  fi
}

# Files and directories a cluster's render reads, from one of the trees: the cluster
# path, then the spec.path of every Flux Kustomization reading a GitRepository (the
# repository root when it sets none; the path of another source is inside its artifact)
# and the local files and directories every kustomization.yaml lists, until no new one
cluster_paths() { # <root> <cluster-path>
  local root=$1 paths queue files file
  paths=$(resolve "$root/$2")
  [[ -n $paths ]] || return 0
  queue=$paths
  while [[ -n $queue ]]; do
    printf '%s\n' "$paths" > "$work/known"
    queue=$({
      # One yq per batch of files, not per file: the tree may hold hundreds
      files=()
      while read -r file; do files+=("$file"); done < <(while read -r path; do flux_files "$path"; done <<< "$queue" | sort -u)
      yq_all 'select(.kind == "Kustomization" and ((.apiVersion // "") | test("^kustomize\\.toolkit\\.fluxcd\\.io/"))
          and (.spec.sourceRef.kind // "GitRepository") == "GitRepository")
        | (.spec.path // "") | sub("^$"; ".")' ${files[@]+"${files[@]}"} |
        while read -r entry; do printf '%s/%s\n' "$root" "$entry"; done
      files=()
      while read -r file; do files+=("$file"); done < <(while read -r path; do
        find "$path" \( -name kustomization.yaml -o -name kustomization.yml -o -name Kustomization \) 2> /dev/null
      done <<< "$queue" | sort -u)
      yq_all 'filename as $f | ((.resources // []) + (.components // []) + (.bases // []))[]
        | select(tag == "!!str") | select(test("://|^git@") | not) | $f + "\t" + .' ${files[@]+"${files[@]}"} |
        while IFS=$'\t' read -r file entry; do printf '%s/%s\n' "${file%/*}" "$entry"; done
    } | sort -u | while read -r entry; do resolve "$entry"; done | sort -u |
      # Only what is neither known nor inside a known directory
      awk 'NR == FNR { known[++n] = $0; next }
        { for (i = 1; i <= n; i++) if ($0 == known[i] || index($0, known[i] "/") == 1) next; print }' "$work/known" -)
    if [[ -n $queue ]]; then paths=$(printf '%s\n%s' "$paths" "$queue"); fi
  done
  echo "$paths"
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
read_paths=$pr base_paths=$base
if [[ -n $cluster ]]; then
  read_paths=$(cluster_paths "$pr" "$cluster")
  base_paths=$(cluster_paths "$base" "$cluster")
  if [[ -z $read_paths ]]; then
    echo "::warning::kustomization-scope: cluster path $cluster not found, reading the whole tree" >&2
    read_paths=$pr
  fi
fi

# Flux Kustomizations and the sources they may read, declared under the paths on stdin:
# [{kind, namespace, name, path, source}] for a Kustomization, path and source being its
# spec.path and sourceRef, [{kind, namespace, name, spec}] for a source. A FluxInstance
# stands for the source and the Kustomization its spec.sync creates
declarations() {
  local path file dirs=() files=()
  while read -r path; do [[ -z $path ]] || dirs+=("$path"); done
  (( ${#dirs[@]} )) || { echo '[]'; return 0; }
  while read -r file; do files+=("$file"); done < <(flux_files "${dirs[@]}")
  yq_all 'select(tag == "!!map") | select((.kind == "Kustomization"
        and ((.apiVersion // "") | test("^kustomize\\.toolkit\\.fluxcd\\.io/")))
      or .kind == "GitRepository" or .kind == "OCIRepository" or .kind == "Bucket"
      or .kind == "ExternalArtifact" or .kind == "FluxInstance")
    | {"kind": .kind, "namespace": (.metadata.namespace // ""), "name": .metadata.name, "spec": .spec} | @json' \
    ${files[@]+"${files[@]}"} |
    jq -sc 'map(if .kind == "Kustomization" then
        {kind, namespace, name, path: (.spec.path // ""), source: {kind: (.spec.sourceRef.kind // "GitRepository"),
          namespace: (.spec.sourceRef.namespace // .namespace), name: (.spec.sourceRef.name // "")}}
      elif .kind == "FluxInstance" then .namespace as $ns | (.spec.sync | objects) as $sync | ($sync.name // $ns) as $name
        | {kind: $sync.kind, namespace: $ns, name: $name, spec: {url: $sync.url, bucketName: $sync.ref,
            ref: (if $sync.kind == "GitRepository" then {name: $sync.ref}
              elif ($sync.ref // "" | startswith("sha256:")) then {digest: $sync.ref} else {tag: $sync.ref} end)}},
          {kind: "Kustomization", namespace: $ns, name: $name, path: ($sync.path // ""),
            source: {kind: $sync.kind, namespace: $ns, name: $name}}
      else {kind, namespace, name, spec: (.spec // {})} end)'
}
{ declarations <<< "$read_paths"; declarations <<< "$base_paths"; } > "$work/declarations.json" # pull request, then base
origin=$(git -C "$pr" remote get-url origin 2> /dev/null || true)

# Where a Kustomization reads its files, separated by \x1f: "checkout" when flate reads them
# from the two trees, "external" when it does not on either side, nothing when no tree
# declares the Kustomization; its source; the directory of the checkout the source holds;
# its spec.path in the base, or in the pull request for a new one; true when the pull request
# keeps that path. An object without a namespace matches any, a parent kustomization.yaml may
# set it. Another cluster of the repository may declare one with the same name: the one with
# the same path wins.
source_of() { # <namespace> <name> <path> <cluster>
  jq -rs --arg ns "$1" --arg name "$2" --arg path "$3" --arg cluster "$4" --arg origin "$origin" '
    def norm: ltrimstr("./") | rtrimstr("/") | if . == "." then "" else . end;
    # Host and path of a git URL, whatever its scheme, user, port and .git suffix
    def repository: ascii_downcase | sub("^[a-z+]+://"; "") | sub("^[^/@]*@"; "") | sub(":[0-9]+/"; "/")
      | sub(":"; "/") | rtrimstr("/") | rtrimstr(".git");
    def same($id): .kind == $id.kind and .name == $id.name
      and (.namespace == $id.namespace or .namespace == "" or $id.namespace == "");
    # Directory FLATE_SOURCE_ROOT gives a source, null for none
    def mapped: . as $id | [$ENV.FLATE_SOURCE_ROOT // "" | split(":")[]
      | capture("^((?<namespace>[^/=]+)/)?(?<name>[^/=]+)=(?<dir>.+)$")
      | select(.name == $id.name and (.namespace == null or $id.namespace == "" or .namespace == $id.namespace))
      | .dir | norm][0];
    # Whether the Kustomizations applying the cluster path all read this source: flate then
    # takes it for the checkout. It may also do so for one applying a parent directory, but
    # not when that one is the root of an artifact, "./": left out, listed rather than hidden
    def entry($all): . as $id | [$all[] | select(.kind == "Kustomization" and $cluster != ""
          and ([(.source | mapped // ""), (.path | norm)] - [""] | join("/")) == ($cluster | norm))]
      | length > 0 and all(.[]; .source | same($id));
    # Directory of the checkout flate reads a declared source from, null when it fetches the
    # source or reads a commit of it
    # flate takes the GitRepository flux-system/flux-system for the checkout, applied or not
    def checkout($all): mapped as $dir
      | ($dir != null or entry($all) or same({kind: "GitRepository", namespace: "flux-system", name: "flux-system"})) as $local
      | .spec as $spec
      | if .kind == "GitRepository" then
          ($origin != "" and ($spec.url // "" | repository) == ($origin | repository)) as $same
          | ($spec.ref // {}) as $ref
          | if $spec.recurseSubmodules == true then null
            elif $ref.commit or $ref.tag or $ref.semver or ($ref.name and ($ref.name | startswith("refs/heads/") | not))
            then (if $same and $dir == "" then "" else null end)
            elif $same or $local then $dir // "" else null end
        elif .kind == "OCIRepository" then
          if $local and ($spec.url // "" | startswith("oci://")) and ($spec.ref.digest // $spec.ref.semver) == null
            and ($spec.ref.tag // "" | test("[:/@]") | not) then $dir // "" else null end
        elif .kind == "Bucket" then
          if $local and ($spec.bucketName // "" | contains("/") | not) then $dir // "" else null end
        else null end;
    # The pull request side, then the base one: null where the Kustomization is not declared
    map(. as $all
      | [.[] | select(.kind == "Kustomization" and .name == $name and (.namespace == $ns or .namespace == ""))]
      | sort_by([(.path | norm) != $path, .namespace != $ns])[0] | if . == null then null else
          (.path | norm) as $applied | .source
          | . as $id | [$all[] | select(.kind != "Kustomization" and same($id)) | checkout($all)]
          | {name: $id.name, path: $applied, dir: (if any(. == null) or $id.kind == "ExternalArtifact" then null
              # A source no file declares is the checkout to flate
              else .[0] // ($id | mapped) // "" end)} end)
    | (.[1] // .[0]).path as $applied | (.[0] != null and .[0].path == $applied) as $kept
    | map(select(. != null)) | (map(select(.dir == null)) + .)[0] // empty
    | [(if .dir == null then "external" else "checkout" end), .name, .dir // "", $applied, ($kept | tostring)]
    | join("\u001f")' "$work/declarations.json"
}

# Whether the pull request changes a file under <path>, the repository root included
edited() { # <path>
  [[ -n $changed ]] || return 1
  [[ -n $1 ]] || return 0
  grep -qE "^$(sed 's/[][\.*^$+?(){}|/]/\\&/g' <<< "$1")(/|$)" <<< "$changed"
}

# Whether the pull request changes a kustomization file under <path> beyond `images:`,
# which Renovate bumps and the diff shows
restructured() { # <path>
  local file old new
  while read -r file; do
    case ${file##*/} in kustomization.yaml | kustomization.yml | Kustomization) ;; *) continue ;; esac
    [[ -z $1 || $file == "$1"/* ]] || continue
    old=$(yq -o json 'del(.images)' "$base/$file" 2> /dev/null || echo absent)
    new=$(yq -o json 'del(.images)' "$pr/$file" 2> /dev/null || echo absent)
    if [[ $old != "$new" ]]; then return 0; fi
  done <<< "$changed"
  return 1
}

# A Kustomization objects leave (producerChange, flate 0.8.1+) comes without its path, and is
# also a parent when it keeps changes of its own
jq -r '[if type == "array" then .[] else . end | (.cluster // "") as $cluster | .changes // [] | .[]
    | (.parent + {left: false}), (.producerChange.from | objects | . + {left: true}) | select(.kind == "Kustomization")
    | {cluster: $cluster, namespace: (.namespace // ""), name, path: (.path // ""), left}]
  | group_by([.cluster, .namespace, .name])[]
  | [.[0].cluster, .[0].namespace, .[0].name, (map(.path) | max), (any(.left) | tostring)] | join("\u001f")' "$ks" |
  while IFS=$'\x1f' read -r of ns name shown left; do
    path=${shown#./} path=${path%/}
    if [[ $path == . ]]; then path=; fi
    IFS=$'\x1f' read -r from sname dir applied kept < <(source_of "$ns" "$name" "$path" "${of:-$cluster}") ||
      from='' sname='' dir='' applied='' kept=''
    if [[ -z $shown ]]; then path=$applied; fi
    if [[ -z $shown && -n $from ]]; then shown=${applied:-.}; fi
    if [[ -n $dir ]]; then path=$dir${path:+/$path}; fi
    # Whole output first: `head` closing the pipe early would kill the script under pipefail
    remote=$({ remotes "$pr" "$path" 0; remotes "$base" "$path" 0; } | sed -n 1p)
    # Whatever the local files say
    if [[ $from == external ]]; then
      why=external source=$sname
    elif [[ -n $remote ]]; then
      why=remote source=$remote
    elif [[ -n $path && ! -e $pr/$path && ! -e $base/$path ]]; then
      why=external source=$sname
    elif ! edited "$path"; then
      why=indirect source=
    elif restructured "$path"; then
      why=edited source=
    # Generated by a ResourceSet or a chart, from a source no file names: at the root, any
    # changed file would count as its own
    elif [[ -z $from && -z $path ]]; then
      why=indirect source=
    # Renamed, removed or pointed elsewhere: the diff shows it, not the objects it leaves
    elif [[ $left == true && $kept != true ]]; then
      why=edited source=
    else
      why=direct source=
    fi
    jq -n --arg k "${of:+$of }$ns/$name" --arg why "$why" --arg source "$source" --arg path "$shown" \
      '{($k): {why: $why, source: $source, path: $path}}'
  done | jq -s 'add // {}'
