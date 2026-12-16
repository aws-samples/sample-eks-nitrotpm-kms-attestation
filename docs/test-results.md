# Test results

> This is a summary of one test campaign of this sample. It is not a guarantee. All results come from one run per case, in one account and one Region (`ap-northeast-1`), mostly on `m8a.large`, on one EKS 1.34 cluster. The sample is code for non-production use.
> Evidence tags follow [design.md](design.md): [measured] = observed in a test run, [public docs] = from AWS documentation, [inferred] = reasoning that was not tested.
> The scripts that produce these results are `tests/e2e.sh` (phase 1) and `phase2/tests/e2e-p2.sh`, `phase2/tests/tamper-p2.sh`, `phase2/tests/persist-lab.sh` (phase 2). Case numbers below are the case ids of these scripts.
> A secret is never printed. For a 200 response the plaintext is hashed inside the client pod. Only the sha256 and the byte count are printed and compared with the value kept in the local `.state/` directory.

## Test environment

| Item | Value |
|---|---|
| Account / Region | One account, `ap-northeast-1` |
| EKS | An existing cluster, Kubernetes 1.34, authentication mode `API_AND_CONFIG_MAP`. The EKS Pod Identity agent was a self-installed DaemonSet (3 of 3 ready, toleration `{"operator":"Exists"}`) |
| Node group (phase 1) | A dedicated managed node group, 1 node, taint `nitrotpm=true:NoSchedule` |
| Main instance type | `m8a.large` (AMD), boot mode `uefi`, `NitroTpmSupport=supported` |
| Other instance types | `c8a.large` (AMD) and `m8i.large` (Intel); phase 1: PCR read only, phase 2: smoke test |
| Node AMI (phase 1) | The official `amazon-eks-node-al2023-x86_64-standard-1.34-v20261012` copied and re-registered with `--tpm-support v2.0 --boot-mode uefi` |
| Node software (phase 1) | kubelet v1.34.11-eks-b9510e3, Amazon Linux 2023.12.20261012, kernel 6.12.111-136.204.amzn2023.x86_64, containerd 2.3.5 |
| TPM devices | `/dev/tpm0` and `/dev/tpmrm0`; exposed as `devic.es/tpmrm` (8 per node) by generic-device-plugin (DaemonSet `kube-system/eksntpm-tpm-device-plugin`, image fixed by digest) |
| Broker image | Amazon Linux 2023 + `aws-nitro-tpm-tools` + `tpm2-tools` + crictl v1.34.0 + Python 3 (`python3-boto3` and `python3-cryptography` from AL2023) |
| cosign | v2.6.5 (signing with an asymmetric KMS key `ECC_NIST_P256`, `--tlog-upload=false`) |
| Local tools | AWS CLI 2.34.23, kubectl 1.37 (three minor versions newer than the cluster; the preflight prints a WARN, which did not affect the tests), docker buildx 0.38.0, jq 1.7.1, OpenSSL 3.6.4 |
| Phase 2 build host | `c7i.2xlarge`, Amazon Linux 2023, kiwi-cli 10.3.0, veritysetup 2.6.1, erofs-utils 1.8.6, aws-nitro-tpm-tools 1.1.2; image packages from the pinned repository `2023.12.20261016` |

The PCR reference values were read twice, in two separate pods; the two reads were identical.

## Unit tests

```bash
(cd broker && python3 -m pytest -q -p no:cacheprovider)        # 64 passed
bash tests/lp-retry-selftest.sh                               # cases: 7, failures: 0
```

[measured] 64 passed, including 2 `verify_any` cases (several valid signatures that disagree on `app` give `bad-signature`) and the cases of the `secret_prefix` mapping. The fixture in `broker/tests/data/` is a cosign payload layout that was re-signed with a throwaway P-256 key (the private key was discarded). `tests/lp-retry-selftest.sh` is an offline self-test (a stub `aws` on `PATH`) of the retry on `AccessDenied` of `wait_ssm_online` (`infra/lib.sh`) and `qt` (`lp/10-deploy.sh`); it needs no AWS access. `lp/admin/policy-selftest.py` needs `iam:SimulateCustomPolicy` and was run against AWS in the test campaign (see below). The broker image that was deployed during the end-to-end run of phase 1 was built before the unit tests were extended.

## Phase 1: end-to-end cases

Run with `bash tests/e2e.sh` (order 1 2 3 4 5 8 9 6 7). Plaintext is never printed.

| # | Case | Expected | Observed |
|---|---|---|---|
| 1 | Image signed with `app=wallet` asks for `wallet` | 200, correct plaintext | PASS: 200, 35 bytes, sha256 equal |
| 2 | Unsigned image asks for `wallet` | 403 `unsigned` | PASS: 403 `unsigned` (86 ms in the broker; TPM and KMS were not touched) |
| 3 | Image signed with another key (`app=wallet`) | 403 `bad-signature` | PASS: 403 `bad-signature` (`1 signature(s), none valid ... InvalidSignature`) |
| 4 | Image signed with `app=web` asks for `wallet`, then for `web` | `wallet` refused by KMS; `web` 200 | PASS: `wallet` 403 `kms-denied` / `InvalidCiphertextException`; `web` 200, sha256 equal |
| 5 | A pod in namespace `key-broker` with the broker service account runs aws-cli and calls KMS directly (no attestation document) | `AccessDeniedException` | PASS: the caller was `assumed-role/eksntpm-broker-role/...`; `Decrypt` and `ReEncrypt` both gave `AccessDeniedException ... with an explicit deny in a resource-based policy` |
| 8 | Delete the broker pod and recreate a client pod, 10 times, each time ask for `wallet` | 10 times 200, no TPM resource leak | PASS: 10 of 10 gave 200 with equal sha256; `tpm-error` 0 in the broker log; 32 to 46 s per round |
| 9 | Several values in the PCR4 approved list: `[real, fake]`, then `[fake]`, then restore | allow, refuse, allow | PASS: `[real, fake]` 200; `[fake]` 403 `kms-denied` / `AccessDeniedException`; after the restore 200, and the policy equals the original after normalisation |
| 6 | `tpm2_pcrextend` on PCR4, then ask; reboot the node, then ask | refused after the extend; allowed after the reboot | PASS: after the extend PCR4 differed and the request gave 403 `kms-denied` / `AccessDeniedException`; after the reboot (node Ready about 45 s after the reboot call, broker Ready about 13 s later) PCR4 and PCR7 were back at the reference and the request gave 200 |
| 1' | Case 1 again after the reboot | 200 | PASS |
| 7 | CloudTrail `Decrypt` events of the release key | Allow events carry attestation fields with PCR4 = reference; cases 5 and 6 each have a denied event | PASS (after a fix of the checking script): 16 allow events with `attestationDocumentNitroTpmPCR*`, PCR4 = reference; one AccessDenied in the window of case 5 and one in the window of case 6 |

**Case 4**: with a wrong encryption context KMS returns `InvalidCiphertextException`, not `AccessDeniedException` [public docs] (KMS binds the encryption context to the ciphertext as additional authenticated data; if it does not match, decryption fails). The broker maps both to `403 kms-denied` and keeps the KMS error name in `detail`.

**Case 7**: the CloudTrail event of the last request appeared in the next poll about 2 to 3 minutes later. The first version of the check selected 17 events (16 allow + 1 `InvalidCiphertextException` of case 4) and missed every denied event (see problem 7 below). After the fix the check selected 20 events; the 3 additional ones were all AccessDenied (case 5, the `[fake]` stage of case 9, and case 6).

**Policy version of each run.** The full run of all cases used the release key policy with 7 statements. Later hardening steps were followed by partial re-runs, all PASS: after adding `DenyDecryptExceptBrokerRole`, cases 1, 4 and 5; after adding `DenySignExceptSigner` to the sign key, cases 1, 4 and 5; after limiting the trust policy of the broker role by session tags (cluster, namespace, service account), cases 1, 4 and 5; after adding `DenyDecryptOutsideCluster` (`aws:PrincipalTag/eks-cluster-arn`), cases 1, 4 and 5; after adding the TPM device quota to `kbdemo`, case 1; after renaming the device plugin, case 1. Cases 2, 3, 6, 7, 8 and 9 were not re-run on the final policy.

### Checks made during deployment

| Check | Result |
|---|---|
| An administrator (IAM user, no attestation document) calls `Decrypt` on the release key (with, without and with a wrong encryption context) and `ReEncrypt` | [measured] All `AccessDeniedException` (explicit deny) |
| Secrets Manager holds only ciphertext | [measured] The sha256 of `SecretBinary` equals the local ciphertext |
| cosign verification from three sides | [measured] wallet and web verify; otherkey does not verify with the built-in public key (rc=12) but does with its own; unsigned has no signature (rc=10) |
| ECR tag immutability with the `.sig` exception | [measured] Overwriting the `wallet` tag is refused (`ImageTagAlreadyExistsException`); a second signature can be added to `.sig` and the broker verifies both |
| Broker hardening | [measured] Process `CapEff=0`, `NoNewPrivs=1`, `Seccomp=2`; the smoke test still gave 200 |
| Broker log contains no plaintext | [measured] grep for the two plaintexts: 0 hits |
| AWS identity of the broker | [measured] `assumed-role/eksntpm-broker-role/eks-eks-key-broker-...` (EKS Pod Identity) |

## Latency

The data come from the field `ms` of every broker log line (from receiving the request to returning the result; it includes identification, signature check, attestation and the KMS call). Scope: all requests of the full end-to-end run. p50 and p95 use the nearest-rank method.

| Request type | Count | Min | p50 | p95 | Max |
|---|---|---|---|---|---|
| Allowed (200) | 16 | 919 ms | **992 ms** | **1281 ms** | 1281 ms |
| Refused by KMS (403 `kms-denied`) | 3 | 834 ms | 878 ms | 954 ms | 954 ms |
| Refused by the broker (403 `unsigned` / `bad-signature`) | 2 | 86 ms | 86 ms | 171 ms | 171 ms |

- **With 16 samples, p95 is the maximum.** 1281 ms was the first request after the node reboot; the other 15 allowed requests took 919 to 1102 ms.
- One request, broken down (smoke test after deployment, probes inside the same lock): generating a temporary RSA-2048 key 102 ms; cleaning up + `nitro-tpm-attest` 489 ms; the attestation document had 5208 bytes. The rest is mostly network calls to Secrets Manager, ECR and KMS.
- Attestations on one node are serialised with `flock`. [inferred] The release throughput of a node is about 1 request per second (computed from the time of one request; no load test was done). Applications should fetch a secret once at start-up and keep it in memory.

## Phase 1: problems found and fixed

| # | Problem | Cause | Fix | Verification |
|---|---|---|---|---|
| 1 | cosign could not add a signature or re-sign with a new key | With a plain `IMMUTABLE` ECR repository, cosign 2.x is not allowed to overwrite the tag `sha256-<hex>.sig` | The repository uses `IMMUTABLE_WITH_EXCLUSION` with a `WILDCARD` exception for `sha256-*.sig` (`infra/40-ecr-build.sh`). Image tags stay immutable | Overwriting the `wallet` tag was refused; a second signature was added and the broker verified both. A re-sign with the same key and the same annotation is a no-op in cosign (the `.sig` digest does not change) |
| 2 | `ReEncrypt` could bypass the attestation check | The Deny in the key policy covered only `kms:Decrypt`. `ReEncrypt` cannot carry an attestation document, so a principal with `kms:ReEncryptFrom` could move the ciphertext to its own key and decrypt it | An unconditional Deny of `kms:ReEncryptFrom` for all principals | `ReEncrypt` gave `AccessDeniedException` for the administrator and for the broker role (case 5) |
| 3 | The preflight could wrongly decide that the Pod Identity agent tolerates the TPM taint | A substring match on `"operator":"Exists"` also accepted a toleration for one specific key | The check follows the Kubernetes matching rules: an empty key with `Exists` matches all keys; an empty effect matches all effects; an empty operator means `Equal` (`infra/00-preflight.sh`) | `[{"operator":"Exists"}]` on the real cluster was judged OK |
| 4 | An attacker could impersonate a signed container by PID reuse | The broker read `SO_PEERCRED` after receiving the HTTP request, and connections had no timeout: connect, exit, wait for a signed container to reuse the PID, then send | The peer PID and time are bound at `accept()`; a process that started after the accept is treated as reuse; container id and start time are compared before and after the image lookup; 5-second connection timeout | Unit test `test_start_time_after_accept_rejected` and others pass; all end-to-end cases pass |
| 5 | The broker might send its ECR credentials to a host that is not ECR | The host name of the image reference comes from the caller's container | Signatures are fetched only for ECR-shaped host names that are in the allow list `KB_REGISTRY_HOSTS`; otherwise no request is sent and the result is `unsigned` | Unit tests `test_non_ecr_host_returns_empty_without_request` and `test_ecr_host_not_in_allowed_hosts_returns_empty_without_request` pass |
| 6 | The broker container had too many privileges | Only `privileged: false` and `readOnlyRootFilesystem: true` were set | Added `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`, `seccompProfile: RuntimeDefault`; the node group label was added to the nodeSelector | Process `CapEff=0`; function unchanged |
| 7 | The first run of case 7 failed: no denied event was found in 15 minutes of polling | A `Decrypt` that is explicitly denied by the key policy has **no `resources`, `requestParameters` or `additionalEventData`** in CloudTrail; the key ARN is only in `errorMessage`. The script filtered by `resources[].ARN` / `requestParameters.keyId` and missed all denied events | The check also selects events by the key ARN in `errorMessage`; no change of policy or broker | The re-run passed |
| 8 | Duplicate line numbers in the evidence column of the summary table | A shell construct expanded `$line` twice | Replaced by an explicit if/else; partial runs merge the existing lines | The summary table was regenerated |
| 9 | "Even the account administrator cannot decrypt" was not precise | The original policy refused only by PCR and encryption context. PCR proves the AMI, not the node or the cluster: any instance booted from the approved AMI whose IAM allows Decrypt could decrypt | `DenyDecryptExceptBrokerRole`: Deny `kms:Decrypt` for every principal except the key-broker role (`aws:PrincipalArn` condition) | After the policy change and a 60-second wait, cases 1, 4 and 5 passed; the administrator's direct Decrypt is still `AccessDeniedException` |

**Consequence of problem 7**: the denied events in CloudTrail do not show the PCR values that were presented. Only allowed requests (and `InvalidCiphertextException`) record the attestation fields. Forensics for "PCR4 was tampered with" needs the broker log (`reason=kms-denied, detail=AccessDeniedException`), not CloudTrail alone.

**PCR values around a reboot** (from the CloudTrail events of case 7): PCR0, PCR4 and PCR7 do not change; **PCR8 and PCR9 change**. So the policy can fix only PCR4 and PCR7.

## Phase 2: images and reference values

Environment: the same cluster, Region and instance type; a new node group `eksntpm-p2-prod` (prod image, no SSM) and `eksntpm-p2-tpm` (LAB image, with SSM; only for troubleshooting, T2 and c9). See [phase2-attestable-eks-ami.md](phase2-attestable-eks-ami.md) for the design.

| Image | Purpose | Status |
|---|---|---|
| LAB (first) | Troubleshooting, T2 | Reference value read on the node equals the build-time value |
| prod, build 1 | First prod build | Removed from the approved list |
| prod, build 2 | Second prod build | Removed from the approved list; base of the tampered image |
| prod, build 3 | Data disk with a random key at every boot, PCR13 condition | Removed from the approved list |
| prod, build 4 | **The approved image**: data disk check fixed, containerd depends hard on the data disk | Approved |
| LAB (last) | LAB variant of the same revision as prod build 4 (with SSM), for c9 | Not on the approved list |
| Tampered image ("AMI-B") | The base of prod build 2 with only `cosign.pub` replaced | Never on the approved list |

[measured] The build-time `pcr_measurements.json` equalled the value read on the node bit for bit for the five prod/LAB images. PCR4 was compared on the last LAB image and the tampered image. PCR7 was the same on all images (Secure Boot off) and PCR12 was all zeros. On the prod nodes of builds 3 and 4, PCR13 read on the console was all zeros as well. The phase 2 release key allowed `Decrypt` only for: PCR4 in the approved list (the final image only), PCR12 = 0, PCR13 = 0, principal `eksntpm-p2-node-role`, the source VPC equal to this VPC, and an encryption context `app`. PCR12 and PCR13 being zero is not "no information": [public docs] systemd-stub(7) (v252) measures an overriding command line and credentials into PCR12, and sysext images into PCR13, when Secure Boot is off. Both conditions must stay.

### Phase 2: end-to-end cases (approved image)

| # | Case | Result |
|---|---|---|
| c1 | Image signed with `app=wallet` asks for `wallet` | PASS: 200, sha256 equal |
| c2 | Unsigned image | PASS: 403 `unsigned` |
| c3 | Image signed with another key | PASS: 403 `bad-signature` |
| c4 | `app=web` image asks for `wallet`, then `web` | PASS: `wallet` 403 `kms-denied` / `InvalidCiphertextException`; `web` 200, sha256 equal |
| c5 | KMS directly, no attestation document (operator; the phase 1 `eksntpm-broker-role`) | PASS: `Decrypt` and `ReEncrypt` both `AccessDeniedException` (explicit deny) |
| c6 | Old image | PASS: the effective policy has only the approved PCR4 and only an all-zero PCR13; the older PCR4 values are absent; all Deny statements are present. After the list was switched, the old node got 403 `kms-denied` and the new node got 200 |
| c7 | Reboot the node | PASS: Ready 49 s after the reboot call; a new pod got 200; the CloudTrail `Decrypt` event has a recipient PCR4 equal to the approved reference |
| c8 | The data disk is new at every boot | PASS: `0 83886080 crypt` with a new random key; the containerd root directory (real bind source) had 0 entries after the mount; containerd `Requires=` / `After=` contains `eksntpm-data-disk.service`; the file system UUID changed; the wallet image was pulled again |
| c9 | Data disk content does not survive a reboot (LAB image, SSM) | PASS: marker file absent after the reboot; UUID changed; 0 entries in the containerd root directory after the mount; none of 56 content blobs older than the boot; PCR4 unchanged and equal to the LAB reference |

History: on the previous prod build c1 to c8 passed (its c8 check of the containerd root directory read the wrong path and was fixed afterwards). On the first two prod builds c1 to c7 passed (Ready 37 s after the reboot on the second build). The first two builds formatted the data disk at first boot and reused it, so they had no c8.

### Phase 2: tamper tests

Run with `bash phase2/tests/tamper-p2.sh`.

| # | Case | Result |
|---|---|---|
| T1a | Tampered node image + application signed with the attacker's throw-away key | PASS: 403 `kms-denied` / `AccessDeniedException`. [inferred] The tampered broker accepted the attacker's signature (the reason is `kms-denied`, not a signature error); KMS refused because PCR4 is not on the approved list |
| T1b | The same attacker-signed application on the approved node | PASS: 403 `bad-signature` |
| T1c | The genuine signed wallet on the tampered node | PASS: 403 `bad-signature` |
| T1ct | CloudTrail | PASS: the tampered instance got `AccessDenied` on `Decrypt` of the release key with the node role; the effective policy does not contain the tampered PCR4. A successful `Decrypt` in the same second belongs to Secrets Manager (`alias/aws/secretsmanager`, encryption context `SecretARN`), not to the release key |
| T2 | Change the NodeConfig file on the read-only root of a LAB node, then reboot | PASS (not persistent): the change went to the in-memory overlay, the lower erofs was unchanged, **PCR4 was unchanged while the change was in place**; after the reboot the file was original again |

**Attribution of T1**: KIWI builds are not bit-for-bit reproducible (a random dm-verity salt). So "the PCR4 change comes from the key replacement" is attributed through the build provenance record: the file lists of the tampered and the approved root file system differ only in `cosign.pub` and the file that records its hash, and on the console `cosign_pub_sha256` is the throw-away key. That the tampered image is refused does not depend on this attribution: only the approved build passes. These tests show that an unapproved image is refused. They do not show that the key replacement alone changes PCR4.

### Phase 2: instance type matrix

The launch template of the approved image was copied with only the instance type changed; a temporary node group was created, the console evidence read and a smoke test run; then the node group was deleted. The key policy was not changed.

| Instance type | PCR4 / PCR7 / PCR12 / PCR13 equal to `m8a.large`? | Smoke test |
|---|---|---|
| `c8a.large` (AMD) | Yes, all four | PASS: wallet image gets wallet 200, sha256 equal; web image gets wallet 403 `kms-denied` / `InvalidCiphertextException` |
| `m8i.large` (Intel) | Yes, all four | PASS: same |

On both nodes the broker, containerd, kubelet and the data disk service were active, there was no `amazon-ssm-agent`, the broker had CapEff all zeros and NoNewPrivs 1, and the data disk was `eksntpm-data: 0 83886080 crypt`. On the `c8a.large` boot `set-hostname-imds.service` failed; the node registered with an IP-based host name, was Ready, and the smoke test passed. It was not seen on the other two types and was not investigated. In phase 1 (the re-registered standard AMI) the same PCR4 and PCR7 were read on both types, but the broker was not run there. Only `.large` was tested.

### Phase 2: problems found and fixed

| # | Problem | Fix |
|---|---|---|
| 1 | First LAB node NotReady: the pause image was missing from the new data disk | containerd `ExecStartPost` imports and pins `/etc/eks/pause.tar` |
| 2 | nodeadm read `imds://user-data` | Units that use only `file:///etc/eks/nodeadm.d/`; the NodeConfig is baked into the image |
| 3 | Data disk content could be pre-seeded (format at first boot and reuse) | dm-crypt plain with a random key and `mkfs.xfs` at every boot; containerd depends hard on it; the check after the mount reads the real bind source |
| 4 | zram swap prevents kubelet from starting | zram-generator removed |
| 5 | Broker unit had no hardening and its runtime directory was not preserved | systemd hardening and `RuntimeDirectoryPreserve=yes` |
| 6 | Directory tree hash differed between build host and image | `LC_ALL=C sort` |
| 7 | PCR12 was first thought to carry no information, and PCR13 was not bound | The key policy requires PCR12 = 0 and PCR13 = 0 |
| 8 | First SSM command to a rebooted LAB node stayed Pending | Cancel and send again |

### Phase 2: time of the build steps

[measured] KIWI build 112 to 154 s (six recorded builds). Upload of the 6 GiB image: `dd` about 49 s, snapshot about 6 minutes, 8 to 9 minutes in total. The build host reached SSM Online in about 20 s. A first prod node was Ready about 2 minutes after the node group was created.

## Cleanup test

[measured] `infra/99-cleanup.sh --dry-run` listed 52 tagged resources with 0 errors; `infra/99-cleanup.sh --yes` then deleted all resources of phase 1 and phase 2 with 0 errors. EC2, EKS, IAM, ECR, Secrets Manager, KMS and the objects in the cluster were checked one by one afterwards: nothing was left, and three KMS keys were in the 7-day waiting period. The tag index (`resourcegroupstaggingapi`) kept listing deleted snapshots and volumes for more than 3 minutes. The first run of the script therefore ended with exit code 1 and kept `.state/`; a final step was added that confirms every listed EC2 resource with the matching `describe` call (NotFound counts as deleted), and the re-run passed and removed `.state/`.

## Least-privilege deployment (lp layer)

The lp scripts were run in `ap-northeast-1` with EKS 1.34 and an `m8a.large` node, with an ops role that carried only the ops policies and the boundary. All numbers below are [measured] unless a tag says otherwise; they come from several runs in one account, and each number is one run.

| Item | Result |
|---|---|
| Policies | The ops policy has 46 statements (about 14.4K characters) in three managed policies (21, 15 and 10 statements) and the boundary has 16 statements (about 5.8K of 6144). Access Analyzer `validate-policy` gave 0 ERROR, SECURITY_WARNING, WARNING and SUGGESTION findings for the four policies (v0.9) |
| `lp/00-env-check.sh` | `env-check: 0 failure(s), 0 warning(s)` after the tools were installed and the policies attached |
| Deployment from zero | About 23.5 minutes (one run) and 23 min 50 s (a run with GitHub blocked in DNS Firewall) with 0 `AccessDenied`; a clean redeployment with the final policy took 1453 s (24.2 min) with 0 `AccessDenied`, 0 manual steps and 0 policy changes |
| Second run | 19 steps `SKIP` (`deploy: 19 step(s) skipped, 0 step(s) did work`, about 38 to 39 s); `--dry-run` also shows only `SKIP` |
| Step timing (clean redeployment) | `build` 253 s, `upload` 596 s, `nodegroup` 155 s, `copy-ami` 71 s, `builder` 78 s, `demo-images` 74 s, `source-volume` 83 s, `verify-pcr` 36 s; the other steps under 30 s each |
| First deployment while the policy was completed | The `nodegroup` step took about 22 min because the first node group went to `CREATE_FAILED` for a missing permission; this is not a normal duration |
| Application check | Signed wallet image reads a 200 with a matching sha256; unsigned image 403 `unsigned`; web image asking for wallet 403 `kms-denied`; a secret sealed afterwards (`datasource.password`) without an image rebuild reads a 200 and `p2-wallet` still works |
| `lp/biz/onboard.sh` | First run: signed and sealed 2 secrets, `--check` 200 with matching sha256; second run: all skipped; a second app on the same image, no terminal without a file, and a missing tag each stop the script; interactive input worked; a Deployment from the generated YAML read a 200. The `python3` branch of `--check` was not tested |
| `ENABLE_SSM` switch | `false` to `true`: 32 min, 9 steps redone, 10 skipped, the node was Online in SSM and `send-command` worked, sealed data unchanged; back to `false`: 14 min, PCR4 back to the original value, new node not in SSM; a further run: 19 steps `SKIP` |
| GitHub blocked | With `github.com` and `githubusercontent.com` (and subdomains) blocked in Route 53 Resolver DNS Firewall, the deployment still completed; the query log had no GitHub name from the build host (102 queries) or the node (59 queries). The blocked queries were probes made on purpose from the ops machine |
| Ops machine and Sigstore | With `tuf-repo-cdn.sigstore.dev` blocked, signing with `ci/sign.sh` still succeeded. An ops machine without any Internet access was not tested [inferred] |
| Policy checks | `lp/00-env-check.sh` runs positive and negative probes with `iam:SimulatePrincipalPolicy` (for example a role with the boundary: allowed; a role without the boundary: `implicitDeny`; `iam:PutRolePermissionsBoundary`: `explicitDeny`; `TerminateInstances` on an instance without the tag: `implicitDeny`). `lp/admin/policy-selftest.py` ran the positive and negative cases of the statements, including a union check with the ops policies of the EC2 sample on the same role; against the v0.8 policies the new negative cases failed, as intended |
| Cleanup | `lp/90-cleanup.sh --dry-run`: 25 tagged resources plus 2 roles, 0 errors; `--yes`: 541 s, 0 `AccessDenied`, 0 errors. The first run exited at the last check because of two kinds of resources that no longer existed (a terminated instance, ENIs); after the fix a second run took 44 s and printed `cleanup complete`. An independent read-only check found no resource left (3 KMS keys in `PendingDeletion`) |
| Role removal | `lp/admin/remove-policies.sh --yes` restored the ops role; the boundary was skipped while a role still used it |
| Shared ops role | The two explicit Deny statements of the earlier versions refused the `CreateKey --tags` of the EC2 sample when both sets of policies were on one role (found in a live run of the EC2 sample); v0.8 replaced them with one Allow for keys that carry the prefix tag. `lp/admin/policy-selftest.py` has a union check for this (see the row above) |
| Custom networking | The `nodegroup` step adds the labels with `update-nodegroup-config` to an existing node group; `lp/00-env-check.sh` checks the `aws-node` settings and the ENIConfig (added in v0.7). The package documents give no measurement of a deployment on a cluster with custom networking turned on, so treat this feature as not tested [inferred] |
| Retry after IAM changes | For a few minutes after the policies were attached, single calls were denied (`eks:DescribeCluster`, `ssm:DescribeInstanceInformation`) and recovered by themselves; the scripts retry `AccessDenied` for a limited time (`tests/lp-retry-selftest.sh`: 7 cases) |

## Limits of this test

- One run per case, one account, one Region, one cluster; node groups of size 1. No load test, no multi-AZ test.
- Latency: 16 samples; p95 is the maximum.
- After the later hardening steps only some phase 1 cases were re-run (see "Policy version of each run").
- Phase 1 case 8 (10 recreations) was not re-run on the phase 2 image.
- Not tested: cosign 3.x; IRSA as the credential mode; a rollout of a new node AMI in phase 1 (the policy edit and the multi-value semantics were tested by case 9, replacing the AMI was not); the admission policies in `k8s/guardrails-admission.example.yaml` (checked with a server-side dry run only); a pre-seeded data volume attack; a boot with user data on a phase 2 node; a failed data disk; a pod trying to reach IMDS with hop limit 1; the KMS VPC endpoint condition; instance sizes other than `.large`; Secure Boot with your own keys; `.metal` types (no NitroTPM).
- Phase 2 builds are not bit-for-bit reproducible; the approval applies to the artifact of one build.
- The lp layer: one account, one Region (`ap-northeast-1`), EKS 1.34 and `m8a.large`. Not tested: other Regions and EKS versions (the EKS file list of `phase2/kiwi/eks-files.list` comes from 1.34), an ops machine without Internet access, explicit HTTP proxies, a cluster with VPC CNI custom networking turned on, the node instance type condition for node groups in a Region other than the tested one, and the `python3` branch of `lp/biz/onboard.sh --check`.
