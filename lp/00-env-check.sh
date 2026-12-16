#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/00-env-check.sh - READ-ONLY check of the ops machine before lp/10-deploy.sh. Changes nothing (no AWS write, no kubectl write).
#   lp/00-env-check.sh            (reads lp/lp.env, or $LP_ENV)
# Every line is [OK] / [WARN] / [FAIL] with a fix hint. Always exits 0; the LAST line is
#   env-check: <n> failure(s), <m> warning(s)
# Sections: tools, identity + policies, network endpoints, cluster, node/builder facts.
# Written for bash >= 3.2 and Amazon Linux 2 (bash 4.2, AWS CLI v1 by default, no internet).
set -u
source "$(dirname "$0")/lib-lp.sh"
NFAIL=0; NWARN=0
ok()   { printf '[OK]   %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$1"; shift; for l in "$@"; do printf '         %s\n' "$l"; done; NWARN=$((NWARN + 1)); }
fail() { printf '[FAIL] %s\n' "$1"; shift; for l in "$@"; do printf '         %s\n' "$l"; done; NFAIL=$((NFAIL + 1)); }
sect() { printf '\n== %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
sha256_cmd() { if have sha256sum; then echo sha256sum; elif have shasum; then echo "shasum -a 256"; fi; }
finish() { printf '\nenv-check: %s failure(s), %s warning(s)\n' "$NFAIL" "$NWARN"; exit 0; }

echo "# lp/00-env-check.sh $(date -u +%FT%TZ) on $(hostname 2>/dev/null) ($( . /etc/os-release 2>/dev/null && echo "$PRETTY_NAME" || uname -s ), bash ${BASH_VERSION%%(*})"

# ---- lp.env -------------------------------------------------------------------------------------------------
sect "configuration (lp/lp.env)"
if ( lp_load_env ) >/dev/null 2>&1; then
  lp_load_env
  ok "lp.env: PREFIX=$PREFIX REGION=$REGION ACCOUNT=$ACCOUNT CLUSTER=$CLUSTER K8S_VERSION=$K8S_VERSION INSTANCE_TYPE=$INSTANCE_TYPE"
  CONF=1
else
  fail "lp/lp.env missing or invalid" "$( ( lp_load_env ) 2>&1 | tail -1 )" "fix: cp lp/lp.env.example lp/lp.env and edit it"
  CONF=0
fi

# ---- tools --------------------------------------------------------------------------------------------------
sect "tools"
AWS_V2_RECIPE=(
  "AWS CLI v2 (Amazon Linux 2 ships v1 in /usr/bin/aws; v2 goes to /usr/local/bin and must come first in PATH):"
  "  on a machine WITH internet: curl -o awscliv2.zip https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip"
  "                              aws s3 cp awscliv2.zip s3://<your-bucket>/tools/awscliv2.zip"
  "  on the ops machine:         aws s3 cp s3://<your-bucket>/tools/awscliv2.zip . && unzip -q awscliv2.zip"
  "                              sudo ./aws/install -i /usr/local/aws-cli -b /usr/local/bin   (add --update if it exists)"
  "                              hash -r; aws --version   # expect aws-cli/2.x")
if have aws; then
  AWSV=$(aws --version 2>&1 | head -1)
  case "$AWSV" in
    aws-cli/2.*) ok "AWS CLI: $AWSV" ;;
    aws-cli/1.*) fail "AWS CLI is v1 ($AWSV); lp/10-deploy.sh needs v2" "${AWS_V2_RECIPE[@]}" ;;
    *) warn "AWS CLI: unrecognised version string '$AWSV'" ;;
  esac
  if aws ecr create-repository --generate-cli-skeleton input 2>/dev/null | grep -q imageTagMutabilityExclusionFilters; then
    ok "AWS CLI knows ECR tag-mutability exclusion filters (needed for immutable tags + cosign .sig tags)"
  else
    fail "this AWS CLI cannot set ECR image tag mutability exclusion filters" "update the AWS CLI (see the v2 install recipe)"
  fi
else
  fail "aws CLI not found" "${AWS_V2_RECIPE[@]}"
fi
KUBECTL_MINOR=""
if have kubectl; then
  KV=$(kubectl version --client -o json 2>/dev/null | jq -r '.clientVersion.gitVersion // empty' 2>/dev/null)
  if [ -z "$KV" ]; then KV=$(kubectl version --client 2>&1 | head -1); fi
  KUBECTL_MINOR=$(sed -n 's/^v\{0,1\}1\.\([0-9][0-9]*\)\..*/\1/p' <<< "$KV" | head -1)
  ok "kubectl: ${KV:-unknown}"
else
  fail "kubectl not found" \
    "on a machine with internet: curl -LO https://dl.k8s.io/release/v${K8S_VERSION:-1.34}.0/bin/linux/amd64/kubectl && curl -LO https://dl.k8s.io/release/v${K8S_VERSION:-1.34}.0/bin/linux/amd64/kubectl.sha256" \
    "copy both files to the ops machine via S3, then: echo \"\$(cat kubectl.sha256)  kubectl\" | sha256sum -c && sudo install -m 0755 kubectl /usr/local/bin/kubectl"
fi
if have "${COSIGN:-cosign}"; then
  CV=$("${COSIGN:-cosign}" version 2>&1 | sed -n 's/^GitVersion: *//p' | head -1)
  case "$CV" in
    v2.6.*) ok "cosign: $CV" ;;
    *) fail "cosign must be v2.6.x (found: ${CV:-unknown})" "the broker verifies signatures written by this cosign version; other majors/minors are untested" ;;
  esac
else
  fail "cosign (${COSIGN:-cosign}) not found" \
    "on a machine with internet: curl -LO https://github.com/sigstore/cosign/releases/download/v2.6.5/cosign-linux-amd64 (any v2.6.x)" \
    "copy via S3, then: sudo install -m 0755 cosign-linux-amd64 /usr/local/bin/cosign   (or set COSIGN=/path in lp/lp.env)"
fi
if have jq; then
  JQV=$(jq --version 2>&1)
  # README-lp 2.2 asks for jq 1.6 or newer (older versions are untested): warn below 1.6
  if [[ "$JQV" =~ ^jq-([0-9]+)\.([0-9]+) ]] && { [ "${BASH_REMATCH[1]}" -gt 1 ] || [ "${BASH_REMATCH[2]}" -ge 6 ]; }; then ok "jq: $JQV"
  else warn "jq: $JQV - version 1.6 or newer is expected" "install a newer jq (see README-lp 2.2); older versions are untested"; fi
else
  fail "jq not found" "sudo yum install -y jq   (if the AL2 repositories are reachable)" \
    "else: curl -LO https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-amd64 on a machine with internet, copy via S3, sudo install -m 0755 jq-linux-amd64 /usr/local/bin/jq"
fi
for t in openssl base64; do if have $t; then ok "$t present"; else fail "$t not found" "sudo yum install -y openssl coreutils"; fi; done
if [ -n "$(sha256_cmd)" ]; then ok "sha256: $(sha256_cmd | cut -d' ' -f1)"; else fail "sha256sum / shasum not found" "sudo yum install -y coreutils"; fi
if have timeout || have curl; then ok "timeout/curl available for the endpoint probes"; else warn "neither timeout nor curl found; endpoint probes will use plain bash /dev/tcp"; fi
[ "$CONF" = 1 ] || finish

# ---- identity + policies ------------------------------------------------------------------------------------
sect "identity and permissions"
CALLER=$(aws sts get-caller-identity --query Arn --output text 2>&1) || CALLER=""
if [[ "$CALLER" == arn:aws:* ]]; then
  ok "caller: $CALLER"
  ACCT=$(aws sts get-caller-identity --query Account --output text 2>/dev/null)
  [ "$ACCT" = "$ACCOUNT" ] && ok "account $ACCT == lp.env ACCOUNT" || fail "credentials are for account $ACCT but lp.env ACCOUNT=$ACCOUNT"
else
  fail "aws sts get-caller-identity failed" "$CALLER" "the ops machine needs its instance role (check: curl -s -H 'X-aws-ec2-metadata-token: ...' http://169.254.169.254/latest/meta-data/iam/info)"
fi
SRC_ARN=""; ROLE_NAME=""
if [[ "$CALLER" =~ ^arn:aws:sts::[0-9]+:assumed-role/([^/]+)/ ]]; then
  ROLE_NAME="${BASH_REMATCH[1]}"
  SRC_ARN=$(aws iam get-role --role-name "$ROLE_NAME" --query Role.Arn --output text 2>/dev/null)
  [ -n "$SRC_ARN" ] || { warn "cannot read role $ROLE_NAME (iam:GetRole)"; SRC_ARN="arn:aws:iam::$ACCOUNT:role/$ROLE_NAME"; }
elif [[ "$CALLER" == arn:aws:iam::*:user/* ]]; then SRC_ARN="$CALLER"; fi
BARN="arn:aws:iam::$ACCOUNT:policy/$PREFIX-boundary"
if aws iam get-policy --policy-arn "$BARN" >/dev/null 2>&1; then ok "permissions boundary policy exists: $BARN"
else fail "permissions boundary policy $BARN not found (or not readable)" "ask the administrator to run lp/admin/apply-policies.sh (README-lp, administrator part)"; fi
if [ -n "$ROLE_NAME" ]; then
  # the administrator installs the ops policy either as ONE inline role policy <P>-ops (default) or as managed policies
  # <P>-ops (+ <P>-ops-2 ...) attached to the role (apply-policies.sh --managed)
  INL=$(aws iam list-role-policies --role-name "$ROLE_NAME" --query PolicyNames --output text 2>&1) || INL="ERR $INL"
  ATT=$(aws iam list-attached-role-policies --role-name "$ROLE_NAME" --query 'AttachedPolicies[].PolicyName' --output text 2>&1) || ATT="ERR $ATT"
  if [[ "$INL" == ERR* ]] || [[ "$ATT" == ERR* ]]; then
    warn "cannot list the policies of role $ROLE_NAME (iam:ListRolePolicies / ListAttachedRolePolicies)" "${INL:0:200}" "${ATT:0:200}"
  elif tr '\t' '\n' <<< "$INL" | grep -qx "$PREFIX-ops"; then ok "ops policy $PREFIX-ops is an inline policy of role $ROLE_NAME"
  elif tr '\t' '\n' <<< "$ATT" | grep -qx "$PREFIX-ops"; then
    ok "ops policy $PREFIX-ops is attached to role $ROLE_NAME (managed mode)"
    n=2
    while aws iam get-policy --policy-arn "arn:aws:iam::$ACCOUNT:policy/$PREFIX-ops-$n" >/dev/null 2>&1; do
      if tr '\t' '\n' <<< "$ATT" | grep -qx "$PREFIX-ops-$n"; then ok "ops policy $PREFIX-ops-$n is attached to role $ROLE_NAME"
      else fail "managed policy $PREFIX-ops-$n exists but is not attached to role $ROLE_NAME" "administrator: lp/admin/apply-policies.sh $ROLE_NAME --managed"; fi
      n=$((n + 1))
    done
  else fail "ops policy $PREFIX-ops is neither an inline policy nor attached to role $ROLE_NAME (inline: ${INL:-none}; attached: ${ATT:-none})" "administrator: lp/admin/apply-policies.sh $ROLE_NAME   (or --managed)"; fi
fi
# iam:SimulatePrincipalPolicy: positive probes (must be allowed) and negative probes (must NOT be allowed)
sim() {   # sim <allowed|denied> <label> <action> <resource> [context-entry ...]
  local want="$1" label="$2" act="$3" res="$4" d; shift 4
  d=$(aws iam simulate-principal-policy --policy-source-arn "$SRC_ARN" --action-names "$act" --resource-arns "$res" \
        ${1:+--context-entries "$@"} --query 'EvaluationResults[0].EvalDecision' --output text 2>&1) || d="ERR"
  case "$d" in
    ERR|*rror*|*ccessDenied*) SIM_ERR=1; return 1 ;;
  esac
  if [ "$want" = allowed ]; then
    [ "$d" = allowed ] && ok "policy: $label -> allowed" || fail "policy: $label -> $d (expected allowed)" "the ops policy is missing or out of date: lp/admin/apply-policies.sh"
  else
    [ "$d" = allowed ] && warn "policy: $label -> allowed (expected NOT allowed)" "some policy on this role is wider than $PREFIX-ops (it carries other policies?); review it" || ok "policy: $label -> $d (as intended)"
  fi
}
if [ -n "$SRC_ARN" ]; then
  SIM_ERR=0; P="$PREFIX"; RT="ContextKeyName=aws:RequestTag/Project,ContextKeyValues=$P,ContextKeyType=string"
  TK="ContextKeyName=aws:TagKeys,ContextKeyValues=Project,ContextKeyType=stringList"
  sim allowed "iam:CreateRole role/$P-p2-node-role with the boundary + Project tag" iam:CreateRole "arn:aws:iam::$ACCOUNT:role/$P-p2-node-role" \
      "ContextKeyName=iam:PermissionsBoundary,ContextKeyValues=$BARN,ContextKeyType=string" "$RT" "$TK" || true
  if [ "$SIM_ERR" = 1 ]; then
    warn "cannot run iam:SimulatePrincipalPolicy (missing iam:SimulatePrincipalPolicy); policy probes skipped" \
         "the deploy will still stop with AccessDenied on the first missing permission"
  else
    sim denied "iam:CreateRole role/$P-x (not one of the two pinned role names)" iam:CreateRole "arn:aws:iam::$ACCOUNT:role/$P-x" \
        "ContextKeyName=iam:PermissionsBoundary,ContextKeyValues=$BARN,ContextKeyType=string" "$RT" "$TK"
    sim denied "eks:CreateAccessEntry type STANDARD (cluster-admin path)" eks:CreateAccessEntry "arn:aws:eks:$REGION:$ACCOUNT:cluster/$CLUSTER" \
        "ContextKeyName=eks:accessEntryType,ContextKeyValues=STANDARD,ContextKeyType=string" "ContextKeyName=eks:principalArn,ContextKeyValues=arn:aws:iam::$ACCOUNT:role/$P-x,ContextKeyType=string" "$RT" "$TK"
    sim denied "kms:TagResource on a key without Project=$P (foreign key)" kms:TagResource "arn:aws:kms:$REGION:$ACCOUNT:key/00000000-0000-0000-0000-000000000000" "$RT" "$TK"
    sim denied "eks:TagResource on a node group not named $P-*" eks:TagResource "arn:aws:eks:$REGION:$ACCOUNT:nodegroup/$CLUSTER/other-ng/00000000" "$RT" "$TK"
    sim denied "iam:CreateRole role/$P-x WITHOUT a boundary" iam:CreateRole "arn:aws:iam::$ACCOUNT:role/$P-x" "$RT" "$TK"
    sim denied "iam:PutRolePermissionsBoundary (explicit Deny)" iam:PutRolePermissionsBoundary "arn:aws:iam::$ACCOUNT:role/$P-x"
    sim allowed "iam:PassRole role/$P-p2-builder-role to ec2" iam:PassRole "arn:aws:iam::$ACCOUNT:role/$P-p2-builder-role" \
        "ContextKeyName=iam:PassedToService,ContextKeyValues=ec2.amazonaws.com,ContextKeyType=string"
    sim allowed "ec2:RunInstances instance with Project tag" ec2:RunInstances "arn:aws:ec2:$REGION:$ACCOUNT:instance/i-0" "$RT" \
        "ContextKeyName=aws:TagKeys,ContextKeyValues=Project,Name,ContextKeyType=stringList" \
        "ContextKeyName=ec2:MetadataHttpTokens,ContextKeyValues=required,ContextKeyType=string" \
        "ContextKeyName=ec2:InstanceType,ContextKeyValues=$BUILDER_TYPE,ContextKeyType=string"
    sim denied "ec2:RunInstances instance WITHOUT the Project tag" ec2:RunInstances "arn:aws:ec2:$REGION:$ACCOUNT:instance/i-0"
    sim allowed "ec2:TerminateInstances on an instance tagged Project=$P" ec2:TerminateInstances "arn:aws:ec2:$REGION:$ACCOUNT:instance/i-0" \
        "ContextKeyName=aws:ResourceTag/Project,ContextKeyValues=$P,ContextKeyType=string" "ContextKeyName=aws:RequestedRegion,ContextKeyValues=$REGION,ContextKeyType=string"
    sim denied "ec2:TerminateInstances on an instance WITHOUT the tag" ec2:TerminateInstances "arn:aws:ec2:$REGION:$ACCOUNT:instance/i-0" \
        "ContextKeyName=aws:RequestedRegion,ContextKeyValues=$REGION,ContextKeyType=string"
    sim allowed "kms:CreateKey with the Project tag" kms:CreateKey "*" "$RT" "$TK" \
        "ContextKeyName=aws:RequestedRegion,ContextKeyValues=$REGION,ContextKeyType=string"
    sim allowed "eks:CreateNodegroup on cluster $CLUSTER with the Project tag" eks:CreateNodegroup "arn:aws:eks:$REGION:$ACCOUNT:cluster/$CLUSTER" "$RT" "$TK"
    sim allowed "ecr:CreateRepository $P-demo with the Project tag" ecr:CreateRepository "arn:aws:ecr:$REGION:$ACCOUNT:repository/$P-demo" "$RT" "$TK"
    sim allowed "secretsmanager:CreateSecret $P/p2-x with the Project tag" secretsmanager:CreateSecret "arn:aws:secretsmanager:$REGION:$ACCOUNT:secret:$P/p2-x" "$RT" "$TK"
    sim allowed "ssm:SendCommand with document AWS-RunShellScript" ssm:SendCommand "arn:aws:ssm:$REGION::document/AWS-RunShellScript"
    sim denied "ssm:SendCommand to an instance WITHOUT the tag" ssm:SendCommand "arn:aws:ec2:$REGION:$ACCOUNT:instance/i-0"
    # read statements (v0.9: no read on Resource "*" without a region; KMS / IAM / Secrets / ECR reads by our ARNs / tag).
    # Positive probes only: another lp policy on the same role (e.g. the EC2 lp) may grant more, a negative probe would WARN.
    RG="ContextKeyName=aws:RequestedRegion,ContextKeyValues=$REGION,ContextKeyType=string"
    RES="ContextKeyName=aws:ResourceTag/Project,ContextKeyValues=$P,ContextKeyType=string"
    KEY="arn:aws:kms:$REGION:$ACCOUNT:key/00000000-0000-0000-0000-000000000000"; IAMR="arn:aws:iam::$ACCOUNT:role"
    sim allowed "all steps: ec2:DescribeInstances in $REGION" ec2:DescribeInstances "*" "$RG"
    sim allowed "builder: ssm:DescribeInstanceInformation in $REGION" ssm:DescribeInstanceInformation "*" "$RG"
    sim allowed "build/upload: ssm:GetCommandInvocation in $REGION" ssm:GetCommandInvocation "*" "$RG"
    sim allowed "sign / vendor: ecr:GetAuthorizationToken in $REGION" ecr:GetAuthorizationToken "*" "$RG"
    sim allowed "cleanup: tag:GetResources in $REGION" tag:GetResources "*" "$RG"
    sim allowed "cleanup: kms:ListAliases / secretsmanager:ListSecrets in $REGION" kms:ListAliases "*" "$RG"
    sim allowed "sign-key probe: kms:DescribeKey by alias/$P-sign" kms:DescribeKey "$KEY" "ContextKeyName=kms:RequestAlias,ContextKeyValues=alias/$P-sign,ContextKeyType=string"
    sim allowed "release-key probe: kms:DescribeKey by alias/$P-p2-release" kms:DescribeKey "$KEY" "ContextKeyName=kms:RequestAlias,ContextKeyValues=alias/$P-p2-release,ContextKeyType=string"
    sim allowed "sign-key / release-key probe: kms:ListResourceTags on a key tagged Project=$P" kms:ListResourceTags "$KEY" "$RES"
    sim allowed "release-key probe: kms:GetKeyPolicy on a key tagged Project=$P" kms:GetKeyPolicy "$KEY" "$RES"
    sim allowed "node-role probe: iam:GetRole $P-p2-node-role (by name)" iam:GetRole "$IAMR/$P-p2-node-role"
    sim allowed "builder probe: iam:GetRolePolicy $P-p2-builder-role" iam:GetRolePolicy "$IAMR/$P-p2-builder-role"
    sim allowed "cleanup: iam:GetInstanceProfile $P-p2-builder-role" iam:GetInstanceProfile "arn:aws:iam::$ACCOUNT:instance-profile/$P-p2-builder-role"
    sim allowed "preflight: iam:GetPolicy $P-boundary" iam:GetPolicy "$BARN"
    sim allowed "env-check: iam:ListAttachedRolePolicies on the ops role" iam:ListAttachedRolePolicies "$SRC_ARN"
    sim allowed "seal probe: secretsmanager:DescribeSecret $P/p2-wallet" secretsmanager:DescribeSecret "arn:aws:secretsmanager:$REGION:$ACCOUNT:secret:$P/p2-wallet-AbCdEf"
    sim allowed "ecr / demo-images probe: ecr:DescribeImages $P-demo" ecr:DescribeImages "arn:aws:ecr:$REGION:$ACCOUNT:repository/$P-demo"
    # eks:CreateNodegroup reads the cluster's IAM role with the CALLER's credentials (seen in a test run: iam:GetRole, then
    # iam:ListAttachedRolePolicies on the cluster role); statement ReadEksRoles, rendered from eks:DescribeCluster cluster.roleArn
    CLROLE=$(aws eks describe-cluster --name "$CLUSTER" --query cluster.roleArn --output text 2>/dev/null) || CLROLE=""
    if [[ "$CLROLE" == arn:aws*:iam::*:role/* ]]; then
      sim allowed "nodegroup: iam:GetRole on the cluster role ${CLROLE##*/} (EKS CreateNodegroup)" iam:GetRole "$CLROLE"
      sim allowed "nodegroup: iam:ListAttachedRolePolicies on the cluster role (EKS CreateNodegroup)" iam:ListAttachedRolePolicies "$CLROLE"
    else warn "cannot read the IAM role of cluster $CLUSTER (eks:DescribeCluster); ReadEksRoles not probed"; fi
  fi
else
  warn "caller is not an IAM role/user; policy probes skipped"
fi

# ---- network ------------------------------------------------------------------------------------------------
sect "network (TCP 443 from this machine)"
tcp443() {
  if have timeout; then timeout 5 bash -c "exec 3<>/dev/tcp/$1/443" 2>/dev/null
  elif have curl; then curl -s -m 5 -o /dev/null "https://$1/" 2>/dev/null; rc=$?; [ $rc -ne 7 ] && [ $rc -ne 28 ] && [ $rc -ne 6 ]
  else bash -c "exec 3<>/dev/tcp/$1/443" 2>/dev/null; fi
}
for h in "sts.$REGION.amazonaws.com" "eks.$REGION.amazonaws.com" "api.ecr.$REGION.amazonaws.com" "$ACCOUNT.dkr.ecr.$REGION.amazonaws.com" \
         "kms.$REGION.amazonaws.com" "secretsmanager.$REGION.amazonaws.com" "ssm.$REGION.amazonaws.com" "ec2.$REGION.amazonaws.com" \
         "s3.$REGION.amazonaws.com" "iam.amazonaws.com" "tagging.$REGION.amazonaws.com"; do
  if tcp443 "$h"; then ok "$h:443 reachable"
  else fail "$h:443 NOT reachable" "needs a route to the service (VPC interface/gateway endpoint with private DNS, or a proxy)"; fi
done

# ---- cluster ------------------------------------------------------------------------------------------------
sect "cluster $CLUSTER"
DESC=$(aws eks describe-cluster --name "$CLUSTER" --query 'cluster.[version,accessConfig.authenticationMode,resourcesVpcConfig.vpcId,status]' --output text 2>&1) || DESC=""
CVER=""; VPC=""
if [ -n "$DESC" ] && [ "$(wc -w <<< "$DESC")" -ge 4 ]; then
  read -r CVER AUTHM VPC CST <<< "$DESC"
  ok "cluster: version $CVER, status $CST, vpc $VPC, authenticationMode $AUTHM"
  [ "$CVER" = "$K8S_VERSION" ] && ok "cluster version == lp.env K8S_VERSION" || fail "cluster version is $CVER but lp.env K8S_VERSION=$K8S_VERSION" "set K8S_VERSION=$CVER (it selects the source EKS AMI)"
  case "$AUTHM" in API|API_AND_CONFIG_MAP) ok "authentication mode includes the access-entry API" ;;
    *) fail "authentication mode is $AUTHM; access entries (node role) need API or API_AND_CONFIG_MAP" ;; esac
else
  fail "aws eks describe-cluster --name $CLUSTER failed" "$DESC" "check CLUSTER/REGION in lp.env and the ReadEks statement of the ops policy"
fi
if [ -n "$KUBECTL_MINOR" ] && [ -n "$CVER" ]; then
  CM=${CVER#1.}; D=$((KUBECTL_MINOR - CM)); [ $D -lt 0 ] && D=$((0 - D))
  [ $D -le 1 ] && ok "kubectl minor 1.$KUBECTL_MINOR is within +-1 of cluster 1.$CM" \
    || warn "kubectl 1.$KUBECTL_MINOR is more than one minor away from the cluster (1.$CM)" "install a kubectl v1.$((CM-1))..v1.$((CM+1))"
fi
# VPC CNI custom networking (pods in other subnets than the nodes, via ENIConfig): the node needs to find its ENIConfig,
# either by the label k8s.amazonaws.com/eniConfig=<name> (NODEGROUP_LABELS) or by ENI_CONFIG_LABEL_DEF (e.g. the zone label)
cni_custom_networking_check() {
  local envj custom labeldef want="" kv sazs n az es eaz
  envj=$(kubectl -n kube-system get ds aws-node -o json 2>/dev/null | jq -c '[.spec.template.spec.containers[] | select(.name == "aws-node") | .env[]?] | map({(.name): (.value // "")}) | add // {}' 2>/dev/null)
  if [ -z "$envj" ]; then warn "cannot read daemonset kube-system/aws-node (VPC CNI); custom networking not checked" "if pods use other subnets than the nodes (ENIConfig), set NODEGROUP_LABELS=\"k8s.amazonaws.com/eniConfig=<name>\" in lp/lp.env"; return; fi
  custom=$(jq -r '.AWS_VPC_K8S_CNI_CUSTOM_NETWORK_CFG // "false"' <<< "$envj"); labeldef=$(jq -r '.ENI_CONFIG_LABEL_DEF // ""' <<< "$envj")
  for kv in $NODEGROUP_LABELS; do [ "${kv%%=*}" = k8s.amazonaws.com/eniConfig ] && want="${kv#*=}"; done
  # shellcheck disable=SC2086
  sazs=$(aws ec2 describe-subnets --subnet-ids $SUBNETS --query 'Subnets[].AvailabilityZone' --output text 2>/dev/null | tr '\t' '\n' | sort -u | tr '\n' ' ')
  if [ "$custom" != true ]; then
    [ -z "$want" ] && ok "VPC CNI custom networking is off (pods use the node subnets)" \
      || warn "NODEGROUP_LABELS sets k8s.amazonaws.com/eniConfig=$want but VPC CNI custom networking is off" "the label has no effect; remove it unless the cluster is about to switch"
    return
  fi
  ok "VPC CNI custom networking is ON (AWS_VPC_K8S_CNI_CUSTOM_NETWORK_CFG=true${labeldef:+, ENI_CONFIG_LABEL_DEF=$labeldef})"
  if [ -z "$want" ] && [ -n "$labeldef" ]; then
    for az in $sazs; do
      if kubectl get eniconfigs.crd.k8s.amazonaws.com "$az" >/dev/null 2>&1; then ok "ENIConfig $az exists for subnet zone $az (selected by $labeldef)"
      else fail "no ENIConfig named $az (VPC CNI selects the ENIConfig by $labeldef)" "kubectl get eniconfigs; or set NODEGROUP_LABELS=\"k8s.amazonaws.com/eniConfig=<name>\""; fi
    done
    return
  fi
  if [ -z "$want" ]; then
    fail "custom networking needs the node label k8s.amazonaws.com/eniConfig=<ENIConfig name>, and lp.env does not set it" \
      "available: $(kubectl get eniconfigs.crd.k8s.amazonaws.com -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || echo '(cannot list eniconfigs)')" \
      "set in lp/lp.env: NODEGROUP_LABELS=\"k8s.amazonaws.com/eniConfig=<name>\" and SUBNETS = node subnet(s) in that ENIConfig's zone" \
      "without it the node never becomes Ready (aws-node cannot attach pod ENIs) and the node group ends CREATE_FAILED / NodeCreationFailure"
    return
  fi
  es=$(kubectl get eniconfigs.crd.k8s.amazonaws.com "$want" -o jsonpath='{.spec.subnet}' 2>/dev/null)
  if [ -z "$es" ]; then fail "ENIConfig $want (NODEGROUP_LABELS) not found" "kubectl get eniconfigs"; return; fi
  eaz=$(aws ec2 describe-subnets --subnet-ids "$es" --query 'Subnets[0].AvailabilityZone' --output text 2>/dev/null)
  n=$(wc -w <<< "$sazs" | tr -d ' ')
  if [ "$n" = 1 ] && [ "${sazs% }" = "$eaz" ]; then ok "ENIConfig $want: pod subnet $es is in $eaz, the zone of SUBNETS"
  else fail "ENIConfig $want has its pod subnet $es in ${eaz:-?}, but SUBNETS are in: ${sazs:-?}" \
    "one eniConfig label = one zone: set SUBNETS to the node subnet(s) in ${eaz:-the ENIConfig zone} only"; fi
}
if have kubectl; then
  KCTX=0; lp_kube_ctx_check || KCTX=$?
  if [ "$KCTX" = 1 ]; then
    fail "kubectl points to the WRONG cluster" "$LP_KUBE_MSG" "deploy and cleanup would create / delete namespaces and pods there; stop here until this is fixed"
  elif kubectl get --raw /version >/dev/null 2>&1; then
    if [ "$KCTX" = 0 ]; then ok "kubectl context is cluster $CLUSTER: $LP_KUBE_MSG"; else warn "cannot verify that the kubectl context is cluster $CLUSTER" "$LP_KUBE_MSG"; fi
    ok "kubectl reaches the cluster API ($(kubectl config current-context 2>/dev/null))"
    # the smoke test creates pods, kubectl exec's into them and deletes them; cleanup deletes the namespace
    for q in "create namespaces" "create resourcequotas -n kbdemo" "create pods -n kbdemo" "create pods/exec -n kbdemo" "delete pods -n kbdemo" "get nodes" "get pods -n kbdemo"; do
      if [ "$(kubectl auth can-i $q 2>/dev/null)" = yes ]; then ok "kubectl can-i $q"; else fail "kubectl cannot: $q" "the kube role used by this machine needs it (README-lp, administrator part)"; fi
    done
    # the node role may pull only from <P>-* repos and from the EKS add-on registry account (boundary): compare with the cluster
    KACCTS=$(kubectl -n kube-system get ds,deploy -o 'jsonpath={..image}' 2>/dev/null | tr ' ' '\n' | sed -n 's/^\([0-9]\{12\}\)\.dkr\.ecr[a-z-]*\.[a-z0-9-]*\.amazonaws\.com\/.*/\1/p' | sort -u | tr '\n' ' ')
    if [ -z "$KACCTS" ]; then warn "cannot read the add-on image registry accounts from kube-system (get ds,deploy)" "check EKS_ECR_ACCOUNT=$EKS_ECR_ACCOUNT by hand: kubectl -n kube-system get ds kube-proxy -o jsonpath='{.spec.template.spec.containers[0].image}'"
    else
      for a in $KACCTS; do
        if [ "$a" = "$EKS_ECR_ACCOUNT" ] || [ "$a" = "$ACCOUNT" ]; then ok "kube-system pulls images from registry account $a (boundary allows $EKS_ECR_ACCOUNT)"
        else fail "kube-system images come from registry account $a, but EKS_ECR_ACCOUNT=$EKS_ECR_ACCOUNT" "set EKS_ECR_ACCOUNT=$a in lp/lp.env and let the administrator re-run lp/admin/apply-policies.sh (otherwise the nodes cannot pull the CNI / kube-proxy images)"; fi
      done
    fi
    cni_custom_networking_check
  else
    fail "kubectl cannot reach the cluster" "aws eks update-kubeconfig --name $CLUSTER --region $REGION [--role-arn <existing kube access role>]" \
      "the deploy only needs: namespace kbdemo (create), pods in kbdemo, get nodes"
  fi
fi

# ---- nodes, builder, images ---------------------------------------------------------------------------------
sect "nodes, build host, image source"
for sn in $SUBNETS; do
  SV=$(aws ec2 describe-subnets --subnet-ids "$sn" --query 'Subnets[0].[VpcId,AvailabilityZone]' --output text 2>&1) || SV=""
  if [ "$(wc -w <<< "$SV")" -eq 2 ]; then
    read -r SVPC SAZ <<< "$SV"
    if [ -n "$VPC" ] && [ "$SVPC" != "$VPC" ]; then fail "node subnet $sn is in $SVPC, not in the cluster VPC $VPC"; else ok "node subnet $sn ($SAZ) is in the cluster VPC"; fi
    OFF=$(aws ec2 describe-instance-type-offerings --location-type availability-zone --filters "Name=instance-type,Values=$INSTANCE_TYPE" "Name=location,Values=$SAZ" --query 'InstanceTypeOfferings[0].InstanceType' --output text 2>/dev/null)
    [ "$OFF" = "$INSTANCE_TYPE" ] && ok "$INSTANCE_TYPE is offered in $SAZ" || warn "$INSTANCE_TYPE is not offered in $SAZ (subnet $sn)" "remove that subnet from SUBNETS or pick another INSTANCE_TYPE"
  else fail "cannot describe node subnet $sn" "$SV"; fi
done
BV=$(aws ec2 describe-subnets --subnet-ids "$BUILDER_SUBNET" --query 'Subnets[0].[VpcId,AvailabilityZone]' --output text 2>&1) || BV=""
if [ "$(wc -w <<< "$BV")" -eq 2 ]; then
  read -r BVPC BAZ <<< "$BV"
  ok "builder subnet $BUILDER_SUBNET ($BAZ, $BVPC)"
  if [ -n "$VPC" ] && [ "$BVPC" != "$VPC" ]; then
    fail "BUILDER_SUBNET $BUILDER_SUBNET is in $BVPC, not in the cluster VPC $VPC" "the build host must be in the cluster VPC (the ops policy allows the build host security group only there); pick a subnet of $VPC"
  elif [ -n "$VPC" ]; then ok "builder subnet is in the cluster VPC $VPC"; fi
  RT=$(aws ec2 describe-route-tables --filters "Name=association.subnet-id,Values=$BUILDER_SUBNET" --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null)
  if [ -z "$RT" ] || [ "$RT" = None ]; then
    RT=$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$BVPC" "Name=association.main,Values=true" --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null)
  fi
  DEF=$(aws ec2 describe-route-tables --route-table-ids "$RT" --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'] | [0].[NatGatewayId,GatewayId,TransitGatewayId,InstanceId]" --output text 2>/dev/null)
  case "$DEF" in
    nat-*) ok "builder subnet default route -> NAT gateway ${DEF%%[[:space:]]*} (route table $RT)" ;;
    "") fail "builder subnet has no 0.0.0.0/0 route (route table ${RT:-?})" "the build host needs outbound access to the AL2023 repositories (dnf) and public.ecr.aws (base image), see lp/docs/egress-allowlist.md; pick a subnet that routes to a NAT gateway" ;;
    *) warn "builder subnet default route is not a NAT gateway ($DEF)" "fine if that path reaches the AL2023 repositories and public.ecr.aws (no GitHub access is needed)" ;;
  esac
else fail "cannot describe BUILDER_SUBNET $BUILDER_SUBNET" "$BV"; fi
for it in "$INSTANCE_TYPE" "$BUILDER_TYPE"; do
  IT=$(aws ec2 describe-instance-types --instance-types "$it" --query 'InstanceTypes[0].[NitroTpmSupport,join(`,`,ProcessorInfo.SupportedArchitectures),join(`,`,SupportedBootModes)]' --output text 2>&1) || IT=""
  if [ "$it" = "$INSTANCE_TYPE" ]; then
    if [ "$(awk '{print $1}' <<< "$IT")" = supported ]; then ok "$it: NitroTpmSupport=supported ($IT)"; else fail "$it: NitroTpmSupport is not 'supported' ($IT)" "pick an instance type with NitroTPM (not .metal)"; fi
  else
    [ -n "$IT" ] && ok "build host type $it exists ($IT)" || fail "build host type $it not found in $REGION"
  fi
done
PARAM="/aws/service/eks/optimized-ami/$K8S_VERSION/amazon-linux-2023/x86_64/standard/recommended/image_id"
AMI=$(aws ssm get-parameter --name "$PARAM" --query Parameter.Value --output text 2>&1) || AMI=""
if [[ "$AMI" == ami-* ]]; then
  AN=$(aws ec2 describe-images --image-ids "$AMI" --query 'Images[0].Name' --output text 2>/dev/null)
  ok "official EKS AL2023 AMI for $K8S_VERSION: $AMI ($AN)"
else fail "cannot read SSM parameter $PARAM" "$AMI" "needs the SsmParams statement of the ops policy; check K8S_VERSION"; fi
# crictl: manual download (two files), taken to the build host through your own ECR repository by lp/10-deploy.sh step vendor
VF="$LP_DIR/vendor/crictl-$CRICTL_VERSION-linux-amd64.tar.gz.sha256"; VT="$LP_DIR/vendor/crictl-$CRICTL_VERSION-linux-amd64.tar.gz"
VHELP=("download these two files manually (any machine with internet) from https://github.com/kubernetes-sigs/cri-tools/releases/tag/$CRICTL_VERSION :"
       "  crictl-$CRICTL_VERSION-linux-amd64.tar.gz  and  crictl-$CRICTL_VERSION-linux-amd64.tar.gz.sha256" "and put both into $LP_DIR/vendor/ (the build host itself never contacts GitHub)")
if [ ! -s "$VF" ]; then fail "missing lp/vendor/crictl-$CRICTL_VERSION-linux-amd64.tar.gz.sha256" "${VHELP[@]}"
elif [ ! -s "$VT" ]; then fail "missing lp/vendor/crictl-$CRICTL_VERSION-linux-amd64.tar.gz" "${VHELP[@]}"
elif [ -z "$(sha256_cmd)" ]; then warn "cannot check the sha256 of lp/vendor/crictl-$CRICTL_VERSION-linux-amd64.tar.gz (no sha256sum / shasum)"
else
  VWANT=$(cut -d' ' -f1 < "$VF"); VGOT=$($(sha256_cmd) "$VT" | cut -d' ' -f1)
  if [ "$VWANT" = "$VGOT" ]; then ok "crictl $CRICTL_VERSION: lp/vendor tarball sha256 matches the .sha256 file (${VGOT:0:16}...)"
  else fail "lp/vendor/crictl-$CRICTL_VERSION-linux-amd64.tar.gz has sha256 $VGOT, the .sha256 file says $VWANT" "${VHELP[@]}"; fi
fi
for d in "$LP_ROOT/phase2/kiwi/eks" "$LP_ROOT/broker/keybroker" "$LP_ROOT/phase2/build/ssm-run.sh"; do
  [ -e "$d" ] && ok "package file present: ${d#$LP_ROOT/}" || fail "package file missing: ${d#$LP_ROOT/}" "unpack the complete delivered archive"
done
finish
