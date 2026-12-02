# CI/CD security controls (DEV)

Status of the Jenkins pipelines for the development environment. It is derived from `Jenkinsfile`, `Jenkinsfile.terraform` and the Terraform in this repository. It separates three states: controls implemented in code, controls verified by a real run, and controls that are only planned. A control is listed as runtime-verified only when a recorded run or AWS check shows it working.

Two pipelines exist:

- `Jenkinsfile` builds, tests and pushes the Next.js image to ECR, then starts the `erudition-terraform` job.
- `Jenkinsfile.terraform` runs `terraform init`, `validate` and `plan` for `ecs-terraform/envs/dev`. Neither pipeline runs `terraform apply`.

## Implemented in code

| Control | Where |
|---|---|
| Source comes from one default SCM checkout of `main` per job. The explicit `git` checkout stages were removed. | both Jenkinsfiles |
| Immutable image tag `sha-<7 hex>` derived from the Git commit | `Jenkinsfile`, stage "Prepare Image Tag" |
| Image tag is re-validated before use (`^sha-[0-9a-fA-F]{7}$`, and `^sha-[0-9a-f]{7,40}$` in the Terraform job) | both Jenkinsfiles |
| Docker build with `--pull --no-cache --provenance=false` (single-manifest image) | `Jenkinsfile` |
| Container smoke test with a per-build container name and cleanup on exit | `Jenkinsfile` |
| Short-lived AWS credentials through IAM Roles Anywhere, selected by AWS CLI profile | both Jenkinsfiles |
| ECR login with a temporary, mode-700 `DOCKER_CONFIG` that is removed on exit, and the password passed on stdin | `Jenkinsfile` |
| Existing-tag detection, bounded push retry, and a digest format check after push | `Jenkinsfile` |
| ECR scan on push, lifecycle policy and `force_delete = false` | `ecs-terraform/modules/backend/ecr.tf` |
| Terraform backend and tfvars supplied as Jenkins file credentials, `init -lockfile=readonly`, `plan -input=false`, `-lock-timeout=120s`, `umask 077`, and no saved plan file | `Jenkinsfile.terraform` |
| No `terraform apply` or `destroy` in any pipeline | both Jenkinsfiles |
| Separate IAM roles for ECR push (`JenkinsECRPushDevRole`) and Terraform (`JenkinsTerraformDevRole`) | `iam-policies/jenkins/dev` |
| Four managed policies and four attachments for `JenkinsTerraformDevRole` are deployed, and the live documents match the repository JSON files | Verified read-only against AWS on 2026-11-30 |
| Roles Anywhere trust policy for `JenkinsECRPushDevRole` is parameterized (trust anchor, issuer and subject) and matches the live role | An administrator-run `terraform plan` returned exit code 0 (no changes) |
| No IAM role-lifecycle permissions on `JenkinsTerraformDevRole` (`iam:CreateRole`, `iam:DeleteRole`, `iam:UpdateAssumeRolePolicy`, `iam:AttachRolePolicy`, `iam:DetachRolePolicy`). The only IAM action is `iam:GetRole`. | Verified read-only against AWS on 2026-11-30 |

## Runtime-verified

Evidence comes from Jenkins builds on 2026-11-30 and 2026-12-02: `erudition-app-ci` #20 and #21, and `erudition-terraform` #6, #7, #8 and #9.

| Control | Evidence |
|---|---|
| Automatic downstream trigger with the immutable image tag, synchronous result propagation, and plan-only Terraform | `erudition-app-ci` #20 started `erudition-terraform` #6 on commit `649e634` with `IMAGE_TAG=sha-649e634`. After the reliability changes, `erudition-app-ci` #21 built commit `0684982`, published `sha-0684982` to ECR with a verified image digest, and started `erudition-terraform` #9. Both succeeded. |
| Executor released while waiting for the downstream job | In #21 the CI `node` block was closed before `Trigger Terraform Pipeline` started, and the `build` step was scheduled outside any node. |
| One SCM checkout per pipeline run | #21 and #9 each show a single checkout of the commit under test. The explicit `git` checkout stages are gone. |
| Upstream revision check in `Verify Checkout` | In #21 `GIT_COMMIT` was set, the comparison with `HEAD` ran and passed, and the ancestor-of-`origin/main` check passed. |
| Upstream timeouts (40, 20 and 15 minutes) and the downstream 15 minute timeout are applied | #21 logged all three upstream timeouts being set (40, 20 and 15 minutes), and #9 logged its own 15 minute timeout. Expiry itself has not been exercised. |
| Downstream source pinning | #9 planned commit `0684982` from `IMAGE_TAG=sha-0684982`. #7 planned `649e634` from `sha-649e634`. |
| Downstream rejection of an unknown commit | #8 with `IMAGE_TAG=sha-0000000` passed tag validation, failed at `Pin Source Revision` with exit code 128, skipped Terraform Init, Validate and Plan, and still ran the post cleanup. |
| No saved plan file | #7 and #9 ended with `Terraform plan completed (no plan file saved)` and ran the post cleanup. No `tfplan-ci` exists in the downstream workspace afterwards. |
| No Terraform apply or destroy | No apply or destroy executed in any of these builds. The only "apply" text is Terraform's standard hint in the plan output. |
| Terraform plan result | 48 to add, 2 to change, 0 to destroy, identical in #6, #7 and #9. |
| IAM Roles Anywhere authentication and ECR publishing | #21 authenticated through Roles Anywhere, found the new tag absent, pushed it and verified the digest. |
| Temporary Docker credential directory is removed | Not observed directly. No temporary directories from the build remain under `/tmp`. The credential directory's own location is not logged. |
| IAM state of `JenkinsTerraformDevRole` and `JenkinsECRPushDevRole` | Verified read-only against AWS on 2026-11-30 (see the rows above). |

## Implemented in code, not yet runtime-verified

| Control | Notes |
|---|---|
| Queueing of a second build of the same job (`disableConcurrentBuilds()`) | Declared in both Jenkinsfiles, and the Jenkins jobs also set it in the UI. A concurrent start has not been tested. It does not cover other jobs that use the same `Jenkinsfile`. |
| Abort propagation: aborting the upstream build during the downstream wait aborts the downstream build | Not tested. |
| Timeout expiry for any of the four timeouts | Not tested. |
| Negative cases of the revision checks: a `GIT_COMMIT` mismatch, a checkout outside `origin/main`, and an `IMAGE_TAG` commit that exists but is not an ancestor of `origin/main` | Not tested. Only the unknown-commit case is verified. |
| Empty or unreadable `TFVARS_FILE`, and a missing image tag, fail before `terraform plan` | Not tested. |
| `-lock-timeout=120s` | Not exercised, because no state lock was contended. |

## Planned, not implemented

| Control | Where it is specified |
|---|---|
| `npm audit` gate | `.kiro/specs/ci-security-gates` |
| ECR scan-result gate. The scan runs on push, but no stage reads the findings. | `.kiro/specs/ci-security-gates` |
| Content or digest comparison when an image tag already exists | `.kiro/specs/ci-security-gates` |
| OCI manifest and ECR scan verification (runbook prepared, not executed) | `release/docs/oci-verification.md` |
| ECS release, approval gate and deployment verification | `.kiro/specs/ecs-continuous-deployment` |
| `terraform fmt -check` and a plan review step in the Terraform job | not specified yet |

## Things to know when operating the pipelines

- The pipeline definitions are read from the `main` branch on GitHub, so protect that branch.
- The "AWS Authentication" stage prints `aws sts get-caller-identity`, which includes the account ID and role session ARN. Restrict who can read console output.
- `terraform plan` no longer saves a plan file. An older `tfplan-ci` in the Jenkins workspace is removed by the next Terraform pipeline run. Logged-in Jenkins users can browse workspaces, so leftover files there are not private.
- `disableConcurrentBuilds()` serializes runs of one job only. A second Jenkins job that uses the same `Jenkinsfile` is not covered, so disable duplicate jobs.
- ECR tag immutability rejects overwriting an existing tag. It does not remove the race between two builds that check for the same tag and push it at the same time.
- The AWS CLI profiles `jenkins-rolesanywhere` and `jenkins-terraform` are defined in `/var/lib/jenkins/.aws/config` on the Jenkins host. That file and the certificate material are not in this repository.

## Configuration examples

| Purpose | Example file |
|---|---|
| Terraform backend for `envs/dev` (Jenkins credential `ecs-dev-terraform-backend`) | `ecs-terraform/backend.config.example` |
| Terraform variables for `envs/dev` (Jenkins credential `ecs-dev-terraform-tfvars`) | `ecs-terraform/envs/dev/terraform.tfvars.example` |
| Jenkins IAM root, including the Roles Anywhere trust values | `iam-policies/jenkins/dev/terraform.tfvars.example` |

Copy an example, remove the `.example` suffix, replace the placeholders, and keep the result out of Git. Real values stay in ignored local files or in Jenkins credentials.
