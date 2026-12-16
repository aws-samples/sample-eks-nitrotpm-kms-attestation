# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
FROM public.ecr.aws/amazonlinux/amazonlinux:2023
ARG CRICTL_VERSION=v1.34.0
# boto3/botocore from AL2023 dnf (1.40.31 supports KMS Decrypt Recipient); no pypi at build time
RUN dnf install -y -q aws-nitro-tpm-tools tpm2-tools openssl python3 python3-pip python3-cryptography \
        python3-boto3 util-linux tar gzip && dnf clean all
# crictl is vendored by infra/fetch-vendor.sh (github.com is not reachable at build time)
COPY vendor/crictl-${CRICTL_VERSION}-linux-amd64.tar.gz /tmp/crictl.tgz
RUN tar -xzf /tmp/crictl.tgz -C /usr/local/bin crictl && rm /tmp/crictl.tgz
COPY keybroker /opt/key-broker/keybroker
COPY tests /opt/key-broker/tests
COPY tpm-scrub.sh /opt/key-broker/tpm-scrub.sh
COPY cosign.pub /etc/key-broker/cosign.pub
ENV PYTHONPATH=/opt/key-broker CONTAINER_RUNTIME_ENDPOINT=unix:///run/containerd/containerd.sock
# the image defaults to nobody; the DaemonSet (k8s/broker.yaml.tpl) sets runAsUser 0 on purpose: containerd.sock is root:root 0660,
# /dev/tpmrm0 is root:tss 0660 and the broker creates its socket in a hostPath directory that the kubelet creates as root
USER 65534:65534
# the same probe as the readinessProbe of k8s/broker.yaml.tpl (Kubernetes ignores HEALTHCHECK; it helps with docker run)
HEALTHCHECK --interval=30s --timeout=5s CMD curl -sf --unix-socket /run/key-broker/sock/broker.sock http://x/healthz || exit 1
CMD ["python3", "-m", "keybroker.server"]
