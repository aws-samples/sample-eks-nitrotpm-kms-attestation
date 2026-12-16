# NitroTPM on EKS: security mechanisms and production hardening

This document applies to the lp layer of this sample. Readers: the security team, the platform team, and the people who approve a go-live. How an application is onboarded is in [onboarding-your-application.md](onboarding-your-application.md); how a node is checked is in [node-health-check.md](node-health-check.md). This is sample code for non-production use; this document lists what you would have to add or decide before you used the pattern in production, and it is not a formal assessment.

Evidence tags: **[measured]** observed in a test run, **[public docs]** from AWS or upstream documentation, **[inferred]** reasoning that was not tested.

## 1. What this solution enforces and what it does not

**What it enforces**: a business secret (for example a database password) is handed only to a process that meets all three conditions:
1. It runs on the TPM node group, and the node image (AMI) was not changed: PCR4/12/13 equal the approved values.
2. The image of the container that the process runs in has a valid signature.
3. The `app` in the signature equals the `app` that the secret was bound to when it was sealed.

These three are enforced by the key policy and the encryption context of KMS; the key-broker cannot change them. The key-broker itself is part of the AMI and is also measured by PCR4.

**What it does not enforce** (each point is expanded below):
- Someone who can **run** the signed image does not get the secret: whoever can start a pod with this image and exec into it can read it (section 2.1).
- Misuse by someone who may approve a new PCR4 or change the key policy (section 2.2).
- The protection of the plaintext after it was handed to the application process; that is up to the application (section 2.4).
- A node that is compromised while it runs, with root access (an SSM session counts too). The PCRs measure only the state at boot.

### 1.1 What a PCR is, and which ones this solution uses

A **PCR** (Platform Configuration Register) is one of a set of registers in the TPM. At boot, every time the firmware or the boot loader loads something, it first computes the hash and then "extends" a PCR: new value = hash(old value + hash of the new content). A PCR can only be extended, never overwritten, and it is cleared at reboot. So the value of a PCR after boot is a fingerprint of "what was loaded in this boot, in this order": one changed byte in the loaded content gives a completely different value.

When KMS decrypts, it verifies the attestation document that NitroTPM issues, reads the PCR values from it and compares them with the approved values in the key policy (condition key `kms:RecipientAttestation:NitroTPMPCR<number>`).

The node image of this solution is an Attestable AMI: the kernel, the initrd and the kernel command line are packed into one UKI file; the root file system is protected with dm-verity, and the root hash is in the UKI. The PCRs mean:

| PCR | What it records | Value in this solution | In the release key policy? |
|---|---|---|---|
| PCR0 | Firmware code (provided by the Nitro firmware of AWS) | The same on all instances, a constant [measured: the same on x86 and Arm] | No: it cannot tell images apart |
| **PCR4** | The boot loader that UEFI loads. In this solution it is the whole UKI: the kernel, the initrd, the kernel command line, and the dm-verity root hash inside the initrd | **Different for every build**; it is computed offline at build time and is bit-for-bit equal to the value measured on the node [measured]. The root hash determines every byte of the read-only root, so the key-broker program, the signature verification public key and the cluster join configuration are all counted in PCR4 indirectly | **Yes**: this ties the node to "the image that we approved" |
| PCR7 | Secure Boot policy (whether it is on, and the key databases PK, KEK, db, dbx) | With Secure Boot off it is the same on all instances [measured] | No: it has no discriminating power now. With Secure Boot on and your own keys it could become "anything signed by us is allowed" [measured in an experiment; not enabled in this solution] |
| **PCR12** | What systemd-stub records as "content added from outside the image": the override command line passed through EFI boot parameters, and credentials | All zeros [measured] = no added command line and no credentials | **Yes**: it prevents someone from booting the approved UKI with another kernel command line while PCR4 stays the same [public docs: the systemd-stub documentation; this attack was not tested] |
| **PCR13** | The system extension (sysext) images that systemd-stub records | All zeros [measured] = no added images | **Yes**: it prevents another file system from being layered on top of the image |

In one sentence: **PCR4 proves "which image was started"; PCR12 and PCR13 prove "nothing was added from outside the image at boot".** KMS allows the decrypt only when all three equal the approved values.

Things to know:
- **A different instance type does not matter**: the same image has exactly the same PCR4/7/12/13 on m8a, c8a and m8i [measured], so one policy can cover the three instance families.
- **A rebuilt image has another PCR4**: a KIWI build is not bit-for-bit reproducible, and two builds of the same code have different PCR4 [measured]. What is approved is "the artifact of that build", so after every AMI rebuild the PCR4 must be approved again (the `release-key` step of the deploy script does it, see section 2.2).
- **PCRs show only the state at boot**: if someone changes memory or the root directory while the node runs (writes to the root directory go to memory), the PCRs do not change; they are restored only at reboot [measured, see sections 2.1 and 2.2].
- **Compared with the standard EKS AMI**: the PCR4 of the standard AMI covers only shim and GRUB, not the kernel and the root file system. Two machines with different kernel versions have bit-for-bit equal PCR4 [measured]. This is why this solution uses an Attestable AMI.
- **How to look at them**: on the node run `tpm2_pcrread sha384:4,7,12,13`, or read the boot evidence; the approved value is on the ops machine in `.state/state.env` (`P2_PROD_PCR4`); see section 2.3 of [node-health-check.md](node-health-check.md).

## 2. Risks in order of priority, with hardening

| # | Risk | Priority | Today | Hardening for production |
|---|---|---|---|---|
| 2.1 | Whoever can run the signed image or exec into it gets the secret | **Highest** | Only cluster RBAC; the admission policies exist only as examples and are **not applied** | Tighten RBAC, images without a shell, apply admission policies |
| 2.2 | The ops role and the account administrators are a root of trust | **Highest** | Ops can change the release key policy and approve a new PCR4; root has `kms:*` | Two-person approval, SCP, CloudTrail alarms |
| 2.3 | Who can encrypt, and who can write to Secrets Manager | High | Any identity in the account that has `kms:Encrypt` through IAM can create ciphertext; the ciphertext is not bound to a version | Deny `Encrypt` for others; resource policy on the secrets; alarms |
| 2.4 | Protection of the plaintext inside the application process | High | The application's own job | Do not write it to disk or to the environment; turn off heap dumps |
| 2.5 | Revocation and rollback of signatures | Medium | Signatures do not expire; deleting a signature revokes at once | Control who can push and delete signatures; keep a list of approved digests |
| 2.6 | The signing key is not split by team | Medium | All apps share one signing key and only ops can sign | Change to one key per team if needed (a medium change) |
| 2.7 | Audit | Medium | The key-broker logs every request; CloudTrail records by default but there are no alarms | Configure the alarms listed below |
| 2.8 | Availability and performance | Medium | Depends on KMS, Secrets Manager and ECR; the TPM step queues per node | Read once at start-up; plan the KMS quota |
| 2.9 | Replay | Low | Solved by one-time temporary keys | No extra measure needed |

### 2.1 Whoever can run the signed image gets the secret (the most important point)

**Why**: the key-broker recognizes "which image the container that sent the request uses", not "who started this pod". Someone who may create pods in the namespace `kbdemo` can start a pod with the signed image of trade-svc (with the start command replaced by `sleep`) and exec into it to read the password with curl. Someone who may exec into a running application pod has the same effect.

In addition, to mount the socket directory, the namespace can only use the Pod Security level `privileged`. Without an admission policy, a privileged container can see all devices of the node and read the memory of the node, which is node root.

**Today**:
- lp applies only `k8s/guardrails.yaml`: the namespace label, and a quota that forbids requesting the TPM device.
- The three admission policies in `k8s/guardrails-admission.example.yaml` (only the socket directory may be mounted and it must be read-only; no privileged container, hostPID, hostNetwork, hostIPC or added capabilities; only the key-broker may use the TPM) **are only examples and are not applied**.

**Hardening**:
1. **RBAC**: give `pods/create`, `pods/exec`, `pods/attach`, `pods/portforward` in `kbdemo` (or your own application namespace), and the permissions on Deployments, Jobs and so on that create pods indirectly, only to the release pipeline, not to individuals.
2. **No shell and no debug tools in the application image**: use a base image such as distroless; even someone who can exec cannot run commands. Note that `onboard.sh --check` needs `sh` and `curl` in the image; when you remove them from a production image, confirm through the application log instead.
3. **Apply the admission policies**: change `k8s/guardrails-admission.example.yaml` to your prefix and apply it (needs a cluster administrator; ValidatingAdmissionPolicy is supported from EKS 1.30 [public docs]). Verify it in a test cluster first [not tested here; only `kubectl apply --dry-run=server` on 1.34 was run].
4. **Allow application pods on the TPM nodes only for the right namespaces**: the TPM node has a taint, but anyone can add a toleration to their own pod. An admission policy can restrict that only the pods of named namespaces may carry the `nitrotpm` toleration.

### 2.2 The ops role and the account administrators are a root of trust

**Why**: the assumption "the node image was not changed" holds only if the release key accepts only approved PCR4 values. Approving a new PCR4 is a `put-key-policy` of the deploy script on the release key. So:
- Someone who controls the ops role and the build host can build an AMI with a backdoored key-broker, write its PCR4 into the policy, and open all secrets.
- The `Admin` statement of the key policy gives the account root `kms:*` (to prevent the key from being locked out), so an account administrator who is authorized through IAM can also change the policy (design document, threat T13).

**Hardening**:
1. **Separate "approve a new PCR4" from "build the AMI"**: ops may build, but changing the release key policy needs a second person (for example through a change process, where another role runs `phase2/build/70-release-key.sh`).
2. **SCP**: at the organization level, allow only named roles to run `kms:PutKeyPolicy`, `kms:CreateGrant` and `kms:ScheduleKeyDeletion` on `alias/nitrotpmpoc-*`.
3. **Build host**: turn it on only during the build (lp stops it after the build), give nobody a login, and put the build inputs (the KIWI description, the key-broker code, the public key) under code review. Note that a KIWI build is not reproducible bit for bit; what is approved is "the artifact of that build".
4. **Alarms**: see section 2.7.

### 2.3 Who can encrypt, and who can write to Secrets Manager

**Why**: encrypting needs no TPM attestation, only the permission `kms:Encrypt`. Someone who can encrypt and can write `nitrotpmpoc/p2-*` can:
- **replace**: replace the database password with their own, or put a fake database address into another secret, to lead the application to their own database;
- **roll back**: put an old ciphertext back (for example an old password that was retired). The ciphertext is bound to `app` only, not to a version.

**Note**: `AllowEncryptByKeyAdmin` in the key policy is granted only to the ops role, but the `Admin` statement gives the account root `kms:*`. So an identity in the account that has `kms:Encrypt` through IAM can also encrypt with this key (design document, threat T10).

**Hardening**:
1. In the key policy of the release key, add an explicit Deny of `kms:Encrypt` for all principals other than the ops role (and the encryption pipeline role that you name).
2. Add a Secrets Manager resource policy to `nitrotpmpoc/p2-*`: only the encryption pipeline may `PutSecretValue`, `UpdateSecret` and `DeleteSecret`.
3. To prevent rollback, the version number can also be put into the encryption context (for example `app=trade-svc,ver=3`), and the key-broker checks the version as well. This needs a code change and is not implemented.
4. Who encrypts in production:

| Approach | Fits | What must change |
|---|---|---|
| Ops or the security team encrypts on the ops machine (today) | Test environments, few secrets, infrequent changes | Nothing |
| The release pipeline encrypts | Production | Add the CI role or a "secret administrator" role to `AllowEncryptByKeyAdmin` of the release key policy (change the template that `phase2/build/70-release-key.sh` uses; a small change). The pipeline calls `ci/seal-secret.sh`, and gets the plaintext from your existing password system, or a person types it at release time |
| Periodic rotation | Database passwords that change regularly | After the rotation script changes the password, it encrypts it the same way, writes a new version, and then rolls the application pods |

Example statements for points 1 and 2 [inferred: not tested, not enabled in the test account]. An explicit Deny also binds the account root and administrators, but whoever holds `kms:PutKeyPolicy` can still remove it:

```json
{"Sid": "DenyEncryptExceptSealer", "Effect": "Deny", "Principal": "*", "Action": "kms:Encrypt", "Resource": "*",
 "Condition": {"ArnNotEquals": {"aws:PrincipalArn": "arn:aws:iam::123456789012:role/<sealing-role>"}}}
```

```json
{"Version": "2012-10-17", "Statement": [{"Sid": "DenyWriteExceptSealer", "Effect": "Deny", "Principal": "*",
 "Action": ["secretsmanager:PutSecretValue", "secretsmanager:UpdateSecret", "secretsmanager:DeleteSecret"], "Resource": "*",
 "Condition": {"ArnNotEquals": {"aws:PrincipalArn": "arn:aws:iam::123456789012:role/<sealing-role>"}}}]}
```

Whichever approach you use, combine it with points 1 and 2, so that the identities that can encrypt and write are limited to this one role or a few roles.

### 2.4 Protection of the plaintext inside the application process

After the key-broker has handed out the plaintext, this solution has no influence on it. The application side must:
- keep it only in memory, not write it to disk, not write it to logs, and **not put it in an environment variable** (root on the same node can read `/proc/<pid>/environ`);
- **Java**: turn off heap dumps that write to disk (do not configure `-XX:+HeapDumpOnOutOfMemoryError`, or point it to a location that is not on disk); do not open a remote JMX port; do not put `jcmd` or `jmap` into the production image;
- turn off core dumps (`ulimit -c 0` in the container);
- zero byte arrays when you are done with them. This helps, but a Java String cannot be wiped completely, so do not rely on it.

### 2.5 Revocation and rollback of signatures

**Today**:
- A signature does not expire. The signature of an old image (for example the version in which a vulnerability was found) stays valid, and someone who has deploy permission can roll the application back to the old image, which still gets the secret.
- **How to revoke**: delete the signature object `sha256-<digest>.sig` in ECR. The key-broker does not cache signatures, so the next request fails at once [inferred: this follows from the design; it was not tested separately].
- When the private signing key leaks, change the signing key and the public key with it. The public key is baked into the AMI, so you must rebuild the AMI, approve the new PCR4, and sign all images again.

**Hardening**:
1. Give the permission to push and delete `sha256-*.sig` in ECR only to the signing pipeline.
2. Keep a list of "currently approved digests", and delete the signature of a vulnerable version when you retire it.
3. Monitor the push and delete of signature objects with CloudTrail.

### 2.6 The signing key is not split by team

**Today**: all apps share one signing key (`alias/nitrotpmpoc-sign`), and the key policy of the signing key allows only the ops role to sign (`DenySignExceptSigner`). Ops decides which app each image belongs to. When an image has two valid signatures with different `app`, the key-broker refuses, so signatures cannot be mixed.

**If each team may sign only its own app**: the key-broker must be changed to match a public key per app (an app-to-public-key table baked into the AMI, so adding an application means rebuilding the AMI), and one signing key per team is created, each with a key policy that allows only that team. This is a medium-sized change that needs separate planning.

### 2.7 Audit and alarms

- **CloudTrail, KMS**:
  - A denied `Decrypt` (`AccessDenied`) can mean that the node image was changed, or that someone is probing.
  - These operations are high-risk and should raise an alarm: `PutKeyPolicy`, `CreateGrant`, `ScheduleKeyDeletion`, `DisableKey`.
- **CloudTrail, Secrets Manager**: `PutSecretValue`, `UpdateSecret`, `DeleteSecret`, `PutResourcePolicy` on `nitrotpmpoc/p2-*`; they correspond to the replacement and rollback of section 2.3.
- **CloudTrail, ECR**: push or delete of `sha256-*.sig`, and `SetRepositoryPolicy`; they correspond to the issuing and revocation of signatures.
- **CloudTrail, EKS and EC2**: a change of the launch template or the AMI of the node group. When the node changes its image, PCR4 changes and KMS refuses; still, such a change usually means that somebody is changing the environment.
- **key-broker log**: the number of denials and the reasons (`unsigned`, `kms-denied`, `unknown-caller`). See section 2.2 of [node-health-check.md](node-health-check.md); journald can be collected with the CloudWatch agent or Fluent Bit.
- **SSM**: Session Manager session records exist only with `ENABLE_SSM=true`. A session is root; turning on the session log is recommended.

### 2.8 Availability and performance

- **Dependencies**: a starting pod uses KMS, Secrets Manager and ECR (to read the signature). If any of them is unreachable, a new pod does not get the secret; pods that already run are not affected, because the plaintext is already in memory.
- **Time**: one request takes about 1 second at p50 and about 1.3 seconds at p95 [measured].
- **Queueing**: generating the TPM attestation is serialized per node, so many pods that start at the same time queue up. The concurrent throughput was not measured [inferred].
- **KMS quota**: decrypt requests count against the KMS cryptographic operations quota of the account in the Region [public docs]; estimate it before scaling out or restarting at large scale.
- **Node restart**: the data disk is encrypted and formatted again at every boot, images are pulled again, and data in an emptyDir is lost.
- **Recommendation**: read once at start-up and keep it in memory; do not read it for every application request. If you need frequent reads, evaluate a short cache in the key-broker, at the price that a revocation does not take effect at once.

### 2.9 Replay (solved; listed last)

- For every request the key-broker generates a new temporary RSA key, lets NitroTPM produce an attestation document that carries this temporary public key, and then calls KMS. The result that KMS returns can be opened only with the private key of this temporary public key, which exists only in the memory of the key-broker and is dropped after use. Capturing the attestation document or the KMS response is of no use [measured: this is how the code works, `broker/keybroker/release.py` and `attest.py`].
- **No nonce is used**: a nonce is a challenge mode in which the verifier chooses a value and the other party brings it back. The KMS interface has no such step, and if we added one KMS would not check it. Freshness comes from the one-time temporary key. Whether KMS also checks the time stamp of the attestation document was not confirmed [inferred], but this does not change the conclusion above.
- There is also no token to replay against the key-broker: every request identifies the container, the image and the signature again from the requesting process, and guards against a process id being reused to impersonate.

## 3. Checklist before go-live

- [ ] Permissions to create pods, exec and attach in `kbdemo` (or the application namespace) are given only to the release pipeline (2.1)
- [ ] Production application images have no shell and no debug tools (2.1)
- [ ] The admission policies were verified in a test cluster and applied in production (2.1)
- [ ] Changing the release key policy and approving a new PCR4 needs a second person; an SCP limits `PutKeyPolicy` (2.2)
- [ ] The release key denies `kms:Encrypt` for principals other than the named encryption role; the `p2-*` secrets have a resource policy (2.3)
- [ ] The application does not put secrets into environment variables, logs or disk; Java heap dumps to disk are off (2.4)
- [ ] Permission to push and delete signatures is limited to the signing pipeline; the signature of a vulnerable version is deleted when it is retired (2.5)
- [ ] The CloudTrail alarms of section 2.7 are configured and the key-broker log goes to your log platform (2.7)
- [ ] `ENABLE_SSM=false` in production; if it must be on, the session log is on and `ssm:StartSession` is narrowed by node tag
- [ ] The KMS quota and the queueing time at large-scale start-up were estimated (2.8)
