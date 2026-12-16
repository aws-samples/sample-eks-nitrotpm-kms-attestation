#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# runs ON the builder (send via SSM, base64). Installs the KIWI toolchain and builds the UNMODIFIED
# official example al2023/attestable-image-example in the background (nohup). Poll /root/p2/build.log;
# the job writes /root/p2/build.done (rc) when finished and a summary to /root/p2/p2-1-build.txt.
# Parameter: DESC = KIWI description dir on the builder (default: the official example). Since the script is shipped
# whole via phase2/build/ssm-run.sh, set it by prepending a line, e.g.  { echo DESC=/root/p2/my-desc; cat 20-build-example.sh; } > /tmp/b.sh
DESC="${DESC:-/usr/share/kiwi-image-descriptions-examples/al2023/attestable-image-example}"
mkdir -p /root/p2
cat > /root/p2/build-example.sh <<'EOS'
#!/bin/bash
set -u
W=/root/p2; S="${1:?usage: build-example.sh <description-dir>}"
exec > $W/build.log 2>&1
rm -f $W/build.done
T0=$(date +%s)
dnf install -y kiwi-cli kiwi-image-descriptions-examples veritysetup erofs-utils aws-nitro-tpm-tools \
               dosfstools e2fsprogs xfsprogs
echo "DNF_RC=$?"
T1=$(date +%s)
rm -rf $W/desc $W/image && cp -r $S $W/desc
diff -r $S $W/desc && echo "DESC_UNMODIFIED=yes"
T2=$(date +%s)
kiwi-ng --loglevel 10 system build --description $W/desc --target-dir $W/image
RC=$?
T3=$(date +%s)
echo "KIWI_RC=$RC"
{
  echo "== example build ($(date -u +%FT%TZ), host $(cat /sys/devices/virtual/dmi/id/board_asset_tag 2>/dev/null) $(curl -s -H "X-aws-ec2-metadata-token: $(curl -s -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token)" http://169.254.169.254/latest/meta-data/instance-type))"
  echo "== OS"; cat /etc/system-release; uname -r
  echo "== toolchain versions (rpm)"
  rpm -q kiwi-cli python3-kiwi kiwi-image-descriptions-examples veritysetup cryptsetup erofs-utils aws-nitro-tpm-tools dosfstools xfsprogs dracut 2>&1
  echo "kiwi-ng --version: $(kiwi-ng --version 2>&1 | head -1)"
  echo "== description: $S (copied unmodified: $(grep -q DESC_UNMODIFIED=yes $W/build.log && echo yes || echo NO))"
  sha256sum $S/appliance.kiwi $S/config.sh $S/edit_boot_install.sh
  echo "== timing (seconds)"
  echo "dnf_install=$((T1-T0)) kiwi_build=$((T3-T2)) total=$((T3-T0))  KIWI_RC=$RC"
  echo "== outputs"; ls -la $W/image
  echo "== raw image sha256"; sha256sum $W/image/*.raw
  echo "== pcr_measurements.json"; cat $W/image/pcr_measurements.json
} > $W/p2-1-build.txt 2>&1
echo $RC > $W/build.done
EOS
nohup bash /root/p2/build-example.sh "$DESC" >/dev/null 2>&1 &
echo "started pid $! (DESC=$DESC)"
