#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Runs LOCALLY: EKS source volume for 40-build-eks.sh - a gp3 volume made from the root snapshot of COPY_AMI_ID (the
# account's copy of the official EKS AL2023 AMI, phase 1 infra/10-tpm-ami.sh), in the builder's AZ, tagged
# Project=$PREFIX Name=$PREFIX-p2-eks-src, attached to the builder (P2_BUILDER_ID) as /dev/sdm. 40-build-eks.sh mounts
# it read-only at /mnt/eks on the builder and copies the files listed in phase2/kiwi/eks-files.list from it.
#   bash phase2/build/35-source-volume.sh            create + attach (idempotent: reuses the state volume P2_EKS_SRC_VOL,
#                                                   or one found by tag, if it exists; attaches it if not attached)
#   bash phase2/build/35-source-volume.sh --check    read-only: report the current state, change nothing
# Writes P2_EKS_SRC_VOL. infra/99-cleanup.sh detaches and deletes it.
source "$(dirname "$0")/../../infra/lib.sh"
CHECK=0; [ "${1:-}" = --check ] && CHECK=1
NAME="$PREFIX-p2-eks-src"; DEV=/dev/sdm
[ -n "${P2_BUILDER_ID:-}" ] || die "P2_BUILDER_ID not set (run phase2/build/10-builder.sh first)"
[ -n "${COPY_AMI_ID:-}" ] || die "COPY_AMI_ID not set (phase 1 infra/10-tpm-ami.sh)"
read -r AZ IST < <(aws ec2 describe-instances --instance-ids "$P2_BUILDER_ID" \
  --query 'Reservations[0].Instances[0].[Placement.AvailabilityZone,State.Name]' --output text)
ROOTDEV=$(aws ec2 describe-images --image-ids "$COPY_AMI_ID" --query 'Images[0].RootDeviceName' --output text)
SNAP=$(aws ec2 describe-images --image-ids "$COPY_AMI_ID" \
  --query "Images[0].BlockDeviceMappings[?DeviceName=='$ROOTDEV'] | [0].Ebs.SnapshotId" --output text)
[[ "$SNAP" == snap-* ]] || die "no root snapshot found for $COPY_AMI_ID"
log "builder $P2_BUILDER_ID ($IST, $AZ); source AMI $COPY_AMI_ID root snapshot $SNAP"

# volume info: id state az snapshot project-tag name-tag attached-instance attachment-state
vinfo() { aws ec2 describe-volumes --volume-ids "$1" --output text 2>/dev/null \
  --query 'Volumes[0].[VolumeId,State,AvailabilityZone,SnapshotId,Tags[?Key==`Project`]|[0].Value,Tags[?Key==`Name`]|[0].Value,Attachments[0].InstanceId,Attachments[0].State]'; }
VOL=""
if [ -n "${P2_EKS_SRC_VOL:-}" ] && vinfo "$P2_EKS_SRC_VOL" >/dev/null; then VOL=$P2_EKS_SRC_VOL
else
  VOL=$(aws ec2 describe-volumes --filters "Name=tag:Name,Values=$NAME" "Name=tag:Project,Values=$PREFIX" \
          "Name=availability-zone,Values=$AZ" --query 'Volumes[0].VolumeId' --output text)
  [ "$VOL" = None ] && VOL=""
fi
if [ -n "$VOL" ]; then
  read -r _ VST VAZ VSNAP VPROJ VNAME VATT VATTST < <(vinfo "$VOL")
  log "volume $VOL: state=$VST az=$VAZ snapshot=$VSNAP Project=$VPROJ Name=$VNAME attached-to=$VATT ($VATTST)"
  [ "$VPROJ" = "$PREFIX" ] && [ "$VNAME" = "$NAME" ] || die "volume $VOL is not ours (Project=$VPROJ Name=$VNAME)"
  [ "$VSNAP" = "$SNAP" ] || log "WARNING: $VOL was made from $VSNAP, not from $COPY_AMI_ID's root snapshot $SNAP"
  [ "$VAZ" = "$AZ" ] || die "volume $VOL is in $VAZ, builder in $AZ (delete it and re-run)"
else log "no source volume ($NAME) found"; fi
if [ "$CHECK" = 1 ]; then
  if [ -n "$VOL" ] && [ "$VATT" = "$P2_BUILDER_ID" ] && [ "$VATTST" = attached ]; then echo "CHECK OK: $VOL attached to $P2_BUILDER_ID"
  elif [ -n "$VOL" ]; then echo "CHECK: $VOL exists but is not attached to $P2_BUILDER_ID (run without --check to attach)"
  else echo "CHECK: no source volume (run without --check to create + attach)"; fi
  exit 0
fi
if [ -z "$VOL" ]; then
  VOL=$(aws ec2 create-volume --snapshot-id "$SNAP" --availability-zone "$AZ" --volume-type gp3 \
          --tag-specifications "ResourceType=volume,Tags=[{Key=Project,Value=$PREFIX},{Key=Name,Value=$NAME}]" \
          --query VolumeId --output text)
  log "created $VOL from $SNAP in $AZ"
  aws ec2 wait volume-available --volume-ids "$VOL"; VATT=None
fi
state_set P2_EKS_SRC_VOL "$VOL"
if [ "$VATT" = "$P2_BUILDER_ID" ]; then log "$VOL already attached to $P2_BUILDER_ID"
elif [ -n "$VATT" ] && [ "$VATT" != None ]; then die "$VOL is attached to another instance $VATT"
else
  aws ec2 attach-volume --volume-id "$VOL" --instance-id "$P2_BUILDER_ID" --device "$DEV" --query State --output text
  aws ec2 wait volume-in-use --volume-ids "$VOL"; log "attached $VOL to $P2_BUILDER_ID as $DEV"
fi
echo "P2_EKS_SRC_VOL=$VOL"
