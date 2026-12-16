#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC1090  # lp.env is chosen at run time
# lp/admin/remove-policies.sh <ops-role-name> [--yes]
# Undo lp/admin/apply-policies.sh (admin, run with admin credentials):
#   1. detach <PREFIX>-ops, <PREFIX>-ops-2, <PREFIX>-ops-3 (if attached) from the ops role and delete an inline <PREFIX>-ops (if any);
#   2. delete those managed policies (non-default versions first);
#   3. delete <PREFIX>-boundary, but only when no entity uses it (run lp/90-cleanup.sh --yes first: it deletes the two roles).
# Without --yes it only prints what it would do. Reads PREFIX / ACCOUNT / REGION from lp/lp.env (LP_ENV overrides).
set -euo pipefail
ROLE="${1:-}"; YES=0; [ "${2:-}" = --yes ] && YES=1
[ -n "$ROLE" ] || { sed -n '5,11p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
HERE="$(cd "$(dirname "$0")/.." && pwd)"
ENVF="${LP_ENV:-$HERE/lp.env}"; [ -f "$ENVF" ] || { echo "no $ENVF (copy lp/lp.env.example and fill it)" >&2; exit 2; }
set -a; . "$ENVF"; set +a
: "${PREFIX:?}" "${ACCOUNT:?}"
# shellcheck disable=SC2318  # AWS_REGION on the right is the value from the environment or lp.env
export AWS_REGION="${REGION:-$AWS_REGION}" AWS_DEFAULT_REGION="${REGION:-$AWS_REGION}"
run() { if [ $YES = 1 ]; then echo "+ $*"; "$@"; else echo "WOULD $*"; fi; }
arn() { echo "arn:aws:iam::$ACCOUNT:policy/$1"; }
exists() { aws iam get-policy --policy-arn "$(arn "$1")" >/dev/null 2>&1; }

echo "== 1. ops role $ROLE"
attached=$(aws iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[].PolicyName' --output text)
for p in "$PREFIX-ops" "$PREFIX-ops-2" "$PREFIX-ops-3"; do
  if tr '\t' '\n' <<<"$attached" | grep -qx "$p"; then run aws iam detach-role-policy --role-name "$ROLE" --policy-arn "$(arn "$p")"
  else echo "  $p not attached"; fi
done
if aws iam list-role-policies --role-name "$ROLE" --query PolicyNames --output text | tr '\t' '\n' | grep -qx "$PREFIX-ops"; then
  run aws iam delete-role-policy --role-name "$ROLE" --policy-name "$PREFIX-ops"
fi

echo "== 2/3. managed policies"
for p in "$PREFIX-ops" "$PREFIX-ops-2" "$PREFIX-ops-3" "$PREFIX-boundary"; do
  exists "$p" || { echo "  $p does not exist"; continue; }
  a=$(arn "$p")
  if [ "$p" = "$PREFIX-boundary" ]; then
    used=$(aws iam list-entities-for-policy --policy-arn "$a" --policy-usage-filter PermissionsBoundary \
             --query 'length(PolicyRoles)' --output text)
    if [ "$used" != 0 ]; then echo "  $p is still the permissions boundary of $used role(s): run lp/90-cleanup.sh --yes first"; continue; fi
  fi
  att=$(aws iam get-policy --policy-arn "$a" --query Policy.AttachmentCount --output text)
  if [ "$att" != 0 ] && [ $YES = 1 ]; then echo "  $p still attached to $att entit(y/ies); not deleting"; continue; fi
  for v in $(aws iam list-policy-versions --policy-arn "$a" --query 'Versions[?!IsDefaultVersion].VersionId' --output text); do
    run aws iam delete-policy-version --policy-arn "$a" --version-id "$v"
  done
  run aws iam delete-policy --policy-arn "$a"
done
[ $YES = 1 ] && echo "done: lp policies removed from $ROLE" || echo "dry run: re-run with --yes to apply"
