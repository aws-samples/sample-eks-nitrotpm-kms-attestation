#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/90-cleanup.sh - delete everything lp/10-deploy.sh created, in reverse order of creation. Run on the ops machine
# with the same <PREFIX>-ops policy (all deletes are allowed by tag Project=<PREFIX> / name prefix <PREFIX>-).
#   lp/90-cleanup.sh --dry-run    list what WOULD be deleted (read-only calls only)
#   lp/90-cleanup.sh --yes        really delete (irreversible: secrets are force-deleted, KMS keys are scheduled for
#                                 deletion in 7 days, AMIs/snapshots are removed)
# Adapted from infra/99-cleanup.sh. A resource is touched only if it is recorded in .state/state.env or found by the tag
# query Project=<PREFIX> AND verified to be ours by a describe call (tag Project=<PREFIX> / label project=<PREFIX>, and a
# <PREFIX>-* name). Every step tolerates "already gone". The last step is the tag query: exit 1 if anything tagged
# Project=<PREFIX> remains (KMS keys in PendingDeletion are reported but allowed: they disappear after the 7-day window).
# Not touched: the policies <PREFIX>-boundary / <PREFIX>-ops (administrator), the cluster and its other node groups.
set -euo pipefail
LPD="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$LPD/lib-lp.sh"
case "${1:-}" in
  --dry-run) DRY=1 ;;
  --yes) DRY=0 ;;
  *) echo "usage: $0 --dry-run | --yes" >&2; exit 2 ;;
esac
lp_load_env
lp_gen_config
source "$LP_ROOT/infra/lib.sh"      # config.env + .state/state.env, log, die
set +e   # each step handles its own errors; failures are counted
cd "$ROOT"
ERRORS=0
say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
skip() { say "  skip: $*"; }
# act <description> <command...>: dry-run prints it; real mode runs it, treats "not found" as already gone
act() {
  local what="$1"; shift
  if [ "$DRY" = 1 ]; then say "  WOULD $what"; say "        \$ $*"; return 0; fi
  say "  $what"; local out
  if out=$("$@" 2>&1); then [ -n "$out" ] && say "$out" | sed 's/^/    /'; return 0; fi
  if grep -qiE 'NotFound|not found|does not exist|NoSuchEntity|InvalidAMIID.Unavailable|InvalidSnapshot.NotFound|InvalidLaunchTemplateId|already|pending deletion' <<< "$out"; then
    say "    already gone: $(head -1 <<< "$out")"; return 0
  fi
  say "    ERROR: $out"; ERRORS=$((ERRORS + 1)); return 1
}
tag_query() {
  aws resourcegroupstaggingapi get-resources --tag-filters "Key=Project,Values=$PREFIX" \
    --query 'ResourceTagMappingList[].ResourceARN' --output text 2>/dev/null | tr '\t' '\n' | sed '/^$/d' | sort
}
# Ownership is verified per service (the resource's own tags), NOT with the tag index: the index is only used to find
# candidates (it lags and keeps deleted resources for a while).
own_kms() { [ "$(aws kms list-resource-tags --key-id "$1" --query "Tags[?TagKey=='Project'].TagValue | [0]" --output text 2>/dev/null)" = "$PREFIX" ]; }
own_ecr() { [ "$(aws ecr list-tags-for-resource --resource-arn "arn:aws:ecr:$REGION:$ACCOUNT:repository/$1" --query "tags[?Key=='Project'].Value | [0]" --output text 2>/dev/null)" = "$PREFIX" ]; }
own_sg()  { [ "$(aws ec2 describe-security-groups --group-ids "$1" --query 'SecurityGroups[0].Tags[?Key==`Project`] | [0].Value' --output text 2>/dev/null)" = "$PREFIX" ]; }
own_lt()  { [ "$(aws ec2 describe-launch-templates --launch-template-ids "$1" --query 'LaunchTemplates[0].Tags[?Key==`Project`] | [0].Value' --output text 2>/dev/null)" = "$PREFIX" ]; }
by_type() { grep -E "^arn:aws:$1" <<< "$TAGGED"; }   # tagged ARNs of one service/type
uniq_words() { tr ' \t' '\n\n' | sed '/^$/d' | sort -u; }
ROLES="$PREFIX-p2-node-role $PREFIX-p2-builder-role"

say "# lp/90-cleanup.sh $([ "$DRY" = 1 ] && echo --dry-run || echo --yes)  $(date -u +%FT%TZ)  PREFIX=$PREFIX REGION=$REGION CLUSTER=$CLUSTER"
# never touch namespaces of another cluster: the kubectl context must be the cluster $CLUSTER
KCTX=0; lp_kube_ctx_check || KCTX=$?
# fail closed: 1 = other cluster, 3 = cannot verify which cluster the context points to; only 0 or 2 (no kubectl / no context:
# the namespace step then touches nothing) go on
case "$KCTX" in 1|3) die "$LP_KUBE_MSG" ;; esac
TAGGED=$(tag_query)
say "# resources tagged Project=$PREFIX at start: $(grep -c . <<< "$TAGGED")"
sed 's/^/#   /' <<< "$TAGGED"
B_NAME="$PREFIX-p2-builder"; SRC_NAME="$PREFIX-p2-eks-src"; BSG_NAME="$PREFIX-p2-builder-sg"
B_IDS=$( { echo "${P2_BUILDER_ID:-}"; aws ec2 describe-instances --filters "Name=tag:Name,Values=$B_NAME" "Name=tag:Project,Values=$PREFIX" \
           Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null; } | uniq_words)
B_VOLS=$(for b in $B_IDS; do aws ec2 describe-instances --instance-ids "$b" --query 'Reservations[0].Instances[0].BlockDeviceMappings[].Ebs.VolumeId' --output text 2>/dev/null; done | uniq_words)
SRC_VOLS=$( { echo "${P2_EKS_SRC_VOL:-}"; aws ec2 describe-volumes --filters "Name=tag:Name,Values=$SRC_NAME" "Name=tag:Project,Values=$PREFIX" \
           --query 'Volumes[].VolumeId' --output text 2>/dev/null; } | uniq_words)
# leftover upload temp volumes (phase2/build/upload-raw.sh: Name=$PREFIX-p2-<name>-<time>, normally deleted by the script)
TMP_VOLS=$(aws ec2 describe-volumes --filters "Name=tag:Project,Values=$PREFIX" "Name=tag:Name,Values=$PREFIX-p2-*" Name=status,Values=available \
           --query 'Volumes[].[VolumeId,Tags[?Key==`Name`]|[0].Value]' --output text 2>/dev/null | awk -v s="$SRC_NAME" '$2!=s{print $1}' | uniq_words)
BUILDER_RES=$(printf '%s\n' $B_IDS $B_VOLS $SRC_VOLS $TMP_VOLS)

# ---- 1. Kubernetes: namespace kbdemo (demo client pods) ------------------------------------------------------
step "1. Kubernetes namespace kbdemo"
if [ "$(kubectl get ns kbdemo -o jsonpath='{.metadata.labels.project}' 2>/dev/null)" = "$PREFIX" ]; then
  act "delete namespace kbdemo (label project=$PREFIX; pods: $(kubectl -n kbdemo get pod -o name 2>/dev/null | wc -l | tr -d ' '))" \
    kubectl delete ns kbdemo --wait=true --timeout=5m
elif kubectl get ns kbdemo >/dev/null 2>&1; then skip "namespace kbdemo exists but has no label project=$PREFIX (not ours)"
else skip "namespace kbdemo not found (or kubectl cannot reach the cluster${LP_KUBE_MSG:+; $LP_KUBE_MSG})"; fi

# ---- 2. node group(s) (+ their instances/volumes), access entry of the node role ----------------------------------
step "2. managed node group $NODEGROUP_NAME and the access entry of $PREFIX-p2-node-role"
NGS=$( { echo "${P2_PROD_NODEGROUP:-$NODEGROUP_NAME}"; echo "$NODEGROUP_NAME"
         by_type "eks:$REGION:$ACCOUNT:nodegroup/$CLUSTER/" | sed -E 's|.*:nodegroup/[^/]+/([^/]+)/.*|\1|'; } | uniq_words)
for i in $(by_type "ec2:$REGION:$ACCOUNT:(instance|volume)/"); do
  grep -qxF "${i##*/}" <<< "$BUILDER_RES" && continue   # build host / source volume: step 3
  say "  (removed together with its node group: $i)"
done
# The launch template, AMI and node role are still in use until the node group is gone: stop on any failure here.
DELETING=""
for NG in $NGS; do
  ngtag=$(aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --query 'nodegroup.tags.Project' --output text 2>/dev/null)
  if [ -z "$ngtag" ]; then skip "node group $NG not found"
  elif [[ "$NG" != "$PREFIX"-* ]] || [ "$ngtag" != "$PREFIX" ]; then skip "node group $NG: tag Project=$ngtag (not ours)"
  else
    role=$(aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --query 'nodegroup.[nodeRole,launchTemplate.id]' --output text 2>/dev/null)
    act "delete node group $NG (node role ${role%%	*}, launch template ${role##*	}) (~5-10 min)" \
      aws eks delete-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" \
      || die "delete-nodegroup $NG failed; not continuing to launch template / AMI / IAM deletion (re-run after fixing)"
    DELETING="$DELETING $NG"
  fi
done
if [ "$DRY" = 0 ]; then
  for NG in $DELETING; do
    act "wait nodegroup-deleted $NG" aws eks wait nodegroup-deleted --cluster-name "$CLUSTER" --nodegroup-name "$NG" \
      || die "node group $NG is not deleted (wait failed); not continuing to launch template / AMI / IAM deletion (re-run later)"
  done
fi
NODE_ROLE="${P2_NODE_ROLE_ARN:-arn:aws:iam::$ACCOUNT:role/$PREFIX-p2-node-role}"
if [ "${NODE_ROLE##*/}" = "$PREFIX-p2-node-role" ] && aws eks describe-access-entry --cluster-name "$CLUSTER" --principal-arn "$NODE_ROLE" >/dev/null 2>&1; then
  ae=$(aws eks describe-access-entry --cluster-name "$CLUSTER" --principal-arn "$NODE_ROLE" --query 'accessEntry.tags.Project' --output text 2>/dev/null)
  if [ "$ae" = "$PREFIX" ]; then
    act "delete EKS access entry for $NODE_ROLE (if the node group deletion did not remove it)" \
      aws eks delete-access-entry --cluster-name "$CLUSTER" --principal-arn "$NODE_ROLE"
  else skip "access entry for $NODE_ROLE has tag Project=$ae (not ours)"; fi
else skip "no access entry for $NODE_ROLE"; fi

# ---- 3. build host, EKS source volume, build host security group ------------------------------------------------
step "3. build host $B_NAME, EKS source volume $SRC_NAME, security group $BSG_NAME"
[ -n "$B_IDS" ] || skip "no build host in state or by tag Name=$B_NAME"
B_LIVE=""
for b in $B_IDS; do
  read -r bst bproj bname < <(aws ec2 describe-instances --instance-ids "$b" --query \
    'Reservations[0].Instances[0].[State.Name,Tags[?Key==`Project`]|[0].Value,Tags[?Key==`Name`]|[0].Value]' --output text 2>/dev/null)
  if [ -z "$bst" ]; then skip "instance $b not found"
  elif [ "$bproj" != "$PREFIX" ] || [ "$bname" != "$B_NAME" ]; then skip "instance $b: Project=$bproj Name=$bname (not ours)"
  elif [ "$bst" = terminated ] || [ "$bst" = shutting-down ]; then skip "instance $b already $bst"
  else B_LIVE="$B_LIVE $b"; say "  build host $b ($bst; volumes: $(echo $B_VOLS))"; fi
done
SRC_DEL=""
for v in $SRC_VOLS; do
  read -r vst vproj vname vatt < <(aws ec2 describe-volumes --volume-ids "$v" --query \
    'Volumes[0].[State,Tags[?Key==`Project`]|[0].Value,Tags[?Key==`Name`]|[0].Value,Attachments[0].InstanceId]' --output text 2>/dev/null)
  if [ -z "$vst" ]; then skip "volume $v not found"; continue; fi
  if [ "$vproj" != "$PREFIX" ] || [ "$vname" != "$SRC_NAME" ]; then skip "volume $v: Project=$vproj Name=$vname (not ours)"; continue; fi
  # attached to the build host (DeleteOnTermination=false): it is detached by the termination below and kept; delete it after
  if [ -n "$vatt" ] && [ "$vatt" != None ] && ! grep -qw -- "$vatt" <<< "$B_LIVE"; then
    skip "volume $v is attached to $vatt, which is not a build host terminated here (detach it manually)"; continue
  fi
  SRC_DEL="$SRC_DEL $v"
done
# terminate the build host BEFORE deleting the source volume
for b in $B_LIVE; do
  act "terminate build host $b (root volume DeleteOnTermination=true; EKS source volume DeleteOnTermination=false is kept)" \
    aws ec2 terminate-instances --instance-ids "$b" --query 'TerminatingInstances[0].CurrentState.Name' --output text
  [ "$DRY" = 0 ] && act "wait instance-terminated $b" aws ec2 wait instance-terminated --instance-ids "$b"
done
for v in $SRC_DEL; do
  [ "$DRY" = 0 ] && act "wait volume-available $v" aws ec2 wait volume-available --volume-ids "$v"
  act "delete EKS source volume $v ($SRC_NAME)" aws ec2 delete-volume --volume-id "$v"
done
[ -n "$TMP_VOLS" ] || skip "no leftover upload temp volume (available, Project=$PREFIX, Name=$PREFIX-p2-*)"
for v in $TMP_VOLS; do
  vname=$(aws ec2 describe-volumes --volume-ids "$v" --query 'Volumes[0].Tags[?Key==`Name`]|[0].Value' --output text 2>/dev/null)
  act "delete leftover upload temp volume $v ($vname, available)" aws ec2 delete-volume --volume-id "$v"
done
BSGS=$( { echo "${P2_BUILDER_SG:-}"; by_type "ec2:$REGION:$ACCOUNT:security-group/" | sed 's|.*/||'
          aws ec2 describe-security-groups --filters "Name=group-name,Values=$BSG_NAME" --query 'SecurityGroups[].GroupId' --output text 2>/dev/null; } | uniq_words)
[ -n "$BSGS" ] || skip "no build host security group in state or tag query"
for g in $BSGS; do
  gname=$(aws ec2 describe-security-groups --group-ids "$g" --query 'SecurityGroups[0].GroupName' --output text 2>/dev/null)
  if [ -z "$gname" ]; then skip "security group $g not found"
  elif [ "$gname" != "$BSG_NAME" ] || ! own_sg "$g"; then skip "security group $g ($gname): not $BSG_NAME tagged Project=$PREFIX (not ours)"
  else act "delete security group $g ($gname)" aws ec2 delete-security-group --group-id "$g"; fi
done

# ---- 4. launch template ---------------------------------------------------------------------------------------
step "4. launch templates"
LTS=$( { echo "${P2_PROD_LT_ID:-}"; by_type "ec2:$REGION:$ACCOUNT:launch-template/" | sed 's|.*/||'
         aws ec2 describe-launch-templates --filters "Name=launch-template-name,Values=$PREFIX-p2-prod-lt" --query 'LaunchTemplates[].LaunchTemplateId' --output text 2>/dev/null; } | uniq_words)
[ -n "$LTS" ] || skip "no launch template in state or tag query"
for lt in $LTS; do
  name=$(aws ec2 describe-launch-templates --launch-template-ids "$lt" --query 'LaunchTemplates[0].LaunchTemplateName' --output text 2>/dev/null)
  if [ -z "$name" ] || [ "$name" = None ]; then skip "launch template $lt not found"
  elif ! own_lt "$lt"; then skip "launch template $lt ($name) not tagged Project=$PREFIX"
  elif [[ "$name" != "$PREFIX"-* ]]; then skip "launch template $lt ($name): name is not $PREFIX-* (not ours)"
  else act "delete launch template $lt ($name)" aws ec2 delete-launch-template --launch-template-id "$lt"; fi
done

# ---- 5. AMIs (copy of the official EKS AMI + prod image) and their snapshots ---------------------------------------
step "5. AMIs and snapshots (copy of the official EKS AMI; prod node image)"
AMIS=$( { echo "${COPY_AMI_ID:-} ${P2_PROD_AMI:-}"; by_type "ec2:$REGION:$ACCOUNT:image/" | sed 's|.*/||'
          by_type "ec2:$REGION::image/" | sed 's|.*/||'; } | uniq_words)
SNAPS=$( { by_type "ec2:$REGION:$ACCOUNT:snapshot/" | sed 's|.*/||'; by_type "ec2:$REGION::snapshot/" | sed 's|.*/||'; echo "${P2_PROD_SNAP:-}"; } | uniq_words)
[ -n "$AMIS" ] || skip "no AMI in state or tag query"
for ami in $AMIS; do
  info=$(aws ec2 describe-images --owners self --image-ids "$ami" --query 'Images[0].[Name,join(`,`,BlockDeviceMappings[].Ebs.SnapshotId),Tags[?Key==`Project`]|[0].Value]' --output text 2>/dev/null)
  if [ -z "$info" ] || [ "$info" = None ]; then skip "AMI $ami not found"; continue; fi
  iname=$(cut -f1 <<< "$info"); isnaps=$(cut -f2 <<< "$info"); iproj=$(cut -f3 <<< "$info")
  if [ "$iproj" != "$PREFIX" ]; then skip "AMI $ami ($iname) not tagged Project=$PREFIX"; continue; fi
  if [[ "$iname" != "$PREFIX"-* ]]; then skip "AMI $ami ($iname): name is not $PREFIX-* (not ours)"; continue; fi
  act "deregister AMI $ami ($iname; snapshots $isnaps)" aws ec2 deregister-image --image-id "$ami"
  SNAPS="$SNAPS $(tr ',' ' ' <<< "$isnaps")"
done
for s in $(uniq_words <<< "$SNAPS"); do
  sproj=$(aws ec2 describe-snapshots --snapshot-ids "$s" --query 'Snapshots[0].Tags[?Key==`Project`]|[0].Value' --output text 2>/dev/null)
  if [ -z "$sproj" ]; then skip "snapshot $s not found"
  elif [ "$sproj" = "$PREFIX" ]; then act "delete snapshot $s" aws ec2 delete-snapshot --snapshot-id "$s"
  else skip "snapshot $s is used by a lp AMI but not tagged Project=$PREFIX - delete it manually if it is yours"; fi
done

# ---- 6. Secrets Manager -----------------------------------------------------------------------------------------
step "6. Secrets Manager secrets $PREFIX/*"
SECRETS=$( { aws secretsmanager list-secrets --filters "Key=name,Values=$PREFIX/" --query 'SecretList[].ARN' --output text 2>/dev/null
             by_type "secretsmanager:$REGION:$ACCOUNT:secret:"; } | uniq_words)
[ -n "$SECRETS" ] || skip "no secret named $PREFIX/* or tagged"
for s in $SECRETS; do
  sn=$(aws secretsmanager describe-secret --secret-id "$s" --query '[Name,Tags[?Key==`Project`]|[0].Value]' --output text 2>/dev/null)
  if [ -z "$sn" ]; then skip "secret $s not found"
  elif [ "$(cut -f2 <<< "$sn")" = "$PREFIX" ] && [[ "$(cut -f1 <<< "$sn")" == "$PREFIX"/* ]]; then
    act "force-delete secret $(cut -f1 <<< "$sn") (no recovery window)" aws secretsmanager delete-secret --secret-id "$s" --force-delete-without-recovery
  else skip "secret $s ($(cut -f1 <<< "$sn")): not tagged Project=$PREFIX / not named $PREFIX/*"; fi
done

# ---- 7. ECR repository --------------------------------------------------------------------------------------------
step "7. ECR repository $PREFIX-demo"
REPOS=$( { echo "$PREFIX-demo"; by_type "ecr:$REGION:$ACCOUNT:repository/" | sed 's|.*repository/||'; } | uniq_words)
for r in $REPOS; do
  n=$(aws ecr describe-images --repository-name "$r" --query 'length(imageDetails)' --output text 2>/dev/null)
  if [ -z "$n" ]; then skip "repository $r not found"
  elif [[ "$r" != "$PREFIX"-* ]] || ! own_ecr "$r"; then skip "repository $r not named $PREFIX-* tagged Project=$PREFIX (not ours)"
  else act "delete repository $r with all $n images/signatures (--force)" aws ecr delete-repository --repository-name "$r" --force; fi
done

# ---- 8. KMS keys + aliases ---------------------------------------------------------------------------------------
step "8. KMS keys and aliases (alias/$PREFIX-sign, alias/$PREFIX-p2-release)"
KEYS=$( { echo "${SIGN_KEY_ARN:-} ${P2_RELEASE_KEY_ARN:-}"; by_type "kms:$REGION:$ACCOUNT:key/"; } | uniq_words)
for al in "alias/$PREFIX-sign" "alias/$PREFIX-p2-release"; do
  k=$(aws kms describe-key --key-id "$al" --query KeyMetadata.Arn --output text 2>/dev/null)
  if [ -z "$k" ]; then skip "$al not found"
  elif own_kms "$k"; then act "delete $al (-> $k)" aws kms delete-alias --alias-name "$al"; KEYS="$KEYS $k"
  else skip "$al points to $k, which is not tagged Project=$PREFIX"; fi
done
for k in $(uniq_words <<< "$KEYS"); do
  st=$(aws kms describe-key --key-id "$k" --query 'KeyMetadata.[KeyState,Description]' --output text 2>/dev/null)
  if [ -z "$st" ]; then skip "key $k not found"
  elif [[ "$st" == PendingDeletion* ]]; then skip "key $k already PendingDeletion"
  elif ! own_kms "$k"; then skip "key $k not tagged Project=$PREFIX"
  else act "schedule deletion of key $k in 7 days (${st#*	}; state ${st%%	*})" \
         aws kms schedule-key-deletion --key-id "$k" --pending-window-in-days 7 --query DeletionDate --output text; fi
done

# ---- 9. IAM roles (not covered by the tag query API: verified with list-role-tags) ---------------------------------
step "9. IAM roles ($ROLES) and the builder instance profile"
for role in $ROLES; do
  t=$(aws iam list-role-tags --role-name "$role" --query "Tags[?Key=='Project'].Value | [0]" --output text 2>/dev/null)
  if [ -z "$t" ]; then skip "role $role not found"; continue; fi
  if [ "$t" != "$PREFIX" ]; then skip "role $role: tag Project=$t (not ours)"; continue; fi
  for p in $(aws iam list-role-policies --role-name "$role" --query PolicyNames --output text); do
    act "delete inline policy $p of $role" aws iam delete-role-policy --role-name "$role" --policy-name "$p"
  done
  for p in $(aws iam list-attached-role-policies --role-name "$role" --query 'AttachedPolicies[].PolicyArn' --output text); do
    act "detach $p from $role" aws iam detach-role-policy --role-name "$role" --policy-arn "$p"
  done
  for ip in $(aws iam list-instance-profiles-for-role --role-name "$role" --query 'InstanceProfiles[].InstanceProfileName' --output text); do
    act "remove $role from instance profile $ip" aws iam remove-role-from-instance-profile --instance-profile-name "$ip" --role-name "$role"
    ipt=$(aws iam list-instance-profile-tags --instance-profile-name "$ip" --query "Tags[?Key=='Project'].Value | [0]" --output text 2>/dev/null)
    if [[ "$ip" == "$PREFIX"-* ]] && [ "$ipt" = "$PREFIX" ]; then
      act "delete instance profile $ip (tag Project=$PREFIX)" aws iam delete-instance-profile --instance-profile-name "$ip"
    else skip "instance profile $ip: name/tag Project=$ipt not ours (only the role is removed from it)"; fi
  done
  act "delete role $role" aws iam delete-role --role-name "$role"
done

# ---- 10. final check -----------------------------------------------------------------------------------------------
# Name-based existence probes (direct service calls, independent of the tag index): a "not found" error means gone; ANY
# other error (AccessDenied, throttling ...) is reported as "unverified" and counts as remaining - never as gone.
probe_exists() {   # probe_exists <label> <aws command printing the id/name of the resource, "None" or nothing if absent>
  local label="$1" out rc=0; shift
  out=$("$@" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    grep -qiE 'NotFound|not found|does not exist|NoSuchEntity' <<< "$out" && return 0
    LEFT="$LEFT unverified:$label($(head -1 <<< "$out" | cut -c1-80))"; return 0
  fi
  if [ -n "$out" ] && [ "$out" != None ]; then LEFT="$LEFT $label"; fi
  return 0
}
name_probes() {
  local al
  for al in "alias/$PREFIX-sign" "alias/$PREFIX-p2-release"; do
    probe_exists "kms-alias/$al" aws kms list-aliases --query "Aliases[?AliasName=='$al'].AliasName | [0]" --output text
  done
  probe_exists "ecr-repository/$PREFIX-demo" aws ecr describe-repositories --repository-names "$PREFIX-demo" --query 'repositories[0].repositoryName' --output text
  probe_exists "launch-template/$PREFIX-p2-prod-lt" aws ec2 describe-launch-templates --filters "Name=launch-template-name,Values=$PREFIX-p2-prod-lt" --query 'LaunchTemplates[0].LaunchTemplateId' --output text
  probe_exists "security-group/$BSG_NAME" aws ec2 describe-security-groups --filters "Name=group-name,Values=$BSG_NAME" --query 'SecurityGroups[0].GroupId' --output text
  probe_exists "secrets/$PREFIX/" aws secretsmanager list-secrets --filters "Key=name,Values=$PREFIX/" --query 'SecretList[0].Name' --output text
  probe_exists "eks-nodegroup/$NODEGROUP_NAME" aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NODEGROUP_NAME" --query nodegroup.nodegroupName --output text
  probe_exists "eks-access-entry/$PREFIX-p2-node-role" aws eks describe-access-entry --cluster-name "$CLUSTER" --principal-arn "arn:aws:iam::$ACCOUNT:role/$PREFIX-p2-node-role" --query accessEntry.principalArn --output text
  probe_exists "build-host/$B_NAME" aws ec2 describe-instances --filters "Name=tag:Name,Values=$B_NAME" Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[0].Instances[0].InstanceId' --output text
  probe_exists "ami(Project=$PREFIX)" aws ec2 describe-images --owners self --filters "Name=tag:Project,Values=$PREFIX" --query 'Images[0].ImageId' --output text
  probe_exists "snapshot(Project=$PREFIX)" aws ec2 describe-snapshots --owner-ids self --filters "Name=tag:Project,Values=$PREFIX" --query 'Snapshots[0].SnapshotId' --output text
  probe_exists "volume(Project=$PREFIX)" aws ec2 describe-volumes --filters "Name=tag:Project,Values=$PREFIX" --query 'Volumes[0].VolumeId' --output text
  for al in $ROLES; do probe_exists "iam-role/$al" aws iam get-role --role-name "$al" --query Role.RoleName --output text; done
  probe_exists "iam-instance-profile/$PREFIX-p2-builder-role" aws iam get-instance-profile --instance-profile-name "$PREFIX-p2-builder-role" --query InstanceProfile.InstanceProfileName --output text
}
step "10. remaining resources: tag index Project=$PREFIX + name-based probes"
if [ "$DRY" = 1 ]; then
  say "  (dry-run: nothing was deleted; after a real run the tag query must be empty except KMS keys in PendingDeletion)"
  LEFT=""; name_probes; say "  name-based probes right now (read-only): ${LEFT:- none of the named lp resources exists}"
  say "  WOULD remove local state: .state/ and broker/cosign.pub (the sign key is gone)"
  say "# dry-run done: $(grep -c . <<< "$TAGGED") tagged resource(s) + IAM roles listed above; errors: $ERRORS"
  exit 0
fi
LEFT=""; PENDING=""
for i in 1 2 3 4 5 6; do   # the tag index lags a little behind deletions
  LEFT=""; PENDING=""
  for arn in $(tag_query); do
    case "$arn" in
      arn:aws:kms:*) [[ "$(aws kms describe-key --key-id "$arn" --query KeyMetadata.KeyState --output text 2>/dev/null)" == PendingDeletion ]] \
                       && { PENDING="$PENDING $arn"; continue; } ;;
      # a terminated instance disappears from DescribeInstances after about an hour (empty answer / NotFound = gone);
      # ENIs of deleted instances stay in the tag index (NotFound = gone). Any other error (AccessDenied ...) = unverified = remaining.
      arn:aws:ec2:*:instance/*) _is=$(aws ec2 describe-instances --instance-ids "${arn##*/}" --query 'Reservations[0].Instances[0].State.Name' --output text 2>&1) || true
                                case "$_is" in terminated|""|None|*InvalidInstanceID.NotFound*) continue ;; esac ;;
      arn:aws:ec2:*:network-interface/*) _is=$(aws ec2 describe-network-interfaces --network-interface-ids "${arn##*/}" --query 'NetworkInterfaces[0].NetworkInterfaceId' --output text 2>&1) || true
                                case "$_is" in ""|None|*InvalidNetworkInterfaceID.NotFound*) continue ;; esac ;;
      # The tag index keeps deleted EBS snapshots / volumes / AMIs for a long while: ask the owning service,
      # NotFound means the resource is really gone.
      arn:aws:ec2:*:snapshot/*) aws ec2 describe-snapshots --snapshot-ids "${arn##*/}" >/dev/null 2>&1 || continue ;;
      arn:aws:ec2:*:volume/*)   aws ec2 describe-volumes --volume-ids "${arn##*/}" >/dev/null 2>&1 || continue ;;
      arn:aws:ec2:*:image/*)    [ "$(aws ec2 describe-images --image-ids "${arn##*/}" --query 'length(Images)' --output text 2>/dev/null)" = 0 ] && continue ;;
      arn:aws:ec2:*:launch-template/*) aws ec2 describe-launch-templates --launch-template-ids "${arn##*/}" >/dev/null 2>&1 || continue ;;
      arn:aws:ec2:*:security-group/*)  aws ec2 describe-security-groups --group-ids "${arn##*/}" >/dev/null 2>&1 || continue ;;
    esac
    LEFT="$LEFT $arn"
  done
  name_probes
  [ -z "$LEFT" ] && break
  say "  still there (try $i/6):$LEFT"; sleep 30
done
for k in $PENDING; do say "  KMS key $k: PendingDeletion (deleted automatically after 7 days; cancel with aws kms cancel-key-deletion)"; done
if [ -n "$LEFT" ] || [ "$ERRORS" -gt 0 ]; then
  say "FAIL: remaining:${LEFT:- none}; errors: $ERRORS (.state/ kept so the script can be re-run)"
  exit 1
fi
rm -rf "$STATE" "$ROOT/broker/cosign.pub"; say "  removed .state/ and broker/cosign.pub"
say "cleanup complete: no resource tagged Project=$PREFIX remains, and none of the named lp resources (aliases, repository, launch template, security group, secrets, roles, node group, access entry) exists"
