#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # variables used by sourced files, remote scripts or kept for readability; unused loop counters
# Node role, launch template (TPM AMI + nodeadm userdata) and a dedicated tainted managed node group.
# Idempotent: existing role / launch template / node group are reused.
source "$(dirname "$0")/lib.sh"
[ -n "${TPM_AMI_ID:-}" ] || die "TPM_AMI_ID not set; run infra/10-tpm-ami.sh first"
ROLE="$PREFIX-node-role"; LT_NAME="$PREFIX-tpm-lt"; NG="$PREFIX-tpm"

# 1. node role
if NODE_ROLE_ARN=$(aws iam get-role --role-name "$ROLE" --query Role.Arn --output text 2>/dev/null); then
  log "role $ROLE exists"
else
  NODE_ROLE_ARN=$(aws iam create-role --role-name "$ROLE" --tags "$(tags)" --query Role.Arn --output text \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}')
  log "created role $NODE_ROLE_ARN"; sleep 15   # IAM propagation before EKS validates the role
fi
NODE_POLICIES="AmazonEKSWorkerNodePolicy AmazonEKS_CNI_Policy AmazonEC2ContainerRegistryReadOnly"
if [ "${ENABLE_SSM:-false}" = "true" ]; then   # SSM Session Manager = shell on the TPM node (node root); troubleshooting only
  NODE_POLICIES="$NODE_POLICIES AmazonSSMManagedInstanceCore"; log "ENABLE_SSM=true: attaching AmazonSSMManagedInstanceCore"
else
  log "ENABLE_SSM=false: AmazonSSMManagedInstanceCore not attached (an already attached policy is left as is)"
fi
for p in $NODE_POLICIES; do
  aws iam attach-role-policy --role-name "$ROLE" --policy-arn "arn:aws:iam::aws:policy/$p"   # no-op if attached
done
state_set NODE_ROLE_ARN "$NODE_ROLE_ARN"

# 2. nodeadm userdata
read -r ENDPOINT CA CIDR < <(aws eks describe-cluster --name "$CLUSTER" \
  --query 'cluster.[endpoint,certificateAuthority.data,kubernetesNetworkConfig.serviceIpv4Cidr]' --output text)
[ -n "${CIDR:-}" ] || die "could not read endpoint/CA/service CIDR from describe-cluster"
case "$CIDR" in None|"") die "cluster has no serviceIpv4Cidr (IPv6 cluster?); this sample supports IPv4 clusters only";; esac
USERDATA=$(sed -e "s|__CLUSTER__|$CLUSTER|" -e "s|__ENDPOINT__|$ENDPOINT|" -e "s|__CA__|$CA|" -e "s|__CIDR__|$CIDR|" \
             "$ROOT/infra/userdata.mime.tpl" | base64 | tr -d '\n')

# 3. launch template
LT_DATA=$(jq -nc --arg ami "$TPM_AMI_ID" --arg it "$INSTANCE_TYPE" --arg ud "$USERDATA" --arg p "$PREFIX" '{
  ImageId:$ami, InstanceType:$it, UserData:$ud,
  MetadataOptions:{HttpTokens:"required",HttpPutResponseHopLimit:2},
  TagSpecifications:[{ResourceType:"instance",Tags:[{Key:"Project",Value:$p},{Key:"Name",Value:($p+"-tpm-node")}]},
                     {ResourceType:"volume",Tags:[{Key:"Project",Value:$p}]}]}')
if LT_ID=$(aws ec2 describe-launch-templates --launch-template-names "$LT_NAME" \
             --query 'LaunchTemplates[0].LaunchTemplateId' --output text 2>/dev/null); then
  log "launch template $LT_NAME exists ($LT_ID)"
  cur=$(aws ec2 describe-launch-template-versions --launch-template-id "$LT_ID" --versions 1 \
          --query 'LaunchTemplateVersions[0].LaunchTemplateData.ImageId' --output text)
  [ "$cur" = "$TPM_AMI_ID" ] || log "WARNING: $LT_NAME v1 uses $cur, not TPM_AMI_ID=$TPM_AMI_ID (not changing it)"
else
  LT_ID=$(aws ec2 create-launch-template --launch-template-name "$LT_NAME" --launch-template-data "$LT_DATA" \
            --tag-specifications "ResourceType=launch-template,Tags=[{Key=Project,Value=$PREFIX}]" \
            --query LaunchTemplate.LaunchTemplateId --output text)
  log "created launch template $LT_ID"
fi
state_set LT_ID "$LT_ID"

# 4. managed node group (custom AMI in LT: no --ami-type / --instance-types / --disk-size)
if aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" >/dev/null 2>&1; then
  log "node group $NG exists"
else
  # shellcheck disable=SC2086
  aws eks create-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --node-role "$NODE_ROLE_ARN" \
    --subnets $SUBNETS --launch-template "id=$LT_ID,version=1" \
    --scaling-config minSize=1,maxSize=1,desiredSize=1 --labels nitrotpm=true \
    --taints key=nitrotpm,value=true,effect=NO_SCHEDULE --tags "Project=$PREFIX" \
    --query nodegroup.status --output text
  log "create-nodegroup $NG submitted"
fi
state_set NODEGROUP "$NG"

# 5. wait
log "waiting for node group ACTIVE"
aws eks wait nodegroup-active --cluster-name "$CLUSTER" --nodegroup-name "$NG"
log "node group ACTIVE"
if aws eks list-access-entries --cluster-name "$CLUSTER" --query accessEntries --output text | tr '\t' '\n' | grep -qx "$NODE_ROLE_ARN"; then
  log "access entry for $NODE_ROLE_ARN present"
else
  log "no access entry for $NODE_ROLE_ARN, creating EC2_LINUX entry"
  aws eks create-access-entry --cluster-name "$CLUSTER" --principal-arn "$NODE_ROLE_ARN" --type EC2_LINUX --tags "Project=$PREFIX"
fi
for i in $(seq 1 30); do kubectl get node -l nitrotpm=true -o name 2>/dev/null | grep -q . && break; sleep 20; done
kubectl wait node -l nitrotpm=true --for=condition=Ready --timeout=10m

# 6. result
kubectl get node -l nitrotpm=true -o wide | tee "$ROOT/tests/out/20-nodegroup.txt"
