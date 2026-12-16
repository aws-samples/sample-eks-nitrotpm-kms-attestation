#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shared helpers; every infra/ci/tests script starts with: source "$(dirname "$0")/../infra/lib.sh"
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE="$ROOT/.state"; mkdir -p "$STATE"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "FAIL: $*"; exit 1; }
load_config() {
  [ -f "$ROOT/config.env" ] || die "copy config.env.example to config.env first"
  set -a; . "$ROOT/config.env"; [ -f "$STATE/state.env" ] && . "$STATE/state.env"; set +a
  export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
}
state_set() { touch "$STATE/state.env"; grep -v "^$1=" "$STATE/state.env" > "$STATE/.tmp" || true
              printf '%s=%q\n' "$1" "$2" >> "$STATE/.tmp"; mv "$STATE/.tmp" "$STATE/state.env"; export "$1=$2"; }
tags() { echo "Key=Project,Value=$PREFIX"; }
# retry_denied <command...>: run the command; if it fails with AccessDenied / not authorized, retry (default 10 x 6 s,
# RETRY_DENIED_N / RETRY_DENIED_SLEEP). Tag- and alias-based authorization (aws:ResourceTag, kms:ResourceAliases) needs a few
# seconds to take effect on a freshly created key / role (lp ops policy). Every retry is logged; any other error, or the
# last AccessDenied, is passed through unchanged (stdout, stderr, exit code).
retry_denied() {
  local n="${RETRY_DENIED_N:-10}" s="${RETRY_DENIED_SLEEP:-6}" i=1 out err rc
  err=$(mktemp)
  while :; do
    rc=0; out=$("$@" 2>"$err") || rc=$?
    if [ "$rc" -eq 0 ]; then rm -f "$err"; [ -z "$out" ] || printf '%s\n' "$out"; return 0; fi
    if [ "$i" -lt "$n" ] && grep -qE 'AccessDenied|not authorized|UnauthorizedOperation' "$err"; then
      log "AccessDenied for '$1 ${2:-} ${3:-}' - tag/alias authorization of a new resource can take a few seconds; retry $i/$((n - 1)) in ${s}s"
      i=$((i + 1)); sleep "$s"; continue
    fi
    cat "$err" >&2; rm -f "$err"; [ -z "$out" ] || printf '%s\n' "$out"; return "$rc"
  done
}
# wait_ssm_online <instance-id> [polls] [sleep-s]: poll ssm:DescribeInstanceInformation until PingStatus=Online (default
# 40 x 15 s); prints the last status, returns 1 if never Online. AccessDenied is logged and polled again: IAM is
# eventually consistent and SSM was seen in a test run to refuse DescribeInstanceInformation ~4 min after the
# admin attached the ops policies (EC2 / KMS / IAM calls of the same statement already passed). Any other error stops.
wait_ssm_online() {
  local id="$1" n="${2:-40}" s="${3:-15}" i p="" rc err
  err=$(mktemp)
  for i in $(seq 1 "$n"); do
    rc=0; p=$(aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$id" \
                --query 'InstanceInformationList[0].PingStatus' --output text 2>"$err") || rc=$?
    if [ "$rc" -ne 0 ]; then
      grep -qE 'AccessDenied|not authorized' "$err" || { cat "$err" >&2; rm -f "$err"; die "ssm describe-instance-information $id failed"; }
      log "AccessDenied for 'ssm describe-instance-information' (poll $i/$n) - a policy attached a few minutes ago may not be in effect in SSM yet (IAM is eventually consistent); polling again in ${s}s"
      p=""
    fi
    [ "$p" = Online ] && break
    [ "$i" -lt "$n" ] && sleep "$s"
  done
  rm -f "$err"; printf '%s\n' "$p"; [ "$p" = Online ]
}
# ensure_ns <name> [extra kubectl apply flag, e.g. --dry-run=server]: create-only. If the namespace is absent, create it
# with label project=$PREFIX (same as the Namespace document of k8s/broker.yaml.tpl; infra/99-cleanup.sh deletes only
# labelled ones). If it already exists it is never modified; a warning is logged when it is not labelled as ours.
ensure_ns() {
  local owner
  if owner=$(kubectl get namespace "$1" -o jsonpath='{.metadata.labels.project}' 2>/dev/null); then
    if [ "$owner" = "$PREFIX" ]; then
      log "namespace $1 exists (ours)"
    else
      log "WARNING: namespace $1 exists but is not labelled project=$PREFIX; leaving it unmodified, and infra/99-cleanup.sh will NOT delete it"
    fi
    return 0
  fi
  kubectl create namespace "$1" --dry-run=client -o yaml \
    | kubectl label --local -f - "project=$PREFIX" -o yaml \
    | kubectl apply ${2:+"$2"} -f - >&2
}
load_config
