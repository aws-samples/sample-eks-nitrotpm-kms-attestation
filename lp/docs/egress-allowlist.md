# Egress allow-list (observed)

This applies when your outbound traffic goes through a **domain allow-list** (a firewall, AWS Network Firewall or a proxy that allows by domain name). The document lists the domains that the three kinds of machines really used during a deployment and at run time.

**How it was measured** [measured, `ap-northeast-1`, EKS 1.34]:
- Route 53 Resolver query logging was turned on for the cluster VPC, and the whole flow was run: the administrator attaches the permissions, the environment check, a deployment from zero, a second run, and the application check.
- Only the queries of the three instances (ops machine, build host, TPM node) were kept, and every domain was counted.
- During the measurement the VPC had **no VPC endpoint**, so the AWS service endpoints also went out through NAT. If your VPC has VPC endpoints with private DNS, the matching AWS endpoints do not have to be in the egress allow-list.

**Replace the placeholders**: `<region>` is your Region and `<account>` is your account id.

## 1. Build host (`BUILDER_SUBNET`, egress through NAT): the only machine that needs addresses outside AWS

**GitHub is not needed.** The only file that the build host needs from GitHub is crictl. You download **2 files by hand** (`crictl-<version>-linux-amd64.tar.gz` and the `.sha256` file of the same name; the download addresses are in `lp/README-lp.md` 2.2) and put them into `lp/vendor/` on the ops machine. The `vendor` step of `lp/10-deploy.sh` pushes them with the AWS CLI into your own ECR repository `<PREFIX>-demo`, and the build host takes them from ECR (to get the layer it contacts the S3 address where the ECR layer lives, see "AWS service endpoints" below). Verified [measured]: with `github.com`, `*.github.com`, `githubusercontent.com` and `*.githubusercontent.com` all blocked in Route 53 Resolver DNS Firewall, the whole deployment (including the build) still ran from zero, and the Resolver query log has no query of a GitHub domain from the build host (102 queries) or the TPM node (59 queries); the 16 blocked queries were probes that were made on purpose from the ops machine.

**Addresses outside AWS** [measured]:

| Domain | Purpose | Can it stay blocked? |
|---|---|---|
| `public.ecr.aws` | Pulls the base image `amazonlinux:2023` of the demo images | Yes: copy the base image into your own ECR first (see "Keeping `public.ecr.aws` blocked" below) and change the `FROM` of `demo/Dockerfile` to this private address |
| `d5l0dvt14r5h8.cloudfront.net` | Download address of the image layers of `public.ecr.aws` (CloudFront) | As above |

**Keeping `public.ecr.aws` blocked** [inferred; these steps were not run]: on a machine that can reach `public.ecr.aws` and your ECR, run `docker pull public.ecr.aws/amazonlinux/amazonlinux:2023`, `docker tag` it as `<account>.dkr.ecr.<region>.amazonaws.com/<PREFIX>-demo:base-al2023`, and `docker push` it (the repository `<PREFIX>-demo` is created by the `ecr` step; the tag must not be the same as `wallet`, `web`, `unsigned` or `vendor-crictl-*`). Then change the first line of `demo/Dockerfile` to `FROM <account>.dkr.ecr.<region>.amazonaws.com/<PREFIX>-demo:base-al2023`. The build host role has read permission on this repository (`BatchGetImage`, `GetDownloadUrlForLayer`), and the way docker logs in to ECR does not change.

**Non-API addresses that AWS owns** [measured]:

| Domain | Purpose |
|---|---|
| `cdn.amazonlinux.com` | Mirror list of the AL2023 package repository. The build host needs it for `dnf install` and for the KIWI image build |
| `al2023-repos-<region>-*.s3.dualstack.<region>.amazonaws.com` | The real download address of the AL2023 packages. In the test run it was `al2023-repos-ap-northeast-1-<suffix>.s3.dualstack.ap-northeast-1.amazonaws.com`. The bucket suffix may differ in another Region [inferred]; allow it with a wildcard, or run `dnf makecache` once in your Region and look at the real address |
| `time.aws.com` | Time synchronization (NTP, UDP 123). The system prefers the local link address `169.254.169.123`; this is the fallback |

**AWS service endpoints** [measured; they can stay blocked if you have the matching VPC endpoints]: `ssm.<region>.amazonaws.com`, `ssmmessages.<region>.amazonaws.com`, `ec2messages.<region>.amazonaws.com`, `ec2.<region>.amazonaws.com`, `api.ecr.<region>.amazonaws.com`, `<account>.dkr.ecr.<region>.amazonaws.com`, `prod-<region>-starport-layer-bucket.s3.<region>.amazonaws.com` (the pre-signed address of the ECR layer of crictl; the build host resolved this name in the query log).

## 2. TPM node (`SUBNETS`, the node subnets)

**What this solution needs** [measured]:

| Domain | Purpose |
|---|---|
| `<cluster-id>.<suffix>.<region>.eks.amazonaws.com` | EKS API endpoint (`aws eks describe-cluster --query cluster.endpoint` shows it) |
| `<account>.dkr.ecr.<region>.amazonaws.com`, `api.ecr.<region>.amazonaws.com`, `prod-<region>-starport-layer-bucket.s3.<region>.amazonaws.com` | Pull the images from your own ECR and read the cosign signature; the last one is the S3 address where the ECR image layers live |
| `kms.<region>.amazonaws.com` | The key-broker calls KMS decrypt with the attestation document |
| `secretsmanager.<region>.amazonaws.com` | The key-broker reads the ciphertext |
| `ec2.<region>.amazonaws.com` | The VPC CNI manages network interfaces and IPs |
| `time.aws.com` | Time synchronization (fallback, as above) |

**What depends on components that the cluster already has** [measured, but it depends on which DaemonSets and add-ons your cluster runs]:

- `602401143452.dkr.ecr.<region>.amazonaws.com`, `602401143452.dkr.ecr.us-west-2.amazonaws.com`, `api.ecr.us-west-2.amazonaws.com`, `prod-us-west-2-starport-layer-bucket.s3.us-west-2.amazonaws.com`: the EKS add-on images, including kube-proxy and the VPC CNI. In the tested cluster the VPC CNI image came from `us-west-2`. Some Regions use another add-on registry account (for example `800184023465` for `ap-east-1`); `lp/00-env-check.sh` compares it with the registry account that the cluster really uses.
- `public.ecr.aws`, `api.ecr-public.us-east-1.amazonaws.com`, `d5l0dvt14r5h8.cloudfront.net`, `quay.io`, `cdn01.quay.io`: images of other DaemonSets (monitoring and so on) of the shared test cluster; this solution does not introduce them.

**How to decide**: the nodes that your cluster already has are pulling the images of these add-ons and DaemonSets. For the node subnets, keep the allow-list the same as for your existing node groups, and add `kms` and `secretsmanager` that this solution needs.

When `lp.env` sets `ENABLE_SSM=true` (the node has the SSM agent, see `lp/README-lp.md` 2.6.1), the node subnets also need `ssm.<region>.amazonaws.com`, `ssmmessages.<region>.amazonaws.com` and `ec2messages.<region>.amazonaws.com` [public docs: the public requirements of the SSM agent; not measured on the node].

## 3. Ops machine

**What this solution needs** [measured; AWS service endpoints only]:

`sts.<region>.amazonaws.com`, `iam.amazonaws.com` (IAM is a global endpoint), `eks.<region>.amazonaws.com`, the EKS API endpoint, `ec2.<region>.amazonaws.com`, `ssm.<region>.amazonaws.com`, `ssmmessages.<region>.amazonaws.com`, `kms.<region>.amazonaws.com`, `secretsmanager.<region>.amazonaws.com`, `api.ecr.<region>.amazonaws.com`, `<account>.dkr.ecr.<region>.amazonaws.com`, `prod-<region>-starport-layer-bucket.s3.<region>.amazonaws.com`, `tagging.<region>.amazonaws.com`

**What can stay blocked**:
- `tuf-repo-cdn.sigstore.dev`: cosign tries to reach the TUF repository of Sigstore. With it blocked, signing with `ci/sign.sh` still succeeded [measured], so it does not have to be allowed.

## 4. Seen in the measurement but not part of this solution

- Names of an agent that the test account installed on the instances by itself; your environment will not have it.
- `*.compute.internal`: name resolution of the VPC itself, it does not go out.

## 5. About proxies

The list above matches the **transparent** way: a firewall allows by domain name or SNI, and no configuration is needed on the machines. The scripts are written for this way.

If you use an **explicit HTTP proxy** (`HTTPS_PROXY` must be set to get out), `dnf`, `curl` (for the pre-signed S3 address of the ECR layer), `docker pull/push` and the SSM agent on the build host, and containerd and kubelet on the node, all need the proxy to be configured, with `NO_PROXY` for the AWS endpoints and the addresses inside the VPC. The scripts do **not** handle a proxy; it has to be added separately [not tested].
