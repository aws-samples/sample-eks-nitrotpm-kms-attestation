#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/admin/render-example.sh - OFFLINE (no AWS call, no lp.env). Writes lp/policy/rendered-example/: the boundary and ops
# policies with the placeholders replaced by readable markers (<ACCOUNT> <REGION> <CLUSTER> <CLUSTER_SG> <BUILDER_SUBNET>
# <VPC> <EKS_ECR_ACCOUNT> <BUILDER_TYPE> <INSTANCE_TYPE> <OPS_ROLE> <CLUSTER_ROLE>; PREFIX stays nitrotpmpoc), for a security review:
#   nitrotpmpoc-boundary.json   permissions boundary (managed policy, attached to no role)
#   nitrotpmpoc-ops.json, nitrotpmpoc-ops-2.json, nitrotpmpoc-ops-3.json   the ops policy split the way apply-policies.sh attaches it
#   ops-policy-combined.json    the same statements in ONE file (more than 6144 characters: review copy, not attachable)
# The optional statement SimKubeAssumeRole (apply-policies.sh --kube-assume-role) is never part of the templates, so they are not in these files.
# The split uses the same rule as apply-policies.sh (statement order, 6000 characters per part), measured on real-length values.
set -euo pipefail
source "$(dirname "$0")/../lib-lp.sh"
command -v jq >/dev/null || lp_fatal "jq is required"
OUT="$LP_DIR/policy/rendered-example"; mkdir -p "$OUT"; rm -f "$OUT"/*.json
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
# real-length stand-ins, replaced by the markers at the end
export PREFIX=nitrotpmpoc ACCOUNT=1111""11111111 REGION=xx-yyyy-1 CLUSTER=CLUSTERNAMEX BUILDER_SUBNET=subnet-0aaaaaaaaaaaaaaaa EKS_ECR_ACCOUNT=2222""22222222 BUILDER_TYPE=BUILDERTYPEX INSTANCE_TYPE=INSTANCETYPEX
export LP_VPC_ID=vpc-0bbbbbbbbbbbbbbbb LP_CLUSTER_SG=sg-0cccccccccccccccc
export LP_CLUSTER_ROLE_ARN=arn:aws:iam::111111111111:role/CLUSTERROLEXX-CLUSTERROLEXX-CLUSTERROLEXX   # real-length stand-in
export LP_OPS_ROLE=OPSROLENAMEX-OPSROLENAMEX-OPSROLENAMEX-OPSROLENAMEXYZ   # 52 characters, like a typical instance role name
mark() { sed -e 's/111111111111/<ACCOUNT>/g' -e 's/xx-yyyy-1/<REGION>/g' -e 's/CLUSTERNAMEX/<CLUSTER>/g' -e 's/subnet-0aaaaaaaaaaaaaaaa/<BUILDER_SUBNET>/g' \
              -e 's/222222222222/<EKS_ECR_ACCOUNT>/g' -e 's/vpc-0bbbbbbbbbbbbbbbb/<VPC>/g' -e 's/sg-0cccccccccccccccc/<CLUSTER_SG>/g' -e 's/BUILDERTYPEX/<BUILDER_TYPE>/g' -e 's/INSTANCETYPEX/<INSTANCE_TYPE>/g' \
              -e 's/OPSROLENAMEX-OPSROLENAMEX-OPSROLENAMEX-OPSROLENAMEXYZ/<OPS_ROLE>/g' \
              -e 's#role/CLUSTERROLEXX-CLUSTERROLEXX-CLUSTERROLEXX#role/<CLUSTER_ROLE>#g'; }
lp_render "$LP_DIR/policy/boundary-policy.json.tpl" "$T/boundary.json"
lp_render "$LP_DIR/policy/ops-policy.json.tpl" "$T/ops-full.json"
jq -e . "$T/boundary.json" "$T/ops-full.json" >/dev/null
! grep -q '__[A-Z_]*__' "$T/boundary.json" "$T/ops-full.json" || lp_fatal "placeholder left in a rendered policy"
jq . "$T/boundary.json" | mark > "$OUT/$PREFIX-boundary.json"
jq . "$T/ops-full.json" | mark > "$OUT/ops-policy-combined.json"
n=1; cur=""; curlen=40
flush() {
  [ -n "$cur" ] || return 0
  local name="$PREFIX-ops"; [ "$n" -eq 1 ] || name="$PREFIX-ops-$n"
  printf '%s' "$cur" | jq -s '{Version:"2012-10-17",Statement:.}' | mark > "$OUT/$name.json"
  n=$((n + 1)); cur=""; curlen=40
}
while IFS= read -r st; do
  l=$(printf '%s' "$st" | tr -d ' \t\r\n' | wc -c | tr -d ' ')
  if [ $((curlen + l + 1)) -gt 6000 ]; then flush; fi
  cur="$cur$st"$'\n'; curlen=$((curlen + l + 1))
done < <(jq -c '.Statement[]' "$T/ops-full.json")
flush
for f in "$OUT"/*.json; do
  printf '%s: %s non-whitespace characters, %s statements\n' "${f#$LP_ROOT/}" "$(tr -d ' \t\r\n' < "$f" | wc -c | tr -d ' ')" "$(jq '.Statement | length' "$f")"
done
