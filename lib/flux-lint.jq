# Review warnings read from `flate diff -o json` changes, loaded by flux-diff-comment.sh.
# lint: {changes, kustomizations?, removal_kinds?} -> [{rule, resource, parent, detail}], sorted
# and without duplicates. routine: same input -> whether only images and versions change.
# Each rule rests on a row of tests/lint/SEMANTICS.md, named in its comment.

def lint_id: if (.namespace // "") != "" then "\(.namespace)/\(.name)" else .name end;
# The producer of a change, with its cluster when flate reports one. flate gives the entry
# path of the cluster no kind: a Kustomization it does not see applies it. Its path stays out
# of the text: it is the folder given to flate, not always one of the repository
def cluster_suffix: if (.cluster // "") | IN("", ".") | not then " (\(.cluster))" else "" end;
def lint_parent: (.parent | if (.kind // "") != "" then "\(.kind) \(lint_id)"
  else "Kustomization applying the entry path" end) + cluster_suffix;

# API group of a change, "" for the core group: a custom resource may reuse a core kind
def lint_group: [.apiVersion, .new.apiVersion, .old.apiVersion | strings | select(. != "")][0] // ""
  | if test("/") then split("/")[0] else "" end;
def is($group; $kinds): lint_group == $group and (.kind | IN($kinds[]));
# An object across producers: removed from one and added to another, it moves
def object_key: [.cluster // "", lint_group, .kind, .namespace // "", .name] | tojson;

# Fields of spec that differ between both sides, as spec.<key>
def changed_keys($keys): (.old.spec // {}) as $o | (.new.spec // {}) as $n
  | [$keys[] | select($o[.] != $n[.]) | "spec.\(.)"];
# Same, for every key of spec outside the mutable ones
def changed_outside($mutable): (.old.spec // {}) as $o | (.new.spec // {}) as $n
  | changed_keys([$o + $n | keys[] | select(IN($mutable[]) | not)]);

# A kustomize-controller setting on one of $sides: a label or an annotation, its value
# compared case-insensitively (SEMANTICS.md F1, F3)
def flux_set($sides; $key; $value): any($sides[] | objects | .metadata | (.labels, .annotations) | objects
  | .[$key] | strings; ascii_downcase == ($value | ascii_downcase));

# A Helm hook that Helm deletes before creating it again: its delete policy, before-hook-
# creation by default, or hook-succeeded once it ran (H4)
def hook_recreated: (.new.metadata.annotations | objects // {}) as $a
  | .parent.kind == "HelmRelease" and ($a["helm.sh/hook"] | type) == "string"
  and (($a["helm.sh/hook-delete-policy"] | strings // "before-hook-creation") | split(",")
    | any(.[]; gsub("\\s"; "") | IN("before-hook-creation", "hook-succeeded")));

# A Kubernetes quantity in bytes, nothing when it does not parse
def bytes: capture("^(?<n>[0-9]+(\\.[0-9]+)?)(?<u>Ki|Mi|Gi|Ti|Pi|Ei|k|M|G|T|P|E)?$")
  | (.n | tonumber) * ({"": 1, k: 1e3, M: 1e6, G: 1e9, T: 1e12, P: 1e15, E: 1e18,
      Ki: pow(2; 10), Mi: pow(2; 20), Gi: pow(2; 30), Ti: pow(2; 40), Pi: pow(2; 50), Ei: pow(2; 60)}[.u // ""]);

# Both sides with the defaults the API server fills before it validates an update, for
# the fields immutable compares: writing a default out, or dropping it, changes nothing (K11)
def defaulted:
  def spec_with(f): if (.spec // {} | type) == "object" then .spec = (.spec // {} | f) else . end;
  def claim: .volumeMode //= "Filesystem";
  if is("apps"; ["StatefulSet"]) then
    (.old, .new) |= spec_with(.podManagementPolicy |= (if . == null or . == "" then "OrderedReady" else . end)
      | if (.volumeClaimTemplates | type) == "array" then
          .volumeClaimTemplates |= map(if type == "object" and (.spec // {} | type) == "object"
            then .spec = (.spec // {} | claim) else . end)
        else . end)
  # completions is 1 only when neither it nor parallelism is set. The new side is the Job in
  # the cluster once the manifest is applied: a field the old manifest left out keeps the
  # value the API server gave it, one it set and the new one drops is defaulted again
  elif is("batch"; ["Job"]) then
    def job: (if .completions == null and .parallelism == null then .completions = 1 else . end)
      | .parallelism //= 1 | .completionMode //= "NonIndexed";
    (.old.spec | objects // {}) as $old
    | ($old | job) as $live
    | .old |= spec_with(job)
    | .new |= spec_with(reduce ("completions", "parallelism") as $k (.;
        if .[$k] == null and $old[$k] == null and $live[$k] != null then .[$k] = $live[$k] else . end) | job)
  elif is(""; ["PersistentVolumeClaim"]) then (.old, .new) |= spec_with(claim)
  else . end;

# Updates the API server refuses: the apply fails, and the reconciliation with it, until
# the object is deleted and recreated
def immutable:
  select(.status == "changed" and (.old | type) == "object" and (.new | type) == "object"
    and all(.old.spec, .new.spec; type | IN("object", "null")))
  | defaulted
  | is(""; ["PersistentVolumeClaim"]) as $pvc
  # Read on the manifest or on the object in the cluster, under the annotation of the
  # controller; helm-controller never recreates (F1, F2, F9)
  | ({Kustomization: "kustomize.toolkit.fluxcd.io/force", "": "kustomize.toolkit.fluxcd.io/force",
      ResourceSet: "fluxcd.controlplane.io/force"}[.parent.kind // ""]) as $annotation
  | (if $annotation == null or (flux_set([.new, .old]; $annotation; "enabled") | not) then ""
    elif $pvc then " (Flux `force` enabled: recreating the claim can delete its data)"
    elif is("apps"; ["StatefulSet"]) and .new.spec.persistentVolumeClaimRetentionPolicy.whenDeleted == "Delete"
      then " (Flux `force` enabled: recreating it deletes its PersistentVolumeClaims, `whenDeleted: Delete`)"
    else " (Flux `force` enabled: recreated)" end) as $force
  | {resource: "\(.kind) \(lint_id)", parent: lint_parent} as $at
  | (if is("apps"; ["StatefulSet"]) then
      changed_outside(["replicas", "ordinals", "template", "updateStrategy", "revisionHistoryLimit",
        "persistentVolumeClaimRetentionPolicy", "minReadySeconds"])
    elif is("apps"; ["Deployment", "DaemonSet", "ReplicaSet"]) then changed_keys(["selector"])
    # The template of a suspended Job may change; completions only along with parallelism,
    # in Indexed mode (K3). Helm deletes and recreates its hooks (H4)
    elif is("batch"; ["Job"]) then
      if hook_recreated then []
      else changed_keys(["selector", "completionMode", "podFailurePolicy", "backoffLimitPerIndex", "managedBy",
          "successPolicy"] + if .old.spec.suspend == true then [] else ["template"] end)
        + if .old.spec.completions != .new.spec.completions
            and (.new.spec.completionMode != "Indexed" or .new.spec.completions != .new.spec.parallelism)
          then ["spec.completions"] else [] end
      end
    # Only the storage request and the attributes class may change; volumeName may be set
    # once, to bind the claim (K4)
    elif $pvc then
      def other_resources: .spec.resources // {} | del(.requests.storage)
        | if .requests == {} then del(.requests) else . end;
      changed_outside(["resources", "volumeAttributesClassName"]
        + if (.old.spec.volumeName // "") == "" then ["volumeName"] else [] end)
      + ((.old | other_resources) as $o | (.new | other_resources) as $n
        | [$o + $n | keys[] | select($o[.] != $n[.]) | "spec.resources.\(.)"])
    elif is("rbac.authorization.k8s.io"; ["RoleBinding", "ClusterRoleBinding"]) then
      if .old.roleRef != .new.roleRef then ["roleRef"] else [] end
    # An unset clusterIP is allocated by the API server, so only two set values conflict;
    # an ExternalName Service releases or allocates it (K7)
    elif is(""; ["Service"]) and ([.old, .new | .spec.type] | index("ExternalName") | not) then
      (.old.spec.clusterIP // "") as $a | (.new.spec.clusterIP // "") as $b
      | if $a != "" and $b != "" and $a != $b then ["spec.clusterIP"] else [] end
    else [] end) as $fields
  # The TTL of the Job in the cluster, the old one, deletes it once finished; Flux then
  # creates the new one
  | (if is("batch"; ["Job"]) and .old.spec.ttlSecondsAfterFinished != null
      then " (`ttlSecondsAfterFinished` set: fails until the previous Job finishes and its TTL expires)" else "" end) as $ttl
  | (if $fields != [] then
      $at + {rule: "immutable-field", detail: "\($fields | map("`\(.)`") | join(", ")) changed\($ttl)\($force)"}
    else empty end),
    (select($pvc)
      | (.old.spec.resources.requests.storage | strings) as $a
      | (.new.spec.resources.requests.storage | strings) as $b
      | select(($b | bytes) < ($a | bytes))
      | $at + {rule: "pvc-shrink", detail: "storage request `\($a)` → `\($b)`: a PersistentVolumeClaim can only grow\($force)"});

# Key of a Flux object or producer in the lint index
def lint_key($cluster; $namespace; $name): [$cluster // "", $namespace // "", $name] | tojson;

# The Flux objects among the changes, and the prune setting of each Kustomization, keyed
# by lint_key: built once, every removal looks its producer up. `from_entries` is avoided:
# older jq drops a false value
def lint_index($ctx):
  def objects($kind; $group): reduce ($ctx.changes[] | select(.kind == $kind and lint_group == $group)) as $c
    ({}; . + {(lint_key($c.cluster; $c.namespace; $c.name)): $c});
  {Kustomization: objects("Kustomization"; "kustomize.toolkit.fluxcd.io"),
   HelmRelease: objects("HelmRelease"; "helm.toolkit.fluxcd.io"),
   ResourceSet: objects("ResourceSet"; "fluxcd.controlplane.io"),
   prune: (reduce ($ctx.kustomizations // [] | .[]) as $k ({}; . + {(lint_key($k.cluster; $k.namespace; $k.name)): $k.prune}))};

# Whether deleting a removed object deletes what it applied: a HelmRelease (F7), a ResourceSet
# (F9) or a Kustomization by its settings (F5), none of them once suspended
def collects:
  if .old.spec.suspend == true then false
  elif is("kustomize.toolkit.fluxcd.io"; ["Kustomization"]) then (.old.spec.deletionPolicy // "") as $policy
    | ($policy | IN("Delete", "WaitForTermination")) or ($policy != "Orphan" and .old.spec.prune == true)
  else is("helm.toolkit.fluxcd.io"; ["HelmRelease"]) or is("fluxcd.controlplane.io"; ["ResourceSet"]) end;

# What Flux does on merge with a removed object, from its producer:
#   deleted   a HelmRelease, a ResourceSet or a pruning Kustomization no longer renders it
#   orphaned  a Kustomization that does not prune, or removed with `deletionPolicy: Orphan`
#   kept      an annotation keeps it, or its producer stays in the cluster and keeps it
#   ""        the prune setting of a Kustomization is unknown, as is the one that applies the
#             entry path; or a removed Kustomization renders itself, as the entry of a
#             cluster can: nothing tells what deletes it
# $seen: the producers already walked up, which such a loop would repeat without end
def fate($idx; $seen):
  .old.metadata.annotations as $a
  | lint_key(.cluster; .parent.namespace; .parent.name) as $k
  | ($seen + [.parent.kind + $k]) as $up
  | $idx[.parent.kind // ""][$k] as $obj
  | if .parent.kind + $k | IN($seen[]) then ""
    # Settings read on the object in the cluster, not on the manifest that removes it (F3, F9, H2)
    # nor a Helm hook, which is not part of the release (H4)
    elif (if .parent.kind == "HelmRelease" then $a["helm.sh/resource-policy"] == "keep" or $a["helm.sh/hook"] != null
        elif .parent.kind == "ResourceSet" then flux_set([.old]; "fluxcd.controlplane.io/prune"; "disabled")
        else flux_set([.old]; "kustomize.toolkit.fluxcd.io/prune"; "disabled")
          or flux_set([.old]; "kustomize.toolkit.fluxcd.io/reconcile"; "disabled")
          or flux_set([.old]; "kustomize.toolkit.fluxcd.io/ssa"; "Ignore") end) then "kept"
    # The deletion of the producer collects what it applied. Left in the cluster, it keeps its
    # objects, whatever its render here says
    elif $obj.status == "removed" then
      ($obj | fate($idx; $up)) as $own
      | if $own | IN("deleted", "") | not then "kept"
        elif $obj | collects then $own else "orphaned" end
    # Helm and flux-operator always delete what is no longer rendered (H1, F9)
    elif .parent.kind | IN("HelmRelease", "ResourceSet") then "deleted"
    elif .parent.kind != "Kustomization" then ""
    else
      # `flate get ks` names no cluster when the pull request tree keeps only one, while
      # the diff still names both sides. `//` would skip a false prune
      ([$idx.prune[$k], $idx.prune[lint_key(""; .parent.namespace; .parent.name)], ($obj.new.spec.prune | booleans)]
        | map(booleans) | .[0]) as $prune
      | if $prune == true then "deleted" elif $prune == false then "orphaned" else "" end
    end;
def fate($idx): fate($idx; []);

def removal_kinds: ["StatefulSet", "PersistentVolumeClaim", "Namespace", "CustomResourceDefinition", "NetworkPolicy"];
# Why deleting an object matters, "" for a kind neither in removal_kinds nor a Flux producer
def removal_risk:
  if is("apps"; ["StatefulSet"]) then
    if .old.spec.persistentVolumeClaimRetentionPolicy.whenDeleted == "Delete"
    then "its PersistentVolumeClaims go with it, `whenDeleted: Delete`, which can delete their data"
    else "its pods stop, its PersistentVolumeClaims stay" end
  elif is(""; ["PersistentVolumeClaim"]) then "deleting the claim can delete its data, depending on the `reclaimPolicy` of its volume"
  elif is(""; ["Namespace"]) then "deleting the namespace deletes every object in it"
  elif is("apiextensions.k8s.io"; ["CustomResourceDefinition"]) then
    "deleting the definition deletes every `\(.old.spec.names.kind // "custom resource")` in the cluster"
    + if .parent.kind == "HelmRelease" then ", unless the chart ships it in `crds/`, which Helm never deletes" else "" end
  elif is("networking.k8s.io"; ["NetworkPolicy"]) then "traffic it denied can then be allowed"
  elif collects then "deleting it deletes every object it applied"
  else "" end;

# The Helm release of the HelmRelease on a side of a change: its name and its namespace (H5)
def helm_release($side): .[$side].spec as $spec | ($spec.targetNamespace // "") as $target
  | [if ($spec.releaseName // "") != "" then $spec.releaseName elif $target != "" then "\($target)-\(.name)" else .name end,
     if $target != "" then $target else .namespace end];

# Whether the new producer of a moved object does not touch the one it finds in the cluster:
# the labels and the annotations there still name the old one (F8, F9)
def skipped: .parent.kind as $to | [.new] as $new
  | if $to == "HelmRelease" then false
    elif $to == "ResourceSet" then flux_set($new; "fluxcd.controlplane.io/reconcile"; "disabled")
    else flux_set($new; "kustomize.toolkit.fluxcd.io/ssa"; "IfNotPresent")
      or flux_set($new; "kustomize.toolkit.fluxcd.io/ssa"; "Ignore")
      or flux_set($new; "kustomize.toolkit.fluxcd.io/reconcile"; "disabled") end;

# Whether the old producer of a moved object leaves it alone once the new one, that of the
# added change $new, applied it. Each controller checks its own marks on the object: another
# one of its kind replaces them, and flux-operator removes those of the two others (F6, F8,
# F9). A Helm upgrade checks none; an uninstall checks the name of the release, which a
# renamed HelmRelease can keep (H1, H5)
def taken_over($idx; $new): $new.parent.kind as $to
  | def helmrelease: $idx.HelmRelease[lint_key(.cluster; .parent.namespace; .parent.name)];
    if $new | skipped then false
    elif .parent.kind == "HelmRelease" then helmrelease as $old
      | $old.status == "removed" and ($to == "ResourceSet" or ($to == "HelmRelease"
          and ($old | helm_release("old")) != ($new | helmrelease | helm_release("new"))))
    elif .parent.kind == "ResourceSet" then $to == "ResourceSet"
    else $to != "HelmRelease" end;

# What can happen to a removed object that another producer, .to, now renders. With an unknown
# fate, the prune setting is that of the old Kustomization, or of the one that removes the
# old HelmRelease or ResourceSet
def moved_detail: "`\(lint_parent)`" as $from
  | (.fate == "") as $hedge | (.parent.kind | IN("HelmRelease", "ResourceSet")) as $nested
  | "moves to `\(.to)`, " + if .taken then "deleted and recreated if "
      + if $hedge and $nested then "its Kustomization prunes \($from) first"
        else "\($from) reconciles first" + if $hedge then " and prunes" else "" end end
    else "but \($from) can delete it whichever reconciles first"
      + if $hedge | not then "" elif $nested then ", if its Kustomization prunes it" else ", if it prunes" end end;

# Removed objects: a risky kind deleted on merge, and what a Kustomization leaves behind
# without pruning, one warning per Kustomization. An object another producer now renders
# moves, but the old one may delete it before the new one applies it, they reconcile in
# no set order, or even after. $kinds: the kinds worth a warning when deleted
def removals($ctx; $kinds):
  lint_index($ctx) as $idx
  | (reduce ($ctx.changes[] | select(.status == "added")) as $c ({}; . + {($c | object_key): $c})) as $added
  | [$ctx.changes[] | select(.status == "removed" and (.old | type) == "object")
      | .fate = fate($idx) | $added[object_key] as $new
      | if $new != null then .to = ($new | lint_parent) | .taken = taken_over($idx; $new) else . end] as $removed
  # A Flux producer that moves takes its objects along, which the diff does not show: flagged
  # whatever the kinds, unless none is
  | ($removed[] | select((.fate | IN("deleted", ""))
        and ((.kind | IN($kinds[])) or ($kinds != [] and .to != null and collects)))
      # A custom resource reusing one of these kinds is not what the warning describes
      | select(removal_risk != "" or (.kind | IN(removal_kinds[]) | not))
      | {resource: "\(.kind) \(lint_id)", parent: lint_parent, rule: "removed",
         detail: ((if .to != null then moved_detail
           elif .fate == "" then "deleted on merge if the Kustomization prunes" else "deleted on merge" end)
           + (removal_risk | if . != "" then ": \(.)" else "" end))}),
    # flate can print the removal of a Kustomization without the objects it applied: Flux
    # deletes them all the same (D2). One that applies itself, as flux bootstrap writes it,
    # is no such object, nor is its source: git can lose the two alone
    (def applied: "Kustomization \(lint_id)\(cluster_suffix)";
      ($removed | map(select(applied == lint_parent) | {(applied): true}) | add // {}) as $selves
      | ($removed | map(select(applied != lint_parent
            and (lint_group != "source.toolkit.fluxcd.io" or $selves[lint_parent] == null))
          | {(lint_parent): true}) | add // {}) as $listed
      | $removed[] | select($kinds != [] and .to == null and is("kustomize.toolkit.fluxcd.io"; ["Kustomization"]))
      | select((.fate | IN("deleted", "")) and collects
          and $listed[applied] == null)
      | {resource: "\(.kind) \(lint_id)", parent: lint_parent, rule: "removed",
         detail: ("deleted on merge" + (if .fate == "" then " if the Kustomization prunes," else "" end)
           + " with every object it applied, and this diff lists none of them")}),
    # What another producer now applies is managed again
    ($removed | map(select(.fate == "orphaned" and .to == null)) | group_by(lint_parent)[]
      | {resource: (if length == 1 then "\(.[0].kind) \(.[0] | lint_id)" else "\(length) objects" end),
         parent: (.[0] | lint_parent), rule: "not-pruned",
         detail: "removed from git but left in the cluster, where nothing manages \(if length == 1 then "it" else "them" end) any more"});

# Every pod spec of an object: a Pod, a workload template, a CronJob job template, a
# PodTemplate, which keeps it outside spec. A custom resource may give these keys any type
def pod_specs: (.spec | objects | ., (.template | objects | .spec | objects),
    (.jobTemplate | objects | .spec | objects | .template | objects | .spec | objects)),
  (.template | objects | .spec | objects);
# Names of the privileged containers of a manifest. Ephemeral containers cannot be set in
# a manifest, only through the API (S1, S2)
def privileged_containers: [objects | pod_specs | (.containers, .initContainers)
  | arrays[] | select(.securityContext.privileged == true) | .name // "unnamed"] | unique;

def subject_label: "\(.kind) \(if (.namespace // "") != "" then "\(.namespace)/" else "" end)\(.name)";

# What the pull request makes riskier, not what already was: a container that becomes
# privileged, a workload scaled to zero, a role granted cluster-wide to new subjects.
# $removed: the removed objects by object_key. A ClusterRoleBinding created while another
# with the same role goes is a rename: only the subjects it adds count
def transitions($removed):
  select(.status != "removed" and (.new | type) == "object")
  | {resource: "\(.kind) \(lint_id)", parent: lint_parent} as $at
  | (.status == "added") as $created
  | (((.new | privileged_containers) - (.old | privileged_containers))[]
      | $at + {rule: "privileged", detail: "container `\(.)` \(if $created then "runs" else "now runs" end) privileged"}),
    (select(is("apps"; ["Deployment", "StatefulSet", "ReplicaSet"]) or is(""; ["ReplicationController"]))
      | select(.new.spec.replicas == 0)
      | if $created then $at + {rule: "replicas-zero", detail: "created with `spec.replicas: 0`: no pod runs"}
        # An unset count defaults to 1 (S3)
        elif (.old.spec.replicas // 1) != 0 then
          $at + {rule: "replicas-zero", detail: "`spec.replicas` \(.old.spec.replicas // "1 (unset)") → 0: no pod runs any more"}
        else empty end),
    (select(is("rbac.authorization.k8s.io"; ["ClusterRoleBinding"]))
      | (.cluster // "") as $c | .new.roleRef as $role
      | (if $created then [$removed[] | select((.cluster // "") == $c and .old.roleRef == $role
            and is("rbac.authorization.k8s.io"; ["ClusterRoleBinding"])) | .old]
         else [.old] end) as $before
      | ((.new.subjects // [] | map(subject_label)) - [$before[].subjects // [] | .[] | subject_label] | unique) as $granted
      | select($granted != [])
      | "`\(.new.roleRef.kind) \(.new.roleRef.name)` cluster-wide to \($granted | map("`\(.)`") | join(", "))" as $what
      | $at + {rule: "rbac-widened", detail: (if $before == [] then "grants \($what)" else "now also grants \($what)" end)});

# The producer on each side, as the rules read it.
# flate 0.8.1+ pairs an object that changes producer into one change, its producers in
# producerChange (D1): split it into the removal and the addition 0.8.0 printed.
# An object a ResourceSet applies has the enclosing Kustomization as its parent, which never
# deletes it: read the ResourceSet in the labels flate stamps on it (D3)
def producers:
  def resourceset($side): (.[$side].metadata.labels | objects // {}) as $l
    | if .parent.kind == "Kustomization" and $l["kustomize.toolkit.fluxcd.io/name"] == null
        and ($l["resourceset.fluxcd.controlplane.io/name"] | type) == "string"
      then .parent = {kind: "ResourceSet", name: $l["resourceset.fluxcd.controlplane.io/name"],
        namespace: $l["resourceset.fluxcd.controlplane.io/namespace"]} else . end;
  # A path, as Flux or flate writes it: ./clusters/a, clusters/a/, .
  def segments: split("/") | map(select(. != "" and . != "."));
  # The Kustomizations the pull request adds, with their path
  (reduce (.changes[] | select(.status == "added" and is("kustomize.toolkit.fluxcd.io"; ["Kustomization"]))) as $c
    ({}; .[lint_key($c.cluster; $c.namespace; $c.name)] = (($c.new.spec.path | strings) // "." | segments))) as $created
  | .changes |= map(
    # A Kustomization added for the entry path itself, such as the one of a FluxInstance that
    # git now holds, takes over from what already applies this path, and keeps applying it
    if .producerChange != null and (.producerChange.from | (.kind // "") == "" and .path != null)
      and .producerChange.to.kind == "Kustomization"
      and $created[lint_key(.cluster; .producerChange.to.namespace; .producerChange.to.name)] == (.producerChange.from.path | segments)
    then del(.producerChange)
    elif .producerChange != null then
      .producerChange as {$from, $to} | del(.producerChange)
      | (.status = "removed" | .new = null | .parent = $from), (.status = "added" | .old = null | .parent = $to)
    elif .status == "removed" then resourceset("old") else resourceset("new") end);

# lint: .removal_kinds overrides the kinds flagged when deleted
def lint:
  producers as $ctx
  | $ctx
  | (reduce (.changes[] | select(.status == "removed")) as $r ({}; . + {($r | object_key): $r})) as $removed
  # An added object that another producer removes has moved: it is updated in place, so it
  # is compared with its old manifest
  | [(.changes[] | if .status == "added" and $removed[object_key] != null
        then .old = $removed[object_key].old | .status = "changed" else . end
      | immutable, transitions($removed)),
     removals($ctx; $ctx.removal_kinds // removal_kinds)]
  | unique_by(.resource, .parent, .rule, .detail);

# Paths of the leaves that differ between two manifests; a list that changes length is
# reported at its own path, as a structural change
def diff_paths($o; $n):
  if ($o | type) == "object" and ($n | type) == "object" then
    ($o + $n | keys[]) as $k | diff_paths($o[$k]; $n[$k]) | [$k] + .
  elif ($o | type) == "array" and ($n | type) == "array" then
    if ($o | length) != ($n | length) then []
    else range(0; $o | length) as $i | diff_paths($o[$i]; $n[$i]) | [$i] + . end
  elif $o == $n then empty
  else [] end;

# The repository of an image reference, without its tag or digest; a registry port stays
def image_repo: sub("@.*$"; "") | sub(":[^/:]*$"; "");

# A path that only selects which image or version runs (R1, R2, R3):
# - an image reference of a container, of Helm values or of a custom resource spec.image,
#   to another tag or digest of the same repository;
# - an image tag or digest in Helm values or a custom resource spec;
# - the chart version labels;
# - a Flux source tag, digest or semver range, a HelmRelease chart version.
def routine_path($change): . as $p | length as $n
  | ($n >= 2 and $p[0] == "spec" and ($change | is("helm.toolkit.fluxcd.io"; ["HelmRelease"]))
      and $p[1] == "values") as $values
  | $n > 0 and (
    ($p[-1] == "image" and ($values or $p == ["spec", "image"]
        or ($n >= 3 and ($p[-3] | IN("containers", "initContainers"))))
      and ([$change.old, $change.new | getpath($p) | strings | image_repo] | length == 2 and .[0] == .[1]))
    or ($n >= 2 and $p[0] == "spec" and $p[-2] == "image" and ($p[-1] | IN("tag", "digest")))
    or ($n >= 2 and $p[-2] == "labels" and ($p[-1] | IN("helm.sh/chart", "app.kubernetes.io/version")))
    or ($change | is("source.toolkit.fluxcd.io"; ["OCIRepository"])) and ($p | IN(["spec", "ref", "tag"], ["spec", "ref", "digest"], ["spec", "ref", "semver"]))
    or ($change | is("source.toolkit.fluxcd.io"; ["GitRepository"])) and ($p | IN(["spec", "ref", "tag"], ["spec", "ref", "semver"]))
    or ($change | is("helm.toolkit.fluxcd.io"; ["HelmRelease"])) and ($p | IN(["spec", "chart", "spec", "version"],
      ["spec", "chart", "spec", "ref", "tag"], ["spec", "chart", "spec", "ref", "digest"], ["spec", "chart", "spec", "ref", "semver"])));

# Whether the changes only bump images and versions: nothing added or removed, nothing
# else changed, no warning. Wary by design: a false "routine" would hide a real change
def routine:
  .changes != [] and lint == []
  # A change of producer is never routine, whatever the manifest does
  and all(.changes[]; . as $c | .status == "changed" and .producerChange == null
    and ([diff_paths($c.old; $c.new)] | . != [] and all(.[]; routine_path($c))));
