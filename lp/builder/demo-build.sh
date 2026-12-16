#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2154  # rc is set inside the EXIT trap
# lp/builder/demo-build.sh - runs ON THE BUILD HOST (started by lp/10-deploy.sh step demo-images through SSM, in the
# background). The ops machine has no internet and no docker, so the demo images are built and pushed from here.
#   env: PREFIX REGION ACCOUNT VARIANTS ("wallet web unsigned": only the variants whose tag is missing in ECR)
#   files: /root/lp/demo/Dockerfile (shipped by the deploy script, = demo/Dockerfile of the package)
# Result: /root/lp/demo.done holds the exit code; log /root/lp/demo.log. The ops machine reads the digests from ECR.
# Needs: dnf (docker), the builder role's ECR push permission on <PREFIX>-demo (inline policy Sid EcrPushDemoRepo).
set -euo pipefail
W=/root/lp; DONE=$W/demo.done
trap 'rc=$?; echo "$rc" > "$DONE"' EXIT
export AWS_DEFAULT_REGION="$REGION"
REG="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"
command -v docker >/dev/null 2>&1 || dnf install -y docker
systemctl enable --now docker
aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$REG"
for v in $VARIANTS; do
  echo "== build+push $REG/$PREFIX-demo:$v"
  # classic builder: one plain image manifest (no attestation / index), same as the phase-1 flow
  DOCKER_BUILDKIT=0 docker build --build-arg "VARIANT=$v" --build-arg "PREFIX=$PREFIX" -t "$REG/$PREFIX-demo:$v" "$W/demo"
  docker push "$REG/$PREFIX-demo:$v"
done
echo "demo images done"
