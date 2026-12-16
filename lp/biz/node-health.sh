#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# NitroTPM node health check (read-only). Run as root on the TPM node: bash node-health.sh [expected PCR4]
EXPECT_PCR4="${1:-}"; FAIL=0
ok()  { printf '[OK]   %s\n' "$*"; }
bad() { printf '[FAIL] %s\n' "$*"; FAIL=1; }
warn(){ printf '[WARN] %s\n' "$*"; }

echo "== 1. services"
for u in eksntpm-key-broker containerd kubelet eksntpm-data-disk amazon-ssm-agent; do
  s=$(systemctl is-active "$u" 2>&1); [ "$s" = active ] && ok "$u: active" || bad "$u: $s"
done
f=$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')
[ -z "$f" ] && ok "no failed systemd units" || bad "failed units: $f"

echo "== 2. key-broker"
[ -S /run/key-broker/sock/broker.sock ] && ok "socket /run/key-broker/sock/broker.sock exists" || bad "socket does not exist"
n=$(systemctl show -p NRestarts --value eksntpm-key-broker); [ "${n:-0}" = 0 ] && ok "no restart since this boot" || warn "restarted $n time(s) since this boot (check the log)"
d=$(journalctl -u eksntpm-key-broker --since -1h -o cat --no-pager | grep -c '"result": "deny"')
a=$(journalctl -u eksntpm-key-broker --since -1h -o cat --no-pager | grep -c '"result": "allow"')
echo "       last hour: allow $a, deny $d"
journalctl -u eksntpm-key-broker --since -1h -o cat --no-pager | grep '"reason": "\(internal\|tpm-error\|registry-error\)"' | tail -3 | sed 's/^/       server-side error: /'

echo "== 3. TPM and PCRs"
[ -c /dev/tpmrm0 ] && ok "/dev/tpmrm0 exists" || bad "/dev/tpmrm0 does not exist"
P=$(flock /run/key-broker/tpm.lock env TPM2TOOLS_TCTI=device:/dev/tpmrm0 tpm2_pcrread sha384:4,12,13 2>&1)
pcr() { sed 's/:/ : /' <<<"$P" | awk -v i="$1" '$1==i && $2==":"{print $3}' | sed 's/^0x//' | tr 'A-F' 'a-f'; }   # line format "4 : 0x.." / "12: 0x.."
p4=$(pcr 4); p12=$(pcr 12); p13=$(pcr 13)
echo "       PCR4 = $p4"
if [ -n "$EXPECT_PCR4" ]; then [ "$p4" = "$(tr 'A-F' 'a-f' <<<"$EXPECT_PCR4")" ] && ok "PCR4 equals the expected value" || bad "PCR4 differs from the expected value"
else warn "no expected PCR4 given, not compared (pass P2_PROD_PCR4 from .state/state.env on the ops machine as argument 1)"; fi
[[ "$p12" =~ ^0+$ ]] && ok "PCR12 is all zeros" || bad "PCR12 is not all zeros"
[[ "$p13" =~ ^0+$ ]] && ok "PCR13 is all zeros" || bad "PCR13 is not all zeros"

echo "== 4. read-only root and data disk"
st=$(dmsetup status verityroot 2>&1 | awk '{print $NF}')
[ "$st" = V ] && ok "verityroot verification status V (no tampering found)" || bad "verityroot status: $st"
findmnt -no SOURCE,OPTIONS /run/overlay/rootfsbase | grep -q '^/dev/mapper/verityroot .*ro' && ok "root image is mounted read-only on verityroot" || bad "root image mount is not as expected: $(findmnt -no SOURCE,OPTIONS /run/overlay/rootfsbase)"
src=$(findmnt -no SOURCE /var/lib/containerd)
[[ "$src" == /dev/mapper/eksntpm-data* ]] && ok "/var/lib/containerd is on the encrypted data disk" || bad "/var/lib/containerd is not on the encrypted data disk: $src"
df -h /var/lib/containerd | awk 'NR==2{print "       data disk used "$5" ("$3"/"$2")"}'
free -m | awk '/Mem:/{print "       memory available "$7" MiB / total "$2" MiB (writes to the root file system are in memory)"}'

echo "== 5. network and identity"
T=$(curl -s -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token)
R=$(curl -s -H "X-aws-ec2-metadata-token: $T" http://169.254.169.254/latest/meta-data/placement/region)
role=$(curl -s -H "X-aws-ec2-metadata-token: $T" http://169.254.169.254/latest/meta-data/iam/security-credentials/)
[ -n "$role" ] && ok "instance role: $role" || bad "cannot get instance role credentials"
for h in kms secretsmanager api.ecr sts; do
  c=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 "https://$h.$R.amazonaws.com/")
  [ "$c" != 000 ] && ok "$h.$R.amazonaws.com reachable (HTTP $c)" || bad "$h.$R.amazonaws.com not reachable"
done

echo "== 6. containers on the node"
crictl --runtime-endpoint unix:///run/containerd/containerd.sock ps -o table 2>/dev/null | awk 'NR==1 || /Running/' | cut -c1-110 | head -15

echo; [ "$FAIL" = 0 ] && echo "RESULT: OK" || echo "RESULT: FAIL (see the [FAIL] lines above; troubleshooting table: docs/node-health-check.md)"
