# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
apiVersion: v1
kind: Namespace
metadata: {name: key-broker, labels: {project: __PREFIX__}}   # infra/99-cleanup.sh deletes the namespace only with this label
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: key-broker, namespace: key-broker}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: key-broker-config, namespace: key-broker}
data:
  config.json: |
    {"secrets": {"wallet": "__PREFIX__/wallet", "web": "__PREFIX__/web"}}
---
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: key-broker, namespace: key-broker}
spec:
  selector: {matchLabels: {app: key-broker}}
  template:
    metadata: {labels: {app: key-broker}}
    spec:
      serviceAccountName: key-broker
      securityContext: {seccompProfile: {type: RuntimeDefault}}   # pod level; the container sets the same and drops all capabilities
      hostPID: true                      # map the UDS peer PID to its container (design.md, section "key-broker")
      nodeSelector: {nitrotpm: "true", eks.amazonaws.com/nodegroup: __PREFIX__-tpm}
      tolerations: [{key: nitrotpm, operator: Equal, value: "true", effect: NoSchedule}]
      terminationGracePeriodSeconds: 10
      containers:
      - name: broker
        image: __BROKER_IMAGE__
        env:
        - {name: AWS_REGION, value: __REGION__}
        - {name: KB_CONFIG, value: /etc/key-broker-config/config.json}
        - {name: KB_REGISTRY_HOSTS, value: __ACCOUNT__.dkr.ecr.__REGION__.amazonaws.com}
        securityContext:
          privileged: false
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          runAsUser: 0                     # uid 0 owns containerd.sock and /dev/tpmrm0; no capabilities needed
          capabilities: {drop: ["ALL"]}
          seccompProfile: {type: RuntimeDefault}
        resources:
          requests: {cpu: 50m, memory: 128Mi}
          limits: {cpu: 500m, memory: 256Mi, "devic.es/tpmrm": 1}
        readinessProbe:
          exec: {command: ["sh", "-c", "curl -sf --unix-socket /run/key-broker/sock/broker.sock http://x/healthz"]}
          periodSeconds: 10
        volumeMounts:
        - {name: run, mountPath: /run/key-broker}
        - {name: containerd, mountPath: /run/containerd/containerd.sock, readOnly: true}
        - {name: config, mountPath: /etc/key-broker-config, readOnly: true}
        - {name: shm, mountPath: /dev/shm}
        - {name: tmp, mountPath: /tmp}
      volumes:
      - {name: run, hostPath: {path: /run/key-broker, type: DirectoryOrCreate}}
      - {name: containerd, hostPath: {path: /run/containerd/containerd.sock, type: Socket}}
      - {name: config, configMap: {name: key-broker-config}}
      - {name: shm, emptyDir: {medium: Memory, sizeLimit: 16Mi}}
      - {name: tmp, emptyDir: {medium: Memory, sizeLimit: 16Mi}}
