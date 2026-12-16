#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# IAM role/instance profile + security group + build host eksntpm-p2-builder (runs LOCALLY).
# Idempotent: existing role / profile / SG / running instance (by Name tag) are reused; inline policy is (re)put.
# PERMISSIONS_BOUNDARY=<policy arn> (set by lp/ via config.env): the role is created with that permissions boundary; an
# existing role without exactly that boundary stops the script (a boundary cannot be added by the lp ops policy).
source "$(dirname "$0")/../../infra/lib.sh"
ROLE="$PREFIX-p2-builder-role"; SG_NAME="$PREFIX-p2-builder-sg"; NAME="$PREFIX-p2-builder"
# subnet: P2_BUILDER_SUBNET from config.env, default the first of SUBNETS (needs NAT egress: dnf / AL2023 repositories, public.ecr.aws)
SUBNET=${P2_BUILDER_SUBNET:-${SUBNETS%% *}}; TYPE=${P2_BUILDER_TYPE:-c7i.2xlarge}
[ -n "$SUBNET" ] || die "set P2_BUILDER_SUBNET or SUBNETS in config.env"

# ---- IAM role + instance profile
TRUST='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
if aws iam get-role --role-name "$ROLE" >/dev/null 2>&1; then
  log "role $ROLE exists"
  if [ -n "${PERMISSIONS_BOUNDARY:-}" ]; then
    [ "$(aws iam get-role --role-name "$ROLE" --query Role.PermissionsBoundary.PermissionsBoundaryArn --output text)" = "$PERMISSIONS_BOUNDARY" ] \
      || die "role $ROLE exists without permissions boundary $PERMISSIONS_BOUNDARY; delete it (lp/90-cleanup.sh) and re-run"
  fi
else aws iam create-role --role-name "$ROLE" --tags "$(tags)" --assume-role-policy-document "$TRUST" \
       ${PERMISSIONS_BOUNDARY:+--permissions-boundary "$PERMISSIONS_BOUNDARY"} >/dev/null; log "created role $ROLE"; fi
retry_denied aws iam attach-role-policy --role-name "$ROLE" --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore   # (tag-based IAM authz: retried on AccessDenied)
# Volume / snapshot actions are scoped to Project=$PREFIX tags (request tag on create, resource tag afterwards).
# RegisterImage cannot be scoped by request tag on the snapshot resource reliably -> "*". CreateTags is allowed ONLY as
# tag-on-create (ec2:CreateAction in CreateVolume/CreateSnapshot/RegisterImage) and with Project=$PREFIX in the request,
# so the role cannot re-tag existing (foreign) resources into scope.
# CreateVolume from a snapshot: only the root snapshot of COPY_AMI_ID (EKS source volume) or snapshots tagged
# Project=$PREFIX, not any snapshot in the region.
# ECR (lp/): the demo images are built and pushed from the builder, so the role may push to the repo $PREFIX-demo ONLY
# (Sid EcrPushDemoRepo; lp/10-deploy.sh looks for this Sid to decide whether the inline policy is current). The same
# repo is read back (BatchGetImage, GetDownloadUrlForLayer): phase2/build/40-build-eks.sh takes crictl from the OCI artifact
# vendor-crictl-<version> in it (pushed by lp/10-deploy.sh step vendor), not from GitHub.
[ -n "${COPY_AMI_ID:-}" ] || die "COPY_AMI_ID not set (phase 1 infra/10-tpm-ami.sh)"
ROOTDEV=$(aws ec2 describe-images --image-ids "$COPY_AMI_ID" --query 'Images[0].RootDeviceName' --output text)
SRC_SNAP=$(aws ec2 describe-images --image-ids "$COPY_AMI_ID" \
  --query "Images[0].BlockDeviceMappings[?DeviceName=='$ROOTDEV'] | [0].Ebs.SnapshotId" --output text)
[[ "$SRC_SNAP" == snap-* ]] || die "no root snapshot found for $COPY_AMI_ID"
POLICY=$(sed -e "s|__P__|$PREFIX|g" -e "s|__R__|$REGION|g" -e "s|__A__|$ACCOUNT|g" -e "s|__S__|$SRC_SNAP|g" <<'JSON'
{"Version":"2012-10-17","Statement":[
 {"Sid":"Describe","Effect":"Allow","Action":["ec2:DescribeVolumes","ec2:DescribeSnapshots","ec2:DescribeImages"],"Resource":"*",
  "Condition":{"StringEquals":{"aws:RequestedRegion":"__R__"}}},
 {"Sid":"CreateVolumeTagged","Effect":"Allow","Action":"ec2:CreateVolume","Resource":"arn:aws:ec2:__R__:__A__:volume/*",
  "Condition":{"StringEquals":{"aws:RequestTag/Project":"__P__"}}},
 {"Sid":"CreateVolumeFromSourceSnapshot","Effect":"Allow","Action":"ec2:CreateVolume","Resource":"arn:aws:ec2:__R__::snapshot/__S__"},
 {"Sid":"CreateVolumeFromTaggedSnapshot","Effect":"Allow","Action":"ec2:CreateVolume","Resource":"arn:aws:ec2:__R__::snapshot/*",
  "Condition":{"StringEquals":{"aws:ResourceTag/Project":"__P__"}}},
 {"Sid":"VolumeOpsOnTagged","Effect":"Allow","Action":["ec2:AttachVolume","ec2:DetachVolume","ec2:DeleteVolume"],
  "Resource":"arn:aws:ec2:__R__:__A__:volume/*","Condition":{"StringEquals":{"aws:ResourceTag/Project":"__P__"}}},
 {"Sid":"AttachToTaggedInstance","Effect":"Allow","Action":["ec2:AttachVolume","ec2:DetachVolume"],
  "Resource":"arn:aws:ec2:__R__:__A__:instance/*","Condition":{"StringEquals":{"aws:ResourceTag/Project":"__P__"}}},
 {"Sid":"SnapshotFromTaggedVolume","Effect":"Allow","Action":"ec2:CreateSnapshot",
  "Resource":"arn:aws:ec2:__R__:__A__:volume/*","Condition":{"StringEquals":{"aws:ResourceTag/Project":"__P__"}}},
 {"Sid":"SnapshotTagged","Effect":"Allow","Action":"ec2:CreateSnapshot","Resource":"arn:aws:ec2:__R__::snapshot/*",
  "Condition":{"StringEquals":{"aws:RequestTag/Project":"__P__"}}},
 {"Sid":"RegisterImage","Effect":"Allow","Action":"ec2:RegisterImage","Resource":["arn:aws:ec2:__R__::image/*","arn:aws:ec2:__R__::snapshot/*"]},
 {"Sid":"EcrAuthToken","Effect":"Allow","Action":"ecr:GetAuthorizationToken","Resource":"*","Condition":{"StringEquals":{"aws:RequestedRegion":"__R__"}}},
 {"Sid":"EcrPushDemoRepo","Effect":"Allow","Action":["ecr:BatchCheckLayerAvailability","ecr:InitiateLayerUpload","ecr:UploadLayerPart","ecr:CompleteLayerUpload","ecr:PutImage","ecr:BatchGetImage","ecr:GetDownloadUrlForLayer"],
  "Resource":"arn:aws:ecr:__R__:__A__:repository/__P__-demo"},
 {"Sid":"TagOnCreateOnly","Effect":"Allow","Action":"ec2:CreateTags","Resource":["arn:aws:ec2:__R__:__A__:volume/*","arn:aws:ec2:__R__::snapshot/*","arn:aws:ec2:__R__::image/*"],
  "Condition":{"StringEquals":{"aws:RequestTag/Project":"__P__","ec2:CreateAction":["CreateVolume","CreateSnapshot","RegisterImage"]}}}]}
JSON
)
retry_denied aws iam put-role-policy --role-name "$ROLE" --policy-name "$PREFIX-p2-builder" --policy-document "$POLICY"
log "inline policy $PREFIX-p2-builder put on $ROLE"
if aws iam get-instance-profile --instance-profile-name "$ROLE" >/dev/null 2>&1; then log "instance profile $ROLE exists"
else
  aws iam create-instance-profile --instance-profile-name "$ROLE" --tags "$(tags)" >/dev/null
  retry_denied aws iam add-role-to-instance-profile --instance-profile-name "$ROLE" --role-name "$ROLE"
  log "created instance profile $ROLE"; sleep 15   # IAM propagation before run-instances
fi
state_set P2_BUILDER_ROLE "$ROLE"

# ---- security group: no inbound, default all-outbound
VPC=$(aws ec2 describe-subnets --subnet-ids "$SUBNET" --query 'Subnets[0].VpcId' --output text)
SG=$(aws ec2 describe-security-groups --filters Name=group-name,Values="$SG_NAME" Name=vpc-id,Values="$VPC" \
       --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = None ] || [ -z "$SG" ]; then
  SG=$(aws ec2 create-security-group --group-name "$SG_NAME" --vpc-id "$VPC" \
         --description "$PREFIX phase2 build host: no inbound, all outbound" \
         --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=$SG_NAME},{Key=Project,Value=$PREFIX}]" \
         --query GroupId --output text)
  log "created SG $SG"
else log "SG $SG exists"; fi
state_set P2_BUILDER_SG "$SG"

# ---- instance
ID=$(aws ec2 describe-instances --filters Name=tag:Name,Values="$NAME" Name=instance-state-name,Values=pending,running,stopping,stopped \
       --query 'Reservations[0].Instances[0].InstanceId' --output text)
if [ "$ID" = None ] || [ -z "$ID" ]; then
  AMI=$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
          --query Parameter.Value --output text)
  log "AL2023 AMI $AMI"
  ID=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$TYPE" --subnet-id "$SUBNET" --security-group-ids "$SG" \
         --iam-instance-profile Name="$ROLE" \
         --metadata-options HttpTokens=required,HttpEndpoint=enabled,HttpPutResponseHopLimit=1 \
         --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=60,VolumeType=gp3,DeleteOnTermination=true}' \
         --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME},{Key=Project,Value=$PREFIX}]" \
                              "ResourceType=volume,Tags=[{Key=Name,Value=$NAME},{Key=Project,Value=$PREFIX}]" \
                              "ResourceType=network-interface,Tags=[{Key=Name,Value=$NAME},{Key=Project,Value=$PREFIX}]" \
         --query 'Instances[0].InstanceId' --output text)
  log "launched $ID ($TYPE, $AMI)"
else
  log "instance $ID exists"
  st=$(aws ec2 describe-instances --instance-ids "$ID" --query 'Reservations[0].Instances[0].State.Name' --output text)
  [ "$st" = stopped ] && { aws ec2 start-instances --instance-ids "$ID" >/dev/null; log "started $ID"; }
fi
state_set P2_BUILDER_ID "$ID"
aws ec2 wait instance-running --instance-ids "$ID"
p=$(wait_ssm_online "$ID") || die "SSM not Online for $ID (last status '${p:-none}')"
log "SSM Online: $ID"
echo "P2_BUILDER_ID=$ID P2_BUILDER_SG=$SG P2_BUILDER_ROLE=$ROLE"
