#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# usage: ci/sign.sh <repo@sha256:...> <app> [--key <cosign key ref>]
source "$(dirname "$0")/../infra/lib.sh"
REF="$1"; APP="$2"; KEY="awskms:///$SIGN_KEY_ARN"; [ "${3:-}" = "--key" ] && KEY="$4"
[[ "$REF" == *@sha256:* ]] || die "sign by digest, not tag: $REF"
[[ "$APP" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "bad app name: $APP"
if command -v docker >/dev/null 2>&1; then
  aws ecr get-login-password | docker login -u AWS --password-stdin "${REF%%/*}" >/dev/null
else   # no docker (lp ops machine): cosign reads the registry credentials from $DOCKER_CONFIG/config.json
  DOCKER_CONFIG="$(mktemp -d)"; export DOCKER_CONFIG; trap 'rm -rf "$DOCKER_CONFIG"' EXIT
  printf '{"auths":{"%s":{"auth":"%s"}}}\n' "${REF%%/*}" "$(printf 'AWS:%s' "$(aws ecr get-login-password)" | base64 | tr -d '\n')" > "$DOCKER_CONFIG/config.json"
fi
"$COSIGN" sign --yes --tlog-upload=false --key "$KEY" -a app="$APP" "$REF"
