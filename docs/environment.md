# Environment requirements and checklist

> Check each item before you deploy this sample in your own EKS cluster. Most items have a check command. The variables of the low-level scripts (`config.env`) are described in `config.env.example` and in the table below; the variables of the least-privilege flow (`lp/lp.env`) are in the section "Least-privilege flow (`lp/`)" at the end of this document. With the lp flow, `config.env` is generated from `lp/lp.env`; do not edit it.
> Evidence tags: [measured] = observed in a test run, [public docs] = from AWS documentation, [inferred] = reasoning, not tested. The tests ran in one account in `ap-northeast-1`.
> This is sample code for non-production use.

## `config.env`

| Variable | Meaning | Value in the tests |
|---|---|---|
| `PREFIX` | Name prefix of every resource and value of the tag `Project` | `eksntpm` for the low-level scripts (keep it: `k8s/device-plugin.yaml`, `k8s/guardrails.yaml`, `k8s/client-pod.sh` and `k8s/guardrails-admission.example.yaml` contain this value; if you change it, change those files too; `lp/10-deploy.sh` replaces it in `k8s/guardrails.yaml` for the lp flow, whose default prefix is `nitrotpmpoc`) |
| `REGION` | AWS Region | `ap-northeast-1` |
| `ACCOUNT` | Your 12-digit AWS account ID | the example file has the placeholder `<your-12-digit-account-id>` |
| `CLUSTER` | Name of your existing EKS cluster | - |
| `K8S_VERSION` | Kubernetes version of the cluster | `1.34` |
| `INSTANCE_TYPE` | Instance type of the TPM node; it must report `NitroTpmSupport=supported` (`.metal` types do not) | `m8a.large` |
| `SUBNETS` | Private subnets for the node group (they need outbound access, see below) | two private subnets of one VPC |
| `COSIGN` | The cosign binary (v2.6.x) | `cosign` |
| `CRICTL_VERSION` | crictl version baked into the broker image (phase 1) and into the node image (phase 2) | `v1.34.0` |
| `ENABLE_SSM` | `true` attaches `AmazonSSMManagedInstanceCore` to the node role (an SSM shell is node root) | `false` is the default and is what you should keep unless you troubleshoot |
| `P2_BUILDER_SUBNET`, `P2_BUILDER_TYPE` | Phase 2: subnet (default: the first of `SUBNETS`; it needs NAT egress) and instance type of the build host | default `c7i.2xlarge` |

## EKS cluster

| Item | Requirement | Check command |
|---|---|---|
| Kubernetes version | 1.29 or newer (tested: 1.34) | `aws eks describe-cluster --name $CLUSTER --query cluster.version` |
| Nodes can join the cluster | Authentication mode contains `API` or `API_AND_CONFIG_MAP` (a managed node group creates its access entry automatically) | `aws eks describe-cluster --name $CLUSTER --query cluster.accessConfig.authenticationMode` |
| **EKS Pod Identity agent** | The DaemonSet `eks-pod-identity-agent` runs in the cluster and tolerates `nitrotpm=true:NoSchedule` | see the note below |
| Subnets | At least one private subnet can reach ECR, KMS, Secrets Manager and STS (through NAT or VPC endpoints) | `aws eks describe-cluster --name $CLUSTER --query cluster.resourcesVpcConfig.subnetIds` |
| IP family | IPv4 clusters only (only IPv4 was tested). An IPv6 cluster has no `serviceIpv4Cidr` and `infra/20-nodegroup.sh` stops with an error | `aws eks describe-cluster --name $CLUSTER --query cluster.kubernetesNetworkConfig` |
| Pod Security Admission | The namespaces `key-broker` and the client namespace must both allow `privileged`: the broker mounts `/dev/tpmrm0` and the containerd socket, and the clients use a hostPath to mount the broker socket; `baseline` and `restricted` refuse both | `kubectl get ns key-broker kbdemo --show-labels` (look at `pod-security.kubernetes.io/enforce`) |
| kubectl permissions | Can create namespaces and DaemonSets, including a DaemonSet in `kube-system` (device plugin) | `kubectl auth can-i create daemonsets -n kube-system` |

**Outbound access**: nodes, pods and the build host need these addresses (through NAT or a proxy; a VPC endpoint covers AWS services only):

| Who | Address | Purpose |
|---|---|---|
| TPM node (kubelet pulls images) | `ghcr.io` | device plugin image `ghcr.io/squat/generic-device-plugin` |
| TPM node (kubelet pulls images) | `public.ecr.aws` | `amazonlinux:2023` and `aws-cli` images (reading PCRs, test cases) |
| Inside pods | The dnf repository of AL2023 (`cdn.amazonlinux.com` and others) | `infra/41-read-pcrs.sh` and the test cases run `dnf install tpm2-tools` in a pod |
| Build host (phase 1 only) | `github.com`, `api.github.com` | `infra/fetch-vendor.sh` downloads crictl (if this is not possible, put the file into `broker/vendor/` by hand). The lp flow and phase 2 do not need GitHub: see "Least-privilege flow" below |
| Build host | `public.ecr.aws`, the dnf repository of AL2023 | Building the broker image and the demo images |
| Pod Identity agent on the TPM node | `eks-auth.<region>.api.aws` | Exchanging credentials for the broker |
| Nodes and pods | Regional endpoints of ECR, KMS, Secrets Manager and STS | Pulling images, decrypting, reading ciphertext |
| Operator machine | CloudTrail (`cloudtrail.<region>.amazonaws.com`) | Case 7 looks up events |

**Check the DaemonSet for Pod Identity, not only the add-on list.** The agent can be the EKS managed add-on, or it can be installed by yourself with Helm, CDK or Terraform. In the second case `aws eks list-addons` is empty although the agent runs. The test cluster was in this second case.

```bash
kubectl -n kube-system get ds eks-pod-identity-agent \
  -o jsonpath='{.status.numberReady}/{.status.desiredNumberScheduled} tolerations={.spec.template.spec.tolerations}{"\n"}'
# expected: ready count equals the desired count; tolerations contain {"operator":"Exists"} or the taint nitrotpm
```

- If neither exists: install the managed add-on with `aws eks create-addon --cluster-name $CLUSTER --addon-name eks-pod-identity-agent`.
- If your own agent does not tolerate the taint `nitrotpm`: add the toleration, otherwise the broker on the TPM node cannot get credentials.
- If you cannot use Pod Identity you can use IRSA, but the trust policy of the role and the key policy of the release key must both be changed (see the README, section "Usage", subsection "Alternative credentials and cosign versions") ([inferred] not tested).

## Instance types

| Item | Requirement | Note |
|---|---|---|
| Instance type | A **virtualised** instance type that supports NitroTPM. [measured] Working: `m8a.large`, `c8a.large` (AMD) and `m8i.large` (Intel), in both phases (see the matrix below). Other NitroTPM types (for example m7i) were not tested | [public docs] [NitroTPM prerequisites](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/enable-nitrotpm-prerequisites.html). An unsupported type fails to launch; it does not fall back to a launch without a TPM. **Bare metal (`.metal`) types do not support NitroTPM** (see below) |
| Node AMI | The official EKS AL2023 AMI re-registered with `--tpm-support v2.0 --boot-mode uefi` | [measured] The official EKS AMI has TPM off by default. `infra/10-tpm-ami.sh` does this step |
| Architecture | x86_64 (tested). arm64 (Graviton) is supported by the AWS documentation but was not tested here | |
| Node group | A dedicated managed node group with the taint `nitrotpm=true:NoSchedule` and the label `nitrotpm=true` | `infra/20-nodegroup.sh` |
| Operator channel | In production do not open SSH or SSM on this node group | `ENABLE_SSM` in `config.env` is `false` by default; `infra/20-nodegroup.sh` attaches `AmazonSSMManagedInstanceCore` to the node role only if `ENABLE_SSM=true`. The test environment had SSM on for troubleshooting. An SSM session is node root |

**Instance type check** ([measured], `ap-northeast-1`, `aws ec2 describe-instance-types`):

| Instance type | NitroTpmSupport | Boot mode |
|---|---|---|
| `c8a.large`, `m8a.large` (AMD) | supported (2.0) | uefi, legacy-bios |
| `m8i.large` (Intel) | supported (2.0) | uefi, legacy-bios |
| `.metal` types such as `m8a.metal-24xl` and `m8i.metal-48xl` | **unsupported** | legacy-bios only |

**Measured instance type matrix** ([measured], `ap-northeast-1`): `m8a.large` is the reference (all earlier cases ran on it). The launch template of phase 1 and the launch template of the approved phase 2 image were each copied with only the instance type changed; a temporary node group was started, the PCRs were read, and the node group was deleted. The key policy was not changed during the test.

| Instance type | CPU | Phase 1: PCR4 / PCR7 equal to the approved value? | Phase 2: PCR4 / PCR7 / PCR12 / PCR13 equal to the approved image on `m8a.large`? | Phase 2 smoke test |
|---|---|---|---|---|
| `m8a.large` (reference) | AMD | Yes (the approved value was read on it) | Yes (the approved value was read on it) | PASS (phase 2 end-to-end cases) |
| `c8a.large` | AMD | Same (both reads) | All four are the same | PASS: wallet 200, sha256 equal; the web image asking for wallet: 403 `kms-denied` |
| `m8i.large` | Intel | Same (both reads) | All four are the same | PASS: wallet 200, sha256 equal; the web image asking for wallet: 403 `kms-denied` |

- **One KMS approval covers the three families**: the same AMI has identical PCR values on the three types, so the key policy does not need an approval per type. [measured] In phase 2 the secret was actually released on `c8a.large` and `m8i.large`.
- **Phase 1 only read the PCRs on `c8a.large` and `m8i.large`**; the broker was not run there, because the broker DaemonSet and the device plugin are scheduled only to the node group `<PREFIX>-tpm` and the temporary node group did not have them. [inferred] The other conditions of the phase 1 key policy (broker role, cluster tag) do not depend on the instance type, so equal PCRs should be released; this was not verified end to end on `c8a.large` and `m8i.large`.
- **Only `.large` was tested.** Larger sizes of the same family were not tested. [inferred] By design the PCRs measure the boot chain and the image content, not the instance size, so they should be equal; read the PCRs once on your target size before you go live.
- **One failure of `set-hostname-imds.service` on `c8a.large`**: on that one boot of the phase 2 `c8a.large` node, `systemctl --failed` listed `set-hostname-imds.service`. It had no effect: the node registered with an IP-based host name and was Ready, the broker, containerd, kubelet and the data disk service were active, and the smoke test passed. It did not occur on `m8i.large` or `m8a.large` and was not investigated further.

You can check any instance type yourself:

```bash
aws ec2 describe-instance-types --instance-types <instance-type> \
  --query 'InstanceTypes[].[InstanceType,NitroTpmSupport,BareMetal]' --output text
```

**Workloads on bare metal** (for example a latency-sensitive service on `.metal`) cannot get a secret with this sample, because there is no NitroTPM. Such a service can call a signing or decryption service that runs on a TPM node, so the key itself does not leave the TPM node; or you can use other controls for `.metal` nodes (a dedicated account, least privilege, audit). This was not built here.

**DaemonSets that tolerate every taint also land on the TPM node**, for example aws-node, kube-proxy, CSI drivers and monitoring agents. They do not get the TPM device, because the device is handed only to pods that request `devic.es/tpmrm`. Still, list these components and make sure you trust them:

```bash
kubectl get ds -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,TOL:.spec.template.spec.tolerations | grep -E 'operator:Exists\]|nitrotpm'
```

## AWS services and permissions

The identity that runs the deployment scripts needs these permissions (an administrator role is fine for a test; narrow it for anything else):

| Service | Purpose | Operations |
|---|---|---|
| EC2 | Copy and re-register the AMI, create launch templates | `ec2:CopyImage`, `ec2:RegisterImage`, `ec2:DescribeImages`, `ec2:CreateLaunchTemplate` and so on |
| EKS | Create the node group and the Pod Identity association | `eks:CreateNodegroup`, `eks:CreatePodIdentityAssociation` |
| IAM | Node role, broker role, CI signing role | `iam:CreateRole`, `iam:PutRolePolicy`, `iam:PassRole` |
| KMS | Two keys (sign key, release key) | `kms:CreateKey`, `kms:PutKeyPolicy`, `kms:CreateAlias` |
| ECR | Broker image, demo application images, signatures. The repository tags are `IMMUTABLE_WITH_EXCLUSION` with a `WILDCARD` exception for `sha256-*.sig` (so cosign can add signatures; see [design.md](design.md), section "CI side") | `ecr:CreateRepository`, `ecr:PutImageTagMutability`, `ecr:ListTagsForResource`, push permissions |
| Secrets Manager | Store the ciphertext | `secretsmanager:CreateSecret` |
| CloudTrail | Look up the attestation events (case 7) | `cloudtrail:LookupEvents` |

**The key policy of the release key refuses every Decrypt without an attestation document, including account administrators.** This is intended (see [design.md](design.md), section "KMS keys"). A secret that is encrypted under this key must have another recoverable copy at its source.

## Local tools

| Tool | Version | Purpose |
|---|---|---|
| AWS CLI | v2 | All `infra/` and `ci/` scripts |
| kubectl | Preferably within one minor version of the cluster ([measured] a 1.37 client with a 1.34 cluster worked for deployment and tests; the preflight prints a WARN) | Deployment and tests |
| Docker | With `buildx`, able to build `linux/amd64` images | Building the broker image and the demo images |
| cosign | **v2.6.x** (tested: v2.6.5) | Signing. cosign 3.x writes a new bundle format by default and the broker verifies the 2.x `.sig` format (see the README) |
| jq, openssl | Any recent version | Used by the scripts |
| `sha256sum` or `shasum` | Any (Linux normally has `sha256sum`, macOS has `shasum`) | The scripts compute digests; one of the two is enough |
| git, `base64` | Any | Phase 2 only: `phase2/build/40-build-eks.sh` records the build origin with git (short revision, with `-dirty` if there are uncommitted changes) and uses the time of the HEAD commit as `SOURCE_DATE_EPOCH`. Outside a git work tree it uses the build id `nogit-<first 8 hex of the sha256 over the build inputs (phase2/kiwi/eks, eks-files.list, broker/keybroker, broker/tpm-scrub.sh)>`, skips the uncommitted-changes check (one log line), and takes `SOURCE_DATE_EPOCH` from the environment if it is set, else the newest modification time of the build inputs. To see only the build id: `BUILD_ID_ONLY=1 bash phase2/build/40-build-eks.sh` (no AWS access; [measured] in a git repository and in a copy made with `git archive`; a full build in a directory without git was not tested). `phase2/build/ssm-run.sh` uses `base64` to encode the script it sends to the build host |

Phase 2 does not need the Session Manager plugin: `phase2/build/ssm-run.sh` uses SSM Run Command (`aws ssm send-command` + `get-command-invocation`) and opens no interactive session. Usage: `sh phase2/build/ssm-run.sh <instance-id> <local-script> [poll count, 15 s each]`; exit code 0 success, 1 failure, 2 still running after the last poll.

## Self-check before deployment

`infra/00-preflight.sh` checks the sections "EKS cluster" to "Local tools" above. It prints `OK`, `FAIL` or `WARN` with a reason for each item and exits 1 if any item is `FAIL`. You can skip checks with `--skip cosign[,other]` or `PREFLIGHT_SKIP=cosign`.

The preflight checks phase 1 only. The requirements of phase 2 (section "Extra requirements of phase 2") are not checked automatically. Check them by hand before you deploy:

```bash
# the subnet of the build host has outbound access (a route 0.0.0.0/0 to a NAT gateway)
aws ec2 describe-route-tables --filters Name=association.subnet-id,Values=$P2_BUILDER_SUBNET \
  --query 'RouteTables[].Routes[?DestinationCidrBlock==`0.0.0.0/0`].[NatGatewayId,GatewayId]' --output text
# the source AMI (the official EKS AMI copied by phase 1 infra/10-tpm-ami.sh) exists
aws ec2 describe-images --image-ids $COPY_AMI_ID --query 'Images[].[Name,State]' --output text
# the cluster authentication mode contains API (the phase 2 node role needs an EC2_LINUX access entry)
aws eks describe-cluster --name $CLUSTER --query cluster.accessConfig.authenticationMode
# after the build host is up: SSM is online
aws ssm describe-instance-information --filters Key=InstanceIds,Values=$P2_BUILDER_ID --query 'InstanceInformationList[].PingStatus'
```

## Extra requirements of phase 2

Phase 2 ([phase2-attestable-eks-ami.md](phase2-attestable-eks-ami.md)) builds the Attestable EKS node AMI on top of the phase 1 environment. The phase 1 deployment must be finished first (`config.env`, `.state/state.env`, the ECR repositories with the signed demo images, the sign key). The extra requirements follow; the relevant script is in brackets.

**Build host** (`phase2/build/10-builder.sh`):

| Item | Requirement | Note |
|---|---|---|
| Operating system | AL2023 x86_64 | The script takes the latest AMI of the public SSM parameter `/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64`. Tested: `c7i.2xlarge`, 60 GiB gp3 (`P2_BUILDER_TYPE` can change the type) |
| Network | **A private subnet with outbound access through NAT**; a security group without inbound rules | The subnet is set by `P2_BUILDER_SUBNET` (default: the first of `SUBNETS`). Outbound access is needed to the AL2023 package repository (build tools, packages of the image) and to `public.ecr.aws` (base image of the demo images). The build host does **not** need `github.com`: crictl is taken from an OCI artifact (tag `vendor-crictl-<CRICTL_VERSION>`) in your own ECR repository `<PREFIX>-demo`, which the `vendor` step of `lp/10-deploy.sh` pushes from the two files that you downloaded by hand into `lp/vendor/`; `phase2/build/40-build-eks.sh` checks the layer digest and the sha256 against `broker/vendor/crictl-<CRICTL_VERSION>-linux-amd64.tar.gz.sha256` (the lp scripts copy that file from `lp/vendor/`; `infra/fetch-vendor.sh` also downloads it) |
| Management channel | Managed by SSM; no SSH | The instance role has `AmazonSSMManagedInstanceCore`; IMDSv2 required, hop limit 1. All build and upload commands are sent through `phase2/build/ssm-run.sh` |
| Instance role `<PREFIX>-p2-builder-role` | Only the EC2 permissions needed for build and upload, narrowed by the tag `Project=<PREFIX>` | `ec2:DescribeVolumes` / `DescribeSnapshots` / `DescribeImages`; `ec2:CreateVolume` (only with the tag `Project=<PREFIX>`, or from the root snapshot of the source AMI or a snapshot with that tag); `ec2:AttachVolume` / `DetachVolume` / `DeleteVolume` (only for volumes and instances with the tag); `ec2:CreateSnapshot` (only of a volume with the tag; the new snapshot must carry the tag too); `ec2:RegisterImage` (`Resource: *`); `ec2:CreateTags` only at creation time (`ec2:CreateAction` is `CreateVolume` / `CreateSnapshot` / `RegisterImage` and the request tag is `Project=<PREFIX>`); it cannot re-tag an existing resource |
| EKS source volume | In the Availability Zone of the build host, a volume made from the root snapshot of the source AMI, mounted read-only | `phase2/build/35-source-volume.sh`; do not terminate the build host, only stop it (the source volume is attached to it) |
| Upload | The build host creates a temporary EBS volume, writes the image with `dd`, verifies the sha256 by reading back, takes a snapshot and calls `register-image --tpm-support v2.0 --boot-mode uefi` | `phase2/build/upload-raw.sh`; [measured] 8 to 9 minutes from start to registered AMI for a 6 GiB image |

**Source AMI**: the official EKS AL2023 AMI that phase 1 `infra/10-tpm-ami.sh` copied into your account (`COPY_AMI_ID` in `.state`). Phase 2 takes the non-rpm files (nodeadm, kubelet and so on) from its root snapshot and installs the rpm components at the same versions from a pinned AL2023 repository.

**Node role `<PREFIX>-p2-node-role`** (`phase2/build/60-node-role.sh`):

- It trusts `ec2.amazonaws.com`; the managed policies are only `AmazonEKSWorkerNodePolicy`, `AmazonEKS_CNI_Policy` and `AmazonEC2ContainerRegistryReadOnly`; **no SSM policy**.
- The inline policy allows only: `kms:Decrypt` on the phase 2 release key, reading the secrets `<PREFIX>/p2-*`, and reading the signatures in the repositories `<PREFIX>-*`.
- It creates an EKS access entry of type `EC2_LINUX` (the cluster authentication mode must contain `API`). The broker runs as a systemd service on the node and uses this instance role directly, not Pod Identity.

**Launch template** (`phase2/build/55-nodegroup-prod.sh`):

| Item | Requirement |
|---|---|
| Instance type | A virtualised type that supports NitroTPM (`INSTANCE_TYPE` in `config.env`); [measured] `m8a.large`, `c8a.large` and `m8i.large` work (see "Instance types") |
| Boot mode | UEFI; the AMI is registered with `--tpm-support v2.0 --boot-mode uefi` (done by the upload script) |
| IMDS | IMDSv2 required, `HttpPutResponseHopLimit=1` |
| Data disk | A second EBS volume `/dev/xvdb`, 40 GiB gp3, encrypted, `DeleteOnTermination=true`; at every boot the image opens it with a random key in dm-crypt and formats it again |
| User data | Not needed: the NodeConfig, labels and taint are baked into the image, and the image can join only the cluster it was built for |

**The identity that runs the deployment scripts needs extra permissions** (in addition to the table "AWS services and permissions"):

| Service | Purpose | Operations |
|---|---|---|
| EC2 | Build host, security group, source volume, launch template; the node group starts instances through it | `ec2:RunInstances`, `ec2:StartInstances` / `StopInstances`, `ec2:CreateSecurityGroup`, `ec2:CreateVolume` / `AttachVolume`, `ec2:CreateLaunchTemplate`, `ec2:CreateLaunchTemplateVersion`, and `ec2:GetConsoleOutput` (see below) |
| IAM | Build host role and instance profile, phase 2 node role | `iam:CreateRole`, `iam:AttachRolePolicy`, `iam:PutRolePolicy`, `iam:CreateInstanceProfile`, `iam:AddRoleToInstanceProfile`; `iam:PassRole` for `<PREFIX>-p2-builder-role` and `<PREFIX>-p2-node-role` |
| KMS | The phase 2 release key `alias/<PREFIX>-p2-release` | `kms:CreateKey`, `kms:PutKeyPolicy`, `kms:CreateAlias` |
| EKS | Node group and the access entry of the node role | `eks:CreateNodegroup`, `eks:UpdateNodegroupVersion`, `eks:CreateAccessEntry`, `eks:DescribeCluster` |
| SSM | Send commands to the build host | `ssm:SendCommand`, `ssm:GetCommandInvocation`, `ssm:DescribeInstanceInformation`, `ssm:GetParameter` (reads the public AL2023 AMI parameter) |

Whoever can `iam:PassRole` `<PREFIX>-p2-node-role`, change the launch template or the node group, or register images in the account is inside the phase 2 trust boundary (see [phase2-attestable-eks-ami.md](phase2-attestable-eks-ami.md), section "Credentials of the broker").

**Phase 2 nodes have no SSM**: the prod image has no `amazon-ssm-agent` and the node role has no SSM permission. Verification on the node uses the serial console: at boot `eksntpm-evidence.service` prints the PCR values, mounts, the dm table, unit states, hashes of the broker files and process privileges to the serial console. Read it with `ec2:GetConsoleOutput`:

```bash
aws ec2 get-console-output --instance-id <instance-id> --latest --output text | grep EKSNTPM-EVIDENCE
```

For interactive troubleshooting on a node use the LAB variant with SSM (build it with `phase2/build/40-build-eks.sh lab <name>` and start the node group with `phase2/build/50-nodegroup.sh`; it uses the phase 1 node role `<PREFIX>-node-role`, which must have `AmazonSSMManagedInstanceCore`, that is, phase 1 with `ENABLE_SSM=true`). The PCR values of a LAB image are not put on the approved list.

**Cleanup**: all phase 2 resources are named `<PREFIX>-p2-*` and carry the tag `Project=<PREFIX>`; `infra/99-cleanup.sh` removes them together (node groups, launch templates, the build host and its security group, the source volume, leftover temporary upload volumes, AMIs and snapshots, the two phase 2 roles, the release key, the secrets). Check with `--dry-run` first.

## Least-privilege flow (`lp/`)

The lp flow deploys phase 2 into an existing cluster with a restricted set of permissions (see [design.md](design.md), section "Least-privilege deployment (lp layer)" and [lp/README-lp.md](../lp/README-lp.md)). Requirements that differ from the low-level scripts:

**Machines and roles**

| Item | Requirement |
|---|---|
| Ops machine | An Amazon Linux 2 instance (or any host) with an instance role that can reach the AWS service endpoints and the cluster API. The administrator attaches the ops policies to this existing role. By design it needs no Internet access and no docker; this was **not tested** (the ops machine of the test run had Internet access) [inferred] |
| Tools on the ops machine | AWS CLI **v2** (AL2 ships v1; the scripts refuse v1; put `/usr/local/bin` first in `PATH`), `kubectl` within one minor version of the cluster, `cosign` 2.6.x, `jq` 1.6 or newer, `openssl`, `curl`, `sha256sum`. For the unit tests also `python3` and `pytest` |
| kubectl access | The role of the ops machine needs an EKS access entry (or an `aws-auth` mapping) and the Kubernetes permissions to create a namespace, a ResourceQuota and pods, `pods/exec`, delete pods and read nodes; this is granted by the cluster administrator, and `lp/00-env-check.sh` checks it with `kubectl auth can-i` |
| Administrator | One-time permissions for IAM, Access Analyzer, EKS and EC2 to run `lp/admin/apply-policies.sh`; AWS CLI v2 and `jq` |
| Policies | Three ops managed policies and one boundary managed policy are created; the ops role can carry at most 10 managed policies in the check that the script uses (add 3 more when the EC2 sample shares the role) |

**`lp/lp.env`** (copy `lp/lp.env.example`; the administrator and the operator must use the same content because the values are written into the policies)

| Variable | Meaning | Default / value in the tests |
|---|---|---|
| `PREFIX` | Name prefix and value of the tag `Project`; lowercase letters, digits and `-`, at most 20 characters | `nitrotpmpoc` |
| `REGION` | AWS Region | `ap-northeast-1` (the only Region tested) |
| `ACCOUNT` | 12-digit account id | placeholder in the example file |
| `CLUSTER` | Existing EKS cluster; it is not modified, only `<PREFIX>-*` node groups and access entries are added | `eks` in the tests |
| `K8S_VERSION` | Cluster version `1.xx`; selects the official EKS AL2023 AMI as the image source | `1.34` (the only version tested) |
| `SUBNETS` | Private node subnets in the cluster VPC | two subnets |
| `BUILDER_SUBNET` | Build host subnet, in the cluster VPC, with a `0.0.0.0/0` route to a NAT gateway | one subnet |
| `INSTANCE_TYPE` | Node type; must report `NitroTpmSupport=supported` | `m8a.large` |
| `COSIGN` | cosign binary (2.6.x) | `cosign` |
| `ENABLE_SSM` | `true`: node image with the SSM agent and the SSM policy on the node role (troubleshooting only) | `false` |
| `BUILDER_TYPE` | Build host type | `c7i.2xlarge` |
| `CRICTL_VERSION` | crictl version; the files `lp/vendor/crictl-<version>-linux-amd64.tar.gz` and its `.sha256` must be in place | `v1.34.0` |
| `EKS_ECR_ACCOUNT` | Account that owns the EKS add-on image registry of the Region; `lp/lib-lp.sh` has defaults, and `lp/00-env-check.sh` compares it with the cluster | `602401143452` for `ap-northeast-1` |
| `NODEGROUP_NAME` | Node group name, default `<PREFIX>-p2-prod`; may name an existing node group of ours | default |
| `NODEGROUP_LABELS` | Extra node labels `"k=v k2=v2"`; VPC CNI custom networking needs `k8s.amazonaws.com/eniConfig=<ENIConfig name>` and `SUBNETS` limited to the zone of that ENIConfig | empty |

`lp/lib-lp.sh` removes same-named variables that happen to be exported in the shell before it reads `lp.env`, so `lp.env` and `.state/state.env` are the only sources. The EKS file list `phase2/kiwi/eks-files.list` and the package versions in `phase2/kiwi/eks/appliance.kiwi` come from a 1.34 source AMI; for another EKS version you must confirm or regenerate them ([lp/README-lp.md](../lp/README-lp.md), 2.5).

**Network**: the three kinds of machines and the domains that were observed are in [lp/docs/egress-allowlist.md](../lp/docs/egress-allowlist.md). In short [measured]: only the build host needs addresses outside AWS (`public.ecr.aws` and its CloudFront address for the base image, `cdn.amazonlinux.com` and the AL2023 S3 repository address for packages); GitHub is not needed; the ops machine contacts only AWS service endpoints and the cluster API (cosign needed no Sigstore TUF address for signing); the node needs the EKS API endpoint, ECR, KMS, Secrets Manager and EC2 endpoints plus whatever your cluster add-ons already pull (the VPC CNI image of the test cluster came from `us-west-2`). With `ENABLE_SSM=true` the node subnets also need the SSM, SSM messages and EC2 messages endpoints. An explicit HTTP proxy is not handled by the scripts.

**Permissions of the ops role**: see the section "Permissions" of the [README](../README.md) and [lp/policy/README.md](../lp/policy/README.md). The three policy files of the review copy are in `lp/policy/rendered-example/`.

**Account-level side effect**: in some accounts something outside this sample (for example a Lambda function) attaches `AmazonSSMManagedInstanceCore` to every new role, including the node role. The production image has no SSM agent and the boundary gives the node role no SSM permission, so it has no effect; `lp/90-cleanup.sh` detaches the policy before it deletes the role [measured].
