#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Checks docs/environment.md, sections "EKS cluster" to "Local tools". Prints OK/FAIL/WARN per item; exit 1 if any FAIL.
# Skip checks with: --skip cosign[,other]   or   PREFLIGHT_SKIP=cosign
source "$(dirname "$0")/lib.sh"
set +e   # keep going after a failed check; we tally failures ourselves

SKIP="${PREFLIGHT_SKIP:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --skip) SKIP="$SKIP,$2"; shift 2 ;;
    --skip=*) SKIP="$SKIP,${1#--skip=}"; shift ;;
    *) die "unknown arg $1" ;;
  esac
done
FAILS=0
ok()   { printf 'OK    %-28s %s\n' "$1" "$2"; }
fail() { printf 'FAIL  %-28s %s\n' "$1" "$2"; FAILS=$((FAILS+1)); }
warn() { printf 'WARN  %-28s %s\n' "$1" "$2"; }
skipped() { case ",$SKIP," in *",$1,"*) printf 'SKIP  %-28s %s\n' "$1" "skipped by request"; return 0;; esac; return 1; }
# Reads a tolerations JSON array on stdin; returns 0 iff it tolerates taint nitrotpm=true:NoSchedule
# (Kubernetes semantics: empty key + Exists matches all keys; empty effect matches all effects;
#  empty operator means Equal).
tolerates_nitrotpm() {
  jq -e '(. // []) | any(.[];
    ((.effect // "") == "" or .effect == "NoSchedule") and
    ( ((.key // "") == "" and .operator == "Exists") or
      (.key == "nitrotpm" and (.operator == "Exists" or
        (((.operator // "") == "" or .operator == "Equal") and .value == "true"))) ))' >/dev/null 2>&1
}

# --- 3. AWS identity ---
acct=$(aws sts get-caller-identity --query Account --output text 2>&1)
[ "$acct" = "$ACCOUNT" ] && ok account "$acct" || fail account "got '$acct', want $ACCOUNT"

# --- 1. EKS cluster ---
cl=$(aws eks describe-cluster --name "$CLUSTER" \
      --query 'cluster.[version,accessConfig.authenticationMode,resourcesVpcConfig.subnetIds]' --output json 2>&1)
if ver=$(jq -r '.[0]' <<<"$cl" 2>/dev/null); then
  mode=$(jq -r '.[1]' <<<"$cl")
  minor=${ver#1.}
  [[ "$ver" == 1.* && "$minor" -ge 29 ]] && ok k8s-version "$ver" || fail k8s-version "got '$ver', need >= 1.29"
  [ "$ver" = "$K8S_VERSION" ] || warn k8s-version-config "cluster $ver != K8S_VERSION=$K8S_VERSION in config.env"
  [[ "$mode" == API || "$mode" == API_AND_CONFIG_MAP ]] && ok auth-mode "$mode" || fail auth-mode "got '$mode', need API or API_AND_CONFIG_MAP"
  for s in $SUBNETS; do
    jq -e --arg s "$s" '.[2] | any(. == $s)' <<<"$cl" >/dev/null \
      && ok "subnet" "$s in cluster" || fail subnet "$s not a cluster subnet"
  done
else
  fail describe-cluster "$cl"
fi

ds=$(kubectl -n kube-system get ds eks-pod-identity-agent -o json 2>&1)
if jq -e . <<<"$ds" >/dev/null 2>&1; then
  ready=$(jq -r '.status.numberReady // 0' <<<"$ds"); want=$(jq -r '.status.desiredNumberScheduled // 0' <<<"$ds")
  tol=$(jq -c '.spec.template.spec.tolerations // []' <<<"$ds")
  [ "$want" -gt 0 ] && [ "$ready" = "$want" ] && ok pod-identity-agent "ready $ready/$want" \
    || fail pod-identity-agent "ready $ready/$want"
  if tolerates_nitrotpm <<<"$tol"; then
    ok pod-identity-toleration "$tol"
  else
    fail pod-identity-toleration "does not tolerate nitrotpm=true:NoSchedule: $tol"
  fi
else
  fail pod-identity-agent "DaemonSet kube-system/eks-pod-identity-agent not found: $ds"
fi

can=$(kubectl auth can-i create daemonsets -n kube-system 2>&1)
[ "$can" = yes ] && ok can-i-ds-kube-system "$can" || fail can-i-ds-kube-system "$can"
can=$(kubectl auth can-i create namespaces 2>/dev/null)
[ "$can" = yes ] && ok can-i-namespaces "$can" || fail can-i-namespaces "$can"

# --- 2. TPM node instance type ---
tpm=$(aws ec2 describe-instance-types --instance-types "$INSTANCE_TYPE" --query 'InstanceTypes[0].NitroTpmSupport' --output text 2>&1)
[ "$tpm" = supported ] && ok nitrotpm-instance-type "$INSTANCE_TYPE $tpm" || fail nitrotpm-instance-type "$INSTANCE_TYPE: $tpm"

# --- 4. local tools ---
if ! skipped cosign; then
  cv=$("$COSIGN" version 2>&1 | grep -i gitversion)
  grep -q 'v2\.' <<<"$cv" && ok cosign "$cv" || fail cosign "need v2.x, got: ${cv:-not found ($COSIGN)}"
fi
av=$(aws --version 2>&1); [[ "$av" == aws-cli/2.* ]] && ok aws-cli "${av%% *}" || fail aws-cli "$av"
kv=$(kubectl version --client -o json 2>/dev/null | jq -r .clientVersion.minor 2>/dev/null)
if [ -n "$kv" ]; then
  ok kubectl "client 1.$kv"
  cm=${K8S_VERSION#1.}; d=$(( ${kv%%[^0-9]*} - cm )); d=${d#-}
  [ "$d" -le 1 ] || warn kubectl-skew "client 1.$kv vs cluster $K8S_VERSION (doc asks for <=1 minor skew)"
else
  fail kubectl "not found"
fi
bx=$(docker buildx version 2>&1) && ok docker-buildx "$bx" || fail docker-buildx "$bx"
command -v jq >/dev/null && ok jq "$(jq --version)" || fail jq "not found"
command -v openssl >/dev/null && ok openssl "$(openssl version)" || fail openssl "not found"

echo "preflight: $FAILS failure(s)"
[ "$FAILS" -eq 0 ] || exit 1
