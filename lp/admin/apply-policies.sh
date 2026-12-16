#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2154  # names, doc, attached_now are assigned by iam_get through printf -v
# lp/admin/apply-policies.sh - ADMIN step (run once, with administrator credentials, not on the ops machine).
#   lp/admin/apply-policies.sh <ops-role-name> [--inline] [--kube-assume-role ARN] [--render-only]
# 1. renders lp/policy/{boundary,ops}-policy.json.tpl with PREFIX/REGION/ACCOUNT/CLUSTER/BUILDER_SUBNET from lp/lp.env, the
#    VPC id, cluster security group and cluster IAM role of the cluster (read with eks:DescribeCluster; BUILDER_SUBNET must be in
#    that VPC; the cluster role: statement ReadEksRoles, EKS CreateNodegroup reads it with the caller's credentials) and
#    <ops-role-name> (__OPS_ROLE__, statement ReadOpsSelf: the ops role may read / simulate only itself)  (output: lp/policy/rendered/)
# 2. runs `aws accessanalyzer validate-policy --policy-type IDENTITY_POLICY` on every rendered policy; ERROR and
#    SECURITY_WARNING findings stop the script, WARNING / SUGGESTION findings are shown
# 3. (not with --render-only) creates or updates the managed policy <PREFIX>-boundary (new default version; non-default
#    versions pruned so that at most 5 exist; it is NOT attached to any role) and installs the ops policy on <ops-role-name>,
#    an EXISTING role (nothing else on it is touched):
#    DEFAULT      managed policies <PREFIX>-ops, <PREFIX>-ops-2, ... (6144 characters each; the rendered policy is split
#                 in statement order, Deny statements first), attached to the role (the ops policy needs 3 of them). IAM allows at
#                 most 10 managed policies per role (quota, can be raised): the script counts the role's attached policies and
#                 stops with a clear message if they would not fit. A stale <PREFIX>-ops-N that is no longer needed is detached
#                 and deleted.
#    --inline     ONE inline role policy <PREFIX>-ops instead. IAM allows 10240 characters for ALL inline policies of a role
#                 together; the script counts the other inline policies of the role and stops BEFORE writing anything, with a
#                 message that says how many characters are missing, if it does not fit. The policy alone (about 10.6K
#                 characters) does not fit, so this mode normally only works with a smaller policy (e.g. a trimmed copy).
#    Re-running is idempotent. A get/list call that fails for any reason other than NoSuchEntity stops the script.
# Optional extra (not part of the standard policy; it is added only by this flag):
#   --kube-assume-role ARN   adds sts:AssumeRole on that role (kubectl access through an existing role)
set -euo pipefail
source "$(dirname "$0")/../lib-lp.sh"
usage() { sed -n '5,/^set -/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2; }
ROLE=""; KUBE_ROLE=""; RENDER_ONLY=0; MANAGED=1
while [ $# -gt 0 ]; do
  case "$1" in
    --kube-assume-role) [ $# -ge 2 ] || usage; KUBE_ROLE="$2"; shift 2 ;;
    --render-only) RENDER_ONLY=1; shift ;;
    --inline) MANAGED=0; shift ;;
    --managed) MANAGED=1; shift ;;   # default; accepted for old command lines
    -h|--help) usage ;;
    -*) echo "unknown option $1" >&2; usage ;;
    *) [ -z "$ROLE" ] || usage; ROLE="$1"; shift ;;
  esac
done
[ -n "$ROLE" ] || usage
[[ "$ROLE" =~ ^[A-Za-z0-9+=,.@_-]{1,64}$ ]] || lp_fatal "'$ROLE' is not an IAM role NAME (letters, digits, +=,.@_-; at most 64; no path, no ARN)"
# shellcheck disable=SC2034  # read by lp_render (lp/lib-lp.sh)
LP_OPS_ROLE="$ROLE"   # rendered into the ops policy (__OPS_ROLE__, statement ReadOpsSelf)
command -v jq >/dev/null || lp_fatal "jq is required"
command -v aws >/dev/null || lp_fatal "aws CLI is required"
lp_load_env
[ -z "$KUBE_ROLE" ] || [[ "$KUBE_ROLE" =~ ^arn:aws:iam::[0-9]{12}:role/.+ ]] || lp_fatal "--kube-assume-role needs an IAM role ARN"
OUT="$LP_DIR/policy/rendered"; mkdir -p "$OUT"; rm -f "$OUT"/*.json "$OUT"/*.txt
SPLIT_LIMIT=6000      # managed policy limit is 6144 non-whitespace characters; keep headroom when splitting
INLINE_LIMIT=10240    # all inline policies of one role together
size_of() { tr -d ' \t\r\n' < "$1" | wc -c | tr -d ' '; }

# ---- 0. VPC of the cluster (the build host security group may only be created there) -----------------------
CL_VPC=$(aws eks describe-cluster --name "$CLUSTER" --query cluster.resourcesVpcConfig.vpcId --output text 2>&1) \
  || lp_fatal "cannot read cluster $CLUSTER (eks:DescribeCluster): $CL_VPC"
SN_VPC=$(aws ec2 describe-subnets --subnet-ids "$BUILDER_SUBNET" --query 'Subnets[0].VpcId' --output text 2>&1) \
  || lp_fatal "cannot read BUILDER_SUBNET $BUILDER_SUBNET: $SN_VPC"
[[ "$CL_VPC" =~ ^vpc-[0-9a-f]+$ ]] || lp_fatal "unexpected VPC id of cluster $CLUSTER: '$CL_VPC'"
[ "$CL_VPC" = "$SN_VPC" ] || lp_fatal "BUILDER_SUBNET $BUILDER_SUBNET is in $SN_VPC, but cluster $CLUSTER is in $CL_VPC (the policy allows the build host only in the cluster VPC)"
LP_CLUSTER_SG=$(aws eks describe-cluster --name "$CLUSTER" --query cluster.resourcesVpcConfig.clusterSecurityGroupId --output text 2>&1) \
  || lp_fatal "cannot read the cluster security group of $CLUSTER: $LP_CLUSTER_SG"
[[ "$LP_CLUSTER_SG" =~ ^sg-[0-9a-f]+$ ]] || lp_fatal "unexpected cluster security group of $CLUSTER: '$LP_CLUSTER_SG'"
LP_CLUSTER_ROLE_ARN=$(aws eks describe-cluster --name "$CLUSTER" --query cluster.roleArn --output text 2>&1) \
  || lp_fatal "cannot read the IAM role of cluster $CLUSTER: $LP_CLUSTER_ROLE_ARN"
[[ "$LP_CLUSTER_ROLE_ARN" =~ ^arn:aws[a-z-]*:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$ ]] || lp_fatal "unexpected IAM role of cluster $CLUSTER: '$LP_CLUSTER_ROLE_ARN'"
LP_VPC_ID="$CL_VPC"; echo "cluster VPC $LP_VPC_ID, cluster security group $LP_CLUSTER_SG, cluster role $LP_CLUSTER_ROLE_ARN, build host subnet $BUILDER_SUBNET, EKS add-on image registry account $EKS_ECR_ACCOUNT"

# ---- 1. render ---------------------------------------------------------------------------------------------
lp_render "$LP_DIR/policy/boundary-policy.json.tpl" "$OUT/$PREFIX-boundary.json"
lp_render "$LP_DIR/policy/ops-policy.json.tpl" "$OUT/ops-full.json"
jq -e . "$OUT/$PREFIX-boundary.json" >/dev/null || lp_fatal "rendered boundary is not valid JSON"
jq -e . "$OUT/ops-full.json" >/dev/null || lp_fatal "rendered ops policy is not valid JSON"
! grep -q '__[A-Z_]*__' "$OUT/$PREFIX-boundary.json" "$OUT/ops-full.json" || lp_fatal "placeholder left in a rendered policy"
if [ -n "$KUBE_ROLE" ]; then
  jq --arg r "$KUBE_ROLE" '.Statement += [{"Sid":"SimKubeAssumeRole","Effect":"Allow","Action":"sts:AssumeRole","Resource":$r}]' \
    "$OUT/ops-full.json" > "$OUT/.t" && mv "$OUT/.t" "$OUT/ops-full.json"
fi
PARTS=""
if [ "$MANAGED" = 0 ]; then
  # --inline: ONE document, installed as the inline role policy <PREFIX>-ops
  jq . "$OUT/ops-full.json" > "$OUT/$PREFIX-ops.json"; PARTS=" $PREFIX-ops"
else
  # split ops-full.json into parts of at most $SPLIT_LIMIT characters (statement order is kept)
  n=1; cur=""; curlen=40
  flush() {
    [ -n "$cur" ] || return 0
    local name="$PREFIX-ops"; [ "$n" -eq 1 ] || name="$PREFIX-ops-$n"
    printf '%s' "$cur" | jq -s '{Version:"2012-10-17",Statement:.}' > "$OUT/$name.json"
    PARTS="$PARTS $name"; n=$((n + 1)); cur=""; curlen=40
  }
  while IFS= read -r st; do
    l=$(printf '%s' "$st" | tr -d ' \t\r\n' | wc -c | tr -d ' ')
    if [ $((curlen + l + 1)) -gt "$SPLIT_LIMIT" ]; then flush; fi
    cur="$cur$st"$'\n'; curlen=$((curlen + l + 1))
  done < <(jq -c '.Statement[]' "$OUT/ops-full.json")
  flush
fi
rm -f "$OUT/ops-full.json"
POLICIES="$PREFIX-boundary$PARTS"
for p in $POLICIES; do
  s=$(size_of "$OUT/$p.json"); lim=6144; kind="managed policy"
  if [ "$MANAGED" = 0 ] && [ "$p" = "$PREFIX-ops" ]; then lim=$INLINE_LIMIT; kind="inline policy"; fi
  echo "rendered $OUT/$p.json ($s of $lim characters, $(jq '.Statement | length' "$OUT/$p.json") statements, $kind)"
  [ "$s" -le "$lim" ] || lp_fatal "$p is $s characters; a $kind may hold $lim$([ "$MANAGED" = 0 ] && [ "$p" = "$PREFIX-ops" ] && echo ' (the ops policy does not fit into the inline limit: run without --inline, i.e. as managed policies)')"
done

# ---- 2. validate -------------------------------------------------------------------------------------------
FAILED=0
for p in $POLICIES; do
  res=$(aws accessanalyzer validate-policy --policy-type IDENTITY_POLICY --policy-document "file://$OUT/$p.json" --output json) \
    || lp_fatal "validate-policy call failed for $p (needs access-analyzer:ValidatePolicy)"
  echo "$res" > "$OUT/$p.validate.json.txt"
  cnt() { jq --arg t "$1" '[.findings[] | select(.findingType == $t)] | length' <<< "$res"; }
  echo "validate-policy $p: ERROR=$(cnt ERROR) SECURITY_WARNING=$(cnt SECURITY_WARNING) WARNING=$(cnt WARNING) SUGGESTION=$(cnt SUGGESTION)"
  jq -r '.findings[] | "  [\(.findingType)] \(.issueCode): \(.findingDetails) (\(.locations[0].path // [] | map(tostring) | join("/")))"' <<< "$res"
  if [ "$(cnt ERROR)" != 0 ] || [ "$(cnt SECURITY_WARNING)" != 0 ]; then FAILED=1; fi
done
[ "$FAILED" = 0 ] || lp_fatal "validate-policy reported ERROR / SECURITY_WARNING findings (see above)"
echo "validate-policy: no ERROR / SECURITY_WARNING findings"
if [ "$RENDER_ONLY" = 1 ]; then echo "render-only: nothing changed in IAM"; exit 0; fi

# ---- 3. create / update / attach --------------------------------------------------------------------------
CALLER_ACCT=$(aws sts get-caller-identity --query Account --output text)
[ "$CALLER_ACCT" = "$ACCOUNT" ] || lp_fatal "credentials are for account $CALLER_ACCT, lp.env says $ACCOUNT"
# iam_get <var> <aws iam get-/list- command...>: stdout in <var>; "" if NoSuchEntity; any other error stops the script
iam_get() {
  local __v="$1" __o __rc=0; shift
  __o=$("$@" 2>&1) || __rc=$?
  if [ "$__rc" -ne 0 ]; then
    if grep -q 'NoSuchEntity' <<< "$__o"; then __o=""; else lp_fatal "$* -> $(tr '\n' ' ' <<< "$__o" | cut -c1-300)"; fi
  fi
  printf -v "$__v" '%s' "$__o"
}
iam_get rolearn aws iam get-role --role-name "$ROLE" --query Role.Arn --output text
[ -n "$rolearn" ] || lp_fatal "ops role '$ROLE' not found"

# apply_managed <policy-name> <attach 0|1>
apply_managed() {
  local p="$1" att="$2" arn="arn:aws:iam::$ACCOUNT:policy/$1" got dv cur old v attached
  iam_get got aws iam get-policy --policy-arn "$arn" --query Policy.DefaultVersionId --output text
  if [ -n "$got" ]; then
    dv="$got"
    cur=$(aws iam get-policy-version --policy-arn "$arn" --version-id "$dv" --query PolicyVersion.Document --output json | jq -S -c .)
    if [ "$cur" = "$(jq -S -c . "$OUT/$p.json")" ]; then echo "policy $p: unchanged"
    else
      # at most 5 versions: delete the oldest non-default ones until there are 4, then add the new default version
      while [ "$(aws iam list-policy-versions --policy-arn "$arn" --query 'length(Versions)' --output text)" -ge 5 ]; do
        old=$(aws iam list-policy-versions --policy-arn "$arn" --query 'sort_by(Versions[?IsDefaultVersion==`false`], &CreateDate)[0].VersionId' --output text)
        aws iam delete-policy-version --policy-arn "$arn" --version-id "$old"; echo "policy $p: pruned old version $old"
      done
      v=$(aws iam create-policy-version --policy-arn "$arn" --policy-document "file://$OUT/$p.json" --set-as-default \
            --query PolicyVersion.VersionId --output text)
      echo "policy $p: new default version $v"
    fi
  else
    aws iam create-policy --policy-name "$p" --policy-document "file://$OUT/$p.json" --tags "Key=Project,Value=$PREFIX" \
      --description "$PREFIX least-privilege PoC: $p" --query Policy.Arn --output text | sed "s|^|policy $p: created |"
  fi
  [ "$att" = 1 ] || return 0
  attached=$(aws iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[].PolicyArn' --output text | tr '\t' '\n')
  if grep -qx "$arn" <<< "$attached"; then echo "policy $p: already attached to $ROLE"
  else aws iam attach-role-policy --role-name "$ROLE" --policy-arn "$arn"; echo "policy $p: attached to $ROLE"; fi
}

if [ "$MANAGED" = 0 ]; then
  # inline mode (checked BEFORE anything is written): the sum of all inline policies of the role must fit into 10240 characters
  iam_get names aws iam list-role-policies --role-name "$ROLE" --query PolicyNames --output text
  other=0
  for n in $(tr '\t' '\n' <<< "$names" | grep -vx "$PREFIX-ops" || true); do
    iam_get doc aws iam get-role-policy --role-name "$ROLE" --policy-name "$n" --query PolicyDocument --output json
    other=$((other + $(printf '%s' "$doc" | tr -d ' \t\r\n' | wc -c | tr -d ' ')))
  done
  mine=$(size_of "$OUT/$PREFIX-ops.json")
  if [ $((other + mine)) -gt "$INLINE_LIMIT" ]; then
    lp_fatal "inline policy $PREFIX-ops ($mine characters) + the other inline policies of $ROLE ($other characters) = $((other + mine)) > $INLINE_LIMIT, the IAM limit for all inline policies of one role. Run without --inline (managed policies, 6144 characters each, the default) or remove an inline policy of the role."
  fi
fi
if [ "$MANAGED" = 1 ]; then
  # managed mode (checked BEFORE anything is written): IAM allows 10 managed policies per role (default quota, adjustable)
  iam_get attached_now aws iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[].PolicyName' --output text
  new_n=0; for p in $PARTS; do tr '\t' '\n' <<< "$attached_now" | grep -qx "$p" || new_n=$((new_n + 1)); done
  have_n=$(tr '\t' '\n' <<< "$attached_now" | grep -c . || true)
  if [ $((have_n + new_n)) -gt 10 ]; then
    lp_fatal "role $ROLE has $have_n managed policies attached and needs $new_n more ($PARTS): over the IAM quota of 10 managed policies per role. Raise the quota (Service Quotas: 'Managed policies per role') or detach a policy that is not needed."
  fi
fi
apply_managed "$PREFIX-boundary" 0
if [ "$MANAGED" = 1 ]; then
  for p in $PARTS; do apply_managed "$p" 1; done
  # stale parts: <PREFIX>-ops-N (N >= 2) that are not in $PARTS any more -> detach from the role, delete if used nowhere else
  for stale in $(aws iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[].PolicyName' --output text | tr '\t' '\n' \
                 | grep -E "^$PREFIX-ops-[0-9]+$" || true); do
    case " $PARTS " in *" $stale "*) continue ;; esac
    sarn="arn:aws:iam::$ACCOUNT:policy/$stale"
    aws iam detach-role-policy --role-name "$ROLE" --policy-arn "$sarn"; echo "policy $stale: no longer needed, detached from $ROLE"
    others=$(aws iam list-entities-for-policy --policy-arn "$sarn" --query 'length(PolicyRoles) + length(PolicyUsers) + length(PolicyGroups)' --output text)
    if [ "$others" = 0 ]; then
      for v in $(aws iam list-policy-versions --policy-arn "$sarn" --query 'Versions[?IsDefaultVersion==`false`].VersionId' --output text); do
        aws iam delete-policy-version --policy-arn "$sarn" --version-id "$v"
      done
      aws iam delete-policy --policy-arn "$sarn"; echo "policy $stale: deleted"
    else echo "policy $stale: still attached to $others other entity(ies); detached from $ROLE only"; fi
  done
  iam_get inl aws iam list-role-policies --role-name "$ROLE" --query "PolicyNames[?@=='$PREFIX-ops']" --output text
  [ -z "$inl" ] || echo "NOTE: $ROLE still has the inline policy $PREFIX-ops from the --inline mode; remove it when the managed policies work: aws iam delete-role-policy --role-name $ROLE --policy-name $PREFIX-ops"
else
  iam_get cur aws iam get-role-policy --role-name "$ROLE" --policy-name "$PREFIX-ops" --query PolicyDocument --output json
  if [ -n "$cur" ] && [ "$(jq -S -c . <<< "$cur")" = "$(jq -S -c . "$OUT/$PREFIX-ops.json")" ]; then echo "inline policy $PREFIX-ops on $ROLE: unchanged ($mine + $other other = $((mine + other)) of $INLINE_LIMIT characters)"
  else
    aws iam put-role-policy --role-name "$ROLE" --policy-name "$PREFIX-ops" --policy-document "file://$OUT/$PREFIX-ops.json"
    echo "inline policy $PREFIX-ops on $ROLE: $([ -n "$cur" ] && echo updated || echo created) ($mine + $other other = $((mine + other)) of $INLINE_LIMIT characters)"
  fi
  att=$(aws iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[].PolicyName' --output text | tr '\t' '\n' | grep -E "^$PREFIX-ops(-[0-9]+)?$" || true)
  [ -z "$att" ] || echo "NOTE: $ROLE also has the managed ops policy(ies) $(echo $att) from the managed mode; detach them when the inline policy works (same permissions, no harm meanwhile)"
fi
echo "done. The boundary $PREFIX-boundary is NOT attached to any role: the ops machine passes it to every role it creates."
