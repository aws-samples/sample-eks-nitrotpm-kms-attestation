# Start here

This repository shows how to release a secret only to a container image that you signed and that runs on an Amazon EKS node that proves, with NitroTPM attestation and AWS KMS, that it booted from an approved image. It also shows a least-privilege way to deploy it into an existing cluster. It is sample code for non-production use and learning.

Who reads what:

| You are | Read | Then |
|---|---|---|
| Anyone who wants the idea first | [README.md](README.md) (what it is, safety, requirements) and [docs/glossary.md](docs/glossary.md) | [docs/design.md](docs/design.md) |
| The **administrator** who attaches the permissions | [README.md](README.md), "Permissions", and [lp/README-lp.md](lp/README-lp.md) Part 1 | [lp/policy/README.md](lp/policy/README.md) (every policy statement), then run `lp/admin/apply-policies.sh` |
| The **operator** who deploys | [lp/README-lp.md](lp/README-lp.md) Part 2 and [lp/docs/egress-allowlist.md](lp/docs/egress-allowlist.md) | `lp/lp.env.example`, `lp/00-env-check.sh`, `lp/10-deploy.sh`, `lp/90-cleanup.sh` |
| The **application owner** | [docs/onboarding-your-application.md](docs/onboarding-your-application.md) and [lp/README-lp.md](lp/README-lp.md) Part 3 | `lp/biz/onboard.sh`, [docs/node-health-check.md](docs/node-health-check.md) |
| A **security reviewer** | [docs/threat-model.txt](docs/threat-model.txt), [docs/security-and-hardening.md](docs/security-and-hardening.md) | [docs/design.md](docs/design.md), [docs/phase2-attestable-eks-ami.md](docs/phase2-attestable-eks-ami.md), [docs/test-results.md](docs/test-results.md) |
| Someone who wants to run the low-level scripts one by one | [README.md](README.md), "Run the low-level scripts one by one", and [docs/environment.md](docs/environment.md) | `infra/`, `ci/`, `phase2/`, `tests/` |

The order of work, in short:

1. The operator copies `lp/lp.env.example` to `lp/lp.env`, fills it in, and downloads the two crictl files into `lp/vendor/` (see README, "Usage", step 1).
2. The administrator runs `lp/admin/apply-policies.sh <ops-role-name>` once.
3. The operator runs `lp/00-env-check.sh` (expect 0 failures), then `lp/10-deploy.sh`.
4. The application owner signs and seals with `lp/biz/onboard.sh --app <app> --tag <tag> --secret <name> --check` and deploys the generated YAML.
5. Anyone checks health with `lp/biz/node-health.sh` on a node (SSM-enabled image) or with the boot evidence on the serial console.
6. When the deployment is no longer needed, the operator runs `lp/90-cleanup.sh --yes`, then the administrator runs `lp/admin/remove-policies.sh <ops-role-name> --yes`.

Everything creates real AWS resources and costs money; use a dedicated test account and a test cluster, and run `--dry-run` first where a script has it. The lp scripts and their documents were tested only in `ap-northeast-1` with EKS 1.34. Nothing in this repository was run against your account.
