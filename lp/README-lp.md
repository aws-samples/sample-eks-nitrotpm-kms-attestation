# lp: least-privilege deployment guide (administrator / operator / application owner)

This guide is for the case where you deploy phase 2 of the signed-image secret-release solution (an Attestable EKS node AMI with the `key-broker` baked into its read-only root file system) into an **existing** EKS cluster, using one restricted set of permissions instead of administrator rights. Three roles each read one part:

| Role | What they do | Read |
|---|---|---|
| Administrator | Once: creates the permissions boundary and the ops policies and attaches them to the existing role of the ops machine; can undo it afterwards | Part 1 |
| Operator | On the ops machine (Amazon Linux 2): prepares the tools, fills in `lp/lp.env`, runs `lp/10-deploy.sh`, cleans up | Part 2 |
| Application owner | Signs the application's image, seals business data, writes the pod, reads the secret, checks the negative cases | Part 3 |

Part 4 is a list of manual verification steps (command plus expected output). The numbers come from test runs in `ap-northeast-1` with EKS 1.34 and an `m8a.large` node [measured]. Other Regions and EKS versions were not tested; where a step depends on the Region or the EKS version, the text says so.

Conventions: `<PREFIX>` defaults to `nitrotpmpoc`. Every resource that is created has a name that starts with `<PREFIX>-` and the tag `Project=<PREFIX>` (Kubernetes objects carry the label `project=<PREFIX>`).

Package versions. The numbers v0.3 to v0.9 below are the iterations of this lp layer; the text names the version where a behavior was added: v0.3 (no GitHub access from the build host, egress allow-list), v0.5 (`ENABLE_SSM` switch), v0.6 (`lp/biz/onboard.sh`), v0.7 (VPC CNI custom networking, `NODEGROUP_NAME`, `NODEGROUP_LABELS`), v0.8 (KMS tagging statements that coexist with the EC2 sample), v0.9 (read permissions scoped by resource, three ops policies).

---

## Part 1: administrator

### 1.1 What the two permission files are

| File (template) | Becomes | Purpose |
|---|---|---|
| `lp/policy/ops-policy.json.tpl` | The ops policy `<PREFIX>-ops` (split into three managed policies), attached to the **existing** instance role of the ops machine | All AWS permissions that `lp/00-env-check.sh`, `lp/10-deploy.sh` and `lp/90-cleanup.sh` need on the ops machine: 46 statements, each one explained in `lp/policy/README.md`. Since v0.9 read permissions are also scoped by resource (KMS, IAM, Secrets Manager and ECR are readable only by the name of this prefix or by tag; the other List / Describe calls are limited to one Region). The statements that still have `Resource: *`, and why, are listed in that file under "Statements that are still `Resource: *`" |
| `lp/policy/boundary-policy.json.tpl` | A managed policy `<PREFIX>-boundary`, **attached to no role** | The permissions boundary. Every role that ops creates (the build host role, the node role) must carry it; the effective permissions of such a role are its own policy intersected with the boundary |

An IAM managed policy can hold at most 6144 characters (white space not counted). The rendered ops policy is about 14.4K characters [measured with `lp/admin/render-example.sh`], which does not fit into one managed policy, so **the ops policy is attached as three managed policies**: `<PREFIX>-ops` (21 statements, about 5.7K, with all the explicit Deny statements), `<PREFIX>-ops-2` (15 statements, about 5.7K) and `<PREFIX>-ops-3` (10 statements, about 3.1K). There is one template; `apply-policies.sh` (managed mode is the default) does the split in statement order. What you create in total is: 3 ops policies and 1 boundary policy (`<PREFIX>-boundary`, 16 statements, about 5.8K of 6144), four managed policies; the boundary is attached to no role.

For a one-time review by a security team there are rendered examples in `lp/policy/rendered-example/`:

- `ops-policy-combined.json`: all 46 ops statements in one JSON file (**for review only; it cannot be created as one managed policy**).
- `nitrotpmpoc-ops.json`, `nitrotpmpoc-ops-2.json`, `nitrotpmpoc-ops-3.json`: the three managed policies as they are attached (the same statements as the combined file, in three parts; `<OPS_ROLE>` is the role name of the ops machine, which `apply-policies.sh` fills in from its argument).
- `nitrotpmpoc-boundary.json`: the boundary policy, 16 statements.

In these files the account, Region, cluster and so on are replaced by the markers `<ACCOUNT>`, `<REGION>`, `<CLUSTER>`, `<CLUSTER_SG>` (the cluster security group), `<BUILDER_SUBNET>` (the build host subnet), `<VPC>` (the VPC of the cluster), `<EKS_ECR_ACCOUNT>` (the account that owns the EKS add-on image registry), `<BUILDER_TYPE>` and `<INSTANCE_TYPE>` (the build host and node instance types, used in the `RunInstances` condition). They are not the ids of any real environment. To regenerate them, run `lp/admin/render-example.sh` (offline, it does not call AWS). When you apply the policies for real, `apply-policies.sh` renders them from `lp/lp.env` and the real cluster, into `lp/policy/rendered/` (this directory has real ids and is in `.gitignore`).

The optional statement `SimKubeAssumeRole` is added only when you pass `--kube-assume-role <role-arn>` to `apply-policies.sh` (it adds `sts:AssumeRole` on that role, for `kubectl` access through an existing role). You do not need it in the normal flow, and none of the example files contains it.

### 1.2 Why a permissions boundary

Ops has to create IAM roles (the build host role and the node role), so it needs `iam:CreateRole`, `iam:AttachRolePolicy` and `iam:PutRolePolicy`. Without a boundary this would allow it to create an administrator role for itself. The boundary prevents that:

1. `iam:CreateRole` is allowed only for **two fixed role names**, `<PREFIX>-p2-node-role` and `<PREFIX>-p2-builder-role`, and only if the request carries `iam:PermissionsBoundary = <PREFIX>-boundary`.
2. The ops policy has two **explicit Deny** statements: ops cannot change the boundary policy itself (`CreatePolicyVersion`, `DeletePolicy`, `DeletePolicyVersion`, `SetDefaultPolicyVersion`), and cannot remove or replace the boundary of any role (`DeleteRolePermissionsBoundary`, `PutRolePermissionsBoundary`).
3. `iam:AttachRolePolicy` is allowed only for four AWS managed policies (`AmazonEKSWorkerNodePolicy`, `AmazonEKS_CNI_Policy`, `AmazonEC2ContainerRegistryReadOnly`, `AmazonSSMManagedInstanceCore`); `iam:PassRole` only for these two roles and only to ec2 / eks.
4. The boundary allows only what these roles really need (SSM managed instance, EKS node and CNI, read-only ECR on `repository/<PREFIX>-*`, push to `<PREFIX>-demo`, read of Secrets Manager `<PREFIX>/*`, `Decrypt` on KMS keys that carry the tag and the alias `alias/<PREFIX>-*`). Even if ops writes a wider inline policy on a role, the effective permissions do not exceed the boundary. The boundary is also narrowed per role (`aws:PrincipalArn`): the node-only permissions (ENI actions of the CNI, reading the ciphertext, `kms:Decrypt`, pulling the EKS add-on images, `eks:DescribeCluster`) go only to the node role, and the build-host-only permissions (SSM, volume / snapshot / AMI actions, push to `<PREFIX>-demo`) only to the build host role. In addition, `iam:PutRolePolicy`, `DeleteRolePolicy`, `DetachRolePolicy` and `AttachRolePolicy` are allowed only on roles whose **permissions boundary is still `<PREFIX>-boundary`**.

### 1.3 How tags and name prefixes limit the scope

| Kind of action | How it is limited |
|---|---|
| Read-only (`Describe*`, `Get*`, `List*`) | Since v0.9: by resource where the API supports it (KMS keys with the tag, our roles / profiles / policies, secrets `<PREFIX>/*`, repositories `<PREFIX>-*`); the calls that have no resource-level permissions are listed one by one with `Resource: *` and limited to the Region (`aws:RequestedRegion`) |
| **Create** a resource (EC2 volume / launch template / security group / instance / image, EKS node group, KMS key, ECR repository, Secrets Manager secret, IAM role / instance profile) | The create request must carry the tag `Project=<PREFIX>` (`aws:RequestTag/Project`), and `aws:TagKeys` may only be `Project` (EC2 also allows `Name`) |
| **Change / delete** an existing resource | The resource must already carry the tag `Project=<PREFIX>` (`aws:ResourceTag/Project`), and `aws:RequestedRegion = <REGION>` |
| Tagging afterwards | EC2 can be tagged only at creation (`ec2:CreateAction`); `TagResource` on KMS keys is allowed only for keys that already carry the tag `Project=<PREFIX>` (since v0.8; before, two explicit Deny statements did this and conflicted with the EC2 sample on the same role); EKS `TagResource` is allowed only for the cluster itself, node groups `<PREFIX>-*` and the access entry of our node role. Result: nobody can pull a foreign resource into scope by tagging it |
| IAM roles / instance profiles | Name limit (two roles + instance profile `<PREFIX>-p2-builder-role`) plus tag; `iam:PassRole` only for these two roles |
| Aliases, secrets, repositories | `alias/<PREFIX>-*`, `secret:<PREFIX>/*`, `repository/<PREFIX>-*` |

What ops does **not** get, on purpose: `kms:Decrypt` (only a node that passed attestation can decrypt), `secretsmanager:GetSecretValue`, `iam:CreatePolicy*`, `ssm:StartSession`, `eks:UpdateAccessEntry` and `AssociateAccessPolicy`. The full statement to script step table is in `lp/policy/README.md`.

### 1.4 How to apply

Precondition: `lp/lp.env` exists in the lp directory. **The operator fills it in first (see 2.4) and hands it to the administrator.** `apply-policies.sh` reads it to render the policies: `PREFIX`, `REGION`, `ACCOUNT`, `CLUSTER`, `BUILDER_SUBNET`, `BUILDER_TYPE`, `INSTANCE_TYPE` and `EKS_ECR_ACCOUNT` are written into policy conditions, so the `lp.env` on the ops machine must stay identical afterwards. The administrator credentials need read and write permissions for IAM, Access Analyzer, EKS and EC2; the machine needs AWS CLI v2 and `jq`. The name of the existing instance role of the ops machine is written `<ops-role-name>` below.

```bash
# Render and validate only (IAM is not changed):
lp/admin/apply-policies.sh <ops-role-name> --render-only
# Apply:
lp/admin/apply-policies.sh <ops-role-name>
```

What the script does:

1. Reads the VPC and the security group of the cluster (`eks:DescribeCluster`) and requires `BUILDER_SUBNET` to be in that VPC.
2. Renders the two templates and runs `aws accessanalyzer validate-policy --policy-type IDENTITY_POLICY` on every result; it stops on ERROR or SECURITY_WARNING findings.
3. Creates (or updates to a new default version, keeping at most 5 versions per policy) the managed policies `<PREFIX>-boundary` (**attached to no role**), `<PREFIX>-ops`, `<PREFIX>-ops-2` and `<PREFIX>-ops-3`, and attaches the three ops policies to `<ops-role-name>`. The role name is also written into the policy: `ReadOpsSelf` lets the role read and simulate only itself. Other policies that already exist are not touched.
4. It can be run again; when nothing changed it prints `unchanged` / `already attached`.

Notes:

- **Managed-policy mode is the default** (three managed policies plus the boundary). IAM allows at most **10 managed policies per role** in the check the script uses (a quota; you can ask for a higher value in Service Quotas): the managed policies already on the ops role plus these 3 must not exceed it (add 3 more if you also install the EC2 sample on the same role). The script counts before it writes and stops with a message if the policies do not fit. `--inline` is the other mode: it writes the ops policy as **one inline policy**. IAM allows only 10240 characters for all inline policies of a role together, and this policy (about 14.4K) does not fit alone, so the script stops before writing and says how many characters are missing. Do not use `--inline` [measured: the script refuses it]. The old option `--managed` is still accepted and equals the default.
- Applying by hand (without the script): (1) take `nitrotpmpoc-boundary.json`, `nitrotpmpoc-ops.json`, `nitrotpmpoc-ops-2.json` and `nitrotpmpoc-ops-3.json` from `lp/policy/rendered/` (or from `rendered-example/`, replacing the markers with real values; replace `<OPS_ROLE>` with the role name of the ops machine); (2) `aws iam create-policy --policy-name <PREFIX>-boundary --policy-document file://...`, and the same for the other three (tag them with `Project=<PREFIX>`); (3) `aws iam attach-role-policy --role-name <ops-role-name> --policy-arn arn:aws:iam::<ACCOUNT>:policy/<PREFIX>-ops`, the same for `-ops-2` and `-ops-3`; **do not attach the boundary**.
- The script and the manual way **only add** policies to `<ops-role-name>`; they do not change its trust policy or its existing policies.
- Do not delete `<PREFIX>-boundary` while the roles exist: the roles that were created reference it (IAM does not allow deleting a policy that is still referenced).

### 1.5 How to undo it afterwards

In this order:

1. The operator runs the cleanup first: `lp/90-cleanup.sh --yes` (see 2.6). It deletes everything lp created, including the two roles.
2. Detach and delete the lp policies with one command (without `--yes` it only prints the plan):
   ```bash
   lp/admin/remove-policies.sh <ops-role-name>          # prints what it would do
   lp/admin/remove-policies.sh <ops-role-name> --yes    # detaches the ops policies, deletes the ops policies and the boundary
   ```
   After this the ops role is back to its previous state; the boundary policy is skipped (not deleted) while a role still uses it [measured]. The manual way:
   ```bash
   aws iam detach-role-policy --role-name <ops-role-name> --policy-arn arn:aws:iam::<ACCOUNT>:policy/<PREFIX>-ops
   aws iam detach-role-policy --role-name <ops-role-name> --policy-arn arn:aws:iam::<ACCOUNT>:policy/<PREFIX>-ops-2
   aws iam detach-role-policy --role-name <ops-role-name> --policy-arn arn:aws:iam::<ACCOUNT>:policy/<PREFIX>-ops-3
   ```
3. Delete the managed policies (non-default versions first: `aws iam list-policy-versions`, then `aws iam delete-policy`): `<PREFIX>-ops`, `<PREFIX>-ops-2`, `<PREFIX>-ops-3`, `<PREFIX>-boundary`. The boundary policy can be deleted only after the two roles are gone (no entity uses it any more).
4. In an emergency step 2 can be done alone and first: the permissions stop at once. Existing node groups and KMS keys are not affected; they still need the cleanup script or an administrator.

Note: the cleanup script does not delete the policies `<PREFIX>-boundary` / `<PREFIX>-ops*` (they belong to the administrator), and it does not touch the cluster or the other node groups in it. After step 2 the ops machine loses all lp permissions at once.

### 1.6 Residual risks (known; the administrator and the security team should be aware of them)

The full list and the reasons are in `lp/policy/README.md`, "Residual risks". In short:

- **Ops has full control of the node group it creates.** The launch template, AMI, userData, labels and taints are chosen by ops (`CreateLaunchTemplate`, `CreateLaunchTemplateVersion`, `UpdateNodegroupConfig`), and the node receives the pods of the kube-system DaemonSets. The node role is still capped by the boundary and the release key still requires the PCR attestation, but what those DaemonSet pods do on that node is not constrained by lp. If a DaemonSet in the cluster holds sensitive content, restrict it on the cluster side (taints, NetworkPolicy, admission policy).
- **The trust policy of `iam:CreateRole` is not restricted.** Ops can create a `<PREFIX>-p2-*` role that trusts any principal; its permissions are still capped by the boundary.
- **`iam:AddRoleToInstanceProfile` has no condition on the role that is added.** To use it, the attacker also has to pass `iam:PassRole`, which allows only the two fixed roles.
- **List / Describe calls in the Region are still `Resource: *`** (since v0.9 they are listed one by one and limited to the Region; the API does not support resource-level limits for them). They can show metadata of other instances in the same account, the content of launch templates (including userData), and so on. Since v0.9, reads on KMS, IAM, secrets and ECR are limited to names of this prefix or resources that carry the tag `Project=<PREFIX>`.
- **`CreateNodegroup` has no limit on instance type, subnet or disk** (only on cluster and request tag; `PassRole` only for the two fixed roles).
- **The source AMI of `CopyImage` is limited only to Amazon's official images in the Region** (`ec2:Owner=amazon`), not to one AMI id.
- **ENI changes of the VPC CNI have no tag condition.** The boundary allows adding the three tag keys that the CNI writes itself to ENIs that already carry `Project=<PREFIX>`, and it allows a read-only pull from the registry accounts of the EKS add-on images (all Regions).
- **`eks:TagResource` on the cluster ARN** (needed by `CreateNodegroup --tags`): the condition can only require that the request tag is `Project=<PREFIX>`. By policy semantics, ops can therefore change an **existing** `Project` tag value on the cluster to `<PREFIX>` (other tags cannot be changed, and no statement uses the `Project` tag of the cluster as a condition, so no additional permission results). In the test run `CreateNodegroup` did not tag the cluster [measured]. If your cluster uses a `Project` tag (for cost allocation or similar), assess this item. Details: `lp/policy/README.md`.
- **Ops is the administrator of the release key** (`PutKeyPolicy`, limited to tagged keys). It has no IAM permission for `kms:Decrypt`, but in theory it can change the key policy to allow itself; the change shows up in CloudTrail. Decrypting still requires the PCR attestation. This is a trust assumption of the sample.
- **KMS tag / alias authorization is eventually consistent.** After a key is created, the condition takes seconds to minutes to take effect; the scripts retry a limited number of times (10 x 6 seconds).
- Name collisions: a `<PREFIX>-*` resource that somebody else created in the same account is treated as in scope; the scripts check the `Project` tag before they use it and refuse a resource without it.

---

## Part 2: operator

The ops machine is an Amazon Linux 2 instance that already has the ops policies attached (it has an instance role and can reach the AWS service endpoints and the cluster API). The domain names observed in a test run are listed in [`lp/docs/egress-allowlist.md`](docs/egress-allowlist.md). By design the ops machine **does not need Internet access**: everything that needs the Internet (installing build tools, pulling docker images) is done by the scripts on the **build host**, which has NAT egress. **GitHub does not have to be allowed**: the only file that comes from GitHub, crictl, is downloaded by you (2 files, on any machine with Internet access; see the "crictl" row in 2.2), put into `lp/vendor/`, and the `vendor` step of `10-deploy.sh` pushes it with the AWS CLI into your own ECR repository `<PREFIX>-demo`; the build host takes it from there.

> **"An ops machine without Internet access" was not verified.** The ops machine of the test run could reach the Internet, so this premise was **not tested** [inferred]. On the ops machine the scripts use the network only for: (1) AWS service endpoints (STS, EKS, EC2, ECR (`api.ecr` and `<account>.dkr.ecr`), KMS, Secrets Manager, SSM, S3, IAM, Resource Groups Tagging; the "network" section of `lp/00-env-check.sh` probes each one on 443); (2) the Kubernetes API of the cluster (kubectl); (3) `cosign sign` / `cosign verify`: signing uses `--tlog-upload=false` with the key in KMS (`awskms://`), verification uses `--insecure-ignore-tlog=true` and a local public key, so by design there is no connection to Rekor or Fulcio. **This was not tried on a machine without any network**: on the first run on your ops machine, check that cosign does not try to go online (it would time out or fail). Everything else (docker, dnf, public.ecr.aws) runs on the build host.

### 2.1 Unpack and location

```bash
git clone <your copy of this repository> && cd <repository-directory>
cp lp/lp.env.example lp/lp.env      # then fill it in as in 2.4
```

All scripts run from the repository root (`lp/00-env-check.sh`, `lp/10-deploy.sh`, `lp/90-cleanup.sh`). The run state is kept in `.state/` (`state.env`, the signing public key, ciphertexts and so on); **do not delete it**, a resumed run depends on it. `lp/lp.env` and `.state/` hold real resource ids: do not commit them to git and do not send them to others.

### 2.2 Tools to install on the ops machine (AL2, offline method)

The idea: download on a machine with Internet access, move the files to S3, and fetch them on the ops machine with `aws s3 cp`. `<your-bucket>` is your own bucket. The ops policy has **no** S3 permission, so this step is done with credentials other than the ops role, or by someone who has the permission; it is enough that the ops machine can read the files afterwards.

| Tool | Requirement | Install |
|---|---|---|
| AWS CLI | **v2** (AL2 ships v1 in `/usr/bin/aws`; the scripts refuse to run with v1) | On a machine with Internet: `curl -o awscliv2.zip https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip`, move it to S3; on the ops machine: `unzip -q awscliv2.zip && sudo ./aws/install -i /usr/local/aws-cli -b /usr/local/bin` (add `--update` if it was installed before) |
| kubectl | Within +-1 minor version of the cluster (cluster 1.34: use 1.33 to 1.35, 1.34 recommended) | `curl -LO https://dl.k8s.io/release/v1.34.0/bin/linux/amd64/kubectl` and `.../kubectl.sha256`; on the ops machine `echo "$(cat kubectl.sha256)  kubectl" \| sha256sum -c && sudo install -m 0755 kubectl /usr/local/bin/kubectl` |
| cosign | **2.6.x** (the broker verifies signatures written by this version; other versions were not tested) | `curl -LO https://github.com/sigstore/cosign/releases/download/v2.6.5/cosign-linux-amd64`; on the ops machine `sudo install -m 0755 cosign-linux-amd64 /usr/local/bin/cosign`; if it is in another path, set `COSIGN=/path/to/cosign` in `lp.env` |
| jq | 1.6 or newer | `sudo yum install -y jq` (when the AL2 repository is reachable), otherwise `curl -LO https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-amd64` and `sudo install -m 0755 jq-linux-amd64 /usr/local/bin/jq` |
| **crictl (2 files, downloaded by hand)** | Version = `CRICTL_VERSION` of `lp.env` (default `v1.34.0`; use the `v<K8S minor>.x` release that matches your cluster). **The build host does not access GitHub**, so you download these 2 files on any machine with Internet access and copy them to `lp/vendor/` on the ops machine | Download page: `https://github.com/kubernetes-sigs/cri-tools/releases/tag/v1.34.0`. The two files: `https://github.com/kubernetes-sigs/cri-tools/releases/download/v1.34.0/crictl-v1.34.0-linux-amd64.tar.gz` and `https://github.com/kubernetes-sigs/cri-tools/releases/download/v1.34.0/crictl-v1.34.0-linux-amd64.tar.gz.sha256`. Create the directory (`mkdir -p lp/vendor`) and put **both files** there. For another version replace `v1.34.0` in the URLs (the version appears in the directory and in the file name). `lp/00-env-check.sh` checks that the tarball is there and that its sha256 equals the `.sha256` file; the `vendor` step of `10-deploy.sh` checks it again and pushes it into ECR. (`infra/fetch-vendor.sh` is a different path: it downloads crictl for the container image build of phase 1 and needs GitHub access.) |
| openssl, base64, sha256sum, curl | Part of AL2 | - |

**Watch the PATH.** AWS CLI v2 installs to `/usr/local/bin`, AL2's v1 is in `/usr/bin`. Many login methods (especially `sudo -u ec2-user`) have `/usr/bin` first in PATH and find v1 first. Before you run the scripts:

```bash
export PATH=/usr/local/bin:$PATH
hash -r; aws --version        # must be aws-cli/2.x
```

(This is the problem the test run hit: with `sudo -u ec2-user` the PATH found v1 first and the deploy script rightly refused it [measured].)

kubectl also needs authorization on the Kubernetes side: the IAM role of the ops machine needs an EKS access entry for the cluster (or an `aws-auth` mapping) with these permissions, in the `kbdemo` namespace and at cluster level: create a namespace, ResourceQuota and pods, `pods/exec`, delete pods, read nodes. This is an authorization by the cluster administrator and is not part of the ops IAM policy; `lp/00-env-check.sh` checks each item with `kubectl auth can-i`.

### 2.3 `lp/00-env-check.sh` (read-only check)

```bash
export PATH=/usr/local/bin:$PATH
lp/00-env-check.sh | tee env-check.log
```

It is read-only (no AWS write, no kubectl write) and always exits with 0. The last line is `env-check: <n> failure(s), <m> warning(s)`. Each line is `[OK]`, `[WARN]` or `[FAIL]`; a `FAIL` has a fix hint. What it checks: `lp.env`; the tools and their versions; the calling identity (the account equals `lp.env`); that the boundary policy and the ops policies are in place; a set of positive and negative probes of the ops policy with `iam:SimulatePrincipalPolicy` (what must be allowed is allowed, what must be denied is denied); the 443 connectivity of each AWS endpoint; the cluster (version, authentication mode, the kubectl context is that cluster, `can-i`); whether the registry account that kube-system actually uses equals the one in the boundary; node subnets and instance type; the route of the build host subnet to NAT; the SSM parameter of the official EKS AMI. **Deploy only with 0 failures.**

### 2.4 Fill in `lp/lp.env`

| Variable | Meaning | Value in the test run | Note |
|---|---|---|---|
| `PREFIX` | Prefix of all resource names and the tag value; lowercase letters, digits and `-`, starts with a letter, at most 20 characters | `nitrotpmpoc` | Must equal what the administrator used to render the policies, otherwise the policies do not match |
| `REGION` | Region | `ap-northeast-1` | Only this Region was tested |
| `ACCOUNT` | 12-digit account id | - | Your account |
| `CLUSTER` | Name of the existing EKS cluster (it is not modified; only `<PREFIX>-*` node groups and access entries are added) | `eks` | Your cluster name |
| `K8S_VERSION` | Cluster version (`1.xx`); selects the official EKS AL2023 AMI used as the image source | `1.34` | Only 1.34 was tested; see 2.5 |
| `SUBNETS` | Node subnets (space separated, quoted); they must be in the cluster VPC | two private subnets | The node instance type must be offered in the AZs of these subnets; the script checks it |
| `BUILDER_SUBNET` | Build host subnet | one private subnet | **Must have a `0.0.0.0/0` route to a NAT gateway** (the build host installs docker, kiwi and so on); env-check checks it. It must be in the VPC of the cluster, and the policy allows only this subnet |
| `INSTANCE_TYPE` | Node instance type | `m8a.large` | **Must support NitroTPM** (`NitroTpmSupport=supported`; `.metal` types do not) and be offered in the chosen AZs; env-check uses `describe-instance-types` and `describe-instance-type-offerings`. Whether a type is available in another Region is not known: rely on the env-check result and re-check the PCR result for another type |
| `COSIGN` | cosign executable | `cosign` | 2.6.x |
| `ENABLE_SSM` | (optional) whether the node can be logged in to with SSM for troubleshooting, `true` / `false`, default `false`; see 2.6.1 | `false` | Read the security impact in 2.6.1 before you set `true`; the node subnets then need 3 SSM endpoints |
| `BUILDER_TYPE` | (optional) build host instance type | `c7i.2xlarge` | Must be offered in the AZ of the subnet |
| `CRICTL_VERSION` | (optional) the crictl version baked into the image; the 2 files that you download by hand are `lp/vendor/crictl-<version>-linux-amd64.tar.gz` and `.tar.gz.sha256` (see 2.2) | `v1.34.0` | The minor version that matches `K8S_VERSION`; see 2.5 |
| `EKS_ECR_ACCOUNT` | (optional) account that owns the EKS add-on image registry (kube-proxy, VPC CNI, coredns) of the Region | default `602401143452` | `lib-lp.sh` has built-in defaults for some Regions that use another account (for example `800184023465` for `ap-east-1`). env-check reads the registry account that kube-system actually uses and compares it with this value; if they differ, change this variable and **ask the administrator to run `apply-policies.sh` again** (it is written into the boundary policy). Otherwise the node cannot pull the CNI / kube-proxy images and the node group ends in `CREATE_FAILED` |
| `NODEGROUP_NAME` | (optional) node group name, default `<PREFIX>-p2-prod`, must start with `<PREFIX>-` | default | May name an existing node group of ours: tagged `Project=<PREFIX>` and using the launch template `<PREFIX>-p2-prod-lt`, for example one created by hand |
| `NODEGROUP_LABELS` | (optional) extra Kubernetes labels of the node group, `"k=v k2=v2"` | empty | **VPC CNI custom networking** (pods in separate subnets, selected by ENIConfig) needs `k8s.amazonaws.com/eniConfig=<ENIConfig name>`, and `SUBNETS` may then contain only the node subnet in the zone of that ENIConfig; see "Custom networking" below |

Other points:

- **Image registry Region.** In the test run the VPC CNI image of this cluster came from `us-west-2` and kube-proxy from `ap-northeast-1`, so the boundary uses a **wildcard for the Region and a fixed account** for the EKS add-on registry [measured]. In your cluster, check in which Region the add-on images come from (`kubectl -n kube-system get ds -o jsonpath='{..image}'`). The node subnets must reach these ECR registries (NAT, or VPC endpoints for `ecr.api`, `ecr.dkr` and S3).
- **Instance type and PCRs.** PCR4 is the measurement of the image and does not depend on the instance type; still, confirm with the `verify-pcr` result of the real node (the deploy script does this).
- **AMI and SSM.** The official EKS AMI is taken from the public SSM parameter `/aws/service/eks/optimized-ami/<K8S_VERSION>/amazon-linux-2023/x86_64/standard/recommended/image_id`; env-check checks that the parameter exists for your version.
- Whether the KMS condition keys `kms:RecipientAttestation:NitroTPMPCR*` work in a Region other than `ap-northeast-1` was **not verified**; the `release-key` step and the smoke test show it (the signed image does not get a 200).

### 2.4.1 VPC CNI custom networking (pod subnets separate from node subnets)

When custom networking is on (`AWS_VPC_K8S_CNI_CUSTOM_NETWORK_CFG=true` on `aws-node`), a node must be able to find its ENIConfig. Otherwise `aws-node` does not start, the node stays NotReady and the node group ends in `CREATE_FAILED` (`NodeCreationFailure`).

- **Select the ENIConfig by node label** (`ENI_CONFIG_LABEL_DEF` is not set): set `NODEGROUP_LABELS="k8s.amazonaws.com/eniConfig=<name>"` in `lp/lp.env`. One label selects one ENIConfig, which belongs to one Availability Zone, so `SUBNETS` must contain only the node subnet of that zone. Other labels that other node groups of your cluster use (for example `app=true`) can be written in the same variable.
- **Select by Availability Zone automatically** (`ENI_CONFIG_LABEL_DEF=topology.kubernetes.io/zone`): no label is needed, but there must be an ENIConfig with the zone name for the zone of every subnet in `SUBNETS`.
- `lp/00-env-check.sh` reads the `aws-node` settings and checks the label, that the ENIConfig exists, and that the pod subnet of the ENIConfig is in the same zone as `SUBNETS`; it reports FAIL if not.
- An existing node group that lacks these labels gets them from `lp/10-deploy.sh` with `update-nodegroup-config` (the `nodegroup` step shows `FIX ... lacks the labels`); the nodes are not replaced.
- A node group that you created by hand and that works (tagged `Project=<PREFIX>`, using the launch template `<PREFIX>-p2-prod-lt`) can be taken over with `NODEGROUP_NAME`; it does not have to be re-created.

### 2.5 Other EKS versions: confirm or regenerate `phase2/kiwi/eks-files.list`

The node image is not a conversion of the official AMI as a whole. KIWI builds a minimal Attestable image from scratch on the build host, and then the files of the official EKS AMI that **do not belong to any rpm package** (nodeadm, kubelet, ecr-credential-provider, systemd units and so on) are copied in according to a list. This list, `phase2/kiwi/eks-files.list` (42 lines), and the package versions pinned in `phase2/kiwi/eks/appliance.kiwi` (containerd, runc, nerdctl, soci-snapshotter) **come from a 1.34 source AMI**. Only 1.34 was tested [measured]. About the **drift of the source AMI**: the list was taken from one build of the 1.34 AMI, but when the test run was done the SSM parameter `recommended` pointed at a newer build, and `copy-ami` copied that one. The build with that copy succeeded and the PCR verification passed. So a minor AMI update does not necessarily invalidate the list; this is one observation, not a guarantee [measured]. After every AMI update, the `MISSING <path>` check of `40-build-eks.sh` and the comparison in step 2 below remain the way to decide. When you move to another EKS version:

1. First run `lp/10-deploy.sh --only copy-ami`, `builder` and `source-volume` (with your `K8S_VERSION`), so that a read-only copy of the official AMI of that version is mounted at `/mnt/eks` on the build host. When `40-build-eks.sh` copies the files and finds one of them missing from the list, it prints `MISSING <path>` and stops; it does not continue silently. This is the minimum protection. It also prints `/mnt/eks/etc/eks/release` (if that does not contain the version you expect, that is the warning).
2. On the build host, regenerate the list of "files that do not belong to any rpm" and compare it with the current list (**this method was used to produce the current list on 1.34, but it was not run on another source AMI**; adapt it to the real result):
   ```bash
   cd /mnt/eks
   find usr etc opt -xdev \( -type f -o -type l \) | sed 's#^#/#' \
     | while read -r f; do rpm --root /mnt/eks -qf "$f" >/dev/null 2>&1 || echo "$f"; done > /tmp/unowned-new.txt
   diff <(grep -v '^#' /path/to/phase2/kiwi/eks-files.list | grep -v '/$' | sort) <(sort /tmp/unowned-new.txt)
   ```
   For each new file decide whether you need it. The header of `eks-files.list` names the groups that are left out on purpose: cloud-init, update-motd, dkms / efa / nvidia helpers, ebs-initialize, the bootstrap.sh stub, `nodeadm-config.service` and `nodeadm-run.service` (replaced by the versions in `phase2/kiwi/eks/root/` that read only the baked-in NodeConfig), the legacy network-scripts, setup-local-disks and set-kernel-arg.
3. Look up the runtime package versions of the source AMI and update `appliance.kiwi`: `rpm --root /mnt/eks -qa | grep -E '^(containerd|runc|nerdctl|soci-snapshotter|kernel|iptables-nft)'`. The kernel (6.12 now, as in the 1.34 AMI) must be aligned too. The PCR4 of the new build changes, so **all signatures and the release key must be redone with the new PCR4** (the `release-key` step creates the key from the new build result).
4. Set `CRICTL_VERSION` to the matching `v<minor>.x` and download 2 files by hand into `lp/vendor/`: `crictl-<version>-linux-amd64.tar.gz` and `crictl-<version>-linux-amd64.tar.gz.sha256` (page `https://github.com/kubernetes-sigs/cri-tools/releases/tag/<version>`, download link format as in 2.2). Use the `.sha256` file published upstream; do not compute it yourself.
5. The NodeConfig fields of `nodeadm` may change between versions (`phase2/build/40-nodeconfig.sh` generates and checks it). After the first build look for the line `NodeConfig: ... (checked)` in the deploy log; if the node does not come up, read the console output of the node (`aws ec2 get-console-output --instance-id <node> --latest --output text`).

> This section is the **riskiest part and was not tested on any EKS version other than 1.34**. For another version, run the whole flow up to `verify-pcr` first (the first 13 steps of 2.6) and see whether the node becomes Ready and the PCRs equal the build result, before you continue.

### 2.6 `lp/10-deploy.sh`: steps, timing, resume, idempotency

```bash
export PATH=/usr/local/bin:$PATH
lp/10-deploy.sh --dry-run        # read-only probes; prints for each step SKIP / CREATE / FIX / RESUME; changes nothing
lp/10-deploy.sh                  # full deployment (start to end; finished steps are SKIPped)
lp/10-deploy.sh --from nodegroup # start at one step; earlier steps are not looked at
lp/10-deploy.sh --only smoke --force   # run one step (--force only for smoke: run the smoke test again)
```

The steps (19, in sequence) and the timing measured in the test run in `ap-northeast-1`. The timing includes probing and waiting. The first time column is the first deployment while the policy was still being completed; the second is a clean redeployment from an empty environment with the final policy [measured]:

| # | Step | What it does | First deployment | Clean redeployment |
|---|---|---|---|---|
| 1 | `sign-key` | Creates the KMS signing key `alias/<P>-sign` (ECC P-256) and exports the public key `broker/cosign.pub` | about 2 s | 7 s |
| 2 | `ecr` | Creates the repository `<P>-demo` (tags are immutable except the cosign `.sig` tags) | about 1 s | < 1 s |
| 3 | `vendor` | Checks the crictl package that you downloaded into `lp/vendor/` (sha256 equals the `.sha256` file), and pushes it with the AWS CLI as an OCI artifact (one layer) into `<P>-demo` with the tag `vendor-crictl-<version>`; SKIP if the repository already has the layer. The build host takes it from this repository later and does not access GitHub | (step added after this run) | about 10 s (2 upload parts, 19.6 MB) |
| 4 | `copy-ami` | Copies the official EKS AL2023 AMI into a tagged copy in your account (image source) | about 1-2 min | 71 s |
| 5 | `builder` | Creates the build host role (with the boundary), the security group and the build host (`c7i.2xlarge`), waits for SSM Online | about 5 min the first time; about 0.5 min when the role and others exist | 78 s (including role / security group / instance) |
| 6 | `demo-images` | `docker build` and push of the three demo images wallet, web and unsigned **on the build host** | about 1.3 min | 74 s |
| 7 | `sign` | Signs wallet and web with the KMS signing key on the ops machine (`ci/sign.sh`) | under 1 s | < 1 s |
| 8 | `source-volume` | Creates the source volume from the root snapshot of the AMI copy and attaches it to the build host | about 0.5-1.5 min | 83 s |
| 9 | `build` | Builds the production image with KIWI on the build host; polled | about 3.3-4.2 min | 253 s (4.2 min) |
| 10 | `upload` | The build host `dd`s the raw image to an EBS volume, takes a snapshot, registers the AMI; polled | about 9-10 min (the snapshot is most of it) | 596 s (9.9 min) |
| 11 | `node-role` | Creates the node role (with the boundary; three managed policies `AmazonEKSWorkerNodePolicy`, `AmazonEKS_CNI_Policy`, `AmazonEC2ContainerRegistryReadOnly` plus an inline policy; **not** `AmazonSSMManagedInstanceCore`, the production image has no SSM agent) and the EC2_LINUX access entry | about 0.4 min | 25 s |
| 12 | `nodegroup` | Launch template plus managed node group `<P>-p2-prod` (taint `nitrotpm=true:NoSchedule`); waits for ACTIVE and node Ready | **about 22 min** (see the note below) | **155 s (2.6 min)** |
| 13 | `verify-pcr` | Reads the console evidence of the node; PCR4/7/12/13 must equal the build-time reference, otherwise **no release key is created** | about 7 s | 36 s (waiting for the console evidence) |
| 14 | `release-key` | Creates the KMS release key `alias/<P>-p2-release` (bound to PCR4+12+13, the node role and the VPC) | about 10 s | 4 s |
| 15 | `node-role-kms` | Adds `kms:Decrypt` on the release key to the node role | about 10 s | 14 s |
| 16 | `ns` | Namespace `kbdemo` (label `project=<P>`) plus ResourceQuota guardrails | about 3 s | < 1 s |
| 17 | `seal` | Seals the demo secrets `p2-wallet` and `p2-web` (random 256 bits); the ciphertext goes into Secrets Manager | about 5 s | 10 s |
| 18 | `smoke` | Three client pods: the signed wallet gets a 200 and the sha256 equals the plaintext; the unsigned image gets a 403 `unsigned`; web asking for wallet gets a 403 `kms-denied` | about 15 s | 14 s |
| 19 | `stop-builder` | Stops the build host (not deleted: the source volume is still attached) | about 1 min | about 70 s |

**Clean redeployment (final policy, from an empty environment after the cleanup script)**: one run of `lp/10-deploy.sh` took **1453 s (24.2 min)**, with 0 `AccessDenied`, 0 manual interventions and 0 policy changes. The time of each step was derived from the log time stamps (precision a few seconds). The KMS key, repository, roles and node group that were created after the cleanup went through the final policy and boundary again, including the conditions `ec2:InstanceType`, `iam:PermissionsBoundary` and the boundary narrowed per role, which had been checked only by simulation before [measured]. In the first column the `nodegroup` step took about 22 min because the first node group went to `CREATE_FAILED` for a missing policy permission (about 34 minutes of waiting), was deleted and re-created, and then the CNI had to become ready; **this is not a normal duration**. In the clean deployment, with the policy in place, the node group step (including the launch template) took about 2.6 min and had no `CREATE_FAILED`. The polling limit of `nodegroup` is 80 polls of about 30 s. In that run the step `node-role-kms` was a `FIX` (the release key is created after the node role, so the script creates the role first and adds `kms:Decrypt` later; this is by design), and `stop-builder` was a `FIX` (the build host was running and was stopped).

**A walk-through from the package only**: unpacked in a new directory using only the package and its guide: the administrator ran `apply-policies.sh`, the operator ran `00-env-check.sh` (0 failures) and `10-deploy.sh` from zero, which took about 23.5 min with 0 `AccessDenied`. A second run had all 18 steps `SKIP` in 38 s (the `vendor` step was added later and makes it 19). The application check then gave: `datasource.password` with the signed wallet image 200 with a matching sha256, the unsigned image 403 `unsigned`, web 403 `kms-denied`, and `p2-wallet` still 200 [measured].

**Without access to GitHub**: with Route 53 Resolver DNS Firewall blocking `github.com`, `*.github.com`, `githubusercontent.com` and `*.githubusercontent.com` in the cluster VPC, a deployment from zero with only the package completed in 23 min 50 s, a second run printed `deploy: 19 step(s) skipped, 0 step(s) did work` (39 s), and the application check was as expected. The Resolver query log showed no query of a GitHub domain from the build host [measured].

**Probing and idempotency**: every step first reads the real state; there are only four results: `SKIP` (already correct), `FIX` (exists but wrong or not recorded: it is corrected), `CREATE`, and `RESUME` (a long task is already running: wait for it, do not restart it). Records go to `.state/state.env`. After a complete run, another run must have all 19 steps `SKIP` (`deploy: 19 step(s) skipped, 0 step(s) did work`); `--dry-run` also shows only SKIP. After the clean redeployment the same held: `--dry-run` showed only SKIP and nothing to do, and a complete second run took 38 s [measured].

**Resume after a failure**: if a step fails, the script prints `stopped in step '<step>' (rc=N). Fix the cause, then resume: lp/10-deploy.sh --from <step>`. After you fix the cause, run `lp/10-deploy.sh` again (or add `--from <step>`). The long tasks (build, upload, nodegroup) have a polling limit; on timeout the script prints how to continue; a task that has already started goes on running on the build host and the next run shows `RESUME` and does not submit it twice.

**Common failures**:

| Symptom | Cause and fix |
|---|---|
| A step stops with `AccessDenied` | The administrator's policies and the scripts do not match (different versions, or `lp.env` differs from the values used to render the policies, such as `BUILDER_SUBNET` or `EKS_ECR_ACCOUNT`). Give the action and the resource from the error to the administrator and compare with `lp/policy/README.md`. A short `AccessDenied` right after a KMS key or role was created is retried by the scripts |
| Node group `CREATE_FAILED` (`NodeCreationFailure`) | The node did not become Ready; usually the CNI image cannot be pulled (`EKS_ECR_ACCOUNT` is wrong, or the subnet cannot reach ECR). The next run deletes the failed node group and re-creates it (`FIX`) |
| `verify-pcr` fails (PCR4 differs) | The node does not run the expected image. **Do not create the release key by hand.** Check whether the node group uses the AMI that the `upload` step registered |
| `AWS CLI v2 required` | The PATH found v1 first; see 2.2 |
| `kubectl context ... different cluster` | The current kubectl context is not `CLUSTER`; the script refuses to change another cluster. Switch with `aws eks update-kubeconfig --name <CLUSTER> --region <REGION>` |

### 2.6.1 Turn SSM on the node on or off (`ENABLE_SSM`)

By default the node image has no SSM agent and the node has no way to log in. When you need to log in to a node for troubleshooting:

1. **Administrator**: run `lp/admin/apply-policies.sh <ops-role-name>` once more. The boundary policy of this version allows the node role to register with SSM; the earlier version allowed it only for the build host.
2. **Egress allow-list**: add `ssm.<region>.amazonaws.com`, `ssmmessages.<region>.amazonaws.com` and `ec2messages.<region>.amazonaws.com` for the node subnets, or create VPC endpoints for these three services.
3. **Operator**: set `ENABLE_SSM=true` in `lp/lp.env` and run `bash lp/10-deploy.sh` again.

The script is idempotent and redoes only the steps that depend on this switch:

| Step | What it does |
|---|---|
| `build`, `upload` | Rebuilds the image with the SSM agent (the KIWI `lab` profile) and registers a new AMI (the name carries `-ssm`) |
| `node-role` | Attaches `AmazonSSMManagedInstanceCore` to the node role |
| `nodegroup` | Rolls the node group to the new AMI; the node is replaced once and the pods on it are rescheduled |
| `verify-pcr`, `release-key` | The new image has another PCR4; the release key policy is changed to allow the new PCR4 |

You can run `bash lp/10-deploy.sh --dry-run` first and confirm that only these steps (plus starting and stopping the build host, and `smoke`) are not SKIP.

Measured in the test run: switching from `false` to `true` took 32 minutes, with 9 steps redone and 10 skipped; the node showed Online in SSM and `send-command` worked; the sealed `datasource.password` did not have to be sealed again; the signed image read it with a 200, the unsigned image got a 403, and the web image reading wallet got a 403. Switching back to `false` took 14 minutes (the production build on the build host and the original AMI were reused), the PCR4 went back to the original value, the new node was not in SSM, and the application results were the same. A further run without a change had all 19 steps SKIP [measured].

**What does not change**: the two KMS keys themselves, the sealed data in Secrets Manager (it does not have to be sealed again), the cosign signatures and the images in ECR.

Setting it back to `false` and running again switches back to the image without SSM, and the release key allows only the PCR4 of that image. If the production build of the earlier run is still on the build host, it is reused. `AmazonSSMManagedInstanceCore` stays on the node role (the image has no agent, so it is not used); `lp/90-cleanup.sh` detaches it during cleanup.

**Security impact (you must know this)**:
- An SSM session is root on the node. It can read the keys that the key-broker and the pods have already decrypted in memory.
- The PCRs measure only the image loaded at boot and cannot see that somebody logs in later; KMS still allows the decrypt.
- So with `ENABLE_SSM=true`, "not tampered with" is proven only up to the moment of boot; after that, IAM decides who can open a session.
- Turn it on only in a test environment. If you need it in production, narrow the `ssm:StartSession` authorization by node tag, turn on the Session Manager session log, and audit with CloudTrail.

### 2.7 `lp/90-cleanup.sh`: cleanup

```bash
lp/90-cleanup.sh --dry-run     # lists what would be deleted (read-only calls only)
lp/90-cleanup.sh --yes         # really deletes (irreversible)
```

It deletes in reverse order of creation: namespace `kbdemo`, node group and access entry, build host / source volume / security group, launch template, AMIs and snapshots, secrets (`<P>/*`, deleted at once), ECR repository, KMS keys (**scheduled for deletion in 7 days**) and aliases, IAM roles and the build host instance profile. At the end it queries by the tag `Project=<P>` for leftovers (it exits with 0 only when nothing is left; a KMS key in PendingDeletion is allowed). It touches only what is recorded in `.state/state.env`, or what was found by tag and **confirmed one by one with describe** to be ours (tag `Project=<P>`, name `<P>-*`). It does not touch: the policies `<P>-boundary` and `<P>-ops*` (the administrator's), the cluster, the other node groups in the cluster, and resources of the same name without the tag.

Measured in the test run, executed after approval [measured]:

- `--dry-run`: 25 tagged resources (ARNs from the tag index) plus 2 IAM roles, 0 errors (an earlier dry run listed 27 resources).
- `--yes`: **541 s (about 9 minutes)** to delete everything lp created (namespace, node group plus waiting for the deletion (most of the time), build host / source volume / security group, launch template, 2 AMIs and 2 snapshots, 3 secrets, ECR repository (5 images / signatures), 2 aliases and 2 KMS keys scheduled for deletion in 7 days, 2 IAM roles and the build host instance profile), with **0 `AccessDenied` and 0 errors**, using the ops policy. The `DetachRolePolicy` / `DeleteRolePolicy` path with the `iam:PermissionsBoundary` condition passed in this real run.
- **A script problem was found and fixed** (not a policy problem): the last step, "query by tag for leftovers", treated two kinds of resources that **no longer exist** as leftovers, so the first run exited at step 10 with `FAIL: remaining` (all other resources were already deleted; `.state/` is kept by design): (1) an instance that was terminated and had disappeared from `DescribeInstances` after about an hour, and (2) the ENIs of the deleted instance (the tag index keeps them for a long time). After the fix (only `NotFound` or an empty result counts as "gone"; `AccessDenied` and other errors still count as "not verified = leftover") the run of `--yes` took **44 seconds**, printed `skip: ... not found` everywhere and `cleanup complete`, exited with 0, and removed `.state/` and `broker/cosign.pub`. **So the real duration of a full cleanup was about 9 minutes plus 44 s for the second run; after the fix, one run is enough.**
- Independent check (read-only calls from another machine): no `<P>-*` node group / access entry / launch template / instance (including the build host) / volume / snapshot / AMI / security group / ENI / IAM role / instance profile / ECR repository / secret (not even in the "scheduled for deletion" state, because `--force-delete-without-recovery` is used, so a redeployment can use the same names) / KMS alias; the 3 KMS keys were in `PendingDeletion`; the other node groups of the cluster were unchanged; the resource tag index still listed the ARNs of deleted resources (a stale index, each one confirmed as NotFound with the API of the service itself).

> **The 7-day waiting period of KMS.** An old key in `PendingDeletion` does not hinder a redeployment: the alias is deleted, a redeployment creates a new key, and the alias points to the new key.

> **Account-level automatic SSM onboarding.** In some environments something in the account (for example a Lambda function; the CloudTrail of the test account showed one) automatically attaches `AmazonSSMManagedInstanceCore` to newly created roles, including the node role. This has no effect on the production image (it has no SSM agent, and the node role has no SSM permission in the boundary); `lp/90-cleanup.sh` detaches it before it deletes the role.

---

## Part 3: application owner

An application pod needs no TPM device and no IAM permission. It does only two things: its image is signed by digest, and it asks the key-broker for the secret through a Unix socket on the node. The broker decides in this order: validate the name, identify the container image of the caller, verify the cosign signature and take the `app` annotation from it, then call KMS decrypt with `app` as the encryption context (KMS also checks the PCR attestation of the node).

### 3.0 One command: `lp/biz/onboard.sh`

The manual steps 3.1 to 3.5 below are done by `lp/biz/onboard.sh` in one command (it calls only `ci/sign.sh`, `ci/seal-secret.sh` and kubectl):

```bash
lp/biz/onboard.sh --app trade-svc --tag trade-svc-1.0.0 \
    --secret datasource.password --secret redis.password --check
```

| Step | What it does | On a second run |
|---|---|---|
| 1 | Resolves the tag to a digest (or give `--digest sha256:...` directly) | - |
| 2 | Signs by digest with `app=trade-svc` and verifies with `broker/cosign.pub` | Already signed with the same app: skipped; already signed as another app: stops (an image belongs to one app only) |
| 3 | Each `--secret` is typed twice on the terminal (not echoed), sealed and written to `<PREFIX>/p2-<name>`; or `--secret name=file` | Exists already: skipped (`--reseal` overwrites it) |
| 4 | Writes `./trade-svc.yaml` (a Deployment; `--yaml` changes the path): node selection, toleration, read-only mount of the socket, image by digest | Writes the same content again |
| `--check` | Starts a temporary pod `trade-svc-kbcheck` from this image, reads every secret through the key-broker, prints only the status code, length and sha256 (a secret sealed in this run is compared with the input value), and deletes the pod | - |

Measured in the test run: the first run signed and sealed 2 secrets, `--check` read them with a 200 and the sha256 equals the input; a second run skipped the signature and the secrets; the same image under another app stopped the script; no terminal and no file stopped the script; interactive input on a terminal (simulated with `script`) worked and the temporary plaintext file was deleted; after deploying the generated YAML (with a start command added) the application container read a 200; an unsigned image got a 403 `unsigned`, and the wallet image reading a trade-svc secret got a 403 `kms-denied`. The `python3` branch of `--check` was not tested (the test image had `curl`) [measured].

`--check` needs `sh` in the image, and `curl` or `python3`. If the image has none of them, drop `--check` and rely on the application log.

### 3.1 Sign your image (`ci/sign.sh`)

1. Push the image to the ECR repository **`<PREFIX>-demo`** (the permissions of `ops` cover read and write on this repository only; the node can pull `<PREFIX>-*`; the broker trusts only ECR of the same account and Region). The ops machine has no docker: your CI or a build host builds and pushes; note the digest after the push.
2. On the ops machine, in the repository root, sign **by digest** and declare with `app` which application the image belongs to:

   ```bash
   ci/sign.sh <ACCOUNT>.dkr.ecr.<REGION>.amazonaws.com/<PREFIX>-demo@sha256:<digest> myapp
   ```

   `app` allows lowercase letters, digits and `-`, at most 63 characters. A reference by tag is refused (`sign by digest, not tag`). The signature is made with the KMS signing key that lp created (`alias/<PREFIX>-sign`); the private key never leaves KMS. The key policy allows signing only to the principal that created it (the ops machine role); other principals, including the account administrators, get an explicit Deny.
3. Verify the signature (public key `broker/cosign.pub`):

   ```bash
   # The ops machine has no docker: cosign reads the ECR credentials from $DOCKER_CONFIG/config.json (ci/sign.sh does the same); without it you get 401 Unauthorized
   export DOCKER_CONFIG=$(mktemp -d)
   printf '{"auths":{"<ACCOUNT>.dkr.ecr.<REGION>.amazonaws.com":{"auth":"%s"}}}\n' "$(printf 'AWS:%s' "$(aws ecr get-login-password)" | base64 | tr -d '\n')" > "$DOCKER_CONFIG/config.json"
   cosign verify --key broker/cosign.pub --insecure-ignore-tlog=true <image reference@sha256:...> | jq -r '.[0].optional.app'
   rm -rf "$DOCKER_CONFIG"; unset DOCKER_CONFIG
   ```

   The output must be `myapp`.
4. **A new image does not need a new node image**: the signature public key of the broker is already baked into the node image, so a newly signed image works at once.

### 3.2 Seal business data, for example `datasource.password` (no image rebuild)

The ciphertext is stored in Secrets Manager as `<PREFIX>/p2-<name>`, encrypted with the release key and with `app` as the encryption context. The broker maps the name `<name>` in the request to `<PREFIX>/p2-<name>` automatically (the `secret_prefix` in the broker configuration, `/etc/key-broker/config.json`), so **no configuration change and no redeployment is needed**.

```bash
# On the ops machine, in the repository root; the plaintext file gets restricted permissions
( umask 077; read -rs -p 'password (not echoed): ' PW; echo; printf '%s' "$PW" > .state/p2-datasource.password.txt; unset PW )
SEAL_KEY_ARN=$(sed -n 's/^P2_RELEASE_KEY_ARN=//p' .state/state.env) \
  ci/seal-secret.sh p2-datasource.password wallet .state/p2-datasource.password.txt
shred -u .state/p2-datasource.password.txt      # delete the plaintext when you no longer need it
```

- The first argument `p2-datasource.password` is the secret name (it must have the `p2-` prefix); the second argument `wallet` is the **app that may read it** (only an image that was signed with `app=wallet` can decrypt it; another app gets `kms-denied`).
- A name may contain only `[A-Za-z0-9][A-Za-z0-9._-]{0,127}`. A name with `/`, `..`, an empty name, or one longer than 128 characters gets a 404 `unknown-secret` from the broker directly, and the broker does not call AWS.
- Sealing the same name again is an update (a new secret version).
- The plaintext appears only in the file that you wrote; the script does not print it; the output is only `sealed ... (ciphertext only)`.

### 3.3 Pod specification

Schedule on the TPM node group and mount the socket directory of the broker read-only. The demo pod that `k8s/client-pod.sh` generates is the same (`sleep infinity`, for `kubectl exec`). Usage: `PREFIX=nitrotpmpoc NODEGROUP=nitrotpmpoc-p2-prod k8s/client-pod.sh <pod name> "<image@sha256:...>" | kubectl apply -f -`; the image references are in `.state/state.env` (`DEMO_WALLET`, `DEMO_WEB`, `DEMO_UNSIGNED`):

```yaml
apiVersion: v1
kind: Pod
metadata: {name: myapp, namespace: kbdemo, labels: {project: nitrotpmpoc}}
spec:
  nodeSelector: {nitrotpm: "true", eks.amazonaws.com/nodegroup: nitrotpmpoc-p2-prod}
  tolerations: [{key: nitrotpm, operator: Equal, value: "true", effect: NoSchedule}]
  containers:
  - name: app
    image: <ACCOUNT>.dkr.ecr.<REGION>.amazonaws.com/nitrotpmpoc-demo@sha256:<digest>   # must be referenced by digest
    volumeMounts:
    - {name: kb, mountPath: /kb, readOnly: true}
  volumes:
  - {name: kb, hostPath: {path: /run/key-broker/sock, type: Directory}}
```

Key points: `nodeSelector` and `tolerations` put the pod only on the TPM node group (it has the taint `nitrotpm=true:NoSchedule`); `hostPath` mounts only the socket directory, read-only; the image must be referenced with `@sha256:` because the broker looks up the signature by digest. The namespace `kbdemo` has a ResourceQuota guardrail that limits requests for the TPM device.

### 3.4 Read

In the pod, send HTTP over the Unix socket (the image needs `curl`, or any HTTP client that can connect to a Unix socket; code examples are in the README of the repository root, "Read a secret from your application"):

```bash
curl -s --unix-socket /kb/broker.sock http://localhost/v1/secrets/datasource.password
```

On success it returns `200` and the body is the plaintext. One request takes about 1 second. Read it once at start-up, keep it in memory only, do not write it to disk, and do not read it for every request.

### 3.5 Negative checks (what must fail does fail)

| Case | Expected | Measured in the test run |
|---|---|---|
| The signed wallet image reads `datasource.password` | `200`, content equals the plaintext that was sealed | `200`, 32 bytes, sha256 equal to the plaintext reference |
| An **unsigned** image reads the same name | `403` `{"reason": "unsigned", ...}` | `403 {"reason": "unsigned", "detail": "no cosign signature for ..."}` |
| The signed image of **another app** (web) reads the secret of wallet | `403` `{"reason": "kms-denied", ...}` | `403 {"reason": "kms-denied", "detail": "InvalidCiphertextException"}` |
| The existing wallet secret `p2-wallet` | Still works | `200`, sha256 equal to the `p2-wallet` reference |

### 3.6 Common error messages

| Symptom | Meaning | What to do |
|---|---|---|
| `curl: (7) Failed to connect` / `Couldn't connect to server` (exit 7) | The socket cannot be reached: the pod did not mount `/run/key-broker/sock` (wrong hostPath, not mounted read-only at `/kb`), or the pod is not on a TPM node, or the key-broker service on the node did not start | Check `volumes` / `volumeMounts` and `nodeSelector` in 3.3; check the service on the node (the console evidence of the node has the broker start-up information) |
| `404` `{"reason": "unknown-secret", "detail": "<name>"}` | The name is not valid (contains `/`, `..` and so on), or there is no prefix mapping and no explicit mapping, or the name does not match | Use the name format of 3.2; the secret name at sealing must be `p2-<name>`; confirm it was sealed: `aws secretsmanager describe-secret --secret-id <PREFIX>/p2-<name>` |
| `403` `{"reason": "unsigned"}` | The image has no cosign signature, or the signature is not in a repository that the broker can read | Run `ci/sign.sh` (3.1) for this digest; the repository must be ECR of this account and Region with a name `<PREFIX>-*`; the digest that the pod uses must be the signed one |
| `403` `{"reason": "bad-signature"}` | A signature exists but cannot be verified, or it has no valid `app` annotation | Sign again with `ci/sign.sh`; make sure the signing key was not changed (when the node image has an old public key baked in, changing the key needs a new node image) |
| `403` `{"reason": "kms-denied", "detail": "..."}` | KMS refused to decrypt: (1) the app does not match (the secret was sealed for another app; `InvalidCiphertextException`); (2) the node did not pass the PCR attestation (PCR4/12/13 differ, `AccessDeniedException`); (3) the release key was replaced but the secret was not sealed again | Check (1) first: the second argument of `ci/seal-secret.sh` must equal the `app` of the image signature; then look at `verify-pcr` of `lp/10-deploy.sh`; after the release key was replaced, seal again (`lp/10-deploy.sh --from seal`; for your own secrets use the command of 3.2) |
| `403` `{"reason": "unknown-caller"}` | The broker cannot identify the container of the caller (the container has exited, or the pid was reused during the lookup) | Retry; make sure the pod is a normal container started by containerd |
| `502` `registry-error` | The broker had an error accessing the image registry | Check the network from the node to ECR and the read permission of the node role on the repository |
| `500` `tpm-error` / `internal` | A TPM or server-side error on the node | Look at the key-broker log and the console evidence on the node |

---

## Part 4: manual verification steps

On the ops machine, in the repository root, with `export PATH=/usr/local/bin:$PATH`. The "expected output" comes from the test run (`ap-northeast-1`) [measured]; ids differ between environments, the format and the values should be the same.

**V1 Environment check**

```bash
lp/00-env-check.sh | tail -1
```
Expected: `env-check: 0 failure(s), 0 warning(s)`.

**V2 Deployment plan (read-only)**

```bash
lp/10-deploy.sh --dry-run | tail -2
```
On the first run (nothing deployed yet) most of the 19 steps are `CREATE`. When the deployment is complete, expected: `dry-run: 19 step(s) would be skipped, 0 step(s) would do work; nothing was changed`.

**V3 Node Ready**

```bash
kubectl get node -l eks.amazonaws.com/nodegroup=nitrotpmpoc-p2-prod
```
Expected: 1 node (`m8a.large`) with `STATUS` `Ready`.

**V4 The image the node really runs equals the build-time reference (PCRs)**

```bash
aws ec2 get-console-output --instance-id <node-instance-id> --latest --output text | grep EKSNTPM-EVIDENCE
```
Expected: you see `tpm2_pcrread sha384:4,7,12,13`; PCR4 equals the `PCR4 (approved)` of the deployment summary (your build gives another value than any other build), PCR12 and PCR13 are all zeros. The `verify-pcr` step of `lp/10-deploy.sh` compares them automatically; the success message is `live PCR4/7/12/13 == build-time reference`.

**V5 The key policy of the release key**

```bash
aws kms get-key-policy --key-id "$(sed -n 's/^P2_RELEASE_KEY_ARN=//p' .state/state.env)" --policy-name default --query Policy --output text \
  | jq -r '.Statement[] | .Sid'    # get-key-policy does not accept an alias, so the key ARN from .state/state.env is used
```
Expected: among the Sids `AllowAttestedDecryptByP2Node`, `DenyDecryptWithoutApprovedPCR4`, `DenyDecryptWithoutApprovedPCR12`, `DenyDecryptWithoutApprovedPCR13`, `DenyDecryptWithoutAppContext`, `DenyReEncryptFrom`, `DenyDecryptExceptNodeRole`, `DenyDecryptOutsideVpc`.

**V6 Verify the signature** (first set `DOCKER_CONFIG` as in step 3 of 3.1, otherwise you get 401)

```bash
cosign verify --key broker/cosign.pub --insecure-ignore-tlog=true \
  <ACCOUNT>.dkr.ecr.<REGION>.amazonaws.com/nitrotpmpoc-demo@sha256:<digest of wallet> | jq -r '.[0].optional.app'
```
Expected: `wallet`; the digest of web gives `web`; the digest of unsigned has no signature, and the command prints `Error: no signatures found` and exits non-zero. The three digests are in the deployment summary (`demo images`) and in `.state/state.env` (`DEMO_WALLET`, `DEMO_WEB`, `DEMO_UNSIGNED`).

**V7 Smoke test (one command)**

```bash
lp/10-deploy.sh --only smoke --force
```
Expected:

```
signed wallet image asks wallet   -> 200 sha256=<64 hex> bytes=64
unsigned image asks wallet        -> 403 {"reason": "unsigned", "detail": "no cosign signature for ..."}
web image asks wallet             -> 403 {"reason": "kms-denied", "detail": "InvalidCiphertextException"}
smoke test passed: signed 200 (sha256 == p2-wallet), unsigned 403 unsigned, web->wallet 403 kms-denied
```
(The sha256 differs because the plaintext is random; the script compares it with the sha256 of the plaintext in `.state/p2-wallet.txt`.)

**V8 Read by hand (compare with 3.4)**: create a pod (3.3), then

```bash
kubectl -n kbdemo exec myapp -- sh -c \
  'curl -s -o /tmp/o -w "%{http_code}\n" --unix-socket /kb/broker.sock http://x/v1/secrets/wallet; sha256sum < /tmp/o; rm -f /tmp/o'
```
(Only the sha256 is printed, never the plaintext.) Expected: the first line is `200`, and the sha256 equals `sha256sum .state/p2-wallet.txt`; the same command in a pod with the unsigned image gives `403` (`unsigned`).

**V9 Business data (`datasource.password`, no image rebuild)**: run the sealing command of 3.2, and then the same curl in a pod with the signed wallet image, with the name `datasource.password`. Expected:

```
== signed wallet pod   -> datasource.password: 200 sha256=<64 hex> bytes=32
== unsigned pod        -> datasource.password: 403 {"reason": "unsigned", ...}
== web pod             -> datasource.password: 403 {"reason": "kms-denied", "detail": "InvalidCiphertextException"}
== signed wallet pod   -> p2-wallet still works: 200 sha256=...
```

**V10 The permissions boundary is in place**

```bash
aws iam get-role --role-name nitrotpmpoc-p2-node-role --query Role.PermissionsBoundary.PermissionsBoundaryArn --output text
aws iam get-role --role-name nitrotpmpoc-p2-builder-role --query Role.PermissionsBoundary.PermissionsBoundaryArn --output text
```
Expected: both lines are `arn:aws:iam::<ACCOUNT>:policy/nitrotpmpoc-boundary`.

**V11 Positive and negative cases of the permissions**: the "identity and permissions" section of `lp/00-env-check.sh` lists them one by one, for example: creating a node role with the boundary and the tag gives `allowed`; creating a role without the boundary gives `implicitDeny (as intended)`; `iam:PutRolePermissionsBoundary` gives `explicitDeny`; `TerminateInstances` on an instance without the `Project` tag gives `implicitDeny`; `kms:TagResource` on a key without the `Project` tag is denied.

**V12 A second deployment changes nothing (idempotency)**

```bash
lp/10-deploy.sh | tail -3
```
Expected: `deploy: 19 step(s) skipped, 0 step(s) did work` and `(second run: 0 changes)`.

**V13 Cleanup preview**

```bash
lp/90-cleanup.sh --dry-run | tail -1
```
Expected: `# dry-run done: <n> tagged resource(s) + IAM roles listed above; errors: 0` (n = 25 in the test run).
