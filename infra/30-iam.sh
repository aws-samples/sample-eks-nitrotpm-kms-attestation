#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# key-broker IAM role (EKS Pod Identity) + inline policy + pod identity association.
# Idempotent: existing role / association are reused; trust policy and inline policy are (re)put every run.
source "$(dirname "$0")/lib.sh"
ROLE="$PREFIX-broker-role"; NS=key-broker; SA=key-broker
CLUSTER_ARN=$(aws eks describe-cluster --name "$CLUSTER" --query cluster.arn --output text)
[[ "$CLUSTER_ARN" == arn:aws:eks:* ]] || die "could not read the ARN of cluster $CLUSTER"
# Trust: only EKS Pod Identity, and only for this cluster + namespace/service account (session tags that Pod Identity
# sets on AssumeRole; https://docs.aws.amazon.com/eks/latest/userguide/pod-id-role.html). An association of this role
# to another cluster / namespace / SA (or with session tags disabled) can then not assume it.
TRUST=$(jq -nc --arg c "$CLUSTER_ARN" --arg ns "$NS" --arg sa "$SA" '{Version:"2012-10-17",Statement:[{
  Sid:"AllowEksPodIdentityForKeyBrokerOnly",Effect:"Allow",Principal:{Service:"pods.eks.amazonaws.com"},
  Action:["sts:AssumeRole","sts:TagSession"],
  Condition:{StringEquals:{"aws:RequestTag/eks-cluster-arn":$c,"aws:RequestTag/kubernetes-namespace":$ns,
                           "aws:RequestTag/kubernetes-service-account":$sa}}}]}')
# kms:Decrypt: exactly the release key once it exists (infra/50-kms.sh release); before that, any Project-tagged key
if [ -n "${RELEASE_KEY_ARN:-}" ]; then
  KMS_DECRYPT='{"Effect":"Allow","Action":"kms:Decrypt","Resource":"'"$RELEASE_KEY_ARN"'"}'
else
  KMS_DECRYPT='{"Effect":"Allow","Action":"kms:Decrypt","Resource":"*","Condition":{"StringEquals":{"aws:ResourceTag/Project":"'"$PREFIX"'"}}}'
fi
POLICY=$(sed -e "s|__KMS_DECRYPT__|$KMS_DECRYPT|g" -e "s|__PREFIX__|$PREFIX|g" -e "s|__REGION__|$REGION|g" -e "s|__ACCOUNT__|$ACCOUNT|g" <<'JSON'
{"Version":"2012-10-17","Statement":[
 __KMS_DECRYPT__,
 {"Effect":"Allow","Action":"secretsmanager:GetSecretValue","Resource":"arn:aws:secretsmanager:__REGION__:__ACCOUNT__:secret:__PREFIX__/*"},
 {"Effect":"Allow","Action":["ecr:GetAuthorizationToken"],"Resource":"*"},
 {"Effect":"Allow","Action":["ecr:BatchGetImage","ecr:GetDownloadUrlForLayer"],"Resource":"arn:aws:ecr:__REGION__:__ACCOUNT__:repository/__PREFIX__-*"}]}
JSON
)
if BROKER_ROLE_ARN=$(aws iam get-role --role-name "$ROLE" --query Role.Arn --output text 2>/dev/null); then
  log "role $ROLE exists"
  aws iam update-assume-role-policy --role-name "$ROLE" --policy-document "$TRUST"
  log "trust policy (re)put on $ROLE (cluster $CLUSTER_ARN, $NS/$SA only)"
else
  BROKER_ROLE_ARN=$(aws iam create-role --role-name "$ROLE" --tags "$(tags)" \
    --assume-role-policy-document "$TRUST" --query Role.Arn --output text)
  log "created role $BROKER_ROLE_ARN"; sleep 10   # IAM propagation before EKS validates the role
fi
aws iam put-role-policy --role-name "$ROLE" --policy-name "$PREFIX-broker" --policy-document "$POLICY"
log "inline policy $PREFIX-broker put on $ROLE"
state_set BROKER_ROLE_ARN "$BROKER_ROLE_ARN"

ASSOC=$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER" --namespace "$NS" --service-account "$SA" \
          --query 'associations[0].associationId' --output text)
if [ "$ASSOC" != "None" ] && [ -n "$ASSOC" ]; then
  cur=$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER" --association-id "$ASSOC" \
          --query association.roleArn --output text)
  [ "$cur" = "$BROKER_ROLE_ARN" ] || die "association $ASSOC for $NS/$SA uses $cur, not $BROKER_ROLE_ARN (not changing it)"
  log "pod identity association $ASSOC exists"
else
  ASSOC=$(aws eks create-pod-identity-association --cluster-name "$CLUSTER" --namespace "$NS" --service-account "$SA" \
            --role-arn "$BROKER_ROLE_ARN" --tags "Project=$PREFIX" --query association.associationId --output text)
  log "created pod identity association $ASSOC ($NS/$SA -> $BROKER_ROLE_ARN)"
fi
state_set BROKER_POD_IDENTITY_ASSOC "$ASSOC"
echo "BROKER_ROLE_ARN=$BROKER_ROLE_ARN"
echo "POD_IDENTITY_ASSOCIATION=$ASSOC namespace=$NS serviceAccount=$SA"
echo "TRUST_CONDITION=$(aws iam get-role --role-name "$ROLE" --query Role.AssumeRolePolicyDocument --output json | jq -c '.Statement[0].Condition')"
