# Design: releasing a secret only to signed images on attested Amazon EKS nodes

> This is sample code for non-production use. It shows a pattern. It is not a hardened product.
> Evidence tags: **[measured]** = observed in a test run, **[public docs]** = taken from AWS or upstream documentation, **[inferred]** = reasoning that was not tested.
> All measurements come from one run in one account and one Region: `ap-northeast-1`, EKS 1.34, instance type `m8a.large`, plus smoke tests on `c8a.large` and `m8i.large`. See [test-results.md](test-results.md).
> Test case numbers (case 6, case 9 and so on) refer to `tests/e2e.sh` (phase 1) and to `phase2/tests/e2e-p2.sh`, `phase2/tests/tamper-p2.sh` and `phase2/tests/persist-lab.sh` (phase 2, case ids c1 to c9 and T1 to T2). Terms are explained in [glossary.md](glossary.md). The diagrams are also in [diagrams-mermaid.md](diagrams-mermaid.md).
> The document covers the whole repository: the core (broker, cosign signing, KMS policies, `infra/` scripts, the phase 2 node image in `phase2/`) and the least-privilege deployment layer in `lp/` (see "Least-privilege deployment (lp layer)" below). Resource names use the prefix `<PREFIX>`; the `lp/` scripts default to `nitrotpmpoc`, the low-level scripts to the value in `config.env`.
> This document relies only on public AWS documentation and on the measurements of this sample. It describes two phases: phase 1 (standard EKS AMI re-registered with NitroTPM support, broker as a DaemonSet) and phase 2 (self-built Attestable EKS node AMI, broker in the measured read-only root; see "Phase 2: Attestable EKS node AMI" below and [phase2-attestable-eks-ami.md](phase2-attestable-eks-ami.md)).

## Goals and non-goals

**Goal**: on Amazon EKS, hand a secret only to a container image that **you** signed and that runs on an attested node, and leave auditable evidence for every release. This is for users who already have an Amazon EKS cluster.

- **AWS** provides the proof that the node is an approved node: the NitroTPM attestation document is signed by Nitro, and AWS KMS decides by the PCR values.
- **You** provide the authority of the signature (who may sign, which image is signed as which application) and the security of the image content itself.

**Non-goals** (not done in this sample):
- Integrity of the image while it runs (a TPM covers load time only).
- Admission control, for example Kyverno or Ratify (recommended for production; see "Known gaps and phase 2").
- Several clusters or several Regions.
- A revocation service for signing keys (key rotation or a digest deny list replaces it; see "Known gaps and phase 2").

## Threat model

The table has only the outcome. The handling and the evidence of each row are in the notes with the same number below the table.

| # | Threat | Outcome |
|---|---|---|
| T1 | An unsigned or tampered image asks for a secret | Refused by the broker (cases 2, 3) |
| T2 | An image signed as application A asks for the secret of application B | Refused by KMS (case 4) |
| T3 | Bypass the broker and call KMS directly with the broker's IAM credentials | Refused by KMS (case 5) |
| T4 | The node boot loader is changed, or a PCR is extended at run time | Refused by KMS (case 6) |
| T5 | An administrator grants `kms:Decrypt` to another IAM principal | Refused by KMS |
| T6 | The broker credentials leak, or the broker role is associated with another cluster or service account | Another cluster or service account cannot assume the role; **a residual risk remains** |
| T7 | Use ReEncrypt to move the ciphertext to another key | Refused by KMS |
| T8 | An account administrator signs an arbitrary image as `app=wallet` with the sign key | Refused by KMS; **the policy can be rewritten** |
| T9 | Kubernetes RBAC or admission is abused | **Inside the trust boundary**; relies on RBAC and admission |
| T10 | Seal a key of the attacker's choice in place of the ciphertext of `app=wallet` | **Not prevented**; hardening is recommended |
| T11 | The node is compromised at run time and the attacker gets root | **Beyond what this sample can do** |
| T12 | The broker image or the verification public key is replaced on the node | **Not detected in phase 1**; phase 2 closes it |
| T13 | Someone with `kms:PutKeyPolicy` rewrites a key policy | **Not prevented**; alarms and an SCP |
| E1 | The ops role of the lp layer gives itself more permissions | Refused: roles need the permissions boundary, the boundary cannot be changed or removed (explicit Deny) |
| E2 | The ops role changes or tags a resource of someone else, or a name collides | Refused by the tag and name conditions; the scripts check the tag before they use a resource |
| E3 | The ops role creates its own node group with any launch template | **Not prevented**; the node role is capped by the boundary and the release key still needs PCRs |

**Notes**:

- **T1**: the broker verifies the signature, and the signature binds the image digest.
- **T2**: the signature carries `app=`; KMS enforces the match through the encryption context. The broker makes no authorisation decision.
- **T3**: the key policy has an explicit Deny; a request without an attestation document is refused.
- **T4**: KMS compares the PCRs. Case 6 simulates a changed boot chain by extending PCR4 at run time. [measured] PCR4 of the standard AMI covers only the boot loader, not the kernel, and not user data or the root file system (see "Known gaps and phase 2").
- **T5**: the Deny statements of the key policy apply to every principal (`Principal: *`); a further Deny refuses `Decrypt` for every principal except the key-broker role.
- **T6**: the trust policy of the role requires the Pod Identity session tags `eks-cluster-arn` = this cluster and `kubernetes-namespace` / `kubernetes-service-account` = `key-broker`. The Allow statement and `DenyDecryptOutsideCluster` of the release key require `aws:PrincipalTag/eks-cluster-arn` = this cluster. [public docs] "Another cluster or service account cannot assume the role" follows from the policy conditions and was not tested with another cluster. [measured] The conditions are in effect: after they were added, cases 1, 4 and 5 still passed. **The PCR values do not bind account, cluster or VPC**: a stolen temporary credential, used together with a TPM instance of any approved AMI, may still decrypt while the credential is valid. [inferred] For production add a KMS VPC endpoint and an `aws:SourceVpce` condition.
- **T7**: the key policy explicitly denies `kms:ReEncryptFrom` for every principal (ReEncrypt cannot carry an attestation document).
- **T8**: the key policy of the sign key explicitly denies `kms:Sign` for every principal except the signer (`DenySignExceptSigner`). [public docs] This follows from the evaluation rules of an explicit Deny; the sample has only one signer identity and this was not tested with a second principal. [measured] The policy is in effect and the signer can still sign. **Whoever holds `kms:PutKeyPolicy` can still rewrite the policy (T13).**
- **T9**: whoever can create a pod in the namespace `key-broker`, or `exec` into one, can start a pod with the service account `key-broker` and get the broker credentials; if it also requests `devic.es/tpmrm` on the TPM node it can attest and decrypt with any `app` context, which equals getting every plaintext. A pod that can request the TPM device can extend a PCR so that releases fail. Whoever can use a hostPath is equivalent to node root. Client pods need a hostPath, so a client namespace can only use Pod Security `privileged`, and `privileged` allows privileged pods: a privileged container sees `/dev/tpmrm0` without requesting `devic.es/tpmrm` (this bypasses the quota) and can read the broker's projected token. Handling: cluster RBAC (see the trust assumptions in the README, section "Measured results and limits"); [measured] `kbdemo` has a ResourceQuota `devic.es/tpmrm=0` (`k8s/guardrails.yaml`); [inferred] `k8s/guardrails-admission.example.yaml` is an example ValidatingAdmissionPolicy (its third policy forbids privileged pods, host namespaces and added capabilities in client namespaces); it was only checked with a server-side dry run and was not enabled on a shared cluster.
- **T10**: whoever holds `kms:Encrypt` on the release key and `PutSecretValue` on the secret can seal a key of his own choice. The `kms:*` of the account root lets every IAM-authorised administrator encrypt, so this sample cannot prevent it. [inferred] Recommended: Deny `kms:Encrypt` for every principal except the sealing principal, add a resource policy to the secrets, and alarm on both calls.
- **T11**: root can impersonate the broker. Mitigation: remove the operator channel and use a dedicated node group (see "Known gaps and phase 2").
- **T12**: PCR4 of the standard EKS AMI does not cover the root file system or container images. Phase 2 closes this with an Attestable AMI ([measured] replacing only the verification public key makes KMS refuse; see "Known gaps and phase 2" and "Phase 2: Attestable EKS node AMI").
- **T13**: the account root keeps `kms:*` so that the key cannot be locked out. Alarm on `PutKeyPolicy` in CloudTrail and limit who can change it with an SCP (see "Known gaps and phase 2").

- **E1 to E3** (lp layer, see "Least-privilege deployment (lp layer)" and `lp/policy/README.md`): E1: `iam:CreateRole` is allowed only for two fixed role names and only with the boundary `<PREFIX>-boundary`; `iam:AttachRolePolicy` only for four AWS managed policies; `iam:PassRole` only for the two roles; two explicit Deny statements stop changes to the boundary and to the boundary of any role. E2: changes need `aws:ResourceTag/Project=<PREFIX>`, creation needs `aws:RequestTag/Project=<PREFIX>`, EC2 resources can be tagged only at creation, and tagging of KMS keys and EKS resources afterwards is limited; name prefixes limit roles, aliases, secrets and repositories. E3: ops controls the launch template, AMI, user data, labels and taints of the node group it creates, and the node receives the DaemonSet pods of the cluster; restrict this on the cluster side if a DaemonSet holds sensitive content.

A Decrypt without a valid attestation document is refused for every principal, including account administrators; only the key-broker role can decrypt ([measured] case 5 and the check of the key policy after deployment).

## Architecture

> The three diagrams of this section are Mermaid diagrams; they are also in [diagrams-mermaid.md](diagrams-mermaid.md).

### Deployment view

The "Your CI / security team" box holds the things prepared once (signature, ciphertext). The "EKS node" box shows the calls made when a secret is fetched. The "AWS managed services" box holds ECR, KMS, Secrets Manager and CloudTrail, which both sides use.

```mermaid
flowchart LR
  subgraph CI["Your CI / security team"]
    build["Build pipeline"]
    sign["cosign sign<br/>-a app=#lt;app name#gt;"]
    seal["seal-secret<br/>KMS Encrypt, EC app=#lt;app name#gt;"]
  end

  subgraph AWS["AWS managed services"]
    ecr[("Amazon ECR<br/>images + .sig signatures")]
    signkey["AWS KMS sign key<br/>ECC P-256"]
    relkey["AWS KMS release key (symmetric)<br/>key policy: PCR4/7 + app context"]
    sm[("Secrets Manager<br/>ciphertext only")]
    ct["CloudTrail<br/>audit of attestation fields"]
  end

  subgraph NODE["EKS node (TPM AMI, dedicated node group, taint nitrotpm=true)"]
    app["Application pod<br/>(signed image)"]
    broker["key-broker DaemonSet<br/>built-in cosign.pub"]
    cri["containerd / CRI"]
    tpm["NitroTPM<br/>/dev/tpmrm0"]
  end

  build -->|push image| ecr
  sign -->|kms:Sign| signkey
  sign -->|push signature| ecr
  seal -->|kms:Encrypt| relkey
  seal -->|write ciphertext| sm

  app -->|"UDS GET /v1/secrets/#lt;name#gt;"| broker
  broker -->|look up the caller's image digest| cri
  broker -->|fetch signature| ecr
  broker -->|nitro-tpm-attest| tpm
  broker -->|fetch ciphertext| sm
  broker -->|"Decrypt (Recipient=attestation document, EC app=app from the signature)"| relkey
  relkey -.->|records| ct
```

### Sequence of one secret fetch

The two `alt` branches are the two gates: a wrong signature is refused by the broker; a wrong PCR or app is refused by KMS.

```mermaid
sequenceDiagram
  autonumber
  participant P as Application pod
  participant B as key-broker
  participant C as containerd (CRI)
  participant E as Amazon ECR
  participant T as NitroTPM
  participant S as Secrets Manager
  participant K as AWS KMS release key

  P->>B: GET /v1/secrets/wallet (UDS)
  B->>B: SO_PEERCRED -> PID -> cgroup -> container ID
  B->>C: crictl inspect / inspecti
  C-->>B: repo@sha256:#lt;digest#gt;
  B->>E: GET #lt;repo#gt;:sha256-#lt;digest#gt;.sig
  E-->>B: payload + signature
  B->>B: verify with the built-in cosign.pub, check digest / repo, read app
  alt unsigned or signature check fails
    B-->>P: 403 unsigned / bad-signature
  end
  B->>S: GetSecretValue(wallet)
  S-->>B: KMS ciphertext
  B->>B: generate a temporary RSA-2048 key pair
  B->>T: flock + clean up leftovers -> nitro-tpm-attest --public-key
  T-->>B: attestation document (signed by Nitro, PCR0-23 + temporary public key)
  B->>K: Decrypt(ciphertext, Recipient=attestation document, EncryptionContext app=app from the signature)
  alt PCR not on the approved list / app does not match / no attestation document
    K-->>B: AccessDenied (explicit Deny)
    B-->>P: 403 kms-denied
  else released
    K-->>B: CiphertextForRecipient (CMS, encrypted to the temporary public key)
    B->>B: openssl cms -decrypt (temporary private key, tmpfs, deleted after use)
    B-->>P: 200 plaintext (in memory only)
  end
```

### Chain of trust and responsibilities

Each link depends on the one above it. The orange link is the known gap of phase 1.

```mermaid
flowchart TB
  R["Nitro hardware root of trust<br/>the attestation document is signed by Nitro and cannot be forged"]
  N["The node is trusted<br/>PCR4/PCR7 = the approved node AMI"]
  B["The broker is trusted<br/>verification logic + built-in public key<br/>WARNING: not measured in phase 1"]
  I["The image is trusted<br/>your signature binds digest and app"]
  K["The secret goes only to this app<br/>KMS encryption context must match"]

  R -->|KMS checks| N
  N -->|"Phase 2: the Attestable AMI puts the broker into the PCRs"| B
  B -->|cosign verification| I
  I -->|"EC app=app from the signature"| K

  classDef aws fill:#E8F0FE,stroke:#4A6FA5,color:#1A1A1A
  classDef owner fill:#E6F4EA,stroke:#3C8D5A,color:#1A1A1A
  classDef gap fill:#FFC078,stroke:#E8590C,stroke-width:2px,color:#1A1A1A
  class R,N,K aws
  class I owner
  class B gap
```

Legend: blue is guaranteed by AWS (Nitro / KMS); green is guaranteed by you (who may sign, and the security of the image content); orange is the known gap of phase 1 (see "Known gaps and phase 2").

**Chain of trust**: Nitro-signed PCRs (the node is trusted) -> the broker (verifies signatures) -> your signature (the image is trusted and fixes the app) -> the KMS encryption context (only the ciphertext of this app can be decrypted).

**The final gate is KMS, not the broker.** The broker does not decide whether an app may get a secret. It passes the app from the signature unchanged as the encryption context to KMS. So even if the ConfigMap mapping of the broker is wrong (the secret name of application B is pointed to by a request of application A), application A cannot decrypt the ciphertext of application B. The precondition is that the broker itself was not replaced: a replaced broker can call KMS with any app (see "Known gaps and phase 2", item 1).

## Components and interfaces

### key-broker

Python 3, base image Amazon Linux 2023.

- **How it runs** (phase 1):
  - A DaemonSet whose nodeSelector requires both `nitrotpm=true` and `eks.amazonaws.com/nodegroup=<PREFIX>-tpm` (on a shared cluster it lands only on the node group of this sample), and which tolerates the taint `nitrotpm=true:NoSchedule`.
  - `hostPID: true`, to map the peer PID to a container.
  - It mounts the containerd socket, `/dev/tpmrm0` (handed out by the device plugin) and the hostPath `/run/key-broker` (UDS and lock file).
  - [measured] Container `securityContext`: `privileged: false`, `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, `capabilities.drop: ["ALL"]`, `seccompProfile: RuntimeDefault`, running as uid 0 (the containerd socket and `/dev/tpmrm0` belong to root, so no capability is needed). The broker process had `CapEff=0`, `NoNewPrivs=1`, `Seccomp=2`.
  - Note: `readOnly` on the socket mount has no effect. After `connect()` the whole containerd API can be called, so the broker in practice holds the complete containerd API, **which is equivalent to node root**. This is why the broker image must be trusted and pinned by digest, and why phase 2 moves it into the measured root file system. An optional hardening is an intermediate proxy that allows only read-only CRI calls.
- **Image content**: `aws-nitro-tpm-tools` (provides `nitro-tpm-attest`), `tpm2-tools` (for cleanup), `crictl`, `openssl`, and the verification public key `/etc/key-broker/cosign.pub`.
- **IAM**: a dedicated role, bound through EKS Pod Identity. IRSA can be used instead, but not as is: the trust policy must be replaced by OIDC federation (`sub` = `system:serviceaccount:key-broker:key-broker`, plus `aud`); IRSA sessions have no `eks-cluster-arn` principal tag, so the release key must drop the statement `DenyDecryptOutsideCluster` and the `aws:PrincipalTag/eks-cluster-arn` condition of the Allow statement (`CRED_MODE=irsa infra/50-kms.sh release-update`; see the README, section "Usage") ([inferred] not tested). The permissions are only:
  - `kms:Decrypt` on the release key;
  - `secretsmanager:GetSecretValue` on the ciphertexts;
  - read-only ECR.
- **Interface**: HTTP on the UDS `/run/key-broker/sock/broker.sock`.

| Request | Success | Failure |
|---|---|---|
| `GET /v1/secrets/<name>` | `200`, the body is the plaintext | `403 {"reason": "unsigned" \| "bad-signature" \| "kms-denied" \| "unknown-caller", ...}`; `404 unknown-secret`; `502 registry-error`; `500 tpm-error` / `internal` |
| `GET /healthz` | `200 ok` (only means that it is listening; TPM and KMS are not checked) | - |

- **Configuration** (ConfigMap `key-broker-config`): `secrets` maps `<name>` to the Secrets Manager secret ID (the KMS ciphertext is in `SecretBinary`). This configuration **takes no part in authorisation**: if it is tampered with, the worst case is that the wrong ciphertext is fetched, and KMS cannot decrypt the wrong ciphertext.
- **Caller identification**:
  1. `SO_PEERCRED` gives the peer PID.
  2. The 64-character hexadecimal container ID is taken from `/proc/<pid>/cgroup`.
  3. `crictl inspect` gives the image reference and `crictl inspecti` gives `repoDigests`.

  [measured] Format (containerd 2.3.5, crictl v1.34.0): `.status.imageRef` of `crictl inspect` is `<repo>@sha256:<manifest digest>` and the broker uses it directly. `imageRef` / `image.image` of `crictl ps` is the image config ID (`sha256:...`) and cannot be used for verification. Only when `imageRef` has no `@sha256:` does the broker fall back to `repoDigests` of `crictl inspecti`, and then it requires the same repo. With cgroup v2 the peer's `/proc/<pid>/cgroup` looks like `0::/.../cri-containerd-<64 hex>.scope`.

  A failed identification is always `403`. [measured] Protection against PID reuse (implemented): the time is noted and `SO_PEERCRED` is read at `accept()`; a process that started after the accept is treated as PID reuse; container ID and process start time are read before and after the image lookup and must be equal; every connection has a 5-second timeout, so a caller cannot hold a connection open and pick the moment.
- **Signature verification** (no external service such as Rekor; can be done offline):
  1. Fetch the manifest `<repo>:sha256-<digest>.sig` with the ECR credential. The ECR credential is sent only to host names of ECR form that are in the allow list `KB_REGISTRY_HOSTS` (set to the ECR of this account and Region); for an image from any other host no request is sent and the result is `unsigned`.
  2. Take the payload layer and the annotation `dev.cosignproject.cosign/signature`.
  3. Verify the ECDSA-P256 signature with the built-in public key.
  4. Check that `critical.image.docker-manifest-digest` of the payload equals the caller's digest and `critical.identity.docker-reference` equals the caller's repo.
  5. Read `optional.app`.

  One passing signature in the list is enough ([measured] a `.sig` with 2 signatures: both verified). Exception: if several valid signatures disagree on `app`, the result is `bad-signature` and nothing is released ([measured] unit test `broker/tests/test_cosignverify.py::test_verify_any_conflicting_apps_is_bad_signature`).

  [measured] In a payload made by cosign v2.6.5, `docker-reference` is the **repository name without tag and digest**, for example `<account>.dkr.ecr.<region>.amazonaws.com/eksntpm-demo`, and it equals, character for character, the `imageRef` of `crictl inspect` without `@sha256:...`:

  ```json
  {"critical":{"identity":{"docker-reference":"<account>.dkr.ecr.ap-northeast-1.amazonaws.com/eksntpm-demo"},
               "image":{"docker-manifest-digest":"sha256:d78ec30f..."},"type":"cosign container image signature"},
   "optional":{"app":"wallet"}}
  ```
- **Attestation and decryption** ([measured]; the same flow as the tested one):
  1. Take the host lock `flock /run/key-broker/tpm.lock`; first clean up leftover handles and NV indexes in the owner range; then run `nitro-tpm-attest --public-key <temporary RSA-2048 DER>` with `TPM_DEVICE=/dev/tpmrm0`.
  2. Call KMS `Decrypt` with `Recipient={RSAES_OAEP_SHA_256, attestation document}` and `EncryptionContext={"app": <app from the signature>}`.
  3. Decrypt `CiphertextForRecipient` with `openssl cms -decrypt` and the temporary private key. The temporary private key is in tmpfs and deleted after use.
- **Log**: one JSON line per request: PID, container ID, image digest, app, result, reason, time (`ms`). No plaintext is printed ([measured] grep of the broker log for both plaintexts: 0 hits).
- **Timing** ([measured], `m8a.large`):

  | Request type | Count | p50 | p95 | Max |
  |---|---|---|---|---|
  | Allowed (full flow: identification + signature + attestation + KMS Decrypt) | 16 | 992 ms | 1281 ms | 1281 ms |
  | Refused by KMS (same flow up to KMS) | 3 | 878 ms | 954 ms | 954 ms |
  | Refused by the broker (`unsigned` / `bad-signature`; TPM and KMS not touched) | 2 | 86 ms | 171 ms | 171 ms |

  The scope is all requests of the full end-to-end run. p50 and p95 use the nearest-rank method; **with 16 samples p95 is the maximum**, and 1281 ms was the first request after the node reboot. One request, broken down (probes inside the same lock): generating the temporary RSA-2048 key 102 ms, cleanup + `nitro-tpm-attest` 489 ms, attestation document 5208 bytes. Attestations on one node are serialised by `flock`, so [inferred] the release throughput of a node is about 1 request per second (computed from one request; no load test).

### KMS keys

| Key | Type | Use | Policy |
|---|---|---|---|
| sign key | asymmetric ECC_NIST_P256, SIGN_VERIFY | cosign signatures | below |
| release key | symmetric | encrypts your secrets | below |

Policy of the **sign key**:

1. `Admin`: account root `kms:*`, so the key stays manageable.
2. The signer (in this sample the operator who runs `infra/50-kms.sh sign`, who also acts as the CI signing role) may `kms:Sign`, `kms:GetPublicKey` and `kms:DescribeKey`.
3. `DenySignExceptSigner`: `Principal: *`, `kms:Sign`, condition `"ArnNotEquals": {"aws:PrincipalArn": "<signer ARN>"}`; so even account administrators cannot sign.

For an existing key the policy is updated with `infra/50-kms.sh sign-update` ([measured]). **Whoever holds `kms:PutKeyPolicy` can rewrite this policy.**

Policy of the **release key** ([public docs] condition keys: [conditions-nitro-tpm](https://docs.aws.amazon.com/kms/latest/developerguide/conditions-nitro-tpm.html); [measured] the explicit Denies are needed):

1. `Admin`: account root `kms:*`, so the key stays manageable.
2. `AllowEncrypt`: the key administrator role may `kms:Encrypt`.
3. `AllowAttestedDecrypt`: the `key-broker` role may `kms:Decrypt` if `NitroTPMPCR4` and `NitroTPMPCR7` are both on the approved list.
4. `DenyDecryptWithoutApprovedPCR4` / `...PCR7`: **`Principal: *`**, `kms:Decrypt`, condition `StringNotEqualsIgnoreCase`. When a request has no attestation document the condition key does not exist, and the Deny also matches.
5. `DenyDecryptWithoutAppContext`: `Principal: *`, `kms:Decrypt`, condition `"Null": {"kms:EncryptionContext:app": "true"}`: refuse when the request has no `app` encryption context.
6. `DenyReEncryptFrom`: `Principal: *`, `kms:ReEncryptFrom`, no condition. ReEncrypt cannot carry an attestation document (it has no `Recipient` parameter). Without this Deny, a principal with `kms:ReEncryptFrom` could move the ciphertext to a key it controls and decrypt it there, bypassing the PCR check.
7. `DenyDecryptExceptBrokerRole`: `Principal: *`, `kms:Decrypt`, condition `"ArnNotEquals": {"aws:PrincipalArn": "<key-broker role ARN>"}`. Reason: the PCR values prove only that the node runs the approved AMI; they do not bind a node or a cluster. Without this statement every instance that booted the approved AMI and whose IAM allows Decrypt could decrypt. [measured] After it was added, cases 1, 4 and 5 passed again.
8. `DenyDecryptOutsideCluster`: `Principal: *`, `kms:Decrypt`, condition `"StringNotEquals": {"aws:PrincipalTag/eks-cluster-arn": "<this cluster ARN>"}`; statement 3 (`AllowAttestedDecryptByBroker`) has the same `StringEquals` condition. Reason: statement 7 limits the role but not the cluster the credentials come from. EKS Pod Identity puts the tag `eks-cluster-arn` on the session ([measured] it is in `requestParameters.tags` of the CloudTrail `AssumeRole` event), and these two statements make KMS accept only credentials issued by Pod Identity of this cluster. [measured] After they were added, cases 1, 4 and 5 passed again.

The trust policy of the broker role (`infra/30-iam.sh`) is limited by the Pod Identity session tags in the same way: `aws:RequestTag/eks-cluster-arn` = this cluster ARN, `aws:RequestTag/kubernetes-namespace` = `key-broker`, `aws:RequestTag/kubernetes-service-account` = `key-broker` ([public docs] [Pod Identity trust policy](https://docs.aws.amazon.com/eks/latest/userguide/pod-id-role.html); [measured] in effect).

The approved list can hold several values, for rolling upgrades of the node AMI: add the new value first, remove the old one later. [measured] Several values are treated as OR (case 9): with PCR4 list `[real, fake]` the request is released; with `[fake]` only, KMS refuses; after the restore it is released again, and the policy equals the original after normalisation. Case 9 of `tests/e2e.sh` waits 60 seconds after every `put-key-policy` (`infra/50-kms.sh` itself does not wait), and the first request after that was judged by the new policy ([measured] 3 times); shorter waits were not tested, so plan with "about 1 minute until a policy change takes effect".

**PCR reference values**: the standard EKS AMI cannot be computed offline, so phase 1 reads it from the first node (`infra/41-read-pcrs.sh` reads once in each of two separate pods and writes PCR4 and PCR7 to the state only if both reads are equal), and `infra/50-kms.sh release` writes it into the policy; later changes of the list use `infra/50-kms.sh release-update` (`EXTRA_PCR4` / `EXTRA_PCR7` add new values). This means that **"the first node is trusted" is a precondition**; phase 2 computes the reference at build time (see "Known gaps and phase 2").

**Only PCR4 and PCR7 are fixed**: [measured] PCR0, PCR4 and PCR7 are the same before and after a reboot, while PCR8 and PCR9 change (`attestationDocumentNitroTpmPCR8` / `PCR9` differ in the CloudTrail events of two releases before and after the reboot). So the policy cannot fix PCR8 or PCR9.

### CI side

- `ci/sign.sh <repo>@<digest> <app>` runs `cosign sign --key awskms:///<sign-key-arn> -a app=<app> --tlog-upload=false`. [measured] The sample used cosign v2.6.5, which writes the 2.x `.sig` tag format; the broker reads only this format. cosign 3.x writes a new bundle format by default, which the broker cannot read; [inferred] to write the old format cosign 3.x may need `--new-bundle-format=false --use-signing-config=false`. This was not tested, so use cosign 2.6.x (see the README).
- `ci/seal-secret.sh <name> <app> <plaintext-file>`: KMS `Encrypt` (encryption context `app=<app>`); the ciphertext is written to Secrets Manager.

**ECR tag immutability and the `.sig` exception**: cosign 2.x puts all signatures of an image under one tag `sha256-<hex>.sig`. Adding a second signature, re-signing, or signing again with another key overwrites this tag. [measured] Signing again with the same key and the same annotation: cosign finds that the signature exists and does not overwrite the tag (the `.sig` digest is unchanged); a different payload or annotation (an extra `-a` annotation, or another key) appends a second signature and overwrites the tag. If the repository is plain `IMMUTABLE`, ECR refuses the overwrite, and neither "one valid signature is enough" nor key rotation works. So the repositories of this sample use `--image-tag-mutability IMMUTABLE_WITH_EXCLUSION --image-tag-mutability-exclusion-filters filterType=WILDCARD,filter='sha256-*.sig'`: image tags stay immutable and only the signature tag can be overwritten (`infra/40-ecr-build.sh` sets this when it creates a repository; for an existing repository use `put-image-tag-mutability`). The broker always fetches the image by digest and derives the `.sig` tag from the digest, so an overwritten signature tag does not make it trust another image. An alternative is `COSIGN_REPOSITORY=<separate mutable repository>`, which stores the signatures in another repository, but then the broker would have to read the signatures there. **The broker of this sample does not support this**; it reads only the `.sig` tag in the repository of the image.

## Error handling

- **Refuse by default**: when identification or signature verification fails, or KMS refuses, the broker returns `403` with a reason code (`unknown-caller`, `unsigned`, `bad-signature`, `kms-denied`), does not fall back and does not retry a KMS refusal. Other failures also release nothing, only the status code differs: an error reaching the image registry while fetching signatures is `502 registry-error`; a failed TPM attestation is `500 tpm-error`; other KMS errors and exceptions of the broker are `500 internal`; an unknown name is `404 unknown-secret`.
- **TPM errors**: before every attestation, leftover TPM handles are cleaned up (`broker/tpm-scrub.sh`, for handle exhaustion errors such as `0x14c` and `0x14b`); after a failure the broker cleans up again and retries once; if it still fails, `500 tpm-error`. `/healthz` only says that the service is listening and always returns `200 ok`; it does not reflect the TPM state. [inferred] Base alarms on `reason=tpm-error` in the broker log (log format: see "key-broker").
- **No signature found**: when ECR returns 404 the reason code is `unsigned`; on a network error it is `registry-error`. They are kept apart because the first is an attack signal and the second is an availability problem.

## Test cases (`tests/e2e.sh`)

[measured] All passed (9 of 9, plus a re-test of case 1 after the reboot). Raw results and details: [test-results.md](test-results.md).

| # | Case | Expected | Observed |
|---|---|---|---|
| 1 | An image signed with `app=wallet` asks for the secret `wallet` | 200, correct plaintext | 200, sha256 equal to the plaintext |
| 2 | An unsigned image asks | 403 `unsigned` | 403 `unsigned` |
| 3 | An image signed with another key asks | 403 `bad-signature` | 403 `bad-signature` |
| 4 | An image signed with `app=web` asks for `wallet` | 403 `kms-denied` (refused by KMS, not by the broker) | 403 `kms-denied`, KMS returned `InvalidCiphertextException` (this is what KMS reports for a wrong encryption context, not AccessDenied); the same image asking for `web` got 200 |
| 5 | Call KMS Decrypt directly with the `key-broker` credentials, no attestation document | `AccessDeniedException` | Decrypt and ReEncrypt both gave `AccessDeniedException` (explicit deny in a resource-based policy) |
| 6 | Ask after extending PCR4 on the node | 403 `kms-denied` until the node reboots | After the extend: 403 (`AccessDeniedException`); after the reboot PCR4/PCR7 were back at the reference and the result was 200 |
| 7 | CloudTrail | Allowed Decrypt events carry attestation fields | 16 allowed events carry `attestationDocumentNitroTpmPCR*` with PCR4 equal to the reference; cases 5 and 6 each have 1 AccessDenied event, but **denied events carry no attestation fields** (see "Known gaps and phase 2", item 5) |
| 8 | Delete and recreate the application pod and the broker pod 10 times | Case 1 still passes (no resource leak) | 10 of 10 gave 200; `tpm-error` 0 in the broker log |
| 9 | Several values in the approved PCR4 list | `[real, fake]` released; `[fake]` refused; released again after the restore | Several values are treated as OR; the policy equals the original after the restore |

The unit tests (pytest, no cluster needed) cover: cgroup parsing; verification of the signature payload (with a locally generated P-256 key, and with a sample that reproduces a real cosign v2.6.5 payload layout: the account replaced by the placeholder 123456789012 and re-signed with a throw-away P-256 key); mapping of reason codes; PID reuse; the ECR host allow list; retry after TPM cleanup; the KMS request parameters (Recipient + encryption context); HTTP over the UDS. [measured] 64 passed (they also cover the `secret_prefix` mapping). Two of them check that several valid signatures with different `app` give `bad-signature` and the broker does not pick one (`verify_any`); the broker image that was deployed during the end-to-end run was older than this change, so the end-to-end cases do not cover it.

## Known gaps and phase 2

1. **The broker and the public key are not measured.** After the standard EKS AMI is re-registered as a TPM AMI, PCR4 covers only the boot loader (shim / GRUB). [measured] It does not even cover the kernel (two machines with different kernel versions have the same PCR4), much less the root file system, and not the broker image pulled from ECR. KMS cannot see a replaced broker image or a replaced public key on the node; and since the broker holds the containerd socket, which is equivalent to node root, a replaced broker does more harm.
   - **Phase 2 (measured)**: build an Attestable EKS node AMI (UKI + dm-verity read-only root, [public docs] Attestable AMI documentation), put the broker binary and the public key into the read-only root file system and run the broker as a systemd service. In the test the approved image passed the end-to-end cases c1 to c8, and c9 (data disk content does not survive a reboot) passed on a LAB image of the same revision; PCR4, PCR7, PCR12 and PCR13 were equal on `m8a.large`, `c8a.large` and `m8i.large`. PCR4 covers the broker and the public key, the reference value is computed offline at build time and equals the value read on the node bit for bit, and replacing only the verification public key in the image makes KMS refuse. The data disk (container image layers, kubelet state) is not measured, but it is re-encrypted with a new random key and formatted at every boot, so content left by a previous boot is unusable. The key policy also binds PCR12 = 0 (no overriding command line and no credentials) and PCR13 = 0 (no sysext or extension image); both conditions must stay. Limits: changes made while the node runs are not reflected in PCR4 before a reboot; PCR4 cannot be reproduced bit for bit; node root, the containerd socket and Kubernetes RBAC / admission stay trust boundaries; whoever can `iam:PassRole` the phase 2 node role, change the phase 2 launch template or node group, or register images is inside the trust boundary too. See [phase2-attestable-eks-ami.md](phase2-attestable-eks-ami.md).
2. **Root on the node** can impersonate the broker and read process memory. Mitigation: in production do not open SSM or SSH on the node group (the test environment had SSM on: `ENABLE_SSM`); isolate with a taint and schedule only these workloads; the read-only root of phase 2 raises the bar.
3. **Revocation of the signing key.** The sample supports one public key. To revoke: rotate the key and publish a new broker, or keep a digest deny list in the configuration.
4. **Admission control.** The sample verifies signatures only when a secret is requested. In production also verify at admission, so that unsigned images do not even start.
5. **Audit of refusals.** [measured] For a `Decrypt` that KMS refuses because of an explicit Deny in the key policy, the CloudTrail event has no `resources`, `requestParameters` or `additionalEventData`, so the presented PCR values are not visible; only `errorMessage` carries the key ARN. To find out which PCR was wrong, read the broker log (`reason=kms-denied, detail=AccessDeniedException`). Alarm on refusals of the release key (filter by the key ARN in `errorMessage`) and on `PutKeyPolicy` events.
6. **The key policy can be rewritten.** A Decrypt without a valid attestation document is refused for every principal, including account administrators; only the key-broker role can decrypt; only the signer can `Sign` with the sign key. But whoever holds `kms:PutKeyPolicy` can rewrite the key policy of the release key or the sign key (the account root keeps `kms:*` so that the key cannot be locked out). Alarm on `PutKeyPolicy` in CloudTrail; in production limit who can change it with an SCP.
7. **Kubernetes is inside the trust boundary.** Whoever can create a pod in the namespace `key-broker`, or `exec` into one, gets every plaintext; whoever can request `devic.es/tpmrm` in another namespace can extend a PCR and cause a denial of service; whoever can use a hostPath equals node root. A ResourceQuota covers only pods that **request** `devic.es/tpmrm`: a client namespace is PSA `privileged`, and a privileged container there sees `/dev/tpmrm0` directly and reads the broker's projected token as node root; the quota cannot stop this, so it needs an admission policy (the third example policy, `eksntpm-client-no-host-access`) or RBAC. The sample ships guardrails only as files: a ResourceQuota template for client namespaces ([measured] enabled in `kbdemo`) and an example ValidatingAdmissionPolicy ([inferred] not enabled on a shared cluster). In production use RBAC so that only the deployment pipeline can `create` pods and use `pods/exec` in `key-broker`, and enable admission policies.
8. **Credentials and PCRs are not bound to a VPC.** The trust policy and `aws:PrincipalTag/eks-cluster-arn` limit the credentials to `key-broker/key-broker` of this cluster, but a stolen temporary credential, used together with a TPM instance of any approved AMI, may still decrypt while it is valid. [inferred] In production use a KMS interface VPC endpoint with an `aws:SourceVpce` condition, and alarm on `CreatePodIdentityAssociation` / `UpdatePodIdentityAssociation`.
9. **The sealed secret can be replaced.** Whoever holds `kms:Encrypt` on the release key and `PutSecretValue` on the secret can seal a key of his own choice. [inferred] Deny `kms:Encrypt` for every principal except the sealing principal, add a resource policy to the secrets (example statements: [security-and-hardening.md](security-and-hardening.md), section 2.3), and alarm on both calls in CloudTrail.

## Deliverables and directory

```
sample-eks-nitrotpm-kms-attestation/
|-- README.md              # what it is, safety, usage of the lp flow, permissions, script options
|-- START-HERE.md          # who reads what
|-- config.env.example     # settings of the low-level scripts (account, Region, cluster, instance type, subnets)
|-- docs/                  # design.md (this file), environment.md, test-results.md, diagrams-mermaid.md,
|                          # phase2-attestable-eks-ami.md, glossary.md, threat-model.txt, and the guides
|                          # onboarding-your-application.md, node-health-check.md, security-and-hardening.md
|-- lp/                    # least-privilege deployment: lp.env.example, 00-env-check.sh, 10-deploy.sh, 90-cleanup.sh,
|                          # lib-lp.sh, README-lp.md; admin/ (apply-policies.sh, remove-policies.sh, render-example.sh,
|                          # policy-selftest.py), biz/ (onboard.sh, node-health.sh), builder/ (scripts that run on the
|                          # build host), policy/ (policy templates, rendered-example/, README.md), and
|                          # lp/docs/egress-allowlist.md
|-- broker/                # broker source, Dockerfile, unit tests
|-- demo/                  # demo application image (variants wallet / web / unsigned / otherkey)
|-- infra/                 # 00-preflight / 10-tpm-ami / 20-nodegroup / 30-iam / 40-ecr-build / 41-read-pcrs /
|                          # 50-kms / 60-deploy / lib.sh / policies/ / userdata.mime.tpl
|                          # fetch-vendor.sh (downloads build-time dependencies to broker/vendor/), 99-cleanup.sh
|-- ci/                    # sign.sh, seal-secret.sh
|-- k8s/                   # device plugin, broker DaemonSet template, script that prints a demo pod,
|                          # guardrails.yaml (guardrails for client namespaces), guardrails-admission.example.yaml,
|                          # kyverno-require-signed.example.yaml
|-- tests/                 # e2e.sh (the 9 cases above), lp-retry-selftest.sh (offline self-test)
`-- phase2/                # phase 2 (see below)
    |-- kiwi/              # KIWI description of the Attestable EKS node image (profiles lab / prod), list of EKS files
    |-- build/             # 10-builder / 20-build-example / 30-upload-example / 35-source-volume / 40-build-eks /
    |                      # 40-nodeconfig / 50, 55, 56-nodegroup / 60-node-role / 70-release-key / ssm-run.sh / upload-raw.sh
    `-- tests/             # e2e-p2.sh (c1 to c8), tamper-p2.sh (tamper tests), persist-lab.sh (c9)
```

**Test environment**: one existing EKS 1.34 test cluster with one dedicated node group (AL2023 TPM AMI, one **m8a.large**, taint `nitrotpm=true`), removed after the tests with `infra/99-cleanup.sh`. Instance types: [measured] `m8a.large`, `c8a.large` (AMD) and `m8i.large` (Intel) gave the same PCR values in both phases, so one approval covers the three families (in phase 1 only the PCRs were read on `c8a.large` and `m8i.large` and the broker was not run; in phase 2 the smoke test passed on both). Larger sizes were not tested. **`.metal` types are not supported.** See [environment.md](environment.md), section "Instance types".

## Phase 2: Attestable EKS node AMI

The gap of phase 1 is that "the node is trusted" is proven only up to the boot loader (see "Known gaps and phase 2", item 1). Phase 2 builds the EKS node image itself, so that **the PCR values prove "the node runs the image that was fixed at build time"**. The full design, the measurements and the problems found are in [phase2-attestable-eks-ami.md](phase2-attestable-eks-ami.md); this section is the summary at design level.

### Differences from phase 1

| Aspect | Phase 1 | Phase 2 |
|---|---|---|
| Node image | The official EKS AL2023 AMI re-registered as a TPM AMI | Built with KIWI: UKI (kernel + initrd + command line) + erofs read-only root + dm-verity; run-time writes go only to an in-memory overlay |
| PCR4 covers | Only the boot loader ([measured] not the kernel) | The whole UKI; the dm-verity roothash is in the initrd of the UKI, so the whole root file system is covered indirectly ([measured]) |
| PCR reference value | Read from the first node | Computed offline at build time with `nitro-tpm-pcr-compute`, equal to the value read on the node bit for bit ([measured]) |
| Broker | DaemonSet, image from ECR | A systemd service baked into the read-only root; no capability, NoNewPrivileges, seccomp ([measured] CapEff 0) |
| Verification public key | In the broker container image (not measured) | In the read-only root (covered by PCR4) |
| Cluster join configuration | From user data | Baked into the image; user data is not read |
| TPM device | Handed out by the device plugin | The broker opens it directly; no device plugin |
| Broker credentials | EKS Pod Identity (`eksntpm-broker-role`) | The node instance role (`eksntpm-p2-node-role`); IMDS hop limit 1, so pods cannot reach it |
| Operator channel | SSM kept in the test environment | The production form has no SSM; evidence comes from the serial console |
| Data disk | Not involved | A second EBS volume: dm-crypt with a random key and a new file system at every boot; containerd depends hard on it ([measured] c8, c9) |

### Policy of the phase 2 release key

| Statement | Effect |
|---|---|
| `Admin` | Account root `kms:*`, so the key stays manageable (the lock-out check is not bypassed) |
| `AllowEncryptByKeyAdmin` | The key administrator may `Encrypt` (sealing) |
| `AllowAttestedDecryptByP2Node` | Only the phase 2 node role, and only if PCR4 is on the approved list, PCR12 = 0, PCR13 = 0 and the credentials are from this VPC (`aws:Ec2InstanceSourceVpc`), may `Decrypt` |
| `DenyDecryptWithoutApprovedPCR4` / `PCR12` / `PCR13` | For every principal: refuse when there is no attestation document or the value is wrong (a missing key is refused too) |
| `DenyDecryptWithoutAppContext` | Refuse without the `app` encryption context |
| `DenyReEncryptFrom` | Refuse ReEncrypt unconditionally (it cannot carry an attestation document) |
| `DenyDecryptExceptNodeRole` | No principal except the phase 2 node role can `Decrypt` |
| `DenyDecryptOutsideVpc` | Refuse if the credentials were not obtained on an instance of this VPC (optional; enabled in the test) |

- **PCR12 = 0 must stay.** With Secure Boot off, content passed through EFI boot parameters that overrides the kernel command line is recorded only in PCR12 ([public docs] systemd-stub(7)), and PCR4 stays the same. PCR13 = 0 means that there is no extension (sysext) image.
- **Approve only the final image.** When the approved list is switched, nodes of the old image are refused at once and nodes of the new image are released ([measured] when the last two builds were rolled).

### Architecture diagrams

Build and deployment view: the PCR reference values are computed at build time and KMS accepts only that one image.

```mermaid
flowchart TB
  subgraph BUILD["Build time (build host in a private subnet with NAT; reference values computed offline)"]
    src["Copy of the official EKS AL2023 1.34 AMI (mounted read-only)<br/>nodeadm / kubelet / pause.tar and other files<br/>+ packages from a pinned AL2023 repository<br/>+ key-broker + cosign.pub + the NodeConfig of this cluster"]
    kiwi["KIWI build<br/>erofs read-only root + dm-verity<br/>UKI (kernel + initrd with the veritytab roothash + command line)"]
    pcr["pcr_measurements.json<br/>-> PCR4 / PCR7 / PCR12 reference values"]
    ami["dd to an EBS volume -> snapshot -> register-image<br/>--tpm-support v2.0 --boot-mode uefi"]
    src --> kiwi --> pcr
    kiwi --> ami
  end
  subgraph KMS["AWS KMS alias/eksntpm-p2-release"]
    pol["Key policy: PCR4/PCR12 in the build-time reference values, PCR13 = 0<br/>+ only the node role + source VPC + encryption context app"]
  end
  subgraph NODE["EKS node (managed node group, no user data, no SSM)"]
    uki["UEFI -> UKI (measured into PCR4)"]
    root["Read-only root: kubelet / containerd / nodeadm (file config) /<br/>key-broker (systemd, no capability) / cosign.pub"]
    data["Data disk (writable, not measured; dm-crypt with a random key and a new file system at every boot)<br/>/var/lib/containerd /var/lib/kubelet<br/>/var/log/pods /var/log/containers"]
    uki --> root
    root --- data
  end
  pcr -->|written into the approved list| pol
  ami -->|launch template ImageId| uki
  root -->|attestation document + Decrypt| pol
```

Chain of trust of phase 2: the orange link of phase 1 is covered by PCR4.

```mermaid
flowchart TB
  R["Nitro hardware root of trust<br/>the attestation document is signed by Nitro and cannot be forged"]
  U["The UKI is measured into PCR4<br/>kernel + initrd + command line<br/>PCR12 = 0 (no overriding command line / credentials), PCR13 = 0 (no sysext)"]
  V["dm-verity roothash (inside the initrd of the UKI)<br/>protects the erofs read-only root"]
  B["The broker is trusted<br/>key-broker + cosign.pub in the read-only root<br/>(build-time reference == value read on the node)"]
  I["The image is trusted<br/>your signature binds digest and app"]
  K["The secret goes only to this app<br/>KMS encryption context must match"]

  R -->|KMS checks PCR4/12/13| U
  U -->|initrd content| V
  V -->|content of the read-only root| B
  B -->|cosign verification| I
  I -->|"EC app=app from the signature"| K

  classDef aws fill:#E8F0FE,stroke:#4A6FA5,color:#1A1A1A
  classDef owner fill:#E6F4EA,stroke:#3C8D5A,color:#1A1A1A
  classDef build fill:#D0BFFF,stroke:#7048E8,stroke-width:2px,color:#1A1A1A
  class R,K aws
  class U,V,B build
  class I owner
```

Legend: blue is guaranteed by AWS (Nitro / KMS); purple is guaranteed by your image build and approval process; green is guaranteed by you (who may sign, and the security of the image content). The sequence diagram of phase 2 is in [diagrams-mermaid.md](diagrams-mermaid.md).

### Measured results (summary)

| Item | Result |
|---|---|
| Approved image | PCR7 equal on all images (Secure Boot off); PCR12 and PCR13 all zeros |
| End-to-end cases c1 to c8 | All passed: a signed image is released; unsigned, signed with another key, cross-application and direct KMS calls without an attestation document are refused; the PCR of an old image is not on the list; normal after a reboot; the data disk is new at every boot |
| c9: data disk does not survive a reboot | Write a marker, reboot: the marker is gone, the file system UUID changed, PCR4 unchanged |
| Tamper test | Replace only the verification public key in the image (the attacker signs the application himself and passes the tampered verification): KMS refuses; an application signed by the attacker is refused by the verification on a genuine node |
| Changes at run time | Written only to the in-memory overlay and gone after a reboot; **not reflected in PCR4 while running** (limit) |
| Instance types | PCR values identical on `m8a.large`, `c8a.large`, `m8i.large`; smoke test passed |
| Reproducibility | Building the same description twice gives different PCR4 values (random verity salt); what is approved is the artifact of one build |

### Trust boundaries that remain

Whoever gets node root while it runs, the containerd API that the broker holds, Kubernetes RBAC / admission, and whoever can `iam:PassRole` the phase 2 node role, change the phase 2 launch template or node group, or register images, are inside the trust boundary. See [phase2-attestable-eks-ami.md](phase2-attestable-eks-ami.md), section "What phase 2 does not solve".

## Least-privilege deployment (lp layer)

The core of this sample can be run with wide permissions (the low-level scripts in `infra/` and `phase2/build/`). The `lp/` layer is a way to deploy phase 2 **into an existing cluster with a restricted set of permissions**. The commands are in the [README](../README.md) and in [lp/README-lp.md](../lp/README-lp.md); the statement-by-statement explanation of the policies is in [lp/policy/README.md](../lp/policy/README.md). This section gives the design.

### Roles and what each one can do

| Role | What it does | What it cannot do |
|---|---|---|
| Administrator | Once, with administrator credentials: `lp/admin/apply-policies.sh <ops-role-name>` creates the permissions boundary `<PREFIX>-boundary` (attached to no role) and the ops policies `<PREFIX>-ops`, `-ops-2`, `-ops-3`, and attaches the ops policies to the **existing** instance role of the ops machine. Can undo it with `lp/admin/remove-policies.sh` | - |
| Operator | On the ops machine with only the ops role: `lp/00-env-check.sh`, `lp/10-deploy.sh`, `lp/90-cleanup.sh` | No `kms:Decrypt`, no `secretsmanager:GetSecretValue`, no `ssm:StartSession`, no `iam:CreatePolicy*`; changes only resources with the tag `Project=<PREFIX>` in one Region |
| Application owner | `lp/biz/onboard.sh` (sign, seal, check) and the pod specification | No TPM device and no IAM permission in the pod |

### The permission model [measured: policy self-tests and real runs]

- **Tags and names.** Creating a resource needs the request tag `Project=<PREFIX>`; changing or deleting needs the resource tag `Project=<PREFIX>` and the Region; EC2 can be tagged only at creation; roles, aliases, secrets and repositories are limited by name prefix. Read access is also scoped by resource since v0.9; the List / Describe calls that have no resource-level permissions are listed one by one and limited to the Region.
- **Permissions boundary.** Ops creates exactly two roles (`<PREFIX>-p2-builder-role`, `<PREFIX>-p2-node-role`), only with the boundary; `iam:AttachRolePolicy` is allowed for four AWS managed policies; `iam:PassRole` for the two roles; explicit Deny statements stop changes to the boundary policy and to the boundary of any role; `iam:PutRolePolicy` and related calls work only on roles that still carry the boundary. The boundary allows only what each of the two roles needs, per role through `aws:PrincipalArn` (for example the ENI actions of the CNI and `kms:Decrypt` only for the node role).
- **Size.** The ops policy has 46 statements and about 14.4K characters, so it is attached as three managed policies (a managed policy holds at most 6144 characters); the boundary has 16 statements.
- **Residual risks.** Ops is the administrator of the release key (`PutKeyPolicy`), controls the launch template and AMI of the node group it creates (and the node receives the DaemonSet pods of the cluster), and the trust policy of the roles it creates is not limited. The list is in `lp/policy/README.md` and in [threat-model.txt](threat-model.txt).

### What the deploy script does

`lp/10-deploy.sh` runs 19 idempotent steps in order: `sign-key`, `ecr`, `vendor`, `copy-ami`, `builder`, `demo-images`, `sign`, `source-volume`, `build`, `upload`, `node-role`, `nodegroup`, `verify-pcr`, `release-key`, `node-role-kms`, `ns`, `seal`, `smoke`, `stop-builder`. Every step first reads the real state and reports `SKIP`, `FIX`, `CREATE` or `RESUME`; a second run changes nothing (19 steps skipped). The operator machine needs no docker and (by design) no Internet access: the build host builds and pushes the demo images and does the KIWI build. `verify-pcr` compares the live PCR4/7/12/13 of the first node with the build-time reference **before** the release key is created. `lp/00-env-check.sh` (read-only) checks tools, identity, the policies, probes the ops policy with `iam:SimulatePrincipalPolicy`, and checks the network, the cluster, the instance type and the route of the build subnet. `lp/90-cleanup.sh` deletes in reverse order and only what the state file or the tag and name prefix identify as ours (the cluster, the other node groups and the policies are not touched).

### Design decisions of the lp layer

| Topic | Decision | Why |
|---|---|---|
| Secret naming (`secret_prefix`) | The broker configuration of the node image has `"secret_prefix": "<PREFIX>/p2-"`. A name in the request (`datasource.password`) maps to the secret `<PREFIX>/p2-datasource.password`. The name must match `[A-Za-z0-9][A-Za-z0-9._-]{0,127}` and must not contain `..`; otherwise the broker answers 404 `unknown-secret` without calling AWS | A new secret needs no change of the image (no new PCR4, no redeployment); the name has no part in authorization, which is decided by the signature `app` and the encryption context |
| Onboarding | `lp/biz/onboard.sh` resolves the digest, signs, seals the secrets and writes a Deployment; `--check` reads every secret from a temporary pod and prints only status, length and sha256 | One command and the same checks every time; it only calls `ci/sign.sh`, `ci/seal-secret.sh` and kubectl |
| `ENABLE_SSM` | `false` (default): the image has no SSM agent and the node has no login. `true`: the `lab` KIWI profile with the SSM agent, and `AmazonSSMManagedInstanceCore` on the node role. Changing it rebuilds the AMI, rolls the node and puts the new PCR4 into the release key policy | For troubleshooting only. An SSM session is node root and is not visible in the PCRs |
| Crictl without GitHub | You download two files by hand into `lp/vendor/`; the `vendor` step checks the sha256 and pushes the tarball with the AWS CLI as an OCI artifact into your ECR repository `<PREFIX>-demo`; the build host reads it from there | The build host does not need access to GitHub (checked with DNS Firewall: no GitHub name was queried) |
| Custom networking | `NODEGROUP_LABELS` sets extra node labels (for example `k8s.amazonaws.com/eniConfig=<name>`) and `NODEGROUP_NAME` can take over an existing node group of ours; `lp/00-env-check.sh` checks the `aws-node` settings, the ENIConfig and the zone of `SUBNETS` | A node of a cluster with VPC CNI custom networking must find its ENIConfig, otherwise `aws-node` does not start and the node group fails |
| Approved PCR list | The `release-key` step approves exactly the PCR4 (and PCR12, PCR13) of the current build; a rebuilt image gets a new value and the step reports `FIX`. For a rolling replacement with two values, run `phase2/build/70-release-key.sh` with `EXTRA_PCR4` by hand (see the README); the next run of `lp/10-deploy.sh` resets the list to the current build | KMS approves the artifact of one build; multi-value lists are an OR [measured in phase 1] |
| Node health | `lp/biz/node-health.sh` runs on the node (SSM-enabled image) and checks services, the key-broker log, TPM and PCRs, the read-only root and the data disk, network and identity; see [node-health-check.md](node-health-check.md) | A fast, read-only conclusion; the manual items are explained in the guide |

### Changes between the package versions

| Version | Change |
|---|---|
| v0.3 | The build host no longer needs GitHub (crictl through your ECR repository); the egress allow-list `lp/docs/egress-allowlist.md` |
| v0.5 | The `ENABLE_SSM` switch |
| v0.6 | `lp/biz/onboard.sh` |
| v0.7 | VPC CNI custom networking (`NODEGROUP_LABELS`), `NODEGROUP_NAME`; env-check checks the custom networking settings |
| v0.8 | Policy change only: the two explicit Deny statements on tagging KMS keys of others were replaced by one Allow that works only for keys with the prefix tag, because the Deny statements also refused the `CreateKey --tags` of the EC2 sample on the same ops role |
| v0.9 | Read permissions scoped by resource (KMS, IAM, Secrets Manager, ECR only for the prefix or the tag; other List / Describe calls limited to the Region); the ops policy became three managed policies; Region and role conditions in the boundary; the inline policy of the build host has no `Resource: *` without a condition; retries for the short `AccessDenied` after a policy was attached or a key was created |

Measured results of the lp layer are in [test-results.md](test-results.md), section "Least-privilege deployment (lp layer)".
