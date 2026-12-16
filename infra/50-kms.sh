#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# KMS keys.  usage: infra/50-kms.sh sign|sign-update|release|release-update|release-render
#   sign:           ECC_NIST_P256 SIGN_VERIFY key for cosign (alias/$PREFIX-sign); writes broker/cosign.pub.
#   sign-update:    re-render the sign-key policy (signer = current caller) and put-key-policy it (key is not recreated)
#   release:        symmetric attested release key (alias/$PREFIX-release), policy from release-key-policy.json.tpl
#   release-update: re-render the release-key policy and put-key-policy it (key is not recreated)
#   PCR lists = state PCR4/PCR7 plus optional space-separated EXTRA_PCR4 / EXTRA_PCR7 env values.
#   ONLY_PCR4 (test use, tests/e2e.sh case 9): if set, the PCR4 list is exactly these space-separated values
#   (state PCR4 and EXTRA_PCR4 are ignored). Run release-update without it to restore.
#   release-render: only render the release-key policy (prints its path; nothing is written to AWS).
#   CRED_MODE=pod-identity|irsa (default pod-identity) selects how the broker gets its credentials (README, "Alternative credentials and cosign versions").
#   An explicit CRED_MODE is saved in .state/state.env; when unset, the saved value is used (else pod-identity).
#   irsa: IRSA sessions carry no eks-cluster-arn principal tag, so the rendered policy drops the statement
#   DenyDecryptOutsideCluster and the aws:PrincipalTag/eks-cluster-arn condition of AllowAttestedDecryptByBroker
#   (DenyDecryptExceptBrokerRole still pins Decrypt to the broker role). irsa mode was NOT executed in the test runs.
# Idempotent: an existing alias is reused (key is not recreated).
# The lockout safety check is never bypassed (root keeps kms:*). release-key Deny statements cover only kms:Decrypt
# (every principal except the broker role of this cluster, and requests without approved PCRs / app context) and
# kms:ReEncryptFrom; the sign-key Deny covers only kms:Sign (every principal except the signer).
CRED_MODE_ARG="${CRED_MODE-}"   # captured before lib.sh loads .state/state.env (which may hold a saved CRED_MODE)
source "$(dirname "$0")/lib.sh"
CMD="${1:-}"
# CRED_MODE persistence: an explicit value is saved in state; otherwise use the saved value, else pod-identity
if [ -n "$CRED_MODE_ARG" ]; then
  case "$CRED_MODE_ARG" in pod-identity|irsa) state_set CRED_MODE "$CRED_MODE_ARG" ;;
    *) die "CRED_MODE must be pod-identity or irsa (got '$CRED_MODE_ARG')" ;; esac
else
  CRED_MODE="${CRED_MODE:-pod-identity}"
fi

# operator ARN acting as the "CI signing role" of this sample; assumed-role ARNs are converted to the IAM role ARN
signer_arn() {
  local arn; arn=$(aws sts get-caller-identity --query Arn --output text)
  if [[ "$arn" =~ ^arn:aws:sts::([0-9]+):assumed-role/([^/]+)/.+$ ]]; then
    arn="arn:aws:iam::${BASH_REMATCH[1]}:role/${BASH_REMATCH[2]}"   # (role path is not recoverable from the STS ARN)
  fi
  echo "$arn"
}

render_sign_policy() {   # -> path of the rendered sign-key policy (signer = current caller)
  local pol="$STATE/sign-key-policy.json" signer; signer=$(signer_arn); log "signer principal: $signer"
  sed -e "s|__ACCOUNT__|$ACCOUNT|g" -e "s|__SIGNER_ARN__|$signer|g" "$ROOT/infra/policies/sign-key-policy.json.tpl" > "$pol"
  jq -e . "$pol" >/dev/null || die "rendered policy is not valid JSON"
  echo "$pol"
}

sign_update() {
  local pol
  [ -n "${SIGN_KEY_ARN:-}" ] || die "SIGN_KEY_ARN not in state; run $0 sign first"
  pol=$(render_sign_policy)
  retry_denied aws kms put-key-policy --key-id "$SIGN_KEY_ARN" --policy-name default --policy "file://$pol"
  log "put-key-policy on $SIGN_KEY_ARN (kms:Sign denied to every principal except $(jq -r '.Statement[] | select(.Sid=="DenySignExceptSigner") | .Condition.ArnNotEquals["aws:PrincipalArn"]' "$pol"))"
}

sign_key() {
  local alias="alias/$PREFIX-sign" key_id signer pol
  if key_id=$(aws kms describe-key --key-id "$alias" --query KeyMetadata.KeyId --output text 2>/dev/null); then
    log "$alias exists ($key_id)"
  else
    pol=$(render_sign_policy)
    key_id=$(aws kms create-key --key-spec ECC_NIST_P256 --key-usage SIGN_VERIFY \
               --description "$PREFIX cosign image signing key" --tags "TagKey=Project,TagValue=$PREFIX" \
               --policy "file://$pol" --query KeyMetadata.KeyId --output text)
    retry_denied aws kms create-alias --alias-name "$alias" --target-key-id "$key_id"
    log "created $alias -> $key_id"
  fi
  SIGN_KEY_ARN=$(retry_denied aws kms describe-key --key-id "$key_id" --query KeyMetadata.Arn --output text)   # (lp ReadKmsOwn: tag of a new key)
  state_set SIGN_KEY_ARN "$SIGN_KEY_ARN"
  retry_denied "$COSIGN" public-key --key "awskms:///$SIGN_KEY_ARN" > "$ROOT/broker/cosign.pub.tmp"   # (GetPublicKey: tag-based)
  mv "$ROOT/broker/cosign.pub.tmp" "$ROOT/broker/cosign.pub"
  echo "SIGN_KEY_ARN=$SIGN_KEY_ARN"
  retry_denied aws kms describe-key --key-id "$SIGN_KEY_ARN" --query 'KeyMetadata.[KeySpec,KeyUsage,KeyState]' --output text
  echo "broker/cosign.pub sha256=$( (sha256sum "$ROOT/broker/cosign.pub" 2>/dev/null || shasum -a 256 "$ROOT/broker/cosign.pub") | awk '{print $1}')"
  cat "$ROOT/broker/cosign.pub"
}

render_release_policy() {   # -> path of the rendered policy
  local pol="$STATE/release-key-policy.json" p4 p7
  [ -n "${PCR4:-}" ] && [ -n "${PCR7:-}" ] || die "PCR4/PCR7 not in state; run infra/41-read-pcrs.sh"
  [ -n "${BROKER_ROLE_ARN:-}" ] || die "BROKER_ROLE_ARN not in state; run infra/30-iam.sh"
  local cluster_arn; cluster_arn=$(aws eks describe-cluster --name "$CLUSTER" --query cluster.arn --output text)
  [[ "$cluster_arn" == arn:aws:eks:* ]] || die "could not read the ARN of cluster $CLUSTER"
  if [ -n "${ONLY_PCR4:-}" ]; then
    p4=$(printf '%s\n' $ONLY_PCR4 | jq -R . | jq -cs .)
  else
    p4=$(printf '%s\n' "$PCR4" ${EXTRA_PCR4:-} | jq -R . | jq -cs .)
  fi
  p7=$(printf '%s\n' "$PCR7" ${EXTRA_PCR7:-} | jq -R . | jq -cs .)
  sed -e "s|__ACCOUNT__|$ACCOUNT|g" -e "s|__OPERATOR_ARN__|$(signer_arn)|g" -e "s|__BROKER_ROLE_ARN__|$BROKER_ROLE_ARN|g" -e "s|__CLUSTER_ARN__|$cluster_arn|g" \
      -e "s|__PCR4_LIST__|$p4|g" -e "s|__PCR7_LIST__|$p7|g" "$ROOT/infra/policies/release-key-policy.json.tpl" > "$pol"
  jq -e . "$pol" >/dev/null || die "rendered policy is not valid JSON"
  case "${CRED_MODE:-pod-identity}" in
    pod-identity) ;;
    irsa) jq '.Statement |= (map(select(.Sid != "DenyDecryptOutsideCluster"))
                | map(if .Sid == "AllowAttestedDecryptByBroker" then .Condition |= (del(.StringEquals["aws:PrincipalTag/eks-cluster-arn"])
                                       | if .StringEquals == {} then del(.StringEquals) else . end) else . end))' \
            "$pol" > "$pol.tmp" && mv "$pol.tmp" "$pol" ;;
    *) die "CRED_MODE must be pod-identity or irsa (got '$CRED_MODE')" ;;
  esac
  echo "$pol"
}

release_key() {
  local alias="alias/$PREFIX-release" key_id pol
  if key_id=$(aws kms describe-key --key-id "$alias" --query KeyMetadata.KeyId --output text 2>/dev/null); then
    log "$alias exists ($key_id)"
  else
    pol=$(render_release_policy)
    key_id=$(aws kms create-key --key-spec SYMMETRIC_DEFAULT --key-usage ENCRYPT_DECRYPT \
               --description "$PREFIX attested secret release key (NitroTPM PCR4/PCR7)" \
               --tags "TagKey=Project,TagValue=$PREFIX" --policy "file://$pol" --query KeyMetadata.KeyId --output text)
    aws kms create-alias --alias-name "$alias" --target-key-id "$key_id"
    log "created $alias -> $key_id"
  fi
  RELEASE_KEY_ARN=$(aws kms describe-key --key-id "$key_id" --query KeyMetadata.Arn --output text)
  state_set RELEASE_KEY_ARN "$RELEASE_KEY_ARN"
  echo "RELEASE_KEY_ARN=$RELEASE_KEY_ARN"
  aws kms describe-key --key-id "$RELEASE_KEY_ARN" --query 'KeyMetadata.[KeySpec,KeyUsage,KeyState]' --output text
}

release_update() {
  local pol
  [ -n "${RELEASE_KEY_ARN:-}" ] || die "RELEASE_KEY_ARN not in state; run $0 release first"
  pol=$(render_release_policy)
  aws kms put-key-policy --key-id "$RELEASE_KEY_ARN" --policy-name default --policy "file://$pol"
  log "put-key-policy on $RELEASE_KEY_ARN (PCR4 list: $(jq -c '.Statement[2].Condition.StringEqualsIgnoreCase["kms:RecipientAttestation:NitroTPMPCR4"]' "$pol"))"
}

case "$CMD" in
  sign) sign_key ;;
  sign-update) sign_update ;;
  release) release_key ;;
  release-update) release_update ;;
  release-render) render_release_policy ;;
  *) die "usage: $0 sign|sign-update|release|release-update|release-render" ;;
esac
