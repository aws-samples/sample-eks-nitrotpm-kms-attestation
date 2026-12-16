#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# usage: ci/seal-secret.sh <name> <app> <plaintext-file>
# SEAL_KEY_ARN=<key> overrides the key (default RELEASE_KEY_ARN; phase 2: SEAL_KEY_ARN=$P2_RELEASE_KEY_ARN, name p2-*)
source "$(dirname "$0")/../infra/lib.sh"
NAME="$1"; APP="$2"; PT="$3"; CT="$STATE/$NAME.ct"
aws kms encrypt --key-id "${SEAL_KEY_ARN:-$RELEASE_KEY_ARN}" --encryption-context app="$APP" --plaintext "fileb://$PT" \
    --query CiphertextBlob --output text | base64 -d > "$CT"
if aws secretsmanager describe-secret --secret-id "$PREFIX/$NAME" >/dev/null 2>&1; then
  aws secretsmanager put-secret-value --secret-id "$PREFIX/$NAME" --secret-binary "fileb://$CT" >/dev/null
else
  aws secretsmanager create-secret --name "$PREFIX/$NAME" --secret-binary "fileb://$CT" --tags "Key=Project,Value=$PREFIX" >/dev/null
fi
log "sealed $NAME for app=$APP into secret $PREFIX/$NAME under ${SEAL_KEY_ARN:-$RELEASE_KEY_ARN} (ciphertext only)"
