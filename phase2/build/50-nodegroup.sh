#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Runs LOCALLY: launch template + managed node group for the phase-2 attestable EKS image.
#   bash phase2/build/50-nodegroup.sh <ami-id>
# - LT eksntpm-p2-tpm-lt: new version per AMI (ImageId, m8a.large, IMDSv2 required, hop limit 1, root as registered +
#   /dev/xvdb 40 GiB gp3 encrypted data disk, no userdata: the NodeConfig is baked into the image).
# - node group eksntpm-p2-tpm (node role eksntpm-node-role, which already has an EKS access entry): created if absent, else
#   updated to the new LT version. Labels nitrotpm=true,eksntpm-phase=2, taint nitrotpm=true:NoSchedule, 1/1/1.
# Does not wait; poll with: aws eks describe-nodegroup ... / kubectl get node -l eksntpm-phase=2
source "$(dirname "$0")/../../infra/lib.sh"
AMI=${1:?usage: 50-nodegroup.sh <ami-id>}
LT_NAME="$PREFIX-p2-tpm-lt"; NG="$PREFIX-p2-tpm"
ROLE_ARN=$(aws iam get-role --role-name "$PREFIX-node-role" --query Role.Arn --output text)
LT_DATA=$(jq -nc --arg ami "$AMI" --arg it "$INSTANCE_TYPE" --arg p "$PREFIX" '{
  ImageId:$ami, InstanceType:$it,
  MetadataOptions:{HttpTokens:"required",HttpPutResponseHopLimit:1,HttpEndpoint:"enabled"},
  BlockDeviceMappings:[{DeviceName:"/dev/xvdb",Ebs:{VolumeSize:40,VolumeType:"gp3",Encrypted:true,DeleteOnTermination:true}}],
  TagSpecifications:[{ResourceType:"instance",Tags:[{Key:"Project",Value:$p},{Key:"Name",Value:($p+"-p2-tpm-node")}]},
                     {ResourceType:"volume",Tags:[{Key:"Project",Value:$p}]}]}')
if LT_ID=$(aws ec2 describe-launch-templates --launch-template-names "$LT_NAME" \
             --query 'LaunchTemplates[0].LaunchTemplateId' --output text 2>/dev/null); then
  VER=$(aws ec2 create-launch-template-version --launch-template-id "$LT_ID" --launch-template-data "$LT_DATA" \
          --version-description "$AMI" --query LaunchTemplateVersion.VersionNumber --output text)
  log "launch template $LT_NAME ($LT_ID): new version $VER for $AMI"
else
  read -r LT_ID VER < <(aws ec2 create-launch-template --launch-template-name "$LT_NAME" --launch-template-data "$LT_DATA" \
            --version-description "$AMI" --tag-specifications "ResourceType=launch-template,Tags=[{Key=Project,Value=$PREFIX}]" \
            --query '[LaunchTemplate.LaunchTemplateId,LaunchTemplate.LatestVersionNumber]' --output text)
  log "created launch template $LT_ID version $VER"
fi
state_set P2_LT_ID "$LT_ID"
if aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" >/dev/null 2>&1; then
  aws eks update-nodegroup-version --cluster-name "$CLUSTER" --nodegroup-name "$NG" \
    --launch-template "id=$LT_ID,version=$VER" --force --query update.id --output text
  log "update-nodegroup-version $NG -> LT version $VER submitted"
else
  # shellcheck disable=SC2086
  aws eks create-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --node-role "$ROLE_ARN" \
    --subnets $SUBNETS --launch-template "id=$LT_ID,version=$VER" \
    --scaling-config minSize=1,maxSize=1,desiredSize=1 --labels nitrotpm=true,eksntpm-phase=2 \
    --taints key=nitrotpm,value=true,effect=NO_SCHEDULE --tags "Project=$PREFIX" \
    --query nodegroup.status --output text
  log "create-nodegroup $NG submitted (LT $LT_ID v$VER)"
fi
state_set P2_NODEGROUP "$NG"
