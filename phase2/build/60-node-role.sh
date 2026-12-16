#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Runs LOCALLY: node role for the phase-2 PROD node group, eksntpm-p2-node-role (the key-broker runs on the host and uses
# the node instance role). Idempotent: role / access entry reused, managed policies attached, inline policy (re)put.
# - trust: ec2.amazonaws.com; managed: AmazonEKSWorkerNodePolicy, AmazonEKS_CNI_Policy, AmazonEC2ContainerRegistryReadOnly
#   (AmazonSSMManagedInstanceCore is NOT attached by this script: the prod image has no SSM agent. Environments with automatic SSM
#   onboarding, e.g. an account Lambda, may attach it anyway; that is harmless for the prod image, and lp/90-cleanup.sh detaches it)
# - inline eksntpm-p2-node: kms:Decrypt on the p2 release key only (P2_RELEASE_KEY_ARN; before the key exists: none),
#   secretsmanager:GetSecretValue on eksntpm/p2-*, ECR read of the cosign .sig artifacts in eksntpm-* repos
# - EKS access entry type EC2_LINUX (so the nodes can join)
# PERMISSIONS_BOUNDARY=<policy arn> (set by lp/ via config.env): the role is created with that permissions boundary; an
# existing role without exactly that boundary stops the script.
source "$(dirname "$0")/../../infra/lib.sh"
ROLE="$PREFIX-p2-node-role"
TRUST='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
if ARN=$(aws iam get-role --role-name "$ROLE" --query Role.Arn --output text 2>/dev/null); then
  log "role $ROLE exists"
  if [ -n "${PERMISSIONS_BOUNDARY:-}" ]; then
    [ "$(aws iam get-role --role-name "$ROLE" --query Role.PermissionsBoundary.PermissionsBoundaryArn --output text)" = "$PERMISSIONS_BOUNDARY" ] \
      || die "role $ROLE exists without permissions boundary $PERMISSIONS_BOUNDARY; delete it (lp/90-cleanup.sh) and re-run"
  fi
else
  ARN=$(aws iam create-role --role-name "$ROLE" --tags "$(tags)" --assume-role-policy-document "$TRUST" \
          ${PERMISSIONS_BOUNDARY:+--permissions-boundary "$PERMISSIONS_BOUNDARY"} \
          --description "$PREFIX phase 2 prod attestable node role (host key-broker)" --query Role.Arn --output text)
  log "created role $ARN"; sleep 15
fi
for p in AmazonEKSWorkerNodePolicy AmazonEKS_CNI_Policy AmazonEC2ContainerRegistryReadOnly; do
  retry_denied aws iam attach-role-policy --role-name "$ROLE" --policy-arn "arn:aws:iam::aws:policy/$p"   # (tag-based IAM authz: retried on AccessDenied)
done
if [ "${ENABLE_SSM:-false}" = true ]; then   # lp.env ENABLE_SSM=true: the lab image runs amazon-ssm-agent (session = node root)
  retry_denied aws iam attach-role-policy --role-name "$ROLE" --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
  log "ENABLE_SSM=true: AmazonSSMManagedInstanceCore attached to $ROLE"
fi
if [ -n "${P2_RELEASE_KEY_ARN:-}" ]; then
  KMS='{"Sid":"DecryptP2ReleaseKeyOnly","Effect":"Allow","Action":"kms:Decrypt","Resource":"'"$P2_RELEASE_KEY_ARN"'"},'
else KMS=''; log "P2_RELEASE_KEY_ARN not set yet: no kms:Decrypt statement (re-run after the key exists)"; fi
POLICY=$(sed -e "s|__KMS__|$KMS|" -e "s|__P__|$PREFIX|g" -e "s|__R__|$REGION|g" -e "s|__A__|$ACCOUNT|g" <<'JSON'
{"Version":"2012-10-17","Statement":[ __KMS__
 {"Sid":"P2Secrets","Effect":"Allow","Action":"secretsmanager:GetSecretValue","Resource":"arn:aws:secretsmanager:__R__:__A__:secret:__P__/p2-*"},
 {"Sid":"EcrToken","Effect":"Allow","Action":"ecr:GetAuthorizationToken","Resource":"*"},
 {"Sid":"EcrReadSignatures","Effect":"Allow","Action":["ecr:BatchGetImage","ecr:GetDownloadUrlForLayer"],"Resource":"arn:aws:ecr:__R__:__A__:repository/__P__-*"}]}
JSON
)
echo "$POLICY" | jq -e . >/dev/null || die "inline policy is not valid JSON"
retry_denied aws iam put-role-policy --role-name "$ROLE" --policy-name "$PREFIX-p2-node" --policy-document "$POLICY"
log "inline policy $PREFIX-p2-node put on $ROLE"
state_set P2_NODE_ROLE_ARN "$ARN"
if aws eks list-access-entries --cluster-name "$CLUSTER" --query accessEntries --output text | tr '\t' '\n' | grep -qx "$ARN"; then
  log "access entry for $ARN present"
else
  aws eks create-access-entry --cluster-name "$CLUSTER" --principal-arn "$ARN" --type EC2_LINUX --tags "Project=$PREFIX" \
    --query accessEntry.type --output text
  log "created EC2_LINUX access entry for $ARN"
fi
echo "P2_NODE_ROLE_ARN=$ARN"
aws iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[].PolicyName' --output text
aws iam get-role-policy --role-name "$ROLE" --policy-name "$PREFIX-p2-node" --query PolicyDocument --output json | jq -c .
