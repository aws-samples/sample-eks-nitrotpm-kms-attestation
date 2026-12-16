#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Runs LOCALLY: push upload-raw.sh to the builder via SSM and start it in the background on the example raw image.
#   bash 30-upload-example.sh [raw-image-on-builder] [ami-name-prefix]   (default prefix $PREFIX-p2-example)
# Log on the builder: /root/p2/upload-<name-prefix>.log
# Poll with:  echo 'cat /root/p2/upload-<name-prefix>.log' > /tmp/p.sh && sh phase2/build/ssm-run.sh $P2_BUILDER_ID /tmp/p.sh 2
# Then record:  state_set P2_EXAMPLE_AMI ami-... ; state_set P2_EXAMPLE_SNAP snap-...
source "$(dirname "$0")/../../infra/lib.sh"
SS=${SS:-$ROOT/phase2/build/ssm-run.sh}   # override with SS=<other helper> (same args)
RAW=${1:-/root/p2/image/al2023-attestable-image-example.x86_64-1.0.0.raw}; PFX=${2:-$PREFIX-p2-example}
B=$(base64 < "$(dirname "$0")/upload-raw.sh" | tr -d '\n'); T=$(mktemp)
cat > "$T" <<EOS
mkdir -p /root/p2; echo $B | base64 -d > /root/p2/upload-raw.sh
PREFIX=$PREFIX nohup bash /root/p2/upload-raw.sh $RAW $PFX > /root/p2/upload-$PFX.log 2>&1 &
echo "started; log /root/p2/upload-$PFX.log"
EOS
sh "$SS" "$P2_BUILDER_ID" "$T" 2; rm -f "$T"
