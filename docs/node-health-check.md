# NitroTPM node health check (EKS, with SSM turned on)

This document applies to the lp layer of this sample. Precondition: `lp/lp.env` has `ENABLE_SSM=true` and the deployment was run again, so that you can log in to the TPM node with SSM (see `lp/README-lp.md` 2.6.1). The text uses the default prefix `nitrotpmpoc`. Evidence tags: **[measured]**, **[public docs]**, **[inferred]**.

> **Note**: an SSM session is root on the node. It can read the secrets that were decrypted in memory, and neither the PCRs nor KMS can see that somebody logged in. While you troubleshoot, only look, and leave the session when you are done. In production, set `ENABLE_SSM` back to `false` after the troubleshooting and deploy again.

## The conclusion at a glance: one check script

The script is read-only and changes nothing. Its last line is `RESULT: OK`, or the failed items are listed above `RESULT: FAIL`.

**The script file** is `lp/biz/node-health.sh` in this repository. It must run **on the node as root**: it reads `/dev/tpmrm0`, systemd, `dmsetup`, the instance metadata and the containers of the node.

How to use it:
1. Log in to the node (SSM session) and become root (`sudo -i`).
2. Create `/tmp/node-health.sh` with an editor and paste the content of `lp/biz/node-health.sh` into it (copy the content from the file in the repository, not from a rendered page).
3. Run `bash /tmp/node-health.sh <expected PCR4>`.

Get the expected PCR4 on the ops machine: `sed -n 's/^P2_PROD_PCR4=//p' .state/state.env`. Without an argument the script warns that PCR4 was not compared.

What it checks, in six blocks: (1) the services `eksntpm-key-broker`, `containerd`, `kubelet`, `eksntpm-data-disk`, `amazon-ssm-agent`, and failed systemd units; (2) the socket of the key-broker, restarts, and the allow / deny counts of the last hour; (3) `/dev/tpmrm0`, PCR4 against the expected value, and PCR12 and PCR13 all zeros; (4) the `verityroot` status, the read-only root mount, and that `/var/lib/containerd` is on the encrypted data disk; (5) the instance role and the reachability of `kms`, `secretsmanager`, `api.ecr` and `sts`; (6) the running containers.

An output of a healthy node looks roughly like this (values differ by environment):

```
== 1. services
[OK]   eksntpm-key-broker: active
[OK]   containerd: active
[OK]   kubelet: active
[OK]   eksntpm-data-disk: active
[OK]   amazon-ssm-agent: active
[OK]   no failed systemd units
== 2. key-broker
[OK]   socket /run/key-broker/sock/broker.sock exists
[OK]   no restart since this boot
       last hour: allow 12, deny 1
== 3. TPM and PCRs
...
RESULT: OK
```

The script was written for the real service names, paths and boot evidence format of the node image. It checks `amazon-ssm-agent` as one of the services, so on a node of the image without the SSM agent it reports a `[FAIL]` for that service; the script is meant for the SSM-enabled image [inferred from the script; a full run on an SSM-enabled node was not repeated for this document].

## Item-by-item checks (manual)

### 1. Service status

```bash
systemctl is-active eksntpm-key-broker containerd kubelet eksntpm-data-disk amazon-ssm-agent
systemctl --failed
systemctl status eksntpm-key-broker --no-pager
```

| Service | Purpose | When it is not active |
|---|---|---|
| `eksntpm-key-broker` | Hands out secrets to application pods | Applications cannot read secrets (`curl: (7)`). Look at `journalctl -u eksntpm-key-broker -n 50` |
| `eksntpm-data-disk` | At every boot, encrypts the data disk with a random key and formats it | containerd does not start (it depends on the data disk) and the node does not become Ready |
| `containerd`, `kubelet` | Run containers, register with the cluster | The node is NotReady |
| `amazon-ssm-agent` | SSM login (exists only in an image with `ENABLE_SSM=true`) | - |

### 2. key-broker log

One JSON line per request, with the fields: the requesting `pid`, `container`, `image`, `app`, `secret`, `result` (allow / deny), `reason` and the duration `ms`. The plaintext never appears in the log.

```bash
journalctl -u eksntpm-key-broker --since -1h -o cat --no-pager | tail -20
# only the denied ones (jq is needed; without it use grep '"deny"')
journalctl -u eksntpm-key-broker --since -1h -o cat --no-pager | grep '"result": "deny"' | tail -10
# duration (milliseconds)
journalctl -u eksntpm-key-broker --since -1h -o cat --no-pager | grep -o '"ms": [0-9]*' | awk '{s+=$2;n++} END{if(n) print n" requests, average "int(s/n)" ms"}'
```

| `reason` | Meaning |
|---|---|
| `unsigned` / `bad-signature` | The image of the caller has no signature, or the signature is not valid (a problem on the application side) |
| `kms-denied` | KMS refused to decrypt: the app does not match, or the PCRs of the node differ (see item 3) |
| `unknown-secret` | The name is wrong, or the secret was not sealed |
| `unknown-caller` | The container of the caller cannot be identified (common when you curl from the host directly) |
| `tpm-error` | The TPM failed to produce an attestation document (see item 3) |
| `registry-error` | The signature in ECR cannot be read (see the network in item 5) |
| `internal` | Another server-side error; look at `detail` |

### 3. TPM and PCRs

```bash
ls -l /dev/tpmrm0
flock /run/key-broker/tpm.lock env TPM2TOOLS_TCTI=device:/dev/tpmrm0 tpm2_pcrread sha384:4,7,12,13
```

- `flock` takes the lock that the key-broker uses, so that you do not compete for the TPM with an attestation request in progress.
- **PCR4** must equal the build-time reference (`P2_PROD_PCR4` in `.state/state.env` on the ops machine); **PCR12 and PCR13** must be all zeros. If one of the three differs, KMS refuses to decrypt and the application reads `403 kms-denied`.
- You can also let the deploy script compare it on the ops machine: `bash lp/10-deploy.sh --only verify-pcr`.

### 4. Read-only root and data disk

```bash
dmsetup status verityroot                       # last column V = verification ok; C = tampering found (the node is configured to panic when it finds it)
findmnt /run/overlay/rootfsbase                 # root image: /dev/mapper/verityroot, read-only (ro)
findmnt /                                       # overlay: the read-only image below plus a writable layer in memory
findmnt /var/lib/containerd                     # must be on /dev/mapper/eksntpm-data (the encrypted data disk)
dmsetup table eksntpm-data | cut -d' ' -f1-3    # only the first 3 columns; do not print the key parameter
df -h /var/lib/containerd; free -m
```

Notes:
- That `/` shows an overlay is normal. The real system files are on the read-only `verityroot`, and every block that is read is verified. What you write to `/` (for example temporary troubleshooting files) goes to memory, is gone after a reboot, and uses memory.
- The data disk is encrypted with a random key and formatted again at every boot, so **after a restart everything on it (the image cache, emptyDir) is empty**; this is by design.

### 5. Network and identity

```bash
TOKEN=$(curl -s -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token)
curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/iam/security-credentials/   # should print nitrotpmpoc-p2-node-role
for h in kms secretsmanager api.ecr sts; do curl -s -o /dev/null -w "$h %{http_code}\n" --connect-timeout 5 https://$h.<REGION>.amazonaws.com/; done
```

Any HTTP status code (for example 404 or 400) means that the network works; `000` means no connection, so check the egress allow-list or the VPC endpoints (see `lp/docs/egress-allowlist.md`).

### 6. End to end: can an application pod read

Calling the socket with curl on the node **gives `403 unknown-caller`; this is normal**: the key-broker accepts only containers of a signed image, and a process of the host does not count. Run the end-to-end check on the ops machine:

```bash
lp/biz/onboard.sh --app <app> --tag <tag> --secret <name> --check     # what is signed and sealed already is skipped; only the read check runs
# or read once in an application pod and look only at the status code
kubectl -n kbdemo exec <pod> -- curl -s -o /dev/null -w '%{http_code}\n' --unix-socket /kb/broker.sock http://localhost/v1/secrets/<name>
```

## What you can check without logging in to the node

| What | Run on the ops machine |
|---|---|
| Node group | `aws eks describe-nodegroup --cluster-name <CLUSTER> --nodegroup-name nitrotpmpoc-p2-prod --query 'nodegroup.[status,health.issues]'` |
| Whether the node is Ready | `kubectl get nodes -l eks.amazonaws.com/nodegroup=nitrotpmpoc-p2-prod -o wide` |
| Boot evidence (service status, PCRs, mounts, start-up log of the key-broker) | `aws ec2 get-console-output --instance-id <IID> --latest --query Output --output text \| grep -o 'EKSNTPM-EVIDENCE.*'` |
| Whether the PCRs equal the reference | `bash lp/10-deploy.sh --only verify-pcr` |
| Whether SSM is online | `aws ssm describe-instance-information --filters Key=InstanceIds,Values=<IID> --query 'InstanceInformationList[0].PingStatus'` |

The boot evidence is printed once at every boot; problems that appear while the node runs have to be found with item 2 (the log) and item 6 (end to end).

## Common problems and what to do

| Symptom | Possible cause | What to do |
|---|---|---|
| `eksntpm-key-broker` is not active | It cannot read the configuration or the public key at start-up, or a Python dependency is broken | `journalctl -u eksntpm-key-broker -b --no-pager` and look at the first error. **Do not change files on the node**: the root is read-only, a change disappears after a reboot, and PCR4 does not change, so such a change has no effect |
| The node is NotReady, `eksntpm-data-disk` failed | The data disk device was not found or formatting failed | `journalctl -u eksntpm-data-disk -b`; check the data disk configuration in the launch template |
| PCR4 differs from the reference | The node does not run the approved AMI (the node group was changed by hand, or the image was rebuilt but the release key was not updated) | On the ops machine run `bash lp/10-deploy.sh`; it aligns the node group and the release key with the current build |
| Many `kms-denied` in the log | The app used when sealing differs from the app of the signature for some application, or the PCRs differ | Compare `app` and `secret` in the log, then look at item 3 |
| `tpm-error` in the log | A leaked TPM handle, or the TPM is busy for a moment | Before every attestation the key-broker cleans up leaked handles and retries once; if it persists, restart the service: `systemctl restart eksntpm-key-broker` |
| `registry-error` in the log | The node cannot reach ECR, or the node role cannot read the signature | Network check of item 5; confirm that the image is in a `nitrotpmpoc-*` repository |
| A single request takes more than 3 seconds | Many pods start at once and queue at the TPM step; or KMS or the network is slow | Look at the `ms` field of the log; let the application read once at start-up and keep it in memory |
| Memory keeps falling | Somebody wrote a large file to `/` (it goes to memory) | Find it with `du -xsh /run/overlay/overlayfs/rw/* 2>/dev/null` and delete it, or reboot the node |
