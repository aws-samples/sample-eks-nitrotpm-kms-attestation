#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Re-register the official EKS AL2023 AMI with NitroTPM enabled (TpmSupport can only be set at register-image time).
# Idempotent: skips if TPM_AMI_ID (state) or an AMI with the target name already exists.
source "$(dirname "$0")/lib.sh"

# aws ec2 wait image-available gives up after 10 min; copies can take longer. Poll up to 60 min.
wait_ami() {
  local id=$1 st i
  for i in $(seq 1 120); do
    st=$(aws ec2 describe-images --image-ids "$id" --query 'Images[0].State' --output text)
    case "$st" in
      available) log "$id available"; return 0 ;;
      failed|invalid|error|deregistered) die "$id state $st" ;;
    esac
    log "$id state $st, waiting ($i/120)"; sleep 30
  done
  die "$id not available after 60 min"
}
ami_by_name() { aws ec2 describe-images --owners self --filters "Name=name,Values=$1" --query 'Images[0].ImageId' --output text; }
ami_state() { aws ec2 describe-images --image-ids "$1" --query 'Images[0].State' --output text 2>/dev/null || echo missing; }

if [ -n "${TPM_AMI_ID:-}" ] && [ "$(ami_state "$TPM_AMI_ID")" = available ]; then
  log "TPM_AMI_ID=$TPM_AMI_ID already exists, skipping"
  aws ec2 describe-images --image-ids "$TPM_AMI_ID" --query 'Images[0].[ImageId,BootMode,TpmSupport]' --output text
  exit 0
fi

SRC=$(aws ssm get-parameter --name /aws/service/eks/optimized-ami/$K8S_VERSION/amazon-linux-2023/x86_64/standard/recommended/image_id --query Parameter.Value --output text)
SRC_NAME=$(aws ec2 describe-images --image-ids "$SRC" --query 'Images[0].Name' --output text)
log "source EKS AMI $SRC ($SRC_NAME)"

# 1. private copy (gives us a snapshot we own); tag both image and snapshot so cleanup can find them
COPY=$(ami_by_name "$PREFIX-copy-$SRC_NAME")
if [ "$COPY" = None ] || [ -z "$COPY" ]; then
  COPY=$(aws ec2 copy-image --source-image-id "$SRC" --source-region "$REGION" --name "$PREFIX-copy-$SRC_NAME" \
          --tag-specifications "ResourceType=image,Tags=[{Key=Project,Value=$PREFIX}]" \
                               "ResourceType=snapshot,Tags=[{Key=Project,Value=$PREFIX}]" \
          --query ImageId --output text)
  log "copy-image started: $COPY"
else
  log "copy $COPY already exists"
fi
wait_ami "$COPY"; state_set COPY_AMI_ID "$COPY"
SNAP=$(aws ec2 describe-images --image-ids "$COPY" --query 'Images[0].BlockDeviceMappings[0].Ebs.SnapshotId' --output text)
log "copy snapshot $SNAP"

# 2. register a new AMI from that snapshot with UEFI + TPM 2.0
AMI=$(ami_by_name "$PREFIX-tpm-$SRC_NAME")
if [ "$AMI" = None ] || [ -z "$AMI" ]; then
  AMI=$(aws ec2 register-image --name "$PREFIX-tpm-$SRC_NAME" --architecture x86_64 --root-device-name /dev/xvda \
         --block-device-mappings "DeviceName=/dev/xvda,Ebs={SnapshotId=$SNAP,VolumeSize=20,VolumeType=gp3,DeleteOnTermination=true}" \
         --virtualization-type hvm --ena-support --boot-mode uefi --tpm-support v2.0 --imds-support v2.0 --query ImageId --output text)
  log "registered $AMI"
else
  log "TPM AMI $AMI already exists"
fi
aws ec2 create-tags --resources "$AMI" --tags "$(tags)"
wait_ami "$AMI"; state_set TPM_AMI_ID "$AMI"
aws ec2 describe-images --image-ids "$AMI" --query 'Images[0].[ImageId,BootMode,TpmSupport]' --output text
