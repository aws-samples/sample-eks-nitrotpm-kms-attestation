#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC1090,SC2034  # lp.env is chosen at run time; LP_KUBE_MSG is read by the scripts that source this file
# lp/lib-lp.sh - helpers shared by lp/*.sh and lp/admin/*.sh. Source it; sourcing does not touch AWS.
# Written for bash >= 3.2 (macOS) and 4.2 (Amazon Linux 2 ops machine).
LP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LP_ROOT="$(cd "$LP_DIR/.." && pwd)"
lp_err()   { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
lp_fatal() { lp_err "FAIL: $*"; exit 1; }

# lp_load_env: read lp/lp.env (or $LP_ENV), apply defaults, validate. Exports PREFIX REGION ACCOUNT CLUSTER ...
lp_load_env() {
  local f="${LP_ENV:-$LP_DIR/lp.env}" v
  [ -f "$f" ] || lp_fatal "no $f (copy lp/lp.env.example to lp/lp.env and edit it)"
  # lp.env and .state/state.env are the only sources: drop same-named variables that happen to be exported in the
  # caller's shell (e.g. left over from an earlier `load` of another deployment)
  unset PREFIX REGION ACCOUNT CLUSTER K8S_VERSION SUBNETS BUILDER_SUBNET INSTANCE_TYPE COSIGN BUILDER_TYPE CRICTL_VERSION EKS_ECR_ACCOUNT
  unset SIGN_KEY_ARN RELEASE_KEY_ARN BROKER_IMAGE BROKER_ROLE_ARN BROKER_POD_IDENTITY_ASSOC COPY_AMI_ID TPM_AMI_ID LT_ID NODEGROUP \
        NODE_ROLE_ARN DEMO_REPO PCR4 PCR7 CRED_MODE VPC_BIND ONLY_PCR4 NODE ENABLE_SSM SEAL_KEY_ARN SS VPC 2>/dev/null || true
  for v in $(compgen -e); do case "$v" in P2_*|DEMO_*|LP_*|EXTRA_*) unset "$v" ;; esac; done
  set -a; . "$f"; set +a
  PREFIX="${PREFIX:-nitrotpmpoc}"; INSTANCE_TYPE="${INSTANCE_TYPE:-m8a.large}"; COSIGN="${COSIGN:-cosign}"
  BUILDER_TYPE="${BUILDER_TYPE:-c7i.2xlarge}"; CRICTL_VERSION="${CRICTL_VERSION:-v1.34.0}"; ENABLE_SSM="${ENABLE_SSM:-false}"
  [[ "$ENABLE_SSM" =~ ^(true|false)$ ]] || lp_fatal "ENABLE_SSM '$ENABLE_SSM' must be true or false"
  for v in ACCOUNT REGION CLUSTER K8S_VERSION SUBNETS BUILDER_SUBNET; do
    [ -n "${!v:-}" ] || lp_fatal "$v is not set in $f"
  done
  [[ "$PREFIX" =~ ^[a-z][a-z0-9-]{1,19}$ ]] || lp_fatal "PREFIX '$PREFIX': lowercase letters/digits/'-', start with a letter, 2-20 chars"
  [[ "$ACCOUNT" =~ ^[0-9]{12}$ ]] || lp_fatal "ACCOUNT '$ACCOUNT' is not a 12-digit account id"
  [[ "$REGION" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]$ ]] || lp_fatal "REGION '$REGION' does not look like a region name"
  [[ "$K8S_VERSION" =~ ^1\.[0-9]{2}$ ]] || lp_fatal "K8S_VERSION '$K8S_VERSION' must look like 1.34"
  # account that owns the EKS add-on image registry of the region (kube-proxy, VPC CNI, coredns images; node role must pull
  # from it). Override in lp.env if the region is not in this list: lp/00-env-check.sh compares it with the cluster.
  if [ -z "${EKS_ECR_ACCOUNT:-}" ]; then
    case "$REGION" in
      ap-east-1) EKS_ECR_ACCOUNT=800184023465 ;; me-south-1) EKS_ECR_ACCOUNT=558608220178 ;; af-south-1) EKS_ECR_ACCOUNT=877085696533 ;;
      eu-south-1) EKS_ECR_ACCOUNT=590381155156 ;; ap-southeast-3) EKS_ECR_ACCOUNT=296578399912 ;;
      *) EKS_ECR_ACCOUNT=602401143452 ;;
    esac
  fi
  [[ "$EKS_ECR_ACCOUNT" =~ ^[0-9]{12}$ ]] || lp_fatal "EKS_ECR_ACCOUNT '$EKS_ECR_ACCOUNT' is not a 12-digit account id"
  # node group: name (default <PREFIX>-p2-prod; may name an existing group of ours, e.g. one created by hand) and extra
  # Kubernetes labels, e.g. the VPC CNI custom-networking label k8s.amazonaws.com/eniConfig=<ENIConfig name>
  NODEGROUP_NAME="${NODEGROUP_NAME:-$PREFIX-p2-prod}"
  [[ "$NODEGROUP_NAME" =~ ^${PREFIX}-[A-Za-z0-9_-]{1,40}$ ]] || lp_fatal "NODEGROUP_NAME '$NODEGROUP_NAME' must start with '$PREFIX-' (letters, digits, '-', '_')"
  NODEGROUP_LABELS="$(printf '%s ' ${NODEGROUP_LABELS:-} | sed 's/ $//')"
  local kv k val
  for kv in $NODEGROUP_LABELS; do
    [[ "$kv" == *=* ]] || lp_fatal "NODEGROUP_LABELS: '$kv' is not key=value"
    k="${kv%%=*}"; val="${kv#*=}"
    [[ "$k" =~ ^([a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?/)?[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?$ ]] || lp_fatal "NODEGROUP_LABELS: '$k' is not a valid Kubernetes label key"
    [[ -z "$val" || "$val" =~ ^[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?$ ]] || lp_fatal "NODEGROUP_LABELS: value '$val' of '$k' is not a valid Kubernetes label value"
    case "$k" in nitrotpm|eksntpm-phase|eksntpm-variant) lp_fatal "NODEGROUP_LABELS: '$k' is set by lp itself" ;;
      *kubernetes.io/*|*k8s.io/*|eks.amazonaws.com/*) lp_fatal "NODEGROUP_LABELS: '$k' uses a reserved prefix" ;; esac
  done
  export PREFIX REGION ACCOUNT CLUSTER K8S_VERSION EKS_ECR_ACCOUNT SUBNETS BUILDER_SUBNET INSTANCE_TYPE COSIGN BUILDER_TYPE CRICTL_VERSION ENABLE_SSM
  export NODEGROUP_NAME NODEGROUP_LABELS
  export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
  BOUNDARY_ARN="arn:aws:iam::$ACCOUNT:policy/$PREFIX-boundary"; export BOUNDARY_ARN
}

# lp_gen_config: write <repo>/config.env (read by infra/lib.sh and the reused phase-1/2 scripts) from lp.env.
# Overwrites only a file it generated itself (marker line); never a hand-written config.env.
lp_gen_config() {
  local cfg="$LP_ROOT/config.env" tmp
  if [ -f "$cfg" ] && ! grep -q '^# generated by lp/lib-lp.sh' "$cfg"; then
    lp_fatal "$cfg exists and was not generated by lp (move it away; lp writes its own from lp/lp.env)"
  fi
  tmp="$(mktemp)"
  {
    echo "# generated by lp/lib-lp.sh from lp/lp.env - do not edit (edit lp/lp.env)"
    echo "PREFIX=$PREFIX"
    echo "REGION=$REGION"
    echo "ACCOUNT=$ACCOUNT"
    echo "CLUSTER=$CLUSTER"
    echo "K8S_VERSION=$K8S_VERSION"
    echo "INSTANCE_TYPE=$INSTANCE_TYPE"
    echo "SUBNETS=\"$SUBNETS\""
    echo "COSIGN=$COSIGN"
    echo "CRICTL_VERSION=$CRICTL_VERSION"
    echo "ENABLE_SSM=$ENABLE_SSM"
    echo "P2_BUILDER_SUBNET=$BUILDER_SUBNET"
    echo "P2_BUILDER_TYPE=$BUILDER_TYPE"
    echo "PERMISSIONS_BOUNDARY=$BOUNDARY_ARN"
    echo "NODEGROUP_NAME=$NODEGROUP_NAME"
    printf 'NODEGROUP_LABELS=%q\n' "$NODEGROUP_LABELS"
  } > "$tmp"
  if [ -f "$cfg" ] && cmp -s "$tmp" "$cfg"; then rm -f "$tmp"; else mv "$tmp" "$cfg"; fi
}

# lp_render <template> <out>: substitute __ACCOUNT__ __REGION__ __PREFIX__ __CLUSTER__ __BUILDER_SUBNET__ __EKS_ECR_ACCOUNT__ __BUILDER_TYPE__ __INSTANCE_TYPE__
# and (only if the caller set them) __VPC__ (LP_VPC_ID), __CLUSTER_SG__ (LP_CLUSTER_SG), __CLUSTER_ROLE_ARN__ (LP_CLUSTER_ROLE_ARN, the
# cluster's IAM role: statement ReadEksRoles) and __OPS_ROLE__ (LP_OPS_ROLE, the NAME of
# the ops role: statement ReadOpsSelf; lp/admin/apply-policies.sh sets it from its <ops-role-name> argument); a placeholder that
# is left over is caught by the caller.
lp_render() {
  sed -e "s|__ACCOUNT__|$ACCOUNT|g" -e "s|__REGION__|$REGION|g" -e "s|__PREFIX__|$PREFIX|g" -e "s|__CLUSTER__|$CLUSTER|g" \
      -e "s|__BUILDER_SUBNET__|$BUILDER_SUBNET|g" -e "s|__EKS_ECR_ACCOUNT__|$EKS_ECR_ACCOUNT|g" -e "s|__BUILDER_TYPE__|$BUILDER_TYPE|g" -e "s|__INSTANCE_TYPE__|$INSTANCE_TYPE|g" ${LP_VPC_ID:+-e "s|__VPC__|$LP_VPC_ID|g"} ${LP_CLUSTER_SG:+-e "s|__CLUSTER_SG__|$LP_CLUSTER_SG|g"} \
      ${LP_CLUSTER_ROLE_ARN:+-e "s|__CLUSTER_ROLE_ARN__|$LP_CLUSTER_ROLE_ARN|g"} ${LP_OPS_ROLE:+-e "s|__OPS_ROLE__|$LP_OPS_ROLE|g"} "$1" > "$2"
}

# lp_kube_ctx_check: is the current kubectl context the cluster $CLUSTER? (compares the API server URL of the current
# context with the endpoint EKS reports). Returns 0 = same cluster, 1 = DIFFERENT cluster (LP_KUBE_MSG says which),
# 2 = no kubectl / no current context, 3 = endpoint of $CLUSTER not readable.
lp_kube_ctx_check() {
  local srv ep
  LP_KUBE_MSG=""
  command -v kubectl >/dev/null 2>&1 || { LP_KUBE_MSG="kubectl not found"; return 2; }
  srv=$(kubectl config view --minify -o 'jsonpath={.clusters[0].cluster.server}' 2>/dev/null) || srv=""
  [ -n "$srv" ] || { LP_KUBE_MSG="kubectl has no current context"; return 2; }
  ep=$(aws eks describe-cluster --name "$CLUSTER" --query cluster.endpoint --output text 2>/dev/null) || ep=""
  { [ -n "$ep" ] && [ "$ep" != None ]; } || { LP_KUBE_MSG="cannot read the endpoint of cluster $CLUSTER (eks:DescribeCluster)"; return 3; }
  srv=$(printf '%s' "${srv%/}" | tr '[:upper:]' '[:lower:]'); ep=$(printf '%s' "${ep%/}" | tr '[:upper:]' '[:lower:]')
  if [ "$srv" = "$ep" ]; then LP_KUBE_MSG="kubectl context $(kubectl config current-context 2>/dev/null) -> $ep"; return 0; fi
  LP_KUBE_MSG="kubectl context '$(kubectl config current-context 2>/dev/null)' points to $srv, but cluster '$CLUSTER' has endpoint $ep (fix: aws eks update-kubeconfig --name $CLUSTER --region $REGION)"
  return 1
}
