#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Runs LOCALLY: phase-2 release key alias/eksntpm-p2-release from infra/policies/p2-release-key-policy.json.tpl.
#   bash phase2/build/70-release-key.sh            create the key (or put-key-policy if it exists)
#   VPC_BIND=vpc-... bash phase2/build/70-release-key.sh   + optional aws:Ec2InstanceSourceVpc binding (Allow + Deny)
# PCR lists = the PROD build's offline reference (P2_PROD_PCR4 / P2_PROD_PCR12 from pcr_measurements.json) + EXTRA_PCR4/12.
# PCR13: nitro-tpm-pcr-compute does not output PCR13; P2_PROD_PCR13 = the live value from the prod node's console
# evidence, used ONLY when it is all-zero (known constant: nothing extends PCR13 in this image, no ESP extras); required.
# Root keeps kms:* (no BypassPolicyLockoutSafetyCheck). Writes P2_RELEASE_KEY_ARN; rendered policy .state/p2-release-key-policy.json
source "$(dirname "$0")/../../infra/lib.sh"
[ -n "${P2_PROD_PCR4:-}" ] && [ -n "${P2_PROD_PCR12:-}" ] && [ -n "${P2_PROD_PCR13:-}" ] && [ -n "${P2_NODE_ROLE_ARN:-}" ] \
  || die "P2_PROD_PCR4/12/13, P2_NODE_ROLE_ARN needed"
[[ "$P2_PROD_PCR13" =~ ^0{96}$ ]] || die "P2_PROD_PCR13 must be the all-zero sha384 value (known constant); otherwise drop PCR13"
ALIAS="alias/$PREFIX-p2-release"; POL="$STATE/p2-release-key-policy.json"
OP=$(aws sts get-caller-identity --query Arn --output text)
[[ "$OP" =~ ^arn:aws:sts::([0-9]+):assumed-role/([^/]+)/.+$ ]] && OP="arn:aws:iam::${BASH_REMATCH[1]}:role/${BASH_REMATCH[2]}"
p4=$(printf '%s\n' "$P2_PROD_PCR4" ${EXTRA_PCR4:-} | jq -R . | jq -cs .)
p12=$(printf '%s\n' "$P2_PROD_PCR12" ${EXTRA_PCR12:-} | jq -R . | jq -cs .)
p13=$(printf '%s\n' "$P2_PROD_PCR13" | jq -R . | jq -cs .)
sed -e "s|__ACCOUNT__|$ACCOUNT|g" -e "s|__OPERATOR_ARN__|$OP|g" -e "s|__NODE_ROLE_ARN__|$P2_NODE_ROLE_ARN|g" \
    -e "s|__PCR4_LIST__|$p4|g" -e "s|__PCR12_LIST__|$p12|g" -e "s|__PCR13_LIST__|$p13|g" "$ROOT/infra/policies/p2-release-key-policy.json.tpl" > "$POL"
if [ -n "${VPC_BIND:-}" ]; then
  jq --arg v "$VPC_BIND" '.Statement |= (map(if .Sid == "AllowAttestedDecryptByP2Node"
        then .Condition.StringEquals = {"aws:Ec2InstanceSourceVpc": $v} else . end)
      + [{"Sid":"DenyDecryptOutsideVpc","Effect":"Deny","Principal":"*","Action":"kms:Decrypt","Resource":"*",
          "Condition":{"StringNotEquals":{"aws:Ec2InstanceSourceVpc": $v}}}])' "$POL" > "$POL.tmp" && mv "$POL.tmp" "$POL"
fi
jq -e . "$POL" >/dev/null || die "rendered policy is not valid JSON"
if KID=$(aws kms describe-key --key-id "$ALIAS" --query KeyMetadata.KeyId --output text 2>/dev/null); then
  retry_denied aws kms put-key-policy --key-id "$KID" --policy-name default --policy "file://$POL"
  log "put-key-policy on $ALIAS ($KID)"
else
  KID=$(aws kms create-key --key-spec SYMMETRIC_DEFAULT --key-usage ENCRYPT_DECRYPT \
          --description "$PREFIX phase-2 attested release key (NitroTPM PCR4+PCR12 of the prod node image)" \
          --tags "TagKey=Project,TagValue=$PREFIX" --policy "file://$POL" --query KeyMetadata.KeyId --output text)
  retry_denied aws kms create-alias --alias-name "$ALIAS" --target-key-id "$KID"
  log "created $ALIAS -> $KID"
fi
ARN=$(retry_denied aws kms describe-key --key-id "$KID" --query KeyMetadata.Arn --output text)   # (lp ReadKmsOwn: tag of a new key)
state_set P2_RELEASE_KEY_ARN "$ARN"
echo "P2_RELEASE_KEY_ARN=$ARN"
retry_denied aws kms get-key-policy --key-id "$KID" --policy-name default --query Policy --output text | jq -c '.Statement[] | {Sid, Condition}'
