# Architecture and sequence diagrams (Mermaid)

> The nine diagrams of this sample as Mermaid source. GitHub renders them in the page. The same diagrams are embedded in [design.md](design.md) (the three phase 1 diagrams, and the phase 2 build and deployment view and chain of trust) and in [phase2-attestable-eks-ami.md](phase2-attestable-eks-ami.md) (the phase 2 build and deployment view). The phase 2 sequence diagram is only in this file. If you change one, change all copies.
> The first three diagrams show phase 1 (standard EKS AMI + DaemonSet broker). The next three show phase 2 (Attestable EKS node AMI with the broker baked into the read-only root). The last three show the least-privilege deployment layer (`lp/`) and are only in this file and in [design.md](design.md), section "Least-privilege deployment (lp layer)".
> Names match the repository: `key-broker` (the broker, a DaemonSet in phase 1 and a systemd service in phase 2), `cosign.pub` (the verification public key), `kbdemo` (the demo namespace). "EC" means encryption context.
> Evidence tags: [measured] = result of a test run, [public docs] = from AWS or upstream documentation, [inferred] = reasoning, not tested. The diagrams only show the design. The evidence for each claim is in [design.md](design.md) and [test-results.md](test-results.md).

## Phase 1: deployment view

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

## Phase 1: sequence of one secret fetch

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

## Phase 1: chain of trust and responsibilities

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

Legend: blue is guaranteed by AWS (Nitro / KMS); green is guaranteed by you (who may sign, and the security of the image content); orange is the known gap of phase 1 (see "Known gaps and phase 2" in [design.md](design.md)).

## Phase 2: build and deployment view

Same as the diagram in [phase2-attestable-eks-ami.md](phase2-attestable-eks-ami.md). The reference values are computed offline at build time and written into the key policy. The node needs no device plugin, no Pod Identity and no SSM.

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

## Phase 2: sequence of one secret fetch

Differences from phase 1: the broker is a systemd service on the node (not a DaemonSet) and the verification public key is in the read-only root; the broker opens `/dev/tpmrm0` directly; the AWS credentials are those of the node instance role (IMDSv2, hop limit 1). Besides the PCRs and `app`, KMS also requires that the principal is the phase 2 node role and that the credentials come from this VPC.

```mermaid
sequenceDiagram
  autonumber
  participant P as Application pod
  participant B as key-broker (systemd, read-only root)
  participant C as containerd (crictl)
  participant E as Amazon ECR
  participant T as NitroTPM
  participant S as Secrets Manager
  participant K as AWS KMS phase 2 release key

  P->>B: GET /v1/secrets/wallet (UDS on a hostPath)
  B->>B: SO_PEERCRED -> PID -> cgroup -> container ID
  B->>C: crictl inspect / inspecti
  C-->>B: repo@sha256:#lt;digest#gt;
  B->>E: GET #lt;repo#gt;:sha256-#lt;digest#gt;.sig (node role credentials)
  E-->>B: payload + signature
  B->>B: verify with the cosign.pub of the read-only root, check digest / repo, read app
  alt unsigned or signature check fails
    B-->>P: 403 unsigned / bad-signature
  end
  B->>S: GetSecretValue(p2-wallet)
  S-->>B: KMS ciphertext
  B->>B: generate a temporary RSA-2048 key pair
  B->>T: nitro-tpm-attest --public-key (direct access to /dev/tpmrm0)
  T-->>B: attestation document (signed by Nitro, PCRs + temporary public key)
  B->>K: Decrypt(ciphertext, Recipient=attestation document, EncryptionContext app=app from the signature)
  alt PCR4 / PCR12 / PCR13 not approved, not the node role, wrong source VPC, app does not match, or no attestation document
    K-->>B: AccessDenied (explicit Deny)
    B-->>P: 403 kms-denied
  else released
    K-->>B: CiphertextForRecipient (CMS, encrypted to the temporary public key)
    B->>B: openssl cms -decrypt (temporary private key, deleted after use)
    B-->>P: 200 plaintext (in memory only)
  end
```

## Phase 2: chain of trust and responsibilities

The orange link of phase 1 (the broker and the public key are not measured) is covered by PCR4 in phase 2: the UKI holds the kernel, the initrd and the command line, the initrd holds the dm-verity roothash, and the roothash protects the whole read-only root, including the broker and `cosign.pub`.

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

Legend: blue is guaranteed by AWS (Nitro / KMS); purple is guaranteed by your image build and approval process (the build-time reference values are written into the key policy); green is guaranteed by you (who may sign, and the security of the image content). What phase 2 still does not solve (changes while running are not reflected in PCR4 before a reboot, the data disk is not measured, node root and so on) is in [phase2-attestable-eks-ami.md](phase2-attestable-eks-ami.md), section "What phase 2 does not solve".

## Least-privilege deployment: roles and permissions

The administrator attaches the ops policies to the existing role of the ops machine once. The operator then deploys with that role only. The permissions boundary is attached to no role; it caps the two roles that the ops role creates. The ops role has no `kms:Decrypt`, so only an attested node can decrypt.

```mermaid
flowchart LR
  adm["Administrator<br/>(one time)"]
  ops["Operator on the ops machine<br/>ops role + policies ops, ops-2, ops-3"]
  app["Application owner<br/>lp/biz/onboard.sh"]

  subgraph IAM["IAM"]
    bnd["Managed policy PREFIX-boundary<br/>attached to no role"]
    opsp["Managed policies PREFIX-ops, -ops-2, -ops-3<br/>tag, name and Region conditions"]
    nrole["Node role PREFIX-p2-node-role<br/>boundary + inline policy"]
    brole["Build host role PREFIX-p2-builder-role<br/>boundary + inline policy"]
  end

  subgraph RES["Resources tagged Project=PREFIX"]
    kms["KMS keys: sign key, release key"]
    ec2["Build host, AMI, launch template, node group"]
    ecr["ECR repository PREFIX-demo, secrets PREFIX/p2-*"]
  end

  adm -->|"apply-policies.sh creates and attaches"| opsp
  adm -->|"creates"| bnd
  opsp -->|"attached to"| ops
  ops -->|"CreateRole only with the boundary"| nrole
  ops -->|"CreateRole only with the boundary"| brole
  bnd -.->|"caps"| nrole
  bnd -.->|"caps"| brole
  ops -->|"create / change only with the tag"| RES
  app -->|"sign, seal, check"| ecr
  nrole -->|"kms:Decrypt, only with attestation"| kms

  classDef aws fill:#E8F0FE,stroke:#4A6FA5,color:#1A1A1A
  classDef owner fill:#E6F4EA,stroke:#3C8D5A,color:#1A1A1A
  classDef build fill:#D0BFFF,stroke:#7048E8,stroke-width:2px,color:#1A1A1A
  class bnd,opsp,nrole,brole,kms,ec2,ecr aws
  class adm,ops,app owner
```

## Least-privilege deployment: steps of `lp/10-deploy.sh`

Every step reads the real state first and reports SKIP, FIX, CREATE or RESUME. The release key is created only after `verify-pcr` has compared the live PCRs of the first node with the build-time reference.

```mermaid
flowchart TD
  s1["sign-key, ecr, vendor<br/>signing key, repository, crictl artifact"]
  s2["copy-ami, builder, demo-images, sign<br/>image source, build host, signed demo images"]
  s3["source-volume, build, upload<br/>KIWI build on the build host, AMI"]
  s4["node-role, nodegroup<br/>node role, launch template, managed node group"]
  s5{"verify-pcr<br/>live PCR4/7/12/13 equal the build-time reference?"}
  s6["release-key, node-role-kms<br/>release key bound to PCRs, role and VPC"]
  s7["ns, seal, smoke<br/>namespace, demo secrets, three client pods"]
  s8["stop-builder"]
  stop["stop: do not create the release key"]

  s1 --> s2 --> s3 --> s4 --> s5
  s5 -->|"yes"| s6 --> s7 --> s8
  s5 -->|"no"| stop
```

## Least-privilege deployment: onboarding an application

`lp/biz/onboard.sh` runs the steps on the ops machine. The check pod is temporary and prints only the status code, the length and the sha256.

```mermaid
sequenceDiagram
  autonumber
  participant O as Ops machine (onboard.sh)
  participant E as Amazon ECR
  participant K as AWS KMS
  participant M as Secrets Manager
  participant C as Check pod on the TPM node
  participant B as key-broker (node)

  O->>E: resolve the digest of the tag
  O->>K: Sign (signing key, app=trade-svc)
  O->>E: push the signature (.sig)
  O->>K: Encrypt (release key, context app=trade-svc)
  O->>M: write the ciphertext PREFIX/p2-name
  O->>O: write the Deployment YAML (image by digest)
  O->>C: start a temporary pod from the signed image (--check)
  C->>B: GET /v1/secrets/name over the Unix socket
  B->>E: read the signature, verify it, take app
  B->>M: read PREFIX/p2-name
  B->>K: Decrypt (attestation, context app)
  K-->>B: result for the temporary key only
  B-->>C: 200 and the plaintext
  C-->>O: status code, length and sha256 only
  O->>C: delete the pod
```
