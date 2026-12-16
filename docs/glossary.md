# Glossary: releasing a secret only to signed images on attested EKS nodes

> For readers who meet this sample for the first time. Terms are grouped by topic. Inside a group, each term can be understood from the terms above it.
> Each term has three columns: **What it is** (explained with as few other terms as possible), **What it does in this sample** and **Where to read more**. Names in the last column: README = [README.md](../README.md) (section titles are given), Design = [design.md](design.md) (section titles are given), Phase 2 = [phase2-attestable-eks-ami.md](phase2-attestable-eks-ami.md), Environment = [environment.md](environment.md), Test results = [test-results.md](test-results.md).

## Start here: what the sample does

The goal of the sample: **a secret is released only to a program that runs on a trusted machine and that you have signed**, and every release leaves auditable evidence.

- **The trusted machine** is shown by NitroTPM. When the machine boots, every program that is loaded is "measured" and recorded in a PCR; AWS Nitro signs these records, and nobody can forge them.
- **A program that you signed** is shown by a cosign signature: your CI signs the container image and states which application it belongs to (`app=`).
- **Whether to release the secret** is decided by AWS KMS. It checks together that the PCR values of the machine are right, that the request is for the secret of this application, and that the caller is the named role. If one of them is wrong, it refuses.
- **Phase 1** uses the official EKS node image plus a broker DaemonSet. **Phase 2** builds an "attestable" node image of its own and bakes the broker into the measured read-only system.

## Trusted computing basics

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| AWS Nitro system | The hardware and virtualization platform under EC2, made of dedicated Nitro cards and a minimal Nitro Hypervisor | The root of trust of all attestation: it signs the attestation document | Design: Chain of trust and responsibilities |
| TPM 2.0 | Trusted Platform Module, an international standard for a security chip that records boot measurements, keeps keys and produces attestation | NitroTPM implements this standard | - |
| NitroTPM | A virtual TPM 2.0 that AWS provides for EC2 instances. It is implemented by the Nitro system and has no extra charge | The node uses it to prove which image it booted from | Environment: Instance types |
| Measure | Compute the hash (fingerprint) of a program before it runs and record it | Every step of the boot chain is measured and the result goes to a PCR | - |
| PCR | Platform Configuration Register: a TPM register that can only be extended, never overwritten. It records measurement results | KMS decides by PCR values whether the machine is trusted | Design: KMS keys |
| Extend | The only way to write a PCR: new value = hash(old value + new measurement). It can only accumulate; a reboot resets it | The test uses it to simulate "the boot chain was changed" | Test results: Phase 1 end-to-end cases (case 6) |
| Measured boot | Every stage of the boot measures the next stage before it hands over control, which forms a chain of records | The boot chain of the standard AMI is recorded in PCR4 and PCR7 | Phase 2: Why phase 2 |
| Attestation | The machine shows a third party a verifiable proof of "what my PCR values are now" | The broker does it before every secret fetch | Design: Architecture (sequence) |
| Attestation document | The proof that NitroTPM produces. It holds all 24 PCRs, the instance ID and an optional public key, signed by Nitro | Handed to KMS as `Recipient` | Design: key-broker |
| COSE_Sign1 | The signature format of the attestation document (a CBOR-based standard signature structure) | KMS verifies the signature with it | - |
| `nitro-tpm-attest` | A command line tool from AWS that asks NitroTPM for an attestation document | The broker calls it and attaches a one-time public key | Design: key-broker |
| PCR0 / PCR1 | Measurements of platform firmware. They are controlled by AWS and are constants | Not in the policy | - |
| PCR4 | The measurement of the boot loader (standard AMI) or of the whole UKI (phase 2) | The main "image identity" condition | Phase 2: PCR policy |
| PCR7 | The measurement of the Secure Boot configuration | One of the conditions of phase 1; with Secure Boot off it is the same on all machines | Phase 2: PCR policy |
| PCR8 / PCR9 | What GRUB records in a standard boot: the command line and the loaded files. [measured] They change at reboot | Cannot be put in the policy | Design: KMS keys |
| PCR12 | The measurement of an overriding kernel command line and of credentials passed from outside the UKI. 0 means nothing was overridden | Phase 2 must bind it to 0 | Phase 2: PCR policy |
| PCR13 | The measurement of added system extension images (sysext). 0 means there are none | Phase 2 binds it to 0 | Phase 2: PCR policy |
| PCR16 / PCR23 | Debug PCRs that can be reset | Cannot be used for measurement | - |
| UEFI | The newer computer firmware standard that replaces the legacy BIOS | NitroTPM needs a UEFI boot | Environment: Instance types |
| Secure Boot | The UEFI feature that runs only boot programs signed by a trusted key | Off in this sample; in production it can be strengthened with your own keys | Phase 2: PCR policy |
| PK / KEK / db | The three levels of Secure Boot keys: platform key, key exchange key, and the database of allowed signatures | Managing them yourself would make PCR7 distinctive (not used here) | Phase 2: PCR policy |

## Attestable AMI and image build (phase 2)

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| AMI | Amazon Machine Image, the template of the system disk from which an EC2 instance boots | Nodes boot from an AMI | - |
| TPM AMI | An AMI registered with `--tpm-support v2.0` and UEFI boot; only instances booted from it have a NitroTPM | Phase 1 re-registers the official EKS AMI as a TPM AMI | README: Usage (phase 1, TPM node AMI) |
| Attestable AMI | An AWS concept: the whole system can be measured and the PCRs can be computed offline at build time | The core of phase 2 | Phase 2: Target design |
| UKI | Unified kernel image: the kernel, the initial RAM disk (initrd) and the boot command line packed into one EFI program | The whole UKI is measured into PCR4 | Phase 2: What is measured and what is not |
| initrd | The small in-memory file system used early in the kernel boot | It holds the dm-verity roothash | Phase 2: What is measured and what is not |
| systemd-stub | The small EFI program that runs a UKI; it measures and loads the kernel | Decides which content is recorded in PCR4, PCR12 and PCR13 | Phase 2: PCR policy |
| erofs | A read-only, compressed Linux file system | The root file system format of phase 2 | Phase 2: File system layout |
| dm-verity | Linux block device integrity check: reading a changed block gives an error (here set to panic) | Protects the read-only root against replacement | Phase 2: What is measured and what is not |
| roothash | The root value of the whole dm-verity hash tree; one value stands for the whole file system | Written in the UKI, so PCR4 indirectly covers the whole root | Phase 2: What is measured and what is not |
| verity salt | A random value added when the dm-verity hashes are computed | KIWI uses a new random one every time, which makes builds not bit-for-bit reproducible | Phase 2: Reproducibility |
| overlay / tmpfs | A writable in-memory layer on top of a read-only layer; changes at run time go only to memory | Run-time changes are gone after reboot (case T2) | Phase 2: Tamper tests |
| Data disk | The second EBS volume of a node; it holds container image layers and kubelet state and is not measured | Encrypted with a random key and formatted again at every boot | Phase 2: File system layout |
| dm-crypt (plain) | Linux whole-disk encryption; plain mode stores no key header and the key is given each time | A random key makes the data of the previous boot unusable (case c9) | Phase 2: What is measured and what is not |
| KIWI | An open source tool from SUSE that builds system images; AL2023 uses it for the Attestable AMI example | Phase 2 builds the image with it on a build host | Phase 2: How the image is built |
| `nitro-tpm-pcr-compute` | An AWS tool that computes the PCR4/PCR7/PCR12 reference values offline from a UKI | Produces the values KMS approves, at build time | Phase 2: Build and release steps |
| Reference value | The "correct PCR" computed at build time | Written into the approved list of KMS; [measured] equal to the value read on the node | Design: Phase 2 (measured results) |
| Reproducible build | The same input always gives a bit-for-bit identical output | [measured] KIWI builds are not; the artifact of one build is approved | Phase 2: Reproducibility |
| LAB / prod variant | Two variants of one description: LAB has SSM for troubleshooting, prod has no operator channel | Only the PCR values of prod are approved | Phase 2: What goes into the image |
| Build host | The EC2 instance on which the KIWI build runs (private subnet, operated through SSM) | A fast build that does not depend on your local network | Environment: Extra requirements of phase 2 |
| `.metal` instance types | Bare metal instances, without the virtualization layer of the Nitro Hypervisor | [measured] They do not support NitroTPM and cannot be used with this sample | Environment: Instance types |

## AWS KMS and access control

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| AWS KMS | A managed key service. Keys never leave KMS; KMS performs encryption and decryption | The final gate: decides whether the secret is released | Design: KMS keys |
| Key policy | The access policy written on a KMS key: who may do what under which conditions | The core of the security; all conditions are here | Design: KMS keys |
| Explicit Deny | A statement that says "refuse"; no Allow can override it | An Allow alone can be bypassed, so Deny statements are needed | Design: Threat model (T3) |
| Condition key | A variable in a policy that tests a property of the request, for example `kms:RecipientAttestation:NitroTPMPCR4` | Used to compare PCR values | Design: KMS keys |
| `Recipient` | A parameter of KMS Decrypt that carries the attestation document and a one-time public key | Without it KMS cannot judge by PCR | Design: Architecture (sequence) |
| `CiphertextForRecipient` | What KMS returns when `Recipient` is given: the result encrypted to the public key of the attestation document, not the plaintext | Only the private key on that machine can open it | Design: Architecture (sequence) |
| CMS | A standard format for encrypted messages | The format of `CiphertextForRecipient`; the broker opens it with openssl | - |
| Encryption context (EC) | Key-value pairs given at encryption; they must be given unchanged at decryption, otherwise decryption fails | `app=wallet` means application A cannot open the secret of application B | Design: Chain of trust and responsibilities |
| Sign key | The signing key of this sample (KMS asymmetric key, ECC P-256) | Your CI signs images with it | Design: KMS keys |
| Release key | The release key of this sample (KMS symmetric key); all secrets are encrypted with it | Decrypts only if the PCRs, the role and the context are right | Design: KMS keys |
| ReEncrypt | The KMS operation that re-encrypts a ciphertext from one key to another | It cannot carry an attestation document, so it is denied unconditionally | Design: Threat model (T7) |
| `PutKeyPolicy` | The operation that changes a key policy | Whoever holds it can rewrite the policy; alarms and an SCP are recommended | Design: Threat model (T13) |
| Lockout safety check | KMS refuses a policy that would leave the administrators unable to manage the key | The sample always keeps `kms:*` for the root and does not bypass the check | Design: KMS keys |
| IAM role | An identity with a set of permissions that people or services can assume | The broker uses a dedicated role to reach KMS | Design: key-broker |
| `aws:PrincipalArn` | Condition key: the ARN of the role or user that makes the request | Only the named role may decrypt | Design: KMS keys |
| `aws:PrincipalTag` | Condition key: a tag on the session | Phase 1 requires the session to come from this cluster | Design: Threat model (T6) |
| `aws:Ec2InstanceSourceVpc` | Condition key: the VPC in which the EC2 instance credentials were obtained | Phase 2 limits to this VPC | Design: Phase 2 (policy of the release key) |
| `iam:PassRole` | The permission to hand an IAM role to a service or an instance | One of the trust boundaries of phase 2 | Phase 2: Credentials of the broker |
| SCP | A Service Control Policy of AWS Organizations; it limits what a whole account can do | Recommended to limit who can change a key policy | Design: Known gaps and phase 2 |
| Secrets Manager | A managed secret store | Holds only the ciphertext of the secrets | Design: CI side |
| CloudTrail | The audit log of AWS API calls | Every release is recorded (with PCRs); refused calls carry no PCRs | Design: Known gaps and phase 2 |
| IMDS / IMDSv2 | The EC2 instance metadata service, where an instance gets role credentials; v2 needs a session token | v2 is required | Environment: Extra requirements of phase 2 |
| Hop limit | The number of network hops an IMDS response may take; with 1, pods on the node cannot reach it | Phase 2 sets 1, so pods cannot get the node credentials | Phase 2: Credentials of the broker |
| SSM | Systems Manager; runs commands remotely without SSH | Only for the build host and LAB; production nodes do not have it | Environment: Extra requirements of phase 2 |
| EBS snapshot | A point-in-time backup of an EBS volume; an AMI is registered from a snapshot | The build output is written to a snapshot first, then registered as an AMI | Phase 2: Build and release steps |

## Container signing and supply chain

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| Container image | A packaged application with its runtime environment | Your applications run as images | - |
| ECR | The AWS container registry | Stores images and signatures | README: Usage (phase 1, ECR repositories and images) |
| Tag | A readable name of an image (such as `:wallet`) that can be moved | Not used as identity | Design: CI side |
| Digest | The hash of the image content (`sha256:...`); it changes when the content changes | Signing and verification use the digest | Design: CI side |
| cosign | The container signing tool of the Sigstore project | Your CI signs with it (use v2.6.x) | Design: CI side |
| `.sig` tag | cosign v2 stores the signature as a tag named `sha256-<digest>.sig` in the repository | The broker fetches the signature from here | Design: CI side |
| Signature annotation `app=` | A key-value pair added at signing; it is covered by the signature and cannot be changed | States "which application this image belongs to" | Design: Chain of trust and responsibilities |
| Tag immutability | An ECR repository setting: an existing tag cannot be overwritten | `IMMUTABLE_WITH_EXCLUSION` lets `.sig` tags through | Design: CI side |
| Rekor / transparency log | The public signature record of Sigstore | Not used (`--tlog-upload=false`) | Design: CI side |
| Admission control | Checks that a cluster makes before a pod is created (for example Kyverno, Ratify) | Not enabled in the sample; recommended for production | Design: Known gaps and phase 2 |

## EKS and Kubernetes

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| EKS | Managed Kubernetes on AWS | Your runtime environment | - |
| Node / node group | The EC2 instance that runs containers; a managed node group is a set of nodes with the same configuration | A dedicated TPM node group | README: Usage (phase 1, dedicated node group) |
| Launch template | An EC2 launch template that fixes AMI, instance type, disks and metadata settings | The node group uses it to choose the TPM AMI | Environment: Extra requirements of phase 2 |
| User data | Configuration data passed at instance start; it is not measured | Phase 2 does not read it (so it cannot be used to tamper) | Phase 2: File system layout |
| nodeadm / NodeConfig | The bootstrap program of an EKS AL2023 node / its configuration (cluster name, address, certificate) | Phase 2 bakes the NodeConfig into the image | Phase 2: File system layout |
| kubelet | The Kubernetes agent on every node that manages containers | - | - |
| containerd / CRI | The container runtime / the standard interface through which Kubernetes calls a runtime | The broker asks it for the digest of the caller's image | Design: key-broker |
| crictl | A command line tool for CRI | Used by the broker | Design: key-broker |
| Pod | The smallest running unit in Kubernetes, with one or more containers | Your application runs in a pod | - |
| DaemonSet | A pod that runs once on every (selected) node | How the broker is deployed in phase 1 | Design: key-broker |
| Namespace | A logical partition of the cluster | `key-broker` (broker), `kbdemo` (demo) | Design: Threat model (T9) |
| ServiceAccount | The identity of a pod | Bound to the IAM role of the broker | Design: key-broker |
| EKS Pod Identity | The EKS feature that gives an IAM role to a given ServiceAccount | The credential source of the broker in phase 1 | Design: key-broker |
| IRSA | Another way to give an IAM role to a pod (based on OIDC) | An optional alternative, not tested | README: Usage (alternative credentials and cosign versions) |
| Access entry | The record that allows an IAM role to join or access an EKS cluster | The node role needs it | Environment: Extra requirements of phase 2 |
| Taint / toleration | A mark by which a node "repels" ordinary pods / a pod's declaration "I can accept it" | Only the related pods get onto the TPM node | README: Usage (phase 1, dedicated node group) |
| nodeSelector | A pod setting that says on which nodes it must run | Selects the TPM node group | - |
| Device plugin | A plugin that hands hardware devices of a node to pods | Phase 1 hands `/dev/tpmrm0` to the broker | Design: key-broker |
| `/dev/tpmrm0` | The TPM device file that several processes on Linux can share | It must be used, not `/dev/tpm0` | Design: key-broker |
| `devic.es/tpmrm` | The extended resource name that the device plugin exposes | The quota is 0 in the application namespace | Design: Threat model (T9) |
| hostPath | Mounts a directory of the node into a pod | Application pods mount the socket directory of the broker read-only | README: Usage (onboard your own application) |
| hostPID | Lets a pod see all processes of the node | The phase 1 broker uses it to identify callers | Design: key-broker |
| ResourceQuota | A resource limit of a namespace | Forbids application namespaces to request the TPM device | Design: Threat model (T9) |
| PSA | Pod Security Admission: limits pod privileges by level (privileged / baseline / restricted) | Client namespaces can only use privileged | Design: Threat model (T9) |
| ValidatingAdmissionPolicy | A Kubernetes built-in admission policy | An example is provided; not enabled | Design: Threat model (T9) |
| RBAC | Kubernetes role-based access control | Who can create pods in `key-broker` is a trust boundary | Design: Threat model (T9) |

## Linux and the broker implementation

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| key-broker (broker) | The program of this sample: it finds out who the caller is, verifies the signature, attests, and asks KMS to decrypt | The core component | Design: key-broker |
| UDS | A Unix domain socket: an interface in the form of a file for communication between processes on one machine | Application pods request secrets through it | Design: key-broker |
| `SO_PEERCRED` | A socket option that gives the process ID of the peer of a UDS connection | The broker identifies the caller with it | Design: key-broker |
| cgroup | The Linux mechanism that groups processes; the processes of a container are in their own group | From the process ID to the container ID | Design: key-broker |
| PID reuse | After a process exits, its ID can be reused by a new process | Prevented by noting the start time of the process at connect time | Design: key-broker |
| systemd service | A Linux service management unit | In phase 2 the broker runs as a systemd service | Phase 2: Credentials of the broker |
| Capabilities | The fine-grained parts into which root privileges are split | The broker has none (CapEff 0) | Phase 2: Credentials of the broker |
| NoNewPrivileges | Forbids a process to gain more privileges | Turned on for the broker | Phase 2: Credentials of the broker |
| seccomp | Limits the system calls a process may use | Turned on for the broker | Phase 2: Credentials of the broker |
| Reason code | The standard reason that the broker returns when it refuses (`unsigned`, `bad-signature`, `kms-denied` and so on) | Helps troubleshooting and statistics | Design: Error handling |

## Terms of this sample

| Term | What it is | Where to read more |
|---|---|---|
| Phase 1 | Official EKS AMI re-registered as a TPM AMI + DaemonSet broker; 9 of 9 cases passed | Test results |
| Phase 2 | A self-built Attestable EKS node AMI with the broker baked into the measured read-only root; c1 to c9 passed | Phase 2 |
| prod builds | The successive production images of phase 2; the last one was approved | Test results: Phase 2 images and reference values |
| AMI-B | The image of the tamper test: only the verification public key was replaced | Phase 2: Tamper tests |
| Cases 1 to 9 | The phase 1 end-to-end cases | Design: Test cases |
| c1 to c9 | The phase 2 end-to-end cases (c9 = the data disk does not survive a reboot) | Phase 2: End-to-end cases on the final approved image |
| T1a to T1ct, T2 | The phase 2 tamper tests; T2 = a change at run time | Phase 2: Tamper tests |
| T1 to T13 (design) | The 13 threats of the threat model in the design document | Design: Threat model |
| `eksntpm`, `nitrotpmpoc` | The name prefix and the `Project` tag value of all AWS resources of this sample: `eksntpm` is the default of the low-level scripts (`config.env.example`), `nitrotpmpoc` the default of the lp flow (`lp/lp.env.example`) | README: Usage (cleanup) |
| Trust boundary | A person or component that the design cannot stop and that must be limited by management (node root, Kubernetes RBAC and so on) | Phase 2: What phase 2 does not solve |
| Release | In this sample "release" means handing a secret out ("release key", "released") | README: top section |

## Least-privilege deployment (lp layer)

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| lp | The directory `lp/` and the way of deploying with restricted permissions (the name is short for "least privilege") | The scripts `lp/00-env-check.sh`, `lp/10-deploy.sh`, `lp/90-cleanup.sh`, the administrator scripts, `lp/biz/` for application owners | README: Usage; Design: Least-privilege deployment (lp layer) |
| Ops machine | The host (Amazon Linux 2) from which the operator runs the lp scripts | Has an instance role with the ops policies; needs no docker and, by design, no Internet access (not tested) | lp/README-lp.md, Part 2 |
| Ops role / ops policies | The existing instance role of the ops machine and the three managed policies `<PREFIX>-ops`, `-ops-2`, `-ops-3` attached to it | Allow what the lp scripts need, only for resources that carry the tag `Project=<PREFIX>`, and not `kms:Decrypt` or `secretsmanager:GetSecretValue` | lp/policy/README.md |
| Permissions boundary | A managed policy that caps the permissions of an IAM role: effective permissions = the role's own policies intersected with the boundary | `<PREFIX>-boundary` is attached to no role; the two roles that ops creates (build host, node) must carry it | README: Permissions |
| Administrator / operator / application owner | The three roles of the lp flow | The administrator attaches the policies once; the operator deploys; the application owner signs, seals and checks | README: Usage |
| Tag condition | An IAM condition on `aws:RequestTag` or `aws:ResourceTag` | Creating needs the request tag `Project=<PREFIX>`; changing or deleting needs the resource tag | lp/README-lp.md, 1.3 |
| `secret_prefix` | A setting in the broker configuration of the node image (`<PREFIX>/p2-`) | A requested name `x` reads the secret `<PREFIX>/p2-x`; a new secret needs no new image | Design: Least-privilege deployment (lp layer) |
| Onboarding | Making an application image ready to read secrets: sign, seal, deploy, check | `lp/biz/onboard.sh` does it in one command | docs/onboarding-your-application.md |
| `ENABLE_SSM` | A switch in `lp/lp.env` | `false`: the node image has no SSM agent and no login; `true`: a troubleshooting image with an SSM session that is node root and is not visible in the PCRs | lp/README-lp.md, 2.6.1 |
| Custom networking (VPC CNI) | A mode in which pods use other subnets than the nodes, selected by an `ENIConfig` object | A node needs the label `k8s.amazonaws.com/eniConfig=<name>` (`NODEGROUP_LABELS`); env-check verifies it | lp/README-lp.md, 2.4.1 |
| ENIConfig | A Kubernetes object that names the subnet and security groups for the pods of one zone | See custom networking | lp/README-lp.md, 2.4.1 |
| Approved PCR list | The PCR4 / PCR12 / PCR13 values that the release key policy accepts | The `release-key` step writes the values of the current build; `EXTRA_PCR4` adds old values for a rolling replacement | README: Release and rollback |
| Node health check | `lp/biz/node-health.sh`, a read-only script that runs on the node | Prints `[OK]` / `[WARN]` / `[FAIL]` lines and `RESULT: OK` or `RESULT: FAIL` | docs/node-health-check.md |
| Egress allow-list | The domain names that a machine needs to reach | Listed for the build host, the node and the ops machine | lp/docs/egress-allowlist.md |
| Boot evidence | The block of lines `EKSNTPM-EVIDENCE` that the node prints to the serial console at boot | Shows PCRs, mounts, the dm table and unit states without a login | docs/node-health-check.md |

## Related, but not used in this sample

| Term | What it is | Relation to this sample |
|---|---|---|
| Nitro Enclaves | An isolated environment inside an EC2 instance with no network and no storage, only vsock, with its own attestation | Fits the most sensitive signing logic; can be combined with NitroTPM |
| vsock | The only communication channel between the instance and an enclave | The interface of Enclaves |
| AMD SEV-SNP | Memory encryption and attestation of AMD processors, supported by some EC2 instance types | Not used in this sample |
