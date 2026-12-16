#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Print the YAML of a demo client pod.  usage: k8s/client-pod.sh <name> <image ref>   (| kubectl apply -f -)
# Namespace kbdemo, only on the TPM node group (nitrotpm toleration), broker socket dir
# /run/key-broker/sock mounted read-only at /kb, `sleep infinity`, NO TPM device requested.
# PREFIX (default eksntpm) sets the label project=$PREFIX and the default node group $PREFIX-tpm; NODEGROUP overrides the latter.
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: $0 <name> <image ref>" >&2; exit 2; }
NAME="$1"; IMAGE="$2"; PFX="${PREFIX:-eksntpm}"; NODEGROUP="${NODEGROUP:-$PFX-tpm}"
cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $NAME, namespace: kbdemo, labels: {project: $PFX, role: kb-client}}
spec:
  nodeSelector: {nitrotpm: "true", eks.amazonaws.com/nodegroup: $NODEGROUP}
  tolerations: [{key: nitrotpm, operator: Equal, value: "true", effect: NoSchedule}]
  terminationGracePeriodSeconds: 1
  containers:
  - name: app
    image: $IMAGE
    command: ["sleep", "infinity"]
    volumeMounts:
    - {name: kb, mountPath: /kb, readOnly: true}
  volumes:
  - {name: kb, hostPath: {path: /run/key-broker/sock, type: Directory}}
YAML
