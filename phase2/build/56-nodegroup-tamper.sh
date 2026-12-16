#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Runs LOCALLY: launch template + managed node group for the TAMPERED image AMI-B (same settings as
# 55-nodegroup-prod.sh: m8a.large, IMDSv2 required, hop limit 1, /dev/xvdb 40 GiB gp3 data disk, no userdata,
# node role eksntpm-p2-node-role). AMI-B's PCR4 is NOT added to the release-key policy.
#   bash phase2/build/56-nodegroup-tamper.sh <ami-b-id>
#   bash phase2/build/56-nodegroup-tamper.sh --delete     (after the evidence is saved: node group, then LT)
# MNG labels nitrotpm=true,eksntpm-phase=2,eksntpm-variant=tamper + taint nitrotpm=true:NoSchedule, 1/1/1.
# Note: the image bakes kubelet --node-labels eksntpm-variant=prod (profile prod; only cosign.pub differs from prod2).
source "$(dirname "$0")/../../infra/lib.sh"
LT_NAME="$PREFIX-p2-tamper-lt"; NG="$PREFIX-p2-tamper"
if [ "${1:-}" = --delete ]; then
  if aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" >/dev/null 2>&1; then
    aws eks delete-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --query nodegroup.status --output text
    log "waiting for node group $NG deletion"; aws eks wait nodegroup-deleted --cluster-name "$CLUSTER" --nodegroup-name "$NG"
    log "node group $NG deleted"
  fi
  if aws ec2 describe-launch-templates --launch-template-names "$LT_NAME" >/dev/null 2>&1; then
    aws ec2 delete-launch-template --launch-template-name "$LT_NAME" --query LaunchTemplate.LaunchTemplateId --output text
    log "launch template $LT_NAME deleted"
  fi
  exit 0
fi
AMI=${1:?usage: 56-nodegroup-tamper.sh <ami-id>|--delete}
[ "$AMI" != "${P2_PROD_AMI:-}" ] || die "refusing: $AMI is the approved prod AMI"
ROLE_ARN=$(aws iam get-role --role-name "$PREFIX-p2-node-role" --query Role.Arn --output text)
LT_DATA=$(jq -nc --arg ami "$AMI" --arg it "$INSTANCE_TYPE" --arg p "$PREFIX" '{
  ImageId:$ami, InstanceType:$it,
  MetadataOptions:{HttpTokens:"required",HttpPutResponseHopLimit:1,HttpEndpoint:"enabled"},
  BlockDeviceMappings:[{DeviceName:"/dev/xvdb",Ebs:{VolumeSize:40,VolumeType:"gp3",Encrypted:true,DeleteOnTermination:true}}],
  TagSpecifications:[{ResourceType:"instance",Tags:[{Key:"Project",Value:$p},{Key:"Name",Value:($p+"-p2-tamper-node")}]},
                     {ResourceType:"volume",Tags:[{Key:"Project",Value:$p}]}]}')
aws ec2 describe-launch-templates --launch-template-names "$LT_NAME" >/dev/null 2>&1 && die "$LT_NAME already exists"
read -r LT_ID VER < <(aws ec2 create-launch-template --launch-template-name "$LT_NAME" --launch-template-data "$LT_DATA" \
          --version-description "$AMI (AMI-B, tampered)" --tag-specifications "ResourceType=launch-template,Tags=[{Key=Project,Value=$PREFIX}]" \
          --query '[LaunchTemplate.LaunchTemplateId,LaunchTemplate.LatestVersionNumber]' --output text)
log "created launch template $LT_NAME $LT_ID version $VER"
state_set P2_TAMPER_LT_ID "$LT_ID"
# shellcheck disable=SC2086
aws eks create-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --node-role "$ROLE_ARN" \
  --subnets $SUBNETS --launch-template "id=$LT_ID,version=$VER" \
  --scaling-config minSize=1,maxSize=1,desiredSize=1 --labels nitrotpm=true,eksntpm-phase=2,eksntpm-variant=tamper \
  --taints key=nitrotpm,value=true,effect=NO_SCHEDULE --tags "Project=$PREFIX" \
  --query nodegroup.status --output text
log "create-nodegroup $NG submitted (LT $LT_ID v$VER, role $ROLE_ARN)"
state_set P2_TAMPER_NODEGROUP "$NG"
