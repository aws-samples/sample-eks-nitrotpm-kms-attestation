# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
# Derived from amazonlinux/kiwi-image-descriptions-examples (al2023/attestable-image-example), licensed under the Apache License 2.0; see THIRD-PARTY-LICENSES.
# shellcheck shell=bash
# Enable the set-hostname-imds service. This will set the hostname
# based on IMDS in place of cloud-init

echo "enable set-hostname-imds.service" >> /usr/lib/systemd/system-preset/80-amzn-overrides.preset

systemctl preset set-hostname-imds

# eksntpm phase 2 (EKS node). Units copied from the EKS AMI (eks-files.list) + our own (root/).
# Same enablement as the source EKS AMI (its /etc/systemd/system/*.wants links), minus cloud-init/ebs-initialize/update-motd.
for u in nodeadm-boot-hook.service nodeadm-config.service nodeadm-run.service cni-cache-reset.service \
         soci-snapshotter.socket eksntpm-data-disk.service systemd-networkd.service systemd-resolved.service chronyd.service \
         eksntpm-key-broker.service eksntpm-evidence.service; do
    systemctl enable "$u"
done
# node label eksntpm-variant=<lab|prod> from the KIWI profile (kubelet registers it; the NodeConfig is baked, no userdata)
test -f /.profile && . /.profile
case "${kiwi_profiles:-}" in *prod*) KBV=prod;; *) KBV=lab;; esac
sed -i "s/--node-labels=nitrotpm=true,eksntpm-phase=2\$/--node-labels=nitrotpm=true,eksntpm-phase=2,eksntpm-variant=$KBV/" \
    /etc/eks/nodeadm.d/10-eksntpm-p2.yaml
grep -q "eksntpm-variant=$KBV" /etc/eks/nodeadm.d/10-eksntpm-p2.yaml || { echo "variant label not set"; exit 1; }
# LAB profile only (the package is absent in prod)
if [ -f /usr/lib/systemd/system/amazon-ssm-agent.service ]; then
    systemctl enable amazon-ssm-agent.service
fi
# executables copied from the EKS AMI
chmod 0755 /usr/bin/nodeadm /usr/bin/nodeadm-internal /usr/bin/kubelet /usr/bin/imds /usr/bin/vercmp \
           /usr/bin/cache-pause-container /etc/eks/image-credential-provider/ecr-credential-provider \
           /usr/local/sbin/eksntpm-data-disk /usr/local/sbin/eksntpm-import-pause /usr/local/sbin/eksntpm-evidence \
           /usr/local/bin/crictl /opt/key-broker/tpm-scrub.sh
# key-broker: code and public key root-owned, read-only (and the root file system is erofs anyway)
chown -R root:root /opt/key-broker /etc/key-broker
chmod -R go-w /opt/key-broker /etc/key-broker
mkdir -p /opt/cni/bin /etc/cni/net.d /etc/kubernetes/manifests /var/lib/kubelet /var/lib/containerd \
         /var/log/pods /var/log/containers /mnt/data
# record what was built
{
    echo "eksntpm-p2-eks image"
    cat /etc/eks/release
    cat /etc/eks/kubelet-version.txt /etc/eks/containerd-version.txt
    rpm -q kernel6.12 containerd runc soci-snapshotter amazon-ssm-agent python3 python3-boto3 tpm2-tools aws-nitro-tpm-tools 2>&1
    /usr/local/bin/crictl --version 2>&1
} > /etc/eksntpm-p2-image.txt
