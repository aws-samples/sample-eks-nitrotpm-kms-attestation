#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Read the TPM node's sha384 PCRs with a throw-away pod - run twice, in two separate pods,
# and require PCR4/PCR7 to be identical. Only PCR4/PCR7 go to state (policy); 0,4,7,8,9,11,12 are recorded.
# Namespace key-broker (the only namespace allowed to request devic.es/tpmrm, k8s/guardrails.yaml), default
# ServiceAccount (no AWS credentials).  NODE=<node name> pins both pods to that node (nodeName), e.g. the new node
# during an AMI upgrade (README, "Release and rollback of the approved PCR list"); default = scheduler picks a node of the $PREFIX-tpm node group, and the
# node each pod actually ran on (.spec.nodeName) is recorded in the output.
# The namespace is created here if absent (ensure_ns, lib.sh): on a fresh install this runs before 60-deploy.sh.
# Raw output: tests/out/41-pcrs.txt
source "$(dirname "$0")/lib.sh"
NS=key-broker; OUT="$ROOT/tests/out/41-pcrs.txt"; mkdir -p "$ROOT/tests/out"
PCRS="0,4,7,8,9,11,12"

read_once() {   # $1 = pod name; prints raw tpm2_pcrread output
  local pod="$1"
  kubectl -n "$NS" delete pod "$pod" --ignore-not-found --wait=true >/dev/null
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $pod, namespace: $NS, labels: {project: $PREFIX}}
spec:
  restartPolicy: Never
  serviceAccountName: default
  automountServiceAccountToken: false${NODE:+
  nodeName: $NODE}
  nodeSelector: {nitrotpm: "true", eks.amazonaws.com/nodegroup: $NODEGROUP}
  tolerations: [{key: nitrotpm, operator: Equal, value: "true", effect: NoSchedule}]
  containers:
  - name: pcr
    image: public.ecr.aws/amazonlinux/amazonlinux:2023
    command: ["sh", "-c", "dnf install -y -q tpm2-tools >/dev/null && tpm2_pcrread -T device:/dev/tpmrm0 sha384:$PCRS"]
    resources: {limits: {devic.es/tpmrm: 1}}
YAML
  local phase=""
  for _ in $(seq 1 90); do
    phase=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.phase}')
    [ "$phase" = Succeeded ] || [ "$phase" = Failed ] && break; sleep 4
  done
  echo "# pod $pod ran on node: $(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.spec.nodeName}')"
  kubectl -n "$NS" logs "$pod"
  kubectl -n "$NS" delete pod "$pod" --wait=false >/dev/null
  [ "$phase" = Succeeded ] || die "pod $pod ended in phase '$phase'"
}

pcr() {   # $1 = raw output, $2 = PCR index -> lowercase hex
  local line re='^[[:space:]]+([0-9]+)[[:space:]]*:[[:space:]]*0x([0-9A-F]{96})'
  while IFS= read -r line; do
    if [[ "$line" =~ $re ]] && [ "${BASH_REMATCH[1]}" = "$2" ]; then
      printf '%s' "${BASH_REMATCH[2]}" | tr 'A-F' 'a-f'; return 0
    fi
  done <<< "$1"
  return 1
}

ran_on() { sed -n 's/^# pod .* ran on node: //p' <<< "$1"; }   # $1 = raw output of read_once

if [ -n "${NODE:-}" ]; then
  [ "$(kubectl get node "$NODE" -o jsonpath='{.metadata.labels.eks\.amazonaws\.com/nodegroup}')" = "$NODEGROUP" ] \
    || die "NODE=$NODE is not a node of node group $NODEGROUP"
fi
ensure_ns "$NS"
R1=$(read_once "$PREFIX-pcr-read-1"); R2=$(read_once "$PREFIX-pcr-read-2")
P4a=$(pcr "$R1" 4) || die "PCR4 not found (read 1)"; P7a=$(pcr "$R1" 7) || die "PCR7 not found (read 1)"
P4b=$(pcr "$R2" 4) || die "PCR4 not found (read 2)"; P7b=$(pcr "$R2" 7) || die "PCR7 not found (read 2)"
{
  echo "# node (read 1 / read 2, from the pods' .spec.nodeName): $(ran_on "$R1") / $(ran_on "$R2")  NODE=${NODE:-<unset>}  $(date -u +%FT%TZ)"
  echo "## read 1 (pod $PREFIX-pcr-read-1): tpm2_pcrread -T device:/dev/tpmrm0 sha384:$PCRS"; echo "$R1"
  echo "## read 2 (pod $PREFIX-pcr-read-2): tpm2_pcrread -T device:/dev/tpmrm0 sha384:$PCRS"; echo "$R2"
  echo "## parsed (lowercase)"
  for i in 0 4 7 8 9 11 12; do echo "PCR$i read1=$(pcr "$R1" $i) read2=$(pcr "$R2" $i)"; done
} > "$OUT"
[ "$P4a" = "$P4b" ] && [ "$P7a" = "$P7b" ] || die "PCR4/PCR7 differ between reads (see $OUT)"
echo "PCR4/PCR7 identical across both reads" >> "$OUT"
state_set PCR4 "$P4a"; state_set PCR7 "$P7a"
echo "node=$(ran_on "$R1")"; echo "PCR4=$PCR4"; echo "PCR7=$PCR7"
