#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # variables used by sourced files, remote scripts or kept for readability; unused loop counters
# Runs LOCALLY: launch template + managed node group for the phase-2 PRODUCTION image (no SSM agent in the image, node
# role eksntpm-p2-node-role without SSM). Separate from the LAB node group eksntpm-p2-tpm (kept for troubleshooting).
#   bash phase2/build/55-nodegroup-prod.sh <prod-ami-id>
# - LT eksntpm-p2-prod-lt: new version per AMI (ImageId, m8a.large, IMDSv2 required, hop limit 1, /dev/xvdb 40 GiB gp3
#   encrypted data disk, no userdata: NodeConfig, labels and taint are baked into the image).
# - node group NODEGROUP_NAME (lp.env, default <PREFIX>-p2-prod): created if absent; if it exists, missing labels are added
#   (update-nodegroup-config, waited for) and it is rolled to the new LT version only when it runs another one. MNG labels
#   nitrotpm=true,eksntpm-phase=2,eksntpm-variant=prod + NODEGROUP_LABELS (lp.env, e.g. the VPC CNI custom-networking label
#   k8s.amazonaws.com/eniConfig=<name>) + taint nitrotpm=true:NoSchedule, 1/1/1.
# Does not wait; poll with: aws eks describe-nodegroup ... / kubectl get node -l eksntpm-variant=prod
source "$(dirname "$0")/../../infra/lib.sh"
AMI=${1:?usage: 55-nodegroup-prod.sh <ami-id>}
LT_NAME="$PREFIX-p2-prod-lt"; NG="${NODEGROUP_NAME:-$PREFIX-p2-prod}"
# wanted labels as a JSON object: lp's own three + NODEGROUP_LABELS ("k=v k2=v2", validated by lp/lib-lp.sh)
LABELS=$(printf '%s\n' nitrotpm=true eksntpm-phase=2 eksntpm-variant=prod ${NODEGROUP_LABELS:-} | jq -Rn '[inputs | select(length > 0) | capture("^(?<k>[^=]+)=(?<v>.*)$")] | map({(.k): .v}) | add')
ROLE_ARN=$(aws iam get-role --role-name "$PREFIX-p2-node-role" --query Role.Arn --output text)
# the node security group is the cluster security group (what a managed node group gets by default); naming it in the
# launch template makes it explicit, so that the ops policy can allow exactly this one group (eks:CreateNodegroup checks
# RunInstances with the launch template as the caller)
CSG=$(aws eks describe-cluster --name "$CLUSTER" --query cluster.resourcesVpcConfig.clusterSecurityGroupId --output text)
LT_DATA=$(jq -nc --arg ami "$AMI" --arg it "$INSTANCE_TYPE" --arg p "$PREFIX" --arg sg "$CSG" '{
  ImageId:$ami, InstanceType:$it, SecurityGroupIds:[$sg],
  MetadataOptions:{HttpTokens:"required",HttpPutResponseHopLimit:1,HttpEndpoint:"enabled"},
  BlockDeviceMappings:[{DeviceName:"/dev/xvdb",Ebs:{VolumeSize:40,VolumeType:"gp3",Encrypted:true,DeleteOnTermination:true}}],
  TagSpecifications:[{ResourceType:"instance",Tags:[{Key:"Project",Value:$p},{Key:"Name",Value:($p+"-p2-prod-node")}]},
                     {ResourceType:"volume",Tags:[{Key:"Project",Value:$p}]},
                     {ResourceType:"network-interface",Tags:[{Key:"Project",Value:$p}]}]}')
if LT_ID=$(aws ec2 describe-launch-templates --launch-template-names "$LT_NAME" \
             --query 'LaunchTemplates[0].LaunchTemplateId' --output text 2>/dev/null); then
  # idempotent: no new version when the latest one already has exactly this content (every wanted field equal, arrays order-insensitive)
  CUR=$(aws ec2 describe-launch-template-versions --launch-template-id "$LT_ID" --versions '$Latest' \
          --query 'LaunchTemplateVersions[0].[VersionNumber,LaunchTemplateData]' --output json)
  if jq -e --argjson want "$LT_DATA" 'def sub($w; $h):
          if ($w|type) == "object" then ($h|type) == "object" and ($w | to_entries | all(sub(.value; $h[.key])))
          elif ($w|type) == "array" then ($h|type) == "array" and ($w|length) == ($h|length) and ($w | all(. as $x | any($h[]; sub($x; .))))
          else $w == $h end;
        sub($want; .[1])' <<< "$CUR" >/dev/null; then
    VER=$(jq -r '.[0]' <<< "$CUR")
    log "launch template $LT_NAME ($LT_ID): latest version $VER already has this content (AMI $AMI); no new version"
  else
    VER=$(aws ec2 create-launch-template-version --launch-template-id "$LT_ID" --launch-template-data "$LT_DATA" \
            --version-description "$AMI" --query LaunchTemplateVersion.VersionNumber --output text)
    log "launch template $LT_NAME ($LT_ID): new version $VER for $AMI"
  fi
else
  read -r LT_ID VER < <(aws ec2 create-launch-template --launch-template-name "$LT_NAME" --launch-template-data "$LT_DATA" \
            --version-description "$AMI" --tag-specifications "ResourceType=launch-template,Tags=[{Key=Project,Value=$PREFIX}]" \
            --query '[LaunchTemplate.LaunchTemplateId,LaunchTemplate.LatestVersionNumber]' --output text)
  log "created launch template $LT_ID version $VER"
fi
state_set P2_PROD_LT_ID "$LT_ID"
if CURNG=$(aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --output json 2>/dev/null); then
  MISSING=$(jq -c --argjson want "$LABELS" '(.nodegroup.labels // {}) as $h | $want | with_entries(select($h[.key] != .value))' <<< "$CURNG")
  if [ "$MISSING" != "{}" ]; then
    UID_L=$(aws eks update-nodegroup-config --cluster-name "$CLUSTER" --nodegroup-name "$NG" \
              --labels "$(jq -nc --argjson a "$MISSING" '{addOrUpdateLabels:$a}')" --query update.id --output text)
    log "update-nodegroup-config $NG: add/update labels $MISSING (update $UID_L)"
    for i in $(seq 1 40); do
      st=$(aws eks describe-update --name "$CLUSTER" --nodegroup-name "$NG" --update-id "$UID_L" --query update.status --output text)
      [ "$st" = InProgress ] || break; sleep 15
    done
    [ "$st" = Successful ] || die "label update $UID_L of $NG is $st"
  fi
  CUR_LT=$(jq -r '"\(.nodegroup.launchTemplate.id // "")/\(.nodegroup.launchTemplate.version // "")"' <<< "$CURNG")
  if [ "$CUR_LT" = "$LT_ID/$VER" ]; then
    log "node group $NG already runs launch template $LT_ID version $VER; no roll"
  else
    aws eks update-nodegroup-version --cluster-name "$CLUSTER" --nodegroup-name "$NG" \
      --launch-template "id=$LT_ID,version=$VER" --force --query update.id --output text
    log "update-nodegroup-version $NG -> LT version $VER submitted (was $CUR_LT)"
  fi
else
  # shellcheck disable=SC2086
  aws eks create-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NG" --node-role "$ROLE_ARN" \
    --subnets $SUBNETS --launch-template "id=$LT_ID,version=$VER" \
    --scaling-config minSize=1,maxSize=1,desiredSize=1 --labels "$LABELS" \
    --taints key=nitrotpm,value=true,effect=NO_SCHEDULE --tags "Project=$PREFIX" \
    --query nodegroup.status --output text
  log "create-nodegroup $NG submitted (LT $LT_ID v$VER, role $ROLE_ARN)"
fi
state_set P2_PROD_NODEGROUP "$NG"
