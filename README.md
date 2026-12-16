# Release secrets only to signed container images on attested Amazon EKS nodes with NitroTPM, AWS KMS and cosign

This sample shows how to release a secret (a database password, a signing key, an API key) on Amazon EKS only to a container image that **you signed with cosign** and that runs on an EKS node that proves, with a NitroTPM attestation document, that it is an approved node. A small broker on the node (`key-broker`) finds out which image the calling pod runs (container identity, then image digest), verifies the cosign signature of that digest offline, takes an attestation document from the NitroTPM and asks AWS KMS to decrypt the secret. The key policy of the KMS key lets the decryption happen only if the PCR values of the attestation document are on the approved list and the encryption context names the application that the signature declares. The application needs no TPM access, no IAM permission and no AWS SDK: it reads the secret with one HTTP GET on a Unix socket.

The sample has two phases:

| Phase | Node image | What PCR4 covers | What the broker is |
|---|---|---|---|
| 1 | The official EKS AL2023 AMI, copied and re-registered with `--tpm-support v2.0 --boot-mode uefi` | Only the boot loader (shim / GRUB). The kernel, the root file system, the broker image and the verification public key are not measured | A DaemonSet on a dedicated tainted node group; the image comes from ECR |
| 2 (directory `phase2/`) | A self-built Attestable EKS node AMI (KIWI, UKI + erofs read-only root + dm-verity) | The UKI (kernel, initrd, command line) and, through the dm-verity roothash, the whole read-only root, including the broker and the verification public key | A systemd service in the read-only root |

The sample also shows a **least-privilege way to deploy phase 2 into an existing cluster** (the `lp/` directory): an administrator attaches a set of restricted IAM policies and a permissions boundary to the role of one "ops machine" once, and the operator then checks the environment, deploys, onboards applications and cleans up from that machine without administrator rights. This is the recommended way to run the sample; the scripts of phase 1 and the step-by-step scripts of phase 2 need wide permissions.

A note on the word "release". It has two meanings in this sample. "Release a secret" (and the "release key", the KMS key that does it, and script names such as `release-update` or `70-release-key.sh`) means handing a secret to a container that passed the checks. A "release" of an application is not a concept of this sample: a new version of an application is a new image digest that you sign. The file `/etc/eks/release` is a file of the official EKS AMI.

## What is inside

```
START-HERE.md        who reads what
config.env.example   settings of the low-level scripts (account, Region, cluster, subnets, instance type)
lp/                  least-privilege deployment: lp.env.example, 00-env-check.sh, 10-deploy.sh, 90-cleanup.sh, README-lp.md,
                     admin/ (apply-policies.sh, remove-policies.sh, render-example.sh, policy-selftest.py),
                     biz/ (onboard.sh, node-health.sh), builder/ (scripts that run on the build host),
                     policy/ (policy templates, rendered-example/, and their explanation), docs/ (outbound destinations)
broker/              the key-broker (Python): caller identification, cosign verification, attestation, KMS call; unit tests
infra/               low-level scripts that create and remove the AWS resources (TPM AMI, node group, IAM, ECR images, KMS keys, deployment)
phase2/              phase 2: KIWI image description (kiwi/), build and node group scripts (build/), tests (tests/)
ci/                  sign.sh (cosign signing with a KMS key) and seal-secret.sh (encrypt a secret)
k8s/                 broker DaemonSet template, device plugin, namespace guardrails, example admission policies, demo pod generator
demo/                Dockerfile of the demo application image (variants wallet, web, unsigned, otherkey)
tests/               e2e.sh (phase 1 end-to-end test, 9 cases) and lp-retry-selftest.sh (offline self-test)
docs/                design, threat model, environment, glossary, diagrams, test results, phase 2 description, and guides for your
                     application, node health checks, and security and hardening
```

## Safety: what the scripts do

Read this before you run anything. The scripts create and delete real resources in your AWS account and in your Kubernetes cluster.

- **They create** (lp flow, phase 2): IAM roles with a permissions boundary (the lp flow also needs an administrator to create four managed policies); a build host (`c7i.2xlarge`) with a security group and a source volume; a copy of the official EKS AMI, volumes, snapshots and an AMI; a launch template and a managed node group (one `m8a.large` node with the taint `nitrotpm=true:NoSchedule`); two KMS keys (signing key, release key); an ECR repository with images, signatures and the crictl archive; Secrets Manager secrets (ciphertext only); an EKS access entry. In the cluster: the namespace `kbdemo`, a ResourceQuota and pods. Phase 1 (low-level scripts) instead creates a node group of a TPM AMI, an EKS Pod Identity association, and in the cluster the namespaces `key-broker` and `kbdemo`, a device plugin, the broker DaemonSet, a ResourceQuota and a ConfigMap. Every resource is tagged `Project=<PREFIX>` (Kubernetes objects: label `project=<PREFIX>`). The default `PREFIX` is `nitrotpmpoc` for the lp scripts and `eksntpm` for the low-level scripts.
- **Permissions**: with the lp flow the operator needs only the restricted ops policies (see "Permissions" below), and an administrator runs `lp/admin/apply-policies.sh` once. The low-level scripts need broad permissions (EC2, EKS, IAM, KMS, ECR, Secrets Manager, SSM, CloudTrail read) and cluster-admin rights. In both cases use a dedicated test account and a test cluster, not a shared or production one. The list is in [docs/environment.md](docs/environment.md).
- **Node root and privileged workloads**: the phase 1 broker DaemonSet uses `hostPID`, mounts the containerd socket and `/dev/tpmrm0`, and holds the whole containerd API, which is equivalent to node root. The phase 2 broker is a systemd service on the node. A client namespace has to allow Pod Security `privileged` because client pods mount a hostPath.
- **They write locally**: `.state/state.env` (resource ids, PCR values), `.state/<name>.ct` and the plaintext files of the demo secrets (`.state/p2-wallet.txt` and so on), `broker/cosign.pub` (the public key of the signing key), `broker/vendor/` (crictl, phase 1), `lp/policy/rendered/` (rendered policies with real ids), `lp/out/`, `tests/out/` and `phase2/out/` (logs; the scripts print only sha256 and length of secrets, never the plaintext), and `config.env` (generated by the lp scripts from `lp/lp.env`). `.state/`, `config.env`, `lp/lp.env`, `lp/vendor/`, `lp/policy/rendered/`, `lp/out/`, `tests/out/`, `phase2/out/`, `broker/vendor/` and `broker/cosign.pub` are in `.gitignore`. Delete plaintext files after use.
- **The tests change running nodes**: case 6 of `tests/e2e.sh` extends PCR4 on the TPM node and **reboots it**; case 9 changes the release key policy temporarily and restores it. If case 6 is interrupted, PCR4 may be extended and the node not yet rebooted: every release on that node fails until you reboot it. The phase 2 test case c7 reboots the prod node, `phase2/tests/persist-lab.sh` reboots the LAB node, and the tamper test starts a node group from a modified image.
- **The release key refuses everyone without an attestation document**, including account administrators. A secret that you encrypt under it must have another recoverable copy at its source.
- **An SSM session on a node is root.** With `ENABLE_SSM=true` the node image has an SSM agent; an SSM session on it is root on the node and is not visible in the PCRs. The default is `false` (no login of any kind).
- **Cleanup is destructive**: `lp/90-cleanup.sh --yes` (and `infra/99-cleanup.sh --yes`) deletes the secrets without recovery, deletes AMIs and snapshots at once, deletes the ECR repository with its images and signatures, and schedules the KMS keys for deletion in 7 days (an administrator can cancel with `aws kms cancel-key-deletion`). Anything encrypted under those keys becomes unreadable after that. The scripts touch only resources that are recorded in `.state/` or carry the tag `Project=<PREFIX>`, and they check the ownership of each one (tag, label and name prefix). They do not touch the cluster, the other node groups or the policies of the administrator. Run `--dry-run` first.
- **Costs**: the node, NAT gateway traffic, the build host, EBS volumes and snapshots, ECR storage and the KMS keys are billed to your account until you clean up.

## Requirements

- A dedicated AWS account for non-production use, an existing Amazon EKS cluster (tested with 1.34, IPv4), and a Region where NitroTPM and Attestable AMIs are available. This sample was run only in `ap-northeast-1`.
- Private subnets in the cluster VPC that have a default route to a NAT gateway (the build host and the nodes download packages and images). The build host subnet needs the route to the AL2023 package repositories and to `public.ecr.aws`.
- An instance type that reports `NitroTpmSupport=supported`. `.metal` types do not support NitroTPM. Run on `m8a.large`; smoke-tested on `c8a.large` and `m8i.large`.
- An **ops machine** (lp flow): an Amazon Linux 2 instance (or any host) with an IAM role that can use the AWS service endpoints and the cluster API; the administrator attaches the ops policies to this role. Tools on it: AWS CLI **v2** (AL2 ships v1; put `/usr/local/bin` first in `PATH`), `kubectl`, `jq`, `openssl`, `curl`, and `cosign` 2.6.x (tested: v2.6.5). For the unit tests also `python3` with `pytest` and `cryptography`; `lp/admin/policy-selftest.py` (an optional check of the rendered policies) also needs `boto3`.
- Two files that you download by hand (the build host does not access GitHub): `crictl-<version>-linux-amd64.tar.gz` and its `.sha256` from `kubernetes-sigs/cri-tools`; see "Usage", step 1.
- An administrator with IAM and Access Analyzer permissions for the one-time policy step.
- Phase 1 only: the EKS Pod Identity agent that tolerates the taint `nitrotpm=true:NoSchedule`, and Docker with `buildx`.
- Permissions: see [docs/environment.md](docs/environment.md) and [lp/policy/README.md](lp/policy/README.md).

## Usage

The lp flow has three roles. The commands run from the repository root. The detailed guide, with expected output and timings, is [lp/README-lp.md](lp/README-lp.md).

| Role | What they do |
|---|---|
| Operator | Fills in `lp/lp.env`, checks the environment, deploys, cleans up |
| Administrator | Once: creates the permissions boundary and the ops policies and attaches them to the role of the ops machine |
| Application owner | Signs the image, seals secrets, deploys the pod, checks node health |

### 1. Operator: fill in `lp/lp.env` and put crictl in place

```bash
cp lp/lp.env.example lp/lp.env     # fill in ACCOUNT, CLUSTER, SUBNETS, BUILDER_SUBNET; REGION and K8S_VERSION are the tested values
aws eks update-kubeconfig --name <CLUSTER> --region <REGION>     # kubectl must point to this cluster
mkdir -p lp/vendor      # then put the two crictl files into it (any machine with Internet access can download them):
# https://github.com/kubernetes-sigs/cri-tools/releases/download/v1.34.0/crictl-v1.34.0-linux-amd64.tar.gz
# https://github.com/kubernetes-sigs/cri-tools/releases/download/v1.34.0/crictl-v1.34.0-linux-amd64.tar.gz.sha256
```

The version in the file names is `CRICTL_VERSION` of `lp/lp.env` (default `v1.34.0`). Give a copy of `lp/lp.env` to the administrator: the policies contain these values (for example the build subnet and the instance types), so both must use the same file content. `lp/lp.env.example` lists the optional variables: `NODEGROUP_NAME`, `NODEGROUP_LABELS` (for example `k8s.amazonaws.com/eniConfig=<ENIConfig name>` for VPC CNI custom networking, which also limits `SUBNETS` to the zone of that ENIConfig), `ENABLE_SSM`, `BUILDER_TYPE`, `CRICTL_VERSION` and `EKS_ECR_ACCOUNT`. Do not run `lp/00-env-check.sh` before step 2: its permission checks fail until the policies are attached.

### 2. Administrator, once: least-privilege ops policy and permissions boundary

```bash
lp/admin/apply-policies.sh <ops-role-name> --render-only   # render and validate, IAM is not changed
lp/admin/apply-policies.sh <ops-role-name>                 # create <PREFIX>-boundary, <PREFIX>-ops, -ops-2, -ops-3 and attach the ops policies
```

The boundary policy is attached to no role; it is only the permissions boundary of the two roles that ops creates. The command renders the policies from `lp/lp.env` and from the cluster (VPC and security group), validates them with IAM Access Analyzer, and only adds policies to `<ops-role-name>`. To undo it, after the operator ran the cleanup: `lp/admin/remove-policies.sh <ops-role-name> --yes`. Re-run `apply-policies.sh` whenever the cluster, the subnets or the instance types in `lp.env` change. For a security review, the policies with markers instead of ids are in `lp/policy/rendered-example/` (`lp/admin/render-example.sh` regenerates them offline). After the policies are attached, IAM needs a few minutes: single calls can be denied at first and recover by themselves [measured].

### 3. Operator, on the ops machine

```bash
export PATH=/usr/local/bin:$PATH     # AWS CLI v2 must come first
lp/00-env-check.sh                   # read-only; expect "env-check: 0 failure(s), 0 warning(s)"
lp/10-deploy.sh --dry-run            # plan: SKIP / CREATE / FIX / RESUME per step, changes nothing
lp/10-deploy.sh                      # 19 steps; run it again to continue after a failure; about 24 minutes from zero
```

If a step fails, the script prints `stopped in step '<step>' ... resume: lp/10-deploy.sh --from <step>`. The steps are `sign-key ecr vendor copy-ami builder demo-images sign source-volume build upload node-role nodegroup verify-pcr release-key node-role-kms ns seal smoke stop-builder`; the table with the duration of each step is in [lp/README-lp.md](lp/README-lp.md), 2.6. The release key is created only after `verify-pcr` has compared the live PCR4/7/12/13 of the first node with the build-time reference. A second run prints `deploy: 19 step(s) skipped, 0 step(s) did work`. The `smoke` step runs three client pods: the signed wallet image gets a 200, the unsigned image a 403 `unsigned`, and the web image asking for wallet a 403 `kms-denied`. Other EKS versions need a check of `phase2/kiwi/eks-files.list` (see [lp/README-lp.md](lp/README-lp.md), 2.5).

### 4. Onboard your own application

An application pod needs **no** TPM device and no IAM permission. Onboarding has four parts: sign the image by digest, seal the secrets, deploy the pod, read the secret. The script `lp/biz/onboard.sh` does the first two, writes the pod YAML and can check the result:

```bash
# your CI has pushed the image to the ECR repository <PREFIX>-demo (no docker on the ops machine)
lp/biz/onboard.sh --app trade-svc --tag trade-svc-1.0.0 --secret datasource.password --check
kubectl apply -f trade-svc.yaml      # add your start command, environment variables and resources first
```

The value of `datasource.password` is typed twice and is not echoed (or `--secret name=<file>`). The script signs the digest with `app=trade-svc`, seals each secret into `<PREFIX>/p2-<name>`, writes `./trade-svc.yaml` (node selection, toleration, read-only mount of the broker socket, image by digest), and with `--check` starts a temporary pod that reads every secret once and prints only the status, length and sha256. A second run skips what exists. The broker maps the requested name `datasource.password` to the secret `<PREFIX>/p2-datasource.password` (the `secret_prefix` of its configuration), so a new secret needs no new image and no new PCR4. The full guide, with the manual steps and the limits, is [docs/onboarding-your-application.md](docs/onboarding-your-application.md).

**Read a secret from your application**: HTTP on the Unix socket `/kb/broker.sock` (in the broker it is `/run/key-broker/sock/broker.sock`).

| Request | Success | Failure |
|---|---|---|
| `GET /v1/secrets/<name>` | `200`, the body is the plaintext | `403` with JSON `{"reason": "unsigned" \| "bad-signature" \| "kms-denied" \| "unknown-caller", "detail": ...}`; `404 unknown-secret`; `502 registry-error`; `500 tpm-error` or `internal` |
| `GET /healthz` | `200 ok` (it only says that the broker listens) | - |

```bash
curl -s --unix-socket /kb/broker.sock http://localhost/v1/secrets/datasource.password
```

One request took about 1 second in the test, so fetch the secret once at start-up, keep it in memory, do not write it to disk and do not fetch it per request. Python with the standard library only:

```python
import http.client, socket

class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, sock_path):
        super().__init__("localhost", timeout=10)
        self.sock_path = sock_path
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.sock_path)

conn = UnixHTTPConnection("/kb/broker.sock")
conn.request("GET", "/v1/secrets/datasource.password")
resp = conn.getresponse()
secret = resp.read()                       # bytes, keep in memory only
if resp.status != 200:
    raise RuntimeError(f"key-broker {resp.status}: {secret.decode()}")
```

Go with the standard library only:

```go
package main

import ("context"; "fmt"; "io"; "net"; "net/http"; "os")

func main() {
	c := &http.Client{Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", "/kb/broker.sock")
		}}}
	resp, err := c.Get("http://localhost/v1/secrets/datasource.password")
	if err != nil { fmt.Fprintln(os.Stderr, err); os.Exit(1) }
	defer resp.Body.Close()
	secret, _ := io.ReadAll(resp.Body)     // []byte, keep in memory only
	if resp.StatusCode != http.StatusOK { fmt.Fprintf(os.Stderr, "key-broker %d: %s\n", resp.StatusCode, secret); os.Exit(1) }
	_ = secret
}
```

The Java example is in [docs/onboarding-your-application.md](docs/onboarding-your-application.md).

### 5. Check node health

On an SSM-enabled image (`ENABLE_SSM=true`), log in to the node as root and run `lp/biz/node-health.sh` (paste the file into `/tmp/node-health.sh`):

```bash
bash /tmp/node-health.sh <expected PCR4>     # the value is P2_PROD_PCR4 in .state/state.env on the ops machine
```

The last line must be `RESULT: OK`. Without a login, the boot evidence on the serial console (`aws ec2 get-console-output --instance-id <id> --latest --output text | grep EKSNTPM-EVIDENCE`) and `lp/10-deploy.sh --only verify-pcr` show the PCRs. See [docs/node-health-check.md](docs/node-health-check.md).

### 6. Release and rollback of the approved PCR list

A new node image has another PCR4 (a KIWI build is not bit-for-bit reproducible), and KMS accepts only the values on the list. In the lp flow, changing the image (a change of the build inputs, of `ENABLE_SSM`, or of the source AMI) and running `lp/10-deploy.sh` again builds the image, rolls the node group, and rewrites the release key policy with the PCR4 of the new build (`FIX`); the policy holds exactly one value. For a rolling replacement in which old and new nodes must both be released, add the old value by hand and remove it afterwards:

```bash
EXTRA_PCR4=<old PCR4> bash phase2/build/70-release-key.sh    # approved list = current build + old value; wait about 60 seconds
# roll the node group to the new AMI, check that a pod on the new node gets the secret (bash phase2/tests/e2e-p2.sh c1)
bash phase2/build/70-release-key.sh                          # remove the old value
```

To go back to an old image, put the old value on the list the same way, wait about 60 seconds, and roll the node group back. The next `lp/10-deploy.sh` resets the list to the current build, so run it only after the node group runs the image that it expects. A change of the key policy took about 60 seconds to take effect [measured]; multi-value lists are an OR [measured in phase 1, case 9]; rolling the node group to another AMI was not tested as a rollback [inferred]. For phase 1 the same is done with `infra/50-kms.sh release-update` (`EXTRA_PCR4`, `EXTRA_PCR7`).

### 7. Clean up

```bash
lp/90-cleanup.sh --dry-run
lp/90-cleanup.sh --yes
```

The last line of a successful cleanup is `cleanup complete`. It does not delete the policies of the administrator (`lp/admin/remove-policies.sh <ops-role-name> --yes` does).

### Phase 1 and phase 2 in short

Phase 1 (`infra/`, `k8s/`, `tests/e2e.sh`) shows the idea on the standard EKS AMI: the broker is a DaemonSet on a dedicated node group, its credentials come from EKS Pod Identity, and the PCR reference is read from the first node. PCR4 of the standard AMI covers only the boot loader, so a replaced broker image or public key on the node is not seen by KMS. Phase 2 (`phase2/`, `lp/`) closes this: it builds an Attestable EKS node AMI with KIWI, where the kernel, initrd and command line form one UKI and the root file system is erofs + dm-verity, so PCR4 also covers the broker, `cosign.pub` and the cluster join configuration; the broker credentials are the node instance role (IMDS hop limit 1); the data disk is re-keyed and formatted at every boot; the release key binds PCR4, PCR12 = 0, PCR13 = 0, the node role and the VPC. The design is in [docs/design.md](docs/design.md) and [docs/phase2-attestable-eks-ami.md](docs/phase2-attestable-eks-ami.md).

### Run the low-level scripts one by one

If you want to see or change each step, or work without the ops-role model, the scripts in `infra/`, `ci/`, `k8s/`, `tests/` and `phase2/` can be run directly. They read `config.env` and keep their state in `.state/state.env`; the lp scripts call these scripts. They need broad permissions (see "Safety"). The lp scripts generate `config.env` from `lp/lp.env` and refuse to overwrite a `config.env` that they did not generate.

```bash
cp config.env.example config.env     # fill in ACCOUNT, REGION, CLUSTER, SUBNETS, INSTANCE_TYPE; keep PREFIX=eksntpm
bash infra/00-preflight.sh           # expect "preflight: 0 failure(s)"
load() { set -a; . ./config.env; . .state/state.env; set +a; }   # load the state; run it again after each step that writes state
```

Keep `PREFIX=eksntpm` for phase 1: `k8s/device-plugin.yaml`, `k8s/guardrails.yaml`, `k8s/client-pod.sh` and `k8s/guardrails-admission.example.yaml` contain this name. The Pod Identity agent must be checked as a DaemonSet (a self-installed agent does not appear in `aws eks list-addons`); the preflight checks that `kube-system/eks-pod-identity-agent` is ready and tolerates the taint.

#### Phase 1: deploy

```bash
bash infra/fetch-vendor.sh      # download crictl into broker/vendor/ (needs GitHub access); last line: <sha256>  crictl-v1.34.0-linux-amd64.tar.gz
bash infra/10-tpm-ami.sh        # copy the official EKS AL2023 AMI, re-register with --tpm-support v2.0 --boot-mode uefi
bash infra/20-nodegroup.sh      # node role, launch template, node group <PREFIX>-tpm (one node; label and taint nitrotpm=true)
bash infra/30-iam.sh            # broker role + EKS Pod Identity association (trust only for this cluster, namespace and service account)
bash infra/50-kms.sh sign       # cosign signing key (ECC_NIST_P256); public key to broker/cosign.pub; Deny kms:Sign except the signer
bash infra/40-ecr-build.sh      # ECR repositories, broker image and four demo images (wallet, web, unsigned, otherkey); then: load
bash ci/sign.sh "$DEMO_WALLET" wallet && bash ci/sign.sh "$DEMO_WEB" web      # sign two demo images
(cd /tmp && COSIGN_PASSWORD= cosign generate-key-pair) && COSIGN_PASSWORD= bash ci/sign.sh "$DEMO_OTHERKEY" wallet --key /tmp/cosign.key   # only for test case 3: sign the image "otherkey" with a second key
kubectl apply -f k8s/device-plugin.yaml -f k8s/guardrails.yaml   # TPM device plugin (devic.es/tpmrm, 8 per node), namespace kbdemo with quota 0
bash infra/41-read-pcrs.sh      # two pods read PCR4 / PCR7; written to .state only if both reads are equal
bash infra/50-kms.sh release    # attested release key; then run infra/30-iam.sh again to narrow the broker role to this key
printf '%s' "$(openssl rand -hex 32)" > .state/wallet.txt; bash ci/seal-secret.sh wallet wallet .state/wallet.txt   # seal; same for web
bash infra/60-deploy.sh         # the broker DaemonSet
bash tests/e2e.sh 2>&1 | tee tests/out/e2e-$(date +%Y%m%d-%H%M).txt         # 9 cases; one line "CASE <n> PASS|FAIL <detail>" per case
```

Case 6 extends PCR4 and reboots the TPM node; case 9 changes the release key policy temporarily; case 7 waits for CloudTrail events (about 2 to 3 minutes). The cases: 1 signed image gets `wallet` (200); 2 unsigned image (403 `unsigned`); 3 another key (403 `bad-signature`); 4 image of `app=web` asks `wallet` (403 `kms-denied`); 5 KMS called directly with the broker credentials (`AccessDeniedException`); 6 after extending PCR4 (403 `kms-denied`), after a reboot (200); 7 CloudTrail events carry the PCR values; 8 recreate the broker and application pods 10 times (10 times 200); 9 several values in the approved PCR4 list (`[real, fake]` released, `[fake]` refused, released again after the restore).

#### Phase 1: your own application

With the low-level scripts: sign in CI (`bash ci/sign.sh <repo@sha256:...> <app>`), seal the secret (`bash ci/seal-secret.sh myapp-db myapp ./db-password.txt`), add `"myapp-db": "__PREFIX__/myapp-db"` to the `config.json` in `k8s/broker.yaml.tpl`, and run `bash infra/60-deploy.sh`. The map names secret ids only and takes no part in authorization: if it is wrong, the broker fetches another application's ciphertext and KMS cannot decrypt it. The repository of the image must be ECR of your account and Region (`KB_REGISTRY_HOSTS`) and its name must match `repository/<PREFIX>-*` for the broker role. The pod spec of phase 1 is the one in [docs/onboarding-your-application.md](docs/onboarding-your-application.md), step 5, with the node group `<PREFIX>-tpm` in the `nodeSelector` (`k8s/client-pod.sh` prints a demo pod).

#### Alternative credentials and cosign versions

**cosign 2.6.x.** The broker reads the cosign 2.x signature format: the signature is stored under the tag `sha256-<digest>.sig` in the repository of the image, every layer of its manifest is a payload of media type `application/vnd.dev.cosign.simplesigning.v1+json`, and the signature is in the layer annotation `dev.cosignproject.cosign/signature` [measured with cosign v2.6.5]. cosign 3.x writes a new bundle format by default, which the broker does not read [inferred]; use cosign 2.6.x.

**IRSA instead of Pod Identity** ([public docs] [IAM roles for service accounts](https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html); [inferred] not tested here): (1) the cluster needs an IAM OIDC provider; (2) replace the whole trust policy (`TRUST` in `infra/30-iam.sh`) by OIDC federation with `sub` = `system:serviceaccount:key-broker:key-broker` and `aud` = `sts.amazonaws.com`; (3) create no Pod Identity association, and annotate the service account in `k8s/broker.yaml.tpl` with `eks.amazonaws.com/role-arn`; (4) the release key policy must change, because IRSA sessions have no principal tag `eks-cluster-arn`: `CRED_MODE=irsa bash infra/50-kms.sh release-render` renders it (`.state/release-key-policy.json`) and `CRED_MODE=irsa bash infra/50-kms.sh release-update` puts it. The default is `CRED_MODE=pod-identity`. The permission policy of the role does not change. Phase 2 does not use Pod Identity.

#### Phase 2: build the Attestable EKS node AMI

By hand. `lp/10-deploy.sh` runs exactly these scripts; the order and what each step does are in [lp/README-lp.md](lp/README-lp.md), 2.6. Phase 2 needs `config.env`, `.state/state.env`, the signing key, the ECR repository `<PREFIX>-demo` with the signed demo images, and the crictl archive as an OCI artifact in that repository (tag `vendor-crictl-<version>`, pushed by the `vendor` step of `lp/10-deploy.sh`; the sha256 of the build comes from `broker/vendor/crictl-<version>-linux-amd64.tar.gz.sha256`).

```bash
bash phase2/build/10-builder.sh          # build host: role, security group, c7i.2xlarge in a private subnet with NAT egress; waits for SSM Online
bash phase2/build/35-source-volume.sh    # EKS source volume made from the root snapshot of the AMI copy; --check only reports the state
bash phase2/build/40-build-eks.sh prod prod1     # KIWI build on the build host (profile prod: no SSM agent; lab: with SSM agent); runs in the background
#   renders /etc/key-broker/config.json from PREFIX, writes the NodeConfig of this cluster (phase2/build/40-nodeconfig.sh), stops if the cluster name or
#   endpoint do not match describe-cluster; done marker /root/p2/eks-prod1.done, summary /root/p2/eks-prod1.txt with pcr_measurements.json (PCR4/7/12)
bash phase2/build/30-upload-example.sh <raw image on the build host> "$PREFIX-p2-eks-prod1"   # dd to EBS, snapshot, register-image (TPM 2.0, UEFI)
bash phase2/build/60-node-role.sh        # node role (boundary when PERMISSIONS_BOUNDARY is set; no SSM) and the EKS access entry
bash phase2/build/55-nodegroup-prod.sh <prod-ami-id>     # launch template (IMDSv2, hop limit 1, 40 GiB encrypted data disk) and the node group
VPC_BIND=<vpc-id> bash phase2/build/70-release-key.sh    # release key: PCR4 + PCR12 = reference, PCR13 = zeros, node role, optional VPC binding
bash phase2/build/60-node-role.sh        # again: Decrypt on the new key
SEAL_KEY_ARN=$P2_RELEASE_KEY_ARN bash ci/seal-secret.sh p2-wallet wallet .state/p2-wallet.txt   # and p2-web
bash phase2/tests/e2e-p2.sh 2>&1 | tee phase2/out/e2e-p2-$(date -u +%Y%m%dT%H%M%SZ).txt         # c1 to c8; c7 reboots the prod node
bash phase2/tests/persist-lab.sh         # c9 on the LAB node (SSM image, node group <PREFIX>-p2-tpm via phase2/build/50-nodegroup.sh); reboots it
bash phase2/tests/tamper-p2.sh           # tamper test after phase2/build/56-nodegroup-tamper.sh <ami-b-id> (see the header of the script)
```

The values `P2_PROD_AMI`, `P2_PROD_SNAP`, `P2_PROD_PCR4`, `P2_PROD_PCR7`, `P2_PROD_PCR12` and `P2_PROD_PCR13` go into `.state/state.env` (`state_set` in `infra/lib.sh`); PCR13 is the known constant of 96 zeros, because `nitro-tpm-pcr-compute` does not output it and `70-release-key.sh` stops if it is not all zeros. **Verification on a prod node** (it has no SSM): at boot `eksntpm-evidence.service` prints the PCR values, mounts, the dm-verity table, unit states, hashes of the broker files and the capabilities of the broker process to the serial console (`... | grep EKSNTPM-EVIDENCE`): PCR4/7/12 equal `pcr_measurements.json`, PCR13 is zero, the data disk is `eksntpm-data ... crypt`, `/` is an overlay whose lower erofs is on `/dev/mapper/verityroot`, and the broker has `CapEff 0000000000000000`, `NoNewPrivs 1`, `Seccomp 2`. After the build, stop the build host to save cost (do not terminate it: the source volume is attached).

#### Clean up the low-level resources

```bash
bash infra/99-cleanup.sh --dry-run     # one line "WOULD ..." per resource; only read-only calls
bash infra/99-cleanup.sh --yes         # irreversible; last line: cleanup complete: no resource tagged Project=<PREFIX> remains
```

## Permissions

The idea: one ops role does the whole deployment, and it can do only what the deployment needs, only on resources of one prefix, and it cannot give itself more. The statement-by-statement explanation is [lp/policy/README.md](lp/policy/README.md).

**What the ops role can do** (managed policies `<PREFIX>-ops`, `<PREFIX>-ops-2`, `<PREFIX>-ops-3`; 46 statements in total):

- Create and manage the resources of the sample: the build host and its security group, volumes, snapshots and AMIs, a launch template, the managed node group and its access entry, KMS keys and aliases, secrets, the ECR repository `<PREFIX>-demo`, two IAM roles; send SSM commands to the build host.
- Read what the scripts need, limited by resource name or tag where AWS supports it (KMS keys of the prefix, our roles and policies, secrets `<PREFIX>/*`, repositories `<PREFIX>-*`); the List / Describe calls that have no resource-level permissions are listed one by one and limited to the Region.

**What it cannot do:** `kms:Decrypt` (only an attested node can decrypt), `secretsmanager:GetSecretValue`, start an SSM session, create IAM policies, change the boundary, or change an EKS access entry of someone else. `kms:Encrypt` and `kms:Sign` are not granted by the ops policy to keys of others; the key policy grants them to the role that created the key.

**Tag conditions.** Everything carries `Project=<PREFIX>`. Creating a resource needs `aws:RequestTag/Project=<PREFIX>` and limits the tag keys; changing or deleting needs `aws:ResourceTag/Project=<PREFIX>` and `aws:RequestedRegion`; EC2 tags can be set only at creation; tagging of KMS keys and EKS resources afterwards is limited to resources that already carry the tag, so a foreign resource cannot be tagged into scope. `RunInstances` is also limited by instance type, subnet, AMI owner and IMDSv2.

**Permissions boundary.** Ops creates two IAM roles (the build host role and the node role), so it needs `iam:CreateRole` and `iam:PutRolePolicy`. To stop it from creating an administrator role for itself:

- `iam:CreateRole` is allowed only for the two fixed names `<PREFIX>-p2-builder-role` and `<PREFIX>-p2-node-role` and only with `iam:PermissionsBoundary=<PREFIX>-boundary`; `iam:AttachRolePolicy` only for four AWS managed policies; `iam:PassRole` only for these roles.
- Explicit Deny statements stop ops from changing the boundary policy and from removing or replacing the boundary of any role; `iam:PutRolePolicy` and related calls work only on roles that still carry the boundary.
- The boundary allows only what each of these roles needs, per role with `aws:PrincipalArn`: the build host role gets volume, snapshot and AMI actions on tagged resources and SSM; the node role gets the node and CNI permissions, `GetSecretValue` on `<PREFIX>/*` and `kms:Decrypt` on keys with the prefix tag and alias (the real conditions, PCR4/12/13, VPC and context, are in the key policy).

**Sharing the ops role.** The policies can be attached to the same role as the policies of the companion sample `sample-ec2-nitrotpm-kms-attestation` (prefix `nitrotpmec2`); count 3 managed policies per sample against the limit of managed policies per role. Before v0.8 two explicit Deny statements on KMS tagging also refused the key creation of the EC2 sample on a shared role (found in a live run of the EC2 sample); since v0.8 the KMS tagging statement allows only keys that carry the prefix tag, and `lp/admin/policy-selftest.py` checks the union of both policy sets.

**What remains a trust assumption.** Ops can approve a new PCR4 (`PutKeyPolicy`), so it can approve a backdoored image; the account administrators are a root of trust too. Ops controls the launch template, AMI, user data, labels and taints of the node group it creates, and the node receives the DaemonSet pods of the cluster. Some read-only List / Describe calls stay `Resource: *`. The full list is in [lp/policy/README.md](lp/policy/README.md), "Residual risks", and hardening advice is in [docs/security-and-hardening.md](docs/security-and-hardening.md).

## Script options

| Script | Arguments and environment variables |
|---|---|
| `lp/admin/apply-policies.sh <ops-role-name> [--render-only] [--managed\|--inline] [--kube-assume-role <role-arn>]` | `--inline` does not fit (IAM limit for inline policies); `--kube-assume-role` adds an optional `sts:AssumeRole` statement; `LP_ENV=<file>` selects another `lp.env` |
| `lp/admin/remove-policies.sh <ops-role-name> [--yes]` | Without `--yes` it only prints the plan |
| `lp/admin/render-example.sh` | Offline; regenerates `lp/policy/rendered-example/` |
| `lp/admin/policy-selftest.py` | Needs `boto3` and IAM access (`iam:SimulateCustomPolicy`); `PREFIX`, `ACCOUNT`, `REGION`, `CLUSTER`, `RENDERED`, `OPS_ROLE`, `EC2_RENDERED`; run after `apply-policies.sh --render-only` |
| `lp/00-env-check.sh` | `LP_ENV=<file>`; always exits 0, read the last line |
| `lp/10-deploy.sh [--dry-run] [--from <step>] [--only <step>] [--force]` | `--force` only with `--only smoke`; steps as listed in "Usage", step 3 |
| `lp/biz/onboard.sh --app <app> (--tag <tag> \| --digest sha256:<hex>) [--repo <name>] [--secret <name>[=<file>]]... [--reseal] [--yaml <file>] [--namespace <ns>] [--check]` | Without `=<file>` the value is typed twice |
| `lp/biz/node-health.sh [expected-PCR4]` | On the node, as root |
| `lp/90-cleanup.sh --dry-run \| --yes` | `--yes` is irreversible |
| `infra/00-preflight.sh` | `--skip <check>[,<check>]` or `PREFLIGHT_SKIP=<check>` skips checks (for example `cosign`) |
| `infra/fetch-vendor.sh` | `CRICTL_VERSION` (default: from `config.env`) |
| `infra/40-ecr-build.sh [broker\|demo\|all]` | `BROKER_TAG_ONLY=1` prints only the broker tag |
| `infra/41-read-pcrs.sh` | `NODE=<node name>` pins both PCR reads to one node |
| `infra/50-kms.sh sign \| sign-update \| release \| release-update \| release-render` | `EXTRA_PCR4`, `EXTRA_PCR7` add approved values; `CRED_MODE=pod-identity\|irsa`; `ONLY_PCR4` is for the tests |
| `ci/sign.sh <repo@sha256:...> <app> [--key <cosign key ref>]` | Signs by digest only; `COSIGN` selects the binary; without docker it uses `$DOCKER_CONFIG` |
| `ci/seal-secret.sh <name> <app> <plaintext-file>` | `SEAL_KEY_ARN` overrides the key (default: the phase 1 release key); for phase 2 use the name `p2-<name>` |
| `k8s/client-pod.sh <name> <image>` | Prints the YAML of a demo client pod; `PREFIX` and `NODEGROUP` select the labels and the node group |
| `tests/e2e.sh [case...]` | `E2E_LOG=<file>` adds line references to the summary |
| `tests/lp-retry-selftest.sh` | Offline self-test of the retry on `AccessDenied`; it never calls AWS |
| `infra/99-cleanup.sh --dry-run \| --yes` | `--yes` is irreversible |
| `phase2/build/40-build-eks.sh [prod\|lab] [variant]` | `BUILD_ID_ONLY=1` prints the build id and exits (no AWS access); `SOURCE_DATE_EPOCH` outside a git work tree |
| `phase2/build/35-source-volume.sh [--check]`, `phase2/build/10-builder.sh` | `P2_BUILDER_SUBNET`, `P2_BUILDER_TYPE` in `config.env` |
| `phase2/build/50-nodegroup.sh <ami-id>`, `55-nodegroup-prod.sh <ami-id>`, `56-nodegroup-tamper.sh <ami-id> \| --delete` | The LAB, prod and tamper node groups |
| `phase2/build/70-release-key.sh` | `VPC_BIND=<vpc-id>` binds to a VPC; `EXTRA_PCR4`, `EXTRA_PCR12` keep old values |
| `phase2/build/ssm-run.sh <instance-id> <local-script> [polls]` | Polls every 15 s; exit 0 success, 1 failure, 2 still running |
| `phase2/tests/e2e-p2.sh [case...]`, `phase2/tests/tamper-p2.sh [case...]`, `phase2/tests/persist-lab.sh` | See the header of each script |

## How to read the results

- **env-check**: one line per check (`[OK]`, `[WARN]`, `[FAIL]` with a fix hint), then `env-check: <n> failure(s), <m> warning(s)`. Deploy only with 0 failures.
- **Deployment**: one line per step with the result (`SKIP`, `FIX`, `CREATE`, `RESUME`), and a summary `deploy: <n> step(s) skipped, <m> step(s) did work`. A second run should print `0 step(s) did work`.
- **Onboarding**: `CHECK <name>: 200, <length> <sha256 prefix>` per secret and `check passed: ...`.
- **Node health**: `[OK]` / `[WARN]` / `[FAIL]` lines and a last line `RESULT: OK` or `RESULT: FAIL`.
- **Boot evidence** (serial console, lines with `EKSNTPM-EVIDENCE`): PCR values (PCR4 must equal the build-time value; PCR12 and PCR13 must be all zeros), mounts, the dm table of the data disk, unit states, hashes of the broker files, and the capabilities of the broker process. It is printed at boot.
- **End-to-end tests**: `CASE <id> PASS|FAIL <detail>` per case. The summary of phase 1 is `tests/out/e2e-summary.md`; phase 2 writes `phase2/out/e2e-p2-run-<timestamp>.md` and `phase2/out/tamper-p2-run-<timestamp>.md`.
- **A denied request** returns `403` from the broker with `reason` set to `unknown-caller`, `unsigned`, `bad-signature` or `kms-denied`; for `kms-denied` the `detail` holds the KMS error name (`AccessDeniedException` for a PCR or role mismatch, `InvalidCiphertextException` for a wrong encryption context). A `404 unknown-secret` means that the name is invalid or the secret was not sealed.
- **The broker log** has one JSON line per request (PID, container id, image digest, app, result, reason, `ms`), without plaintext. In CloudTrail a `Decrypt` that was denied by an explicit Deny has no attestation fields; to see which PCR was wrong, use the broker log.

## Output files

| Path | Content |
|---|---|
| `.state/state.env` | Resource ids and PCR values recorded by the scripts (do not delete it: a resumed run depends on it) |
| `.state/<name>.ct`, `.state/*.txt` | Ciphertext of the demo secrets and the plaintext files of the demo secrets (delete the plaintext after use; removed by cleanup) |
| `broker/cosign.pub` | Public key of the signing key (baked into the broker image and into the node image) |
| `broker/vendor/`, `lp/vendor/` | The crictl archive and its sha256 file |
| `config.env` | Generated by the lp scripts from `lp/lp.env` |
| `lp/policy/rendered/` | The rendered policies (they contain real ids) and the `validate-policy` results |
| `lp/out/`, `tests/out/`, `phase2/out/` | Logs and summaries of the lp scripts and of the tests |

## Measured results and limits

Results come from a few runs in one account and one Region (`ap-northeast-1`), on one EKS 1.34 cluster, mostly on `m8a.large` with Amazon Linux 2023. Details are in [docs/test-results.md](docs/test-results.md); the design, trust assumptions and the threat model are in [docs/design.md](docs/design.md) and [docs/threat-model.txt](docs/threat-model.txt).

- Phase 1: 9 of 9 end-to-end cases passed. Unit tests: `broker` 64 passed; the offline self-test of the lp scripts passes (7 cases).
- Phase 2: the build-time PCR4, PCR7 and PCR12 equal the values read on the node bit for bit; the cases c1 to c8 passed on the approved image and c9 (data disk content does not survive a reboot) on a LAB image of the same revision. A tampered image (only the verification public key replaced) is refused by KMS; this shows that an unapproved image is refused, but builds are not bit-for-bit reproducible, so it does not show that the one change alone changes PCR4. A change of the read-only root while the node runs is not persistent and is **not reflected in PCR4**.
- `m8a.large`, `c8a.large` and `m8i.large` gave identical PCR values, so one approval covers the three families (phase 2: smoke test on both others).
- Latency: 16 allowed requests, p50 992 ms and p95 1281 ms (with 16 samples p95 is the maximum); about one release per second per node, because attestations on one node are serialized [inferred]; no load test.
- The lp flow: a deployment from zero took about 24 minutes with 0 AccessDenied, a second run changed nothing (19 steps skipped), the ENABLE_SSM switch took 32 minutes (back: 14 minutes), and the cleanup took about 9 minutes. With GitHub blocked in DNS Firewall the deployment still completed.
- A KIWI build took 112 to 154 s in earlier runs and about 253 s in the clean redeployment; building and registering the 6 GiB AMI took 8 to 10 minutes; a prod node was Ready about 2 to 3 minutes after the node group was created.
- The root user on the node is equivalent to the broker: it can impersonate it and read memory. The production image has no SSH, no SSM agent and no cloud-init. With `ENABLE_SSM=true` an SSM session is root and is not visible in the PCRs.
- The ops role is a root of trust: it can approve a new PCR4 with `PutKeyPolicy` and it controls the node group it creates.
- Kubernetes RBAC and admission are inside the trust boundary. The sample applies only a ResourceQuota; the admission policies in `k8s/guardrails-admission.example.yaml` were checked with a server-side dry run only.
- PCRs do not bind account, cluster or VPC; the key policy of phase 2 adds a VPC condition and the node role.
- One signing key and no revocation service (delete the `.sig` in ECR); only cosign 2.x signatures are read. Admission control that verifies signatures is not part of the sample.
- The data disk and the in-memory overlay are not measured within one boot. Phase 2 builds are not bit-for-bit reproducible: KMS approves the artifact of one build, not a commit.
- `.metal` instance types have no NitroTPM. Only `.large` sizes were tested.
- Not tested: Regions other than `ap-northeast-1`, EKS versions other than 1.34 (the file list `phase2/kiwi/eks-files.list` comes from 1.34), an ops machine without Internet access, explicit HTTP proxies, clusters with VPC CNI custom networking turned on, IPv6 clusters, cosign 3.x, IRSA, and a node group with more than one node.

Kubernetes and account permissions that are inside the trust boundary:

| Who / which permission | What they can do | Control in the sample | Recommendation for production |
|---|---|---|---|
| **Kubernetes RBAC: create pods in, or `exec` into, an application namespace (`kbdemo`)** | A pod or shell of a signed image is authorized and can get the secret of that app; in phase 1 a pod with the service account `key-broker` gets the broker credentials | None (the tests used cluster-admin) | Give `create`, `pods/exec` and `pods/attach` only to the deployment pipeline; images without a shell; see [docs/security-and-hardening.md](docs/security-and-hardening.md), 2.1 |
| **Admission: request `devic.es/tpmrm` in any namespace** | Gets the TPM device. Cannot decrypt without the broker credentials, but can extend PCR4 so that every release on the node fails until reboot | A ResourceQuota `devic.es/tpmrm=0` in `kbdemo` (`k8s/guardrails.yaml`) | Add the quota to every client namespace, or enable the ValidatingAdmissionPolicy in `k8s/guardrails-admission.example.yaml` (example; only a server-side dry run was done) |
| **Admission: start privileged pods in a client namespace** (`privileged`, `hostPID`, `hostNetwork`, `hostIPC`, added capabilities) | A privileged container sees every device including `/dev/tpmrm0` without requesting it, so it bypasses the quota; it is equivalent to node root | None: a client namespace has to be Pod Security `privileged` because of the hostPath, and the quota cannot stop it | The third policy `eksntpm-client-no-host-access` in the example file (namespaces labelled `key-broker-client=true`); RBAC on who may create pods there |
| **Admission: use hostPath** | Mount the containerd socket, `/dev` and so on: node root | Client pods must use a hostPath for `/run/key-broker/sock` | The second policy `eksntpm-client-hostpath` in the example file: only that hostPath, read-only |
| **`kms:Encrypt` on the release key plus `secretsmanager:PutSecretValue` on the ciphertext** | Seal a key of the attacker's choice as `app=wallet` (replacement) | The root `kms:*` of the account lets any IAM-authorised administrator encrypt | [docs/security-and-hardening.md](docs/security-and-hardening.md), 2.3; alarm on both calls |
| **`kms:PutKeyPolicy`** (release key or signing key) | Rewrite the key policy and remove every Deny above | The account root keeps `kms:*` so that the key cannot be locked out | CloudTrail alarm on `PutKeyPolicy`; limit it with an SCP |

Alarms are recommended and not built in: CloudTrail alarms for `PutKeyPolicy` on the keys; denied `Decrypt` on the release key (filter by the key ARN in `errorMessage`); `PutSecretValue` on `<PREFIX>/*`; push and delete of `sha256-*.sig` in ECR; in phase 2 `CreateLaunchTemplateVersion`, `UpdateNodegroupVersion`, `UpdateNodegroupConfig` and `RunInstances` / `CreateNodegroup` calls that use the node role.

## Third-party software

This sample downloads or references the following software. Check the licenses and terms of each before you use them.

| Software | How it is used | License |
|---|---|---|
| [crictl](https://github.com/kubernetes-sigs/cri-tools) (kubernetes-sigs/cri-tools), v1.34.0 | You download it into `lp/vendor/` (or `infra/fetch-vendor.sh` downloads it into `broker/vendor/`); it is baked into the broker image and the phase 2 node image | Apache-2.0 (as shown on the repository page) |
| [generic-device-plugin](https://github.com/squat/generic-device-plugin), image `ghcr.io/squat/generic-device-plugin` | Phase 1 device plugin (`k8s/device-plugin.yaml`), pulled by the node and pinned by digest | Apache-2.0 (as shown on the repository page) |
| [cosign](https://github.com/sigstore/cosign) (Sigstore), v2.6.x | Run on your machine by `ci/sign.sh` to sign images; the broker implements the verification of the 2.x signature format itself | Apache-2.0 (as shown on the repository page) |
| Amazon Linux 2023 packages (`aws-nitro-tpm-tools`, `tpm2-tools`, `python3-boto3`, `python3-cryptography`, `kiwi` and others), the base images `public.ecr.aws/amazonlinux/amazonlinux:2023` and the `aws-cli` image, and the official EKS AL2023 AMI | Installed or pulled when the images are built and when the test pods run | See the project's repository or the package metadata of each package; not checked here |

The KIWI image description files listed in [THIRD-PARTY-LICENSES](THIRD-PARTY-LICENSES) are derived from `amazonlinux/kiwi-image-descriptions-examples` (`al2023/attestable-image-example`), which is licensed under the Apache License 2.0. They keep that license. When you run the scripts they install the third-party software above and the AWS CLI; check these licenses for your use.

## Sample code notice

This is sample code, for non-production usage and for learning. Review it, adapt it to your environment, and work with your security and legal teams to meet your organizational requirements before deploying it.

## Security

See [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications) for more information.

## License

This library is licensed under the MIT-0 License. See the [LICENSE](LICENSE) file.

The KIWI image description files listed in [THIRD-PARTY-LICENSES](THIRD-PARTY-LICENSES) are derived from an Apache-2.0 project and keep the Apache-2.0 license.
