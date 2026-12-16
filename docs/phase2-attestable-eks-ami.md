# Phase 2: an Attestable EKS node AMI

> This is sample code for non-production use. It shows a pattern. It is not a hardened product.
> Evidence tags: **[measured]** = observed in a test run, **[public docs]** = taken from AWS or upstream documentation, **[inferred]** = reasoning that was not tested.
> All measurements come from one run in one account and one Region: `ap-northeast-1`, EKS 1.34, instance type `m8a.large`, plus smoke tests on `c8a.large` and `m8i.large`. See [test-results.md](test-results.md).
> This document continues [design.md](design.md) (phase 1). The commands to build and deploy are in the [README](../README.md): the least-privilege way (`lp/10-deploy.sh`) in the section "Usage", and the step-by-step way in the section "Phase 2: build the Attestable EKS node AMI". What the lp layer adds to phase 2 is summarized at the end of this document, in "How phase 2 is deployed with the lp scripts".

## Summary of measured results

| # | Result | Tag |
|---|---|---|
| 1 | A self-built Attestable EKS node AMI (UKI + erofs read-only root + dm-verity) works as the image of a managed node group. It joins the cluster and runs pods **without user data**. | [measured] |
| 2 | The PCR4, PCR7 and PCR12 values computed offline at build time are **bit-for-bit equal** to the values read on the node (five prod/LAB images compared; PCR4 compared on two more images). PCR13 read on the prod nodes was all zeros. | [measured] |
| 3 | The key-broker and the verification public key are baked into the read-only root and run as a systemd service. The release key allows a Decrypt only for "approved PCR4 + PCR12 + PCR13, the node role, this VPC, and an `app` encryption context". | [measured] |
| 4 | The phase 1 end-to-end cases passed on the final approved image (c1 to c7), and so did c8 (the data disk is new at every boot). | [measured] |
| 5 | **Replacing only the verification public key** in an image built from the same source changes PCR4, and KMS refuses, even though the attacker signed the application with his own key (T1a to T1ct). | [measured] |
| 6 | A change to a file of the read-only root at run time is written to the in-memory overlay and disappears at reboot. **PCR4 does not change while it is there** (T2). | [measured] |
| 7 | KIWI builds are **not bit-for-bit reproducible**: building the same description twice gives two different PCR4 values. What is approved is the artifact of one build, not the description. | [measured] |
| 8 | The data disk (container image layers, kubelet state) is not measured, but it is **new at every boot**: dm-crypt plain mode, a random key at every boot, `mkfs.xfs` at every boot. Content written in one boot is absent after the next boot (c9). A purpose-built "pre-seeded volume" attack was not tried. | [measured] / [inferred] |
| 9 | On `c8a.large` (AMD) and `m8i.large` (Intel) the PCR4, PCR7, PCR12 and PCR13 values are identical to `m8a.large`, and the smoke test passed. One key policy covers the three families. | [measured] |

## Why phase 2

In phase 1 "the node is trusted" is proven only up to the boot loader:

| # | Gap in phase 1 | Basis |
|---|---|---|
| G1 | **PCR4 of the standard AMI covers only the boot loader (shim / GRUB), not the kernel.** Two machines with different kernel versions (6.12 and 6.18) have the same PCR4. | [measured] |
| G2 | **The root file system, user data, the broker image and the verification public key are not measured.** If one of them is replaced on the node, no PCR changes and KMS cannot tell. | [measured] for G1, G2 follows from it. [inferred] reason: in a standard boot PCR4 records the programs loaded by UEFI (shim, GRUB); what GRUB loads (the kernel and so on) is recorded in other PCRs. This agrees with the measurement that PCR8 and PCR9 change at reboot. The phase 1 policy fixes only PCR4 and PCR7. |
| G3 | **The PCR reference value can only be read from the first node.** It cannot be computed offline, so "the first node is trusted" is a precondition. | [measured] |

What G1 means: the PCR4 and PCR7 conditions of phase 1 are in practice equal to "this is a NitroTPM instance that booted the standard AL2023 chain with Secure Boot off". Phase 1 stays safe because of two other conditions: only the broker role can decrypt (`DenyDecryptExceptBrokerRole`), and the session must come from this cluster (`aws:PrincipalTag/eks-cluster-arn`). **The PCR values alone do not bind the node to "the EKS node image that we approved".**

The goal of phase 2 is to make the PCR values strong evidence: if they match, the node booted the image fixed at build time, and the kernel, the root file system, the broker and the public key in it were not replaced. This was reached in the test (summary items 2 and 5). The limits are listed below.

## Target design

The EKS node image is built as an **Attestable AMI**:

- The kernel, the initrd and the kernel command line are packed into one **UKI** (unified kernel image).
- The root file system is **read-only erofs with dm-verity**. The roothash is in the initrd inside the UKI.
- When UEFI boots the UKI, the whole UKI is measured into **PCR4**. [public docs] systemd-stub(7) (v252, the systemd version of this image): an overriding command line passed through EFI load options (systemd-stub accepts it when Secure Boot is off) and credentials are measured into **PCR12**; sysext extension images are measured into **PCR13**. This image uses none of them. [measured] PCR12 and PCR13 are all zeros, and both are in the key policy (see "PCR policy").
- The reference values are computed offline at build time with `nitro-tpm-pcr-compute` ([public docs] EC2 documentation on Attestable AMIs). [measured] The `pcr_measurements.json` of the KIWI build equals the values read on the node, bit for bit.

The broker and the verification public key change from "a DaemonSet pulled from ECR" to "a systemd service baked into the read-only root file system", so PCR4 covers them. This is implemented as `eksntpm-key-broker.service`.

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
    pol["Key policy: PCR4 / PCR12 in the build-time reference values, PCR13 = 0<br/>+ only the node role + source VPC + encryption context app"]
  end
  subgraph NODE["EKS node (managed node group, no user data, no SSM)"]
    uki["UEFI -> UKI (measured into PCR4)"]
    root["Read-only root: kubelet / containerd / nodeadm (file config) /<br/>key-broker (systemd, no capability) / cosign.pub"]
    data["Data disk (writable, not measured; dm-crypt with a random key and a new file system at every boot)<br/>/var/lib/containerd /var/lib/kubelet<br/>/var/log/pods /var/log/containers"]
    uki --> root
    root --- data
  end
  pcr -->|written into the approved list| pol
  root -->|attestation document + Decrypt| pol
```

## What is measured and what is not

| Item | Phase 1 | Phase 2 (measured) | Note |
|---|---|---|---|
| shim / GRUB | PCR4 | no longer used | UEFI starts the UKI through systemd-boot |
| Kernel, initrd | not covered (not in PCR4) | PCR4 (UKI) | [public docs]; [measured] build-time reference == value on the node |
| Kernel command line | no | PCR4 (embedded in the UKI) | [measured] `/proc/cmdline` is `console=ttyS0 rd.shell=0 systemd.getty_auto=false rd.kiwi.verity_options=panic-on-corruption root=overlay:MAPPER=verityroot`. PCR12 is all zeros: no overriding command line and no credentials. |
| dm-verity roothash | - | PCR4 (inside the UKI initrd) | [measured] There is no `roothash=` on the command line: KIWI writes it to `/etc/veritytab`, which is installed in the initrd of the UKI. The roothash taken out of the UKI of a LAB image equalled the one in `dmsetup table` on that node. For prod images this extraction was not repeated; PCR4 == build-time reference covers it. |
| Root file system (kubelet, containerd, nodeadm) | no | indirectly, through the dm-verity roothash | [measured] `/` is a tmpfs overlay; the lower erofs is on `/dev/mapper/verityroot` (sha256, `panic_on_corruption`) |
| key-broker program and `cosign.pub` | no (pulled from ECR) | in the read-only root | [measured] Replacing only `cosign.pub` changed PCR4 (see "Tamper tests") |
| Cluster join configuration (NodeConfig) | no (comes from user data) | baked into the image (covered by PCR4) | [measured] `/etc/eks/nodeadm.d/10-eksntpm-p2.yaml`. [public docs] User data is not read: by the unit files in the image nodeadm uses only a `file://` config source. A negative test "boot with user data" was not done. |
| Changes to the root file system while running | no | not reflected in PCR; not seen before reboot | [measured] T2: the change goes to the in-memory overlay, PCR4 is unchanged; it is gone after reboot |
| Container image layers, kubelet state (data disk) | no | not measured, but **new at every boot** | [measured] see below |
| Run-time behaviour (memory injection and so on) | no | no | A TPM covers integrity at load time only |

The data disk is opened with dm-crypt in plain mode with a new random key at every boot, and `mkfs.xfs` is run again. On the prod node the dm table is `eksntpm-data: 0 83886080 crypt`, and after the mount the containerd root directory (the real bind source of `/var/lib/containerd`) has 0 entries. After a reboot the file system UUID changes and the application image is pulled again [measured] (c8). In the LAB test (c9) a marker file written to `/mnt/data` was absent after the reboot, the UUID changed, none of the 56 image content blobs was older than the boot, and PCR4 was unchanged [measured]. containerd depends hard on the data disk (`Requires=` + `After=eksntpm-data-disk.service`) [measured: the console shows that the dependency is in effect; the failure path of the data disk was not tested]. A purpose-built pre-seeded volume attack was not carried out [inferred]: by construction (random key at every boot + `mkfs`) pre-seeded content is not usable. Within one boot, whoever has node root can still change container content; this is the same class as a run-time change and is not seen before reboot. Application images are still protected by the cosign signature.

## Differences from phase 1

| Aspect | Phase 1 | Phase 2 (measured) |
|---|---|---|
| Node AMI | Official EKS AL2023 AMI re-registered as a TPM AMI | Self-built Attestable EKS AMI (KIWI 10.3.0); 6 GiB raw image, erofs partition 3072 MiB |
| PCR reference | Read from the first node | Computed offline at build time (`pcr_measurements.json`), equal to the value read on the node |
| Broker deployment | DaemonSet, image from ECR | systemd service `eksntpm-key-broker.service` in the read-only root |
| Broker privileges | DaemonSet securityContext | uid 0 with CapEff/CapPrm/CapBnd/CapAmb all zero, `NoNewPrivs 1`, `Seccomp 2` (`SystemCallFilter=@system-service`), `ProtectSystem=strict`, `DevicePolicy=closed` with only `/dev/tpmrm0` allowed |
| TPM access | Device plugin hands out `/dev/tpmrm0` | The broker opens `/dev/tpmrm0` directly (owner root, plain DAC, no capability); no device plugin |
| Broker credentials | EKS Pod Identity (`eksntpm-broker-role`) | The node instance role `eksntpm-p2-node-role`; launch template `HttpPutResponseHopLimit=1` |
| Operator channel | SSM kept in the test environment | The prod image has no `amazon-ssm-agent` and the node role has no SSM policy; troubleshooting through the serial console |
| Upgrades | Node AMI can be patched in place | Immutable: every release is a new build, a change of the approved list and a roll of the node group |
| PCR conditions of the key policy | PCR4 + PCR7 | PCR4 + PCR12 + PCR13, plus node role and source VPC |
| Who decides which machine gets the broker credentials | Pod Identity association + RBAC of namespace `key-broker` | Whoever can `iam:PassRole` `eksntpm-p2-node-role`, change the launch template `eksntpm-p2-prod-lt` or the node group, or register images |

## How the image is built

### Starting point

The official AL2023 example `al2023/attestable-image-example` from `kiwi-image-descriptions-examples` [public docs]. The example uses UEFI, systemd-boot with a UKI, an erofs read-only root with an in-memory overlay, `verity_blocks="all"` and `panic-on-corruption`, and it does not install openssh-server, amazon-ssm-agent or cloud-init. The KIWI description of this sample (`phase2/kiwi/eks/appliance.kiwi`) is derived from it.

The first step was to rebuild the unmodified example on the build host (`phase2/build/20-build-example.sh`) [measured]:

- Build host: AL2023, `c7i.2xlarge`, 60 GiB gp3, in a **private subnet with NAT egress** (it needs the AL2023 package repository), no inbound rule, IMDSv2 with hop limit 1, reached only through SSM. Tools: kiwi 10.3.0, veritysetup 2.6.1, erofs-utils 1.8.6, aws-nitro-tpm-tools 1.1.2, dracut 102.
- Time: dnf install 45 s, **`kiwi-ng system build` 112 s**, 4 GiB raw image.
- The PCR4 of this build differed from the PCR4 of the same example built earlier in another Region: the same description built at another time gives another PCR4 (see "Reproducibility"), so the reference value must always come from the `pcr_measurements.json` of the build itself.
- Upload without coldsnap: the build host creates a temporary EBS volume, writes the image with `dd` (4 GiB in 32 s), **the sha256 read back must equal the sha256 of the raw image**, takes a snapshot (about 4 minutes) and calls `register-image --boot-mode uefi --tpm-support v2.0 --imds-support v2.0 --ena-support`. The temporary volume is deleted (`phase2/build/upload-raw.sh`).

### What goes into the image

**Source**: a copy of the official EKS AL2023 1.34 AMI (`amazon-eks-node-al2023-x86_64-standard-1.34-v20261012`) in your own account. Before the build its snapshot is made into a volume and **mounted read-only** on the build host (`phase2/build/35-source-volume.sh`):

| Class | Method | Version (read from the source AMI) |
|---|---|---|
| Components that have an rpm package (kernel, containerd, runc, nerdctl, soci-snapshotter, SSM agent and so on) | KIWI installs them from a **pinned** AL2023 repository (`mirrors/2023.12.20261016`, not `latest`), at the versions of the source AMI | kernel 6.12.111-136.204, containerd 2.3.5, runc 1.4.3, nerdctl 2.3.5, soci-snapshotter 0.16.0 |
| Files without an rpm package (nodeadm, nodeadm-internal, kubelet, ecr-credential-provider, `/etc/eks/pause.tar`, systemd units, sysctl, modules-load, udev rules, networkd drop-ins) | Copied one by one from the read-only source volume, following the list `phase2/kiwi/eks-files.list` | kubelet v1.34.11-eks-b9510e3 |
| `/opt/cni/bin` | Only the directory is created | It is empty in the source AMI; the VPC CNI DaemonSet installs the plugins |
| `aws-nitro-tpm-tools`, `tpm2-tools`, `openssl`, `python3-boto3`, `python3-cryptography` | AL2023 repository | aws-nitro-tpm-tools 1.1.2, tpm2-tools 5.5, openssl 3.5.8, boto3 1.40.31, cryptography 36.0.1 |
| key-broker (`/opt/key-broker`), `cosign.pub`, `config.json`, `crictl` | `broker/` of this sample; `config.json` has `secret_prefix` `<PREFIX>/p2-` and no fixed secret names; crictl is read from an OCI artifact in your own ECR repository `<PREFIX>-demo` (tag `vendor-crictl-<version>`), and its sha256 must equal the one in `broker/vendor/crictl-<version>-linux-amd64.tar.gz.sha256`; the build host needs no access to GitHub | - |
| Build provenance record `/etc/eks/eksntpm-source-ami` | Name of the source AMI, git revision, profile, `cosign_pub_sha256`, `broker_tree_sha256` | Printed to the serial console at boot by `eksntpm-evidence` |

The image is not made by converting the whole disk of the official AMI to erofs. RPM components are installed from the repository at the same version, and non-rpm files are copied from a list. This keeps the versions equal to the official AMI and keeps the origin traceable to it.

There are two profiles: **LAB** (with SSM; for troubleshooting only; its PCR values are not put on the approved list) and **prod** (no SSM).

### File system layout

| Path | Type | Measured |
|---|---|---|
| `/` (base content of `/usr`, `/etc`) | erofs read-only + dm-verity | `/run/overlay/rootfsbase` is `/dev/mapper/verityroot`, erofs `ro`; writing to the lower layer gives `Read-only file system` |
| Run-time changes of `/etc`, `/run`, `/tmp` | in-memory overlay (tmpfs upper) | Gone after reboot (T2) |
| `/var/lib/containerd`, `/var/lib/kubelet`, `/var/log/pods`, `/var/log/containers` | **second EBS volume** (40 GiB gp3, encrypted; on it dm-crypt plain + xfs) | `eksntpm-data-disk.service` opens the disk at **every boot** with a random key in dm-crypt plain mode, runs `mkfs.xfs`, mounts it on `/mnt/data` and bind-mounts these four directories. If any step fails (including "the containerd root directory is not empty after the mount" or a failed directory listing), `nodeadm-config` and `containerd` do not start (both have `Requires=` + `After=` on it) and the node does not join the cluster. [inferred] from the unit dependencies; the failure path was not tested. |
| Rest of `/var/log` (journal) | in-memory overlay | Simplification: the journal starts before the data disk is mounted and stays in memory; it is lost at reboot |

**User data**: the NodeConfig is baked into the image. At build time `phase2/build/40-build-eks.sh` calls `phase2/build/40-nodeconfig.sh`, which writes `/etc/eks/nodeadm.d/10-eksntpm-p2.yaml` into the staging directory from `describe-cluster` (the file in the repository is a placeholder). It checks that the cluster name and the API endpoint equal `describe-cluster` and that no placeholder is left, and stops otherwise. The `config.json` of the broker is rendered from `PREFIX` and checked in the same way. The kubelet gets `--node-labels=nitrotpm=true,eksntpm-phase=2` and `--register-with-taints=nitrotpm=true:NoSchedule`; KIWI adds `eksntpm-variant=<lab|prod>` per profile. The units `nodeadm-config` and `nodeadm-run` are replaced by versions that use only `--config-source file:///etc/eks/nodeadm.d/` and do not read `imds://user-data` [public docs] (from the unit files; the negative test with user data was not done). The launch template has no user data. [measured] The node joined the cluster with no manual step; the first prod node was Ready about 2 minutes after the node group was created. The price: **an image can join only this one cluster**.

### Credentials of the broker

The broker uses the **node instance role**:

- A dedicated node role `eksntpm-p2-node-role` [measured]: trusts `ec2.amazonaws.com`; managed policies only AmazonEKSWorkerNodePolicy, AmazonEKS_CNI_Policy and AmazonEC2ContainerRegistryReadOnly, **no SSM**; the inline policy allows only `kms:Decrypt` on the phase 2 release key, reading the secrets `eksntpm/p2-*` and reading the signatures in the `eksntpm-*` repositories. EKS access entry type `EC2_LINUX`. The role is not shared with the phase 1 node, and the principal of the release key corresponds only to phase 2 nodes (`phase2/build/60-node-role.sh`).
- The launch template requires IMDSv2 and sets `HttpPutResponseHopLimit=1` [measured]. With hop limit 1 the VPC CNI works: pods get VPC IP addresses and the node DaemonSets run. [public docs] With hop limit 1 a pod that is not on the host network cannot reach IMDS. [inferred] A test "a pod cannot reach IMDS" was not done.
- Hardening of the broker process [measured; same on all prod builds]: `NoNewPrivileges=yes`, empty `CapabilityBoundingSet=` and `AmbientCapabilities=`, `ProtectSystem=strict`, `SystemCallFilter=@system-service`, `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6`, `DevicePolicy=closed` + `DeviceAllow=/dev/tpmrm0 rw`, `RuntimeDirectoryPreserve=yes`. Measured: CapEff 0, NoNewPrivs 1, Seccomp 2. The attributes are in effect on the node. [inferred] The intent of `RuntimeDirectoryPreserve=yes` is to keep the socket directory (same inode) across a broker restart, so the hostPath of client pods stays valid; the broker was not restarted on a prod node to check this. `ProtectProc` and `PrivatePIDs` are not set because the broker reads `/proc/<pid>/cgroup` of the callers.
- The precondition stays: the broker runs as uid 0 and holds the containerd socket, which is equivalent to node root (see "What phase 2 does not solve").
- **New trust boundary** (it replaces the Pod Identity association and the RBAC of namespace `key-broker`): the broker credentials are the node instance role. Whoever decides which instances get `eksntpm-p2-node-role`, with which image and configuration, is inside the trust boundary: whoever can `iam:PassRole` it, change the launch template `eksntpm-p2-prod-lt` or the node group `eksntpm-p2-prod`, or register images in the account. The PCR conditions still release only to the approved image, but these permissions decide everything outside the approved image (the data disk, the network, the number of instances). Raise CloudTrail alarms for `CreateLaunchTemplateVersion`, `UpdateNodegroupVersion`, `UpdateNodegroupConfig`, and for `RunInstances` / `CreateNodegroup` calls that use the role [public docs] (`iam:PassRole` is a permission and has no CloudTrail event of its own; look at the call that uses the role).

### PCR policy

The release key `alias/eksntpm-p2-release` is created by `phase2/build/70-release-key.sh` from the template `infra/policies/p2-release-key-policy.json.tpl` [measured]:

| Statement | Effect |
|---|---|
| `AllowAttestedDecryptByP2Node` | Only `eksntpm-p2-node-role`, with `NitroTPMPCR4` and `NitroTPMPCR12` equal to the build-time reference of the prod image, `NitroTPMPCR13` all zeros, and `aws:Ec2InstanceSourceVpc` equal to this VPC, may `Decrypt` |
| `DenyDecryptWithoutApprovedPCR4` / `...PCR12` / `...PCR13` | Explicit Deny when a PCR is not on the approved list (negated operator: a request without an attestation document is also denied) |
| `DenyDecryptWithoutAppContext` | Deny without the encryption context `app` |
| `DenyReEncryptFrom` | Unconditional Deny |
| `DenyDecryptExceptNodeRole` | Deny for every principal except the node role (including account administrators) |
| `DenyDecryptOutsideVpc` | Deny when the source VPC is not this VPC |

- **PCR12 and PCR13 are all zeros, but the conditions must stay.** [public docs] systemd-stub(7) (v252): with Secure Boot off, systemd-stub accepts an overriding command line passed through EFI load options and measures it into PCR12 (not PCR4); credentials are measured into PCR12; sysext images into PCR13. So PCR12 = 0 means "no overriding command line and no credentials", and PCR13 = 0 means "no sysext or extension image". Without the PCR12 condition it might be possible to boot the approved UKI with another command line while PCR4 stays the same [inferred, not tested]. PCR4 binds the node to the image content; PCR12 and PCR13 make sure nothing was added from outside the image at boot.
- **Reference value of PCR13**: the `pcr_measurements.json` made by `nitro-tpm-pcr-compute` has only PCR4, PCR7 and PCR12. The attestation document that KMS receives contains PCR13 [measured: `attestationDocumentNitroTpmPCR13` is all zeros in the CloudTrail `Decrypt` event], and on the console of the later prod nodes it was all zeros too. `70-release-key.sh` accepts only the known constant "all zeros".
- **PCR7 is not in the policy.** With Secure Boot off, PCR7 is the same on every instance [measured: example, LAB and prod images are equal], so it does not distinguish anything. "Release by signer" needs Secure Boot on with your own PK/KEK/db. [measured] In an earlier experiment (not part of this sample) PCR7 could be computed offline; phase 2 of this sample does not enable Secure Boot.
- [public docs] `aws:Ec2InstanceSourceVpc` is the VPC of the EC2 instance to which the role credentials were issued. It constrains where the credentials came from, not the network path of the request.
- **Version switch** [measured]: for each of the three switches (prod1 -> prod2 -> prod3 -> prod4) the approved list was replaced directly (the policy differed exactly in the PCR4 value; PCR13 was added at the second switch; all Deny statements stayed). After the switch the node of the old version got `403 kms-denied / AccessDeniedException`, and the node rolled out with the new version got 200. In production add the new value first and remove the old one later (phase 1 case 9 showed that several values are an OR); the test replaced them directly on purpose, to show that the old image is refused.

### Build and release steps

The scripts under `phase2/build/` were run by hand; each new version needs these steps:

1. Update the KIWI description (component versions, repository version, NodeConfig), then `bash phase2/build/40-build-eks.sh prod <variant>` [measured: six recorded builds took 112 to 154 s of KIWI time; later builds 114 s, 125 s and, for a LAB image, 204 s].
2. Take `pcr_measurements.json` from the build summary and **archive it together with the raw image, the build log and the sha256**.
3. Upload the snapshot and register the image [measured: 6 GiB image: `dd` about 49 s, snapshot about 6 minutes, 8 to 9 minutes from start to registered AMI].
4. Add the new PCR4 to the approved list of the release key (`phase2/build/70-release-key.sh`; `EXTRA_PCR4` keeps the old values).
5. Roll the node group (`phase2/build/55-nodegroup-prod.sh <ami>` creates a new launch template version).
6. After the rollback window, remove the old value from the approved list.

### Reproducibility

[measured] Two builds of the same description (pinned repository version) gave two different PCR4 values; PCR7 and PCR12 were equal. The causes:

- KIWI 10.3.0 calls `veritysetup format` without `--salt` / `--uuid`, so every build uses a random salt. The dm-verity roothash differs, so `/etc/veritytab` in the initrd of the UKI differs, so PCR4 differs. KIWI has no setting for it.
- `mkfs.erofs` is called without `-U` / `-T`. In addition 15 file contents differ (rpmdb, dnf history and logs, ldconfig cache, random-seed, java cacerts, `/boot/mbrid`, `/etc/fstab` and others) and the mtime of 5939 files differs.
- One fix was tried (export `SOURCE_DATE_EPOCH`, fix the mtime of the staged files). It does not remove the random salt. Whether the other differences disappear after the fix was not measured again.

**Conclusion**: PCR4 **cannot be reproduced bit for bit**. Security is not affected: KMS releases only for the artifact of **that one build** (the PCR4 fixed in the policy), and every other build of the same description is refused. What is lost is the ability of a third party to compute the same PCR4 from the same source. The link between the reference value and the description can only be shown by the **build provenance record** (build log, raw image sha256, the git revision and `cosign_pub_sha256` inside the image, the PCR file).

This also decides how the tamper test is attributed (T1): the tampered image and the approved image were built from the same revision, with only `cosign.pub` replaced. The file lists of the two root file systems differ in **exactly two files** (`/etc/key-broker/cosign.pub` and `/etc/eks/eksntpm-source-ami`, which records its hash) [measured]. Because the build is not reproducible, "the PCR4 change is caused by the key replacement" is attributed through the provenance record (on the console `cosign_pub_sha256` is the throw-away key for the tampered image and the approved one for the approved image), not shown by "a rebuild gives the same PCR4". That the tampered image is refused does not depend on the attribution: only the approved build passes.

**The tool chain is not fully pinned.** The packages in the image come from a pinned repository, but the build host itself uses the latest AL2023 AMI at creation time (`phase2/build/10-builder.sh` reads the public SSM parameter), and KIWI and the other tools were first installed with dnf at their then-latest version. The recorded versions are kiwi 10.3.0, veritysetup 2.6.1, erofs-utils 1.8.6 and aws-nitro-tpm-tools 1.1.2; `40-build-eks.sh` now installs these versions, but the build host AMI and dependencies such as dracut still change over time. This does not affect security (the artifact of one build is what is approved); it affects whether a later rebuild gives the same result.

[inferred] If a third party must check the reference value independently: add a fixed salt / UUID capability to KIWI, or build bit-for-bit reproducible images with the Nix route ([public docs] aws/nitrotpm-attestation-samples).

## Measured results

### End-to-end cases on the final approved image

Command: `bash phase2/tests/e2e-p2.sh`. Node group `eksntpm-p2-prod`. PCR12 and PCR13 are all zeros. c9 ran on a LAB image built from the same revision (node group `eksntpm-p2-tpm`, with SSM) with `bash phase2/tests/persist-lab.sh`.

| Case | Result | Observed |
|---|---|---|
| c1 signed wallet image gets wallet | PASS | 200, sha256 of the content equals the sealed plaintext |
| c2 unsigned image | PASS | 403 `unsigned` |
| c3 image signed with another key | PASS | 403 `bad-signature` |
| c4 web image asks for wallet / web | PASS | wallet: 403 `kms-denied` (`InvalidCiphertextException`, wrong encryption context); web: 200, sha256 equal |
| c5 no attestation document | PASS | The operator's direct `Decrypt` / `ReEncrypt`, and `Decrypt` with the phase 1 `eksntpm-broker-role`, all give `AccessDeniedException` (explicit deny in the resource-based policy) |
| c6 old image | PASS | The effective policy has only the approved PCR4 and only the all-zero PCR13; the PCR4 values of the older builds are not in it; all Deny statements are present (including `DenyDecryptWithoutApprovedPCR13` and `DenyDecryptOutsideVpc`). When the list was switched, the old node got 403. |
| c7 reboot | PASS | After `reboot-instances`: new bootID, node Ready within 49 s, a new pod got 200; the CloudTrail `Decrypt` event shows a recipient PCR4 equal to the approved reference |
| c8 data disk is new at every boot | PASS | After the c7 reboot: `eksntpm-data` is `0 83886080 crypt` (new random key); containerd root directory has 0 entries after the mount; containerd `Requires=` / `After=` contains `eksntpm-data-disk.service`; the file system UUID changed; the kubelet pulled the wallet image again (Pulling event) |
| c9 data disk content does not survive a reboot (LAB, SSM) | PASS | `/mnt/data` is on `/dev/mapper/eksntpm-data` (crypt). A marker file was written, the instance rebooted (new bootID, Ready in 54 s). After the reboot the marker was absent, the UUID changed, the containerd root directory had 0 entries after the mount, none of 56 content blobs was older than the boot (19 images before, 16 after, all pulled or imported after boot), and PCR4 was unchanged and equal to the LAB reference |

History: on the previous prod build c1 to c8 passed. The c8 check of "entries in the containerd root directory" read the wrong path at that time, so its 0 was no evidence; it was fixed in the last build (see "Problems found and fixed"). On the first two prod builds c1 to c7 passed (c7: Ready 37 s after the reboot on the second build); the data disk of those builds was formatted at first boot and reused afterwards, so there was no c8.

### Tamper tests

Command: `bash phase2/tests/tamper-p2.sh`. **T1**: the tampered image ("AMI-B") is the approved prod source with only `broker/cosign.pub` replaced by a freshly generated P-256 public key. Its PCR4 was **not** added to the approved list. On the node console PCR4 equalled the reference of the tampered image and differed from the approved one. A demo image tag was signed with the throw-away private key for `app=wallet`, to simulate "the attacker controls the node image and therefore the verification key".

| Case | Result | Observed |
|---|---|---|
| T1a tampered node + application signed by the attacker | PASS | 403 `kms-denied / AccessDeniedException`: the tampered broker accepted the attacker's signature ([inferred] from the fact that the reason is `kms-denied` and not a signature error), and KMS refused because PCR4 is not on the approved list |
| T1b application signed by the attacker on the approved node | PASS | 403 `bad-signature`: the genuine broker does not accept the attacker's signature |
| T1c genuine signed wallet on the tampered node | PASS | 403 `bad-signature`: the tampered broker does not accept the genuine signature |
| T1ct CloudTrail | PASS | The tampered instance, with the node role, got `AccessDenied` (explicit deny in a resource-based policy) on `Decrypt` of the release key. The effective policy does not contain the tampered PCR4. In the same second there was a **successful** `Decrypt`: it is the envelope decryption of Secrets Manager with the AWS managed key `alias/aws/secretsmanager` (encryption context `SecretARN`) during `GetSecretValue`, not the release key. |
| T2 change a file of the read-only root while running, then reboot (LAB, SSM) | PASS (not persistent) | The NodeConfig file (not a broker file) was changed: the change is copied up to the tmpfs upper layer, the lower erofs is unchanged and not writable, **PCR4 is unchanged**. After the reboot (new bootID) the file was back to the original, the upper directory was empty, PCR4 was unchanged. |

**Limit that must be clear**: a TPM measures only at load time. Changes made to the root file system (the in-memory overlay) while the node runs **are not reflected in PCR4**, and KMS cannot see them before the next reboot. A read-only root with an in-memory overlay only guarantees that changes are **not persistent**. Whoever has node root can change the running system, including the broker, until the next reboot. The same holds for the data disk: it is new at every boot, but within one boot node root can change image layers and container content.

### What phase 2 solves

- "The broker and the public key are not measured": they are in the read-only root, and replacing them changes PCR4 so KMS refuses (T1). [measured]
- "The first node is trusted": the reference value comes from build time and equals the value on the node. [measured]
- G1: the kernel, the initrd, the command line and the dm-verity roothash are in the UKI covered by PCR4. [measured]
- The device plugin and the assignment of the TPM device to other pods: no device plugin is needed. [measured]
- The operator channel: the prod image has no SSM and the node role has no SSM permission. [measured]
- User data is not measured: the NodeConfig is baked into the image. [public docs] User data is not read (from the unit files, no negative test).
- Persistence of data-disk content: the disk is new at every boot (c8, c9). Pre-seeding: [inferred] not usable by construction; a purpose-built attack was not done.

### What phase 2 does not solve

- **Run-time changes**: see the limit above; only a reboot returns to the measured state.
- **The data disk is not measured**: a change of container content within one boot is not seen. Persistence across reboots is closed (c8, c9).
- **PCR4 is not reproducible**: the artifact of one build is approved; the link to the source is the provenance record.
- **PCR12 and PCR13 can only be all zeros**: the policy requires "no overriding command line, no credentials, no sysext". If you want to use these mechanisms, their measurements must enter the approval process.
- **A node that is compromised at run time** (a kernel vulnerability and so on): a TPM covers integrity at load time only. A read-only root, a broker without capabilities and no operator channel raise the bar but do not remove the risk. **Node root is a trust boundary.**
- **The broker runs as uid 0 and holds the containerd socket** (equivalent to node root). To narrow this you would need an intermediate layer that allows only read-only CRI calls.
- **Kubernetes RBAC and admission stay inside the trust boundary**: whoever can start a privileged pod or use a hostPath in a workload namespace is equivalent to node root; whoever can run or `exec` into a signed image can get the secret of that application.
- **Whoever decides which machine gets the node role** is a trust boundary (see "Credentials of the broker").
- Whoever holds `kms:PutKeyPolicy` can rewrite the key policy.
- The integrity of the application image while it runs.

### Instance type matrix

One launch template of the approved image was copied with only the instance type changed; a temporary node group was created with the node role; the serial console evidence was read and a smoke test was run on the node (wallet image asks for wallet, web image asks for wallet); then the node group was deleted. The key policy was not changed. The reference is the approved image on `m8a.large`.

| Instance type | CPU | PCR4 / PCR7 / PCR12 / PCR13 equal to the reference? | Smoke test |
|---|---|---|---|
| `m8a.large` (reference) | AMD | yes (source of the reference) | PASS (see above) |
| `c8a.large` | AMD | yes, all four | PASS: wallet 200, sha256 equal; web asks for wallet: 403 `kms-denied` |
| `m8i.large` | Intel | yes, all four | PASS: same |

- On both nodes the broker, containerd, kubelet and the data disk service were active, `amazon-ssm-agent` was not installed, the broker had CapEff all zeros and NoNewPrivs 1, and the data disk was `eksntpm-data: 0 83886080 crypt`.
- On the `c8a.large` boot `systemctl --failed` listed `set-hostname-imds.service` (console: `Failed to start set-hostname-imds`). It had no effect: the node registered with an IP-based host name and was Ready, the other services were active, the smoke test passed. It did not occur on `m8i.large` or on the earlier `m8a.large` boots; it was not investigated further.
- Phase 1 (the re-registered standard AMI) also read the same PCR4 and PCR7 on these two types, but only the PCR values were read there; the broker was not run.
- Only `.large` was tested. [inferred] PCRs measure the boot chain and the image content, which do not depend on the instance size, so larger sizes should be the same. This was not tested.

## Risks and open points

| # | Risk / unknown | Result |
|---|---|---|
| R1 | Do nodeadm, kubelet and containerd work on a read-only root with an in-memory overlay? | [measured] Yes. Two adaptations were needed: the import of the pause image and the file-based nodeadm configuration (see "Problems found and fixed", items 1 and 2) |
| R2 | Bootstrap of a managed node group with a self-built image | [measured] A managed node group with a launch template for a self-built AMI that injects no user data works, because the NodeConfig is baked into the image; the node role with an `EC2_LINUX` access entry is enough to register. During a rolling update the node group temporarily scaled to 3 nodes and back to 1 (about 14 minutes for the LAB node group); this is normal managed node group behaviour. |
| R3 | Data disk: mount, encryption, first-boot initialisation | [measured] A second 40 GiB encrypted gp3 volume; `eksntpm-data-disk.service` picks the whole disk that is not the root disk and has no partition (`nvme1n1` was picked, root `nvme0n1` excluded), opens it **at every boot** with a random key in dm-crypt plain mode and runs `mkfs.xfs`; containerd and `nodeadm-config` depend hard on it; no persistence across reboots (c9). The first two builds used "format at first boot and reuse, accept a disk labelled `eksntpm-data`"; its content could be pre-seeded, and this was changed after review. |
| R4 | Does the VPC CNI work with hop limit 1? | [measured] The VPC CNI, kube-proxy and the other DaemonSets work, pods get VPC IP addresses. [inferred] Other components of your cluster that are not on the host network and need IMDS must be checked by you. |
| R5 | Troubleshooting without SSM | [measured] `eksntpm-evidence.service` prints the PCR values, mounts, the dm table, unit states, hashes of the broker files and process privileges to the serial console at boot; read it with `aws ec2 get-console-output --latest`. A LAB variant (with SSM; PCR not on the approved list) is kept. The run-time log of the broker is not collected on prod nodes; production needs log forwarding. |
| R6 | Is Bottlerocket an easier route? | Not investigated. [inferred] |
| R7 | The work of rebuilding the image at every EKS release | [measured] The cycle "new build -> new PCR -> roll" was done by hand several times (four prod builds). It was not made a pipeline. |
| R8 | Is the build reproducible? | [measured] No (see "Reproducibility"); attribution needs the provenance record. |

### Problems found and fixed

1. **The pause image was missing and the node was NotReady.** The first LAB node stayed NotReady and every pod sandbox reported `failed to pull image "localhost/kubernetes/pause:latest"`. The official EKS AMI imports the pause image into `/var/lib/containerd` at AMI build time, but here `/var/lib/containerd` is a new data disk and empty on every new node. Fix: an `ExecStartPost` of containerd (`eksntpm-import-pause`) imports and pins `/etc/eks/pause.tar`. Later nodes were Ready with no manual step.
2. **Configuration source of nodeadm.** The official unit reads `imds://user-data`. It was replaced by a unit that uses only `--config-source file:///etc/eks/nodeadm.d/`, and the NodeConfig was baked in. `nodeadm-config` and `nodeadm-run` are oneshot units; `is-active` showing inactive is normal (`systemctl --failed` is empty).
3. **Data disk.** Image layers and pod data cannot live in the in-memory overlay, so `eksntpm-data-disk.service` (format + bind mount) was added and `nodeadm-config` depends on it. At first it formatted at first boot and reused afterwards; the review pointed out that data-disk content could then be pre-seeded (a disk with the label `eksntpm-data` was mounted as is). The next build opens it with a random key in dm-crypt plain mode and formats it at every boot (c8). The last build also made containerd depend hard on it and fixed the check after the mount (item 11).
4. **zram swap.** The example image has zram-generator; swap prevents kubelet from starting. It was removed.
5. **No `roothash=` on the command line.** This is how KIWI works: the roothash is in `/etc/veritytab` in the initrd of the UKI, also covered by PCR4. It was taken out of the UKI and compared (see "What is measured and what is not").
6. **Hardening of the broker unit.** The first unit baked into the image had no systemd hardening and no preserved `RuntimeDirectory` (a broker restart would delete `/run/key-broker` and invalidate the hostPath of client pods). The second prod build added the hardening and `RuntimeDirectoryPreserve=yes`; the same properties were first checked with `systemd-run` on a LAB node: no capability is needed. Because the image changed, the approved PCR4 was replaced.
7. **Different hash of the broker directory tree (locale of `sort`).** The tree hash printed on the console differed from the one recorded at build time although the files were identical: in the image `sort` uses `en_US.UTF-8`, on the build host `C.UTF-8`. It was changed to `LC_ALL=C sort`; this affects only later builds. [measured] On the next build the console hash equalled the recorded one.
8. **EKS source volume.** Every new image needs the snapshot volume of the official EKS AMI mounted on the build host. It was deleted once in the middle of the work and had to be created again from the same snapshot (`phase2/build/35-source-volume.sh`).
9. **First SSM command to a LAB node after a reboot stayed Pending.** The state of the SSM agent is in the in-memory overlay, so it registers again after a reboot. Cancel and send again.
10. **Meaning of PCR12, and PCR13.** An earlier draft wrote "PCR12 = 0 has no discriminating power". This is wrong: with Secure Boot off an overriding command line goes only into PCR12 (see "PCR policy"). From the third prod build the key policy also binds PCR13 = 0.
11. **Path of the data disk check (fixed in the last prod build).** On the third prod build `eksntpm-data-disk` counted "entries of the containerd root directory after the mount" in `/mnt/data/var-lib-containerd`, while the real bind source is `/mnt/data/var_lib_containerd`; its output 0 was therefore no evidence. The last build derives the source directory with the same function as the bind mount, checks that it really is mounted on `/var/lib/containerd`, and fails closed if the directory does not exist, cannot be listed or is not empty. containerd got a drop-in with `Requires=` + `After=eksntpm-data-disk.service`, so it does not start on the in-memory overlay when the data disk fails. The e2e case c8 asserts this output. [measured] 0 entries; c8 passed. The persistence test c9 was added on the LAB image (`phase2/tests/persist-lab.sh`).

## What production would still need

This sample ran in one cluster, one Region, with node groups of size 1. It is not a production design. Things that remain open:

1. **A build pipeline**: connect the build steps to your CI (build, archive the PCR files, approval, roll, remove old values); sign and archive the provenance record.
2. **Reproducible builds**: add a fixed verity salt / UUID capability to KIWI, or use the Nix route; otherwise nobody else can check the reference value.
3. **Multi-AZ, multi-node node groups**: capacity, rolling strategy and rollback window must be validated.
4. **Secure Boot with your own PK/KEK/db**, if you want a policy "release by signer" that spans versions.
5. **A comparison with Bottlerocket** (R6).
6. **Log forwarding** from nodes without SSM, persistent `/var/log`, and the read-only CRI intermediate layer.
7. Decisions that belong to you: is the residual list above acceptable; AL2023 or Bottlerocket; is "one node image per cluster" and an immutable, replace-only operating model acceptable; do you need Secure Boot; does a third party need to check the reference values (then reproducible builds are required); where the KIWI build fits into your existing image pipeline (Packer, EC2 Image Builder), and whether the build host needs a private mirror of the AL2023 repository instead of outbound access.

## How phase 2 is deployed with the lp scripts

The commands are in the [README](../README.md); the design of the layer is in [design.md](design.md), section "Least-privilege deployment (lp layer)". What it changes for phase 2:

- **One script, 19 steps.** `lp/10-deploy.sh` runs the phase 2 scripts of `phase2/build/` in order (`copy-ami`, `builder`, `source-volume`, `build`, `upload`, `node-role`, `nodegroup`, `verify-pcr`, `release-key`, `node-role-kms` and others) with the ops role only. It is idempotent and resumable. The first node is checked by `verify-pcr`: the live PCR4/7/12/13 and the `cosign_pub_sha256` of the boot evidence must equal the build-time reference **before** the release key is created. In the test run a deployment from zero took about 24 minutes and a second run changed nothing [measured].
- **Secret names.** The broker of the node image has `secret_prefix` `<PREFIX>/p2-`: a request for `datasource.password` reads the secret `<PREFIX>/p2-datasource.password`. A new secret therefore needs neither a new image nor a new PCR4. The node role may read only `<PREFIX>/p2-*` in its inline policy, and the boundary allows only `<PREFIX>/*`.
- **`ENABLE_SSM`.** `false` (default) builds the `prod` profile: no SSM agent, no login. `true` builds the `lab` profile with the SSM agent and attaches `AmazonSSMManagedInstanceCore` to the node role; the AMI is rebuilt, the node group is rolled and the release key policy gets the PCR4 of the new image. In the test run the switch to `true` took 32 minutes and back to `false` 14 minutes, and the sealed data did not have to be sealed again [measured]. An SSM session is node root and is not visible in the PCRs.
- **Custom networking and existing node groups.** `NODEGROUP_LABELS` adds node labels such as `k8s.amazonaws.com/eniConfig=<name>`; the labels `nitrotpm`, `eksntpm-phase` and `eksntpm-variant` are set by the scripts and cannot be given. `NODEGROUP_NAME` can take over an existing node group of ours (tag `Project=<PREFIX>`, launch template `<PREFIX>-p2-prod-lt`). `lp/00-env-check.sh` checks the `aws-node` settings, the ENIConfig and the zone of `SUBNETS`.
- **The launch template names the cluster security group** explicitly, because EKS checks `RunInstances` on the security group of the template as the caller, and the policy allows only that group and tagged groups [measured].
- **The approved list has one value.** The `release-key` step writes exactly the PCR4 of the current build (PCR12 and PCR13 as before). A rebuilt image has a new PCR4, and the step reports `FIX`. To approve two values during a rolling replacement, run `EXTRA_PCR4=<old value> bash phase2/build/70-release-key.sh` by hand; the next `lp/10-deploy.sh` resets the list to the current build. To go back to an old image, put the old value on the list the same way, wait about 60 seconds, and roll the node group back [inferred; the rolling replacement with two values was measured in phase 1 and with `EXTRA_PCR4` during the phase 2 image switches].
- **Other EKS versions and AMI drift.** The list `phase2/kiwi/eks-files.list` and the package versions in `phase2/kiwi/eks/appliance.kiwi` were taken from a 1.34 source AMI. `phase2/build/40-build-eks.sh` stops with `MISSING <path>` when a listed file is absent. In the test run the SSM parameter `recommended` pointed at a newer build of the 1.34 AMI than the one the list was taken from, and the build still worked and the PCR check passed [measured]. For another EKS version, confirm or regenerate the list ([lp/README-lp.md](../lp/README-lp.md), 2.5); this was not tested.
