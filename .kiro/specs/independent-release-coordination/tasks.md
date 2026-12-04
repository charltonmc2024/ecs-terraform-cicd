# Implementation Plan: Independent Release Coordination (DEV)

> Status: Phase 6A (documentation) is complete when reviewed. Phases 6B to 6G are planned and each needs separate administrator approval before work starts. Terraform stays plan-only in every phase. No phase runs `terraform apply` or `terraform destroy`.

## Overview

This plan implements `requirements.md` and `design.md`. The order matters: Terraform variable hardening and the IAM permission come first, because the new jobs depend on them. The cutover is one atomic change.

## Phases

- [ ] 6A Architecture and documentation (this change)
  - Documentation and specification changes only. No Jenkinsfile, Terraform, IAM, credential or job change.
  - Files: `.kiro/specs/independent-release-coordination/{requirements,design,tasks}.md`, `docs/ci-cd-security-controls.md`, and Amendment A3 banners in `.kiro/specs/ecs-continuous-deployment/{requirements,design,tasks}.md`.
  - Acceptance: `git diff --check` and Gitleaks pass, no non-documentation file changed.

- [ ] 6B Terraform variable hardening, prepared on a local branch (names `image_tag` and `api_image_tag` stay)
  - **Not pushed to `main` before the cutover** (R16). Jenkins reads the Terraform code from `main`, so a required `api_image_tag` there would break the current pipelines.
  - Add `ecs-terraform/envs/dev/release-contract.txt` with `release_contract=1`.
  - Remove the `latest` default of `api_image_tag` in `envs/dev/variables.tf` and `modules/backend/variables.tf`, and add `can(regex("^sha-[0-9a-f]{7,40}$", var.api_image_tag))` validation to both.
  - Remove `api_image_tag` from `terraform.tfvars.example`.
  - Validation on the branch: `terraform fmt -check`, `terraform validate` and a local plan with a valid tag pair. Negative: `latest`, an uppercase tag and an omitted variable fail.
  - **Compatible pre-cutover step (administrator):** remove `api_image_tag` from the `ecs-dev-terraform-tfvars` credential content. The current `main` then uses its default `latest`, which is today's effective value.
  - Acceptance: the expected plan still shows no destroy, and `api_image_tag` cannot come from a file.

- [ ] 6C IAM: `ecr:DescribeImages` for the Terraform role (separate approval, administrator applies; compatible with the current contract, so it may precede the cutover)
  - In `iam-policies/jenkins/dev/terraform-plan-read-policy.json`, add one statement allowing only `ecr:DescribeImages` on the two DEV repository ARNs (`<name_prefix>-app` and `<name_prefix>-api`).
  - Validation: JSON syntax, Access Analyzer `validate-policy` (0 findings), `check-access-not-granted` for write and delete ECR actions, `terraform fmt` and `validate`, an administrator plan of the Jenkins IAM root expecting exactly one managed policy updated in place, saved plan with restricted permissions, then the administrator applies.
  - Post-apply: no-change plan (exit code 0), IAM simulation allowing `DescribeImages` on both repositories and denying `BatchDeleteImage`, `PutImage`, `GetAuthorizationToken`, and `DescribeImages` on any other repository, then a runtime check from the Jenkins host with the `jenkins-terraform` profile.
  - The `jenkins-rolesanywhere` push profile is not used as a workaround (R6.6).

- [ ] 6D `Jenkinsfile.release` and the `erudition-release` job, prepared on the local branch
  - New pipeline: `agent none`, `disableConcurrentBuilds()`, 25 minute timeout. A short agent stage runs format validation, Git checks, contract check, ECR checks (digest set 1), writes and archives `release-request.json`, and stops there if `DRY_RUN` is true. The executor is released before `build job: 'erudition-terraform', wait: true, propagate: true` runs outside any node.
  - Tests (local, stubbed `git`, `aws` and `docker` where needed): the validation, Git and ECR cases of the test plan, the manifest allow-list, the static no-apply scan, and the executor release.
  - Administrator task at the cutover: create the job (Pipeline from SCM, `main`, `Jenkinsfile.release`, no triggers).
  - Acceptance: a `DRY_RUN=true` run with known-good tags archives a fingerprinted request record and starts nothing else.

- [ ] 6E Terraform job contract and frontend cutover, prepared on the local branch, landed in one push
  - `Jenkinsfile.terraform`: new parameters, upstream cause check (R15.3), independent re-validation of every input (R15.2), pin to `INFRA_GIT_SHA`, contract check, ECR digest checks 2 and 3, transient plan file with the R8.4 safeguards, destruction guard, final manifest archive and cleanup (trap and `post` fallback). The legacy `IMAGE_TAG` parameter is removed and legacy calls fail.
  - `Jenkinsfile`: remove only the `Trigger Terraform Pipeline` stage and add a printed summary of the published tag and digest.
  - Follow the cutover runbook in `design.md`: 6B, 6D and 6E reach `main` together, with 6C applied and the credential edit done first.
  - Acceptance: a frontend build no longer starts Terraform, a direct or legacy start is rejected, and a plan-only release produces a final manifest with three agreeing digest checks.

- [ ] 6F Runtime verification and documentation
  - Administrator runs: a frontend-only, a backend-only, a combined, an infrastructure-only and a rollback release (all plan-only), plus negative cases (missing tag, ambiguous prefix if constructible, unsupported historical `INFRA_GIT_SHA`, a plan with a deliberate destroy using a throwaway local test, a lock contention, a manual start of the Terraform job).
  - Verify the archived manifests against the allow-list, run Gitleaks on them, and confirm no apply or deployment happened and no plan file or `release-plan.*` directory remains on the host, including after an aborted run.
  - Update `docs/ci-cd-security-controls.md` and move controls from planned to verified only with evidence.

- [ ] 6G Recommended, separate approval: Jenkins authorization hardening
  - Switch from "logged-in users can do anything" to project-based matrix authorization (the plugin is installed). Restrict `Build`, `Configure`, `Replay` and `Delete` on `erudition-release` and `erudition-terraform` to the administrators, and review the CI jobs.
  - Not assumed by 6A to 6F. Until it is done, every logged-in user can start a release plan.

- [ ] Prerequisite for any future ECS deployment approval (R17): lifecycle protection
  - Design and approve a Terraform change that protects every deployed image and rollback candidate from ECR lifecycle expiration (for example a larger retention count or a protected tag prefix).
  - No `terraform apply` that starts tasks from these images is requested until it exists and is verified.

## Proposed Jenkins job configuration (6D and 6E, administrator action)

| Job | Script | Parameters | Settings |
|---|---|---|---|
| `erudition-release` (new) | `Jenkinsfile.release` from `main` | `APP_IMAGE_TAG`, `API_IMAGE_TAG`, `INFRA_GIT_SHA`, `DRY_RUN` | No triggers, no concurrent builds |
| `erudition-terraform` (existing) | `Jenkinsfile.terraform` from `main` | `APP_IMAGE_TAG`, `API_IMAGE_TAG`, `INFRA_GIT_SHA`, `APP_IMAGE_DIGEST`, `API_IMAGE_DIGEST`, `REQUEST_SHA256` (integrity only), `RELEASE_ID` | Started only by `erudition-release`, enforced by the upstream cause check. Existing credentials unchanged apart from removing `api_image_tag`. |
| `erudition-app-ci`, `erudition-api-ci` | unchanged | unchanged | Stop at publishing |

## IAM requirements

| Change | Principal | Status |
|---|---|---|
| `ecr:DescribeImages` on both DEV repository ARNs | `JenkinsTerraformDevRole` (plan-read policy) | Design approved (D-C). Implementation needs separate approval (6C). |
| Anything else | none | `DescribeRepositories` and the state backend access already exist. No write, delete, push, token or secret permission is added. |

## Remaining risks and open items

- ECR lifecycle retention can expire a deployed image (see `design.md`). Protection from expiration is a prerequisite for any future ECS deployment approval (R17). It is documented, not fixed, in this feature.
- Provenance stays unverified until a later feature adds label or attestation reading.
- No deployed baseline exists, so "unchanged" inputs are supplied by hand.
- The request checksum is integrity only. Jenkins currently lets every logged-in user start, change and replay jobs, so the upstream cause check and the checksum do not restrict who can run a release plan until 6G is approved and done.
- The transient plan file has documented cleanup limits for forced termination and host failure (R8.5).
- A prefix collision is recovered only with a new commit that has a unique seven-character prefix. Rebuilding the same commit does not help.
- 6B makes `api_image_tag` required, so it is held on a local branch and lands with 6D and 6E in one push (R16). The compatible steps (6C and the credential edit) come first.
- A future `terraform apply` procedure, post-apply verification and approval gate need their own specification.
