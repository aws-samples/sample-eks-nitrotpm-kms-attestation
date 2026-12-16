#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Deploy the key-broker DaemonSet (namespace key-broker) from k8s/broker.yaml.tpl.
# Consumes BROKER_IMAGE (state), REGION, PREFIX (config).
source "$(dirname "$0")/lib.sh"
: "${BROKER_IMAGE:?run infra/40-ecr-build.sh broker first}"
sed -e "s|__BROKER_IMAGE__|$BROKER_IMAGE|g" -e "s|__REGION__|$REGION|g" -e "s|__PREFIX__|$PREFIX|g" -e "s|__ACCOUNT__|$ACCOUNT|g" \
  "$ROOT/k8s/broker.yaml.tpl" | kubectl apply -f -
# always restart: a ConfigMap change alone does not roll the pods
kubectl -n key-broker rollout restart ds/key-broker
kubectl -n key-broker rollout status ds/key-broker --timeout=5m
kubectl -n key-broker logs ds/key-broker --tail=5
