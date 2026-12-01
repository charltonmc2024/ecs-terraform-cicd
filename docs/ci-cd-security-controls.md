# CI/CD security controls (DEV)

Status of the Jenkins pipelines for the development environment. It is derived from `Jenkinsfile`, `Jenkinsfile.terraform` and the Terraform in this repository. It records what the code does, not what has been tested against live AWS.

Two pipelines exist:

- `Jenkinsfile` builds, tests and pushes the Next.js image to ECR, then starts the `erudition-terraform` job.
- `Jenkinsfile.terraform` runs `terraform init`, `validate` and `plan` for `ecs-terraform/envs/dev`. Neither pipeline runs `terraform apply`.

## Implemented in code

| Control | Where |
|---|---|
| Source is checked out from the `main` branch of the GitHub repository | both Jenkinsfiles |
| Immutable image tag `sha-<7 hex>` derived from the Git commit | `Jenkinsfile`, stage "Prepare Image Tag" |
| Image tag is re-validated before use (`^sha-[0-9a-fA-F]{7}$`, and `^sha-[0-9a-f]{7,40}$` in the Terraform job) | both Jenkinsfiles |
| Docker build with `--pull --no-cache --provenance=false` (single-manifest image) | `Jenkinsfile` |
| Container smoke test with a per-build container name and cleanup on exit | `Jenkinsfile` |
| Short-lived AWS credentials through IAM Roles Anywhere, selected by AWS CLI profile | both Jenkinsfiles |
| ECR login with a temporary, mode-700 `DOCKER_CONFIG` that is removed on exit, and the password passed on stdin | `Jenkinsfile` |
| Existing-tag detection, bounded push retry, and a digest format check after push | `Jenkinsfile` |
| ECR scan on push, lifecycle policy and `force_delete = false` | `ecs-terraform/modules/backend/ecr.tf` |
| Terraform backend and tfvars supplied as Jenkins file credentials, `init -lockfile=readonly`, `plan -input=false` | `Jenkinsfile.terraform` |
| No `terraform apply` or `destroy` in any pipeline | both Jenkinsfiles |
| Separate IAM roles for ECR push (`JenkinsECRPushDevRole`) and Terraform (`JenkinsTerraformDevRole`) | `iam-policies/jenkins/dev` |

## Committed but not verified by an integration run

| Control | Notes |
|---|---|
| Stage "Trigger Terraform Pipeline" starts the `erudition-terraform` job with `IMAGE_TAG` and waits for it (`wait: true`, `propagate: true`) | Added in commit `64ddcb8`. The job must exist in Jenkins and accept an `IMAGE_TAG` parameter. Executor availability while the upstream build waits has not been checked. |
| IAM policies in `iam-policies/jenkins/dev/main.tf` (four policies, four attachments) | Evidence from 2026-11-30 reported the networking, tag-management and routing policies as not applied. The applied state of the plan-read policy has not been verified. No runtime permission test is recorded. |

## Not implemented

| Control | Where it is specified |
|---|---|
| `npm audit` gate | `.kiro/specs/ci-security-gates` |
| ECR scan-result gate. The scan runs on push, but no stage reads the findings. | `.kiro/specs/ci-security-gates` |
| Content or digest comparison when an image tag already exists | `.kiro/specs/ci-security-gates` |
| `disableConcurrentBuilds`, build timeouts | `.kiro/specs/ci-security-gates` |
| ECS release, approval gate and deployment verification | `.kiro/specs/ecs-continuous-deployment` |
| `terraform fmt -check` and a plan review step in the Terraform job | not specified yet |

## Things to know when operating the pipelines

- The pipeline definitions are read from the `main` branch on GitHub, so protect that branch.
- The "AWS Authentication" stage prints `aws sts get-caller-identity`, which includes the account ID and role session ARN. Restrict who can read console output.
- `terraform plan` writes `tfplan-ci` into the Jenkins workspace. It is excluded from Git by `.gitignore`.
- The AWS CLI profiles `jenkins-rolesanywhere` and `jenkins-terraform` are defined in `/var/lib/jenkins/.aws/config` on the Jenkins host. That file and the certificate material are not in this repository.

## Configuration examples

| Purpose | Example file |
|---|---|
| Terraform backend for `envs/dev` (Jenkins credential `ecs-dev-terraform-backend`) | `ecs-terraform/backend.config.example` |
| Terraform variables for `envs/dev` (Jenkins credential `ecs-dev-terraform-tfvars`) | `ecs-terraform/envs/dev/terraform.tfvars.example` |
| Jenkins IAM root, including the Roles Anywhere trust values | `iam-policies/jenkins/dev/terraform.tfvars.example` |

Copy an example, remove the `.example` suffix, replace the placeholders, and keep the result out of Git. Real values stay in ignored local files or in Jenkins credentials.
