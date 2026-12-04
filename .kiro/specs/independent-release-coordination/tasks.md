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
  - Remove `api_image_tag` from `terraform.tfvars.example` (the example file only, never a credential).
  - Validation on the branch: `terraform fmt -check`, `terraform validate` and a local plan with a valid tag pair. Negative: `latest`, an uppercase tag and an omitted variable fail.
  - **Compatible pre-cutover step (administrator, needs approval):** create a separate Secret File credential, provisionally `ecs-dev-release-terraform-tfvars`, with the existing content minus `image_tag` and `api_image_tag`. The existing `ecs-dev-terraform-tfvars` credential is not changed and keeps `api_image_tag` until the cutover is verified. It stays available for the rollback.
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
  - `Jenkinsfile.terraform` binds the new `ecs-dev-release-terraform-tfvars` credential, checks that it contains neither `image_tag` nor `api_image_tag` (key names only), and supplies both tags only through `-var` overrides. The plan directory is unique to the build (`release-plan.<job>-<build>.<random>`), validated before deletion, and removed only by that build. Stale directories are reported, never deleted.
  - Follow the cutover runbook in `design.md`: pause the jobs and verify no active builds, complete the pre-cutover record (outside the repository), then land 6B, 6D and 6E together in one push, with 6C applied and the new credential created first.
  - Rollback (R16.6 to R16.9): pause the jobs, `git revert` (never a force-push), restore the job configurations and parameter definitions, confirm the original credential hash, keep `erudition-release` disabled, and verify the legacy contract before resuming.
  - Acceptance: a frontend build no longer starts Terraform, a direct or legacy start is rejected, and a plan-only release produces a final manifest with three agreeing digest checks.

- [ ] 6F Runtime verification and documentation
  - Administrator runs: a frontend-only, a backend-only, a combined, an infrastructure-only and a rollback release (all plan-only), plus negative cases (missing tag, ambiguous prefix if constructible, unsupported historical `INFRA_GIT_SHA`, a plan with a deliberate destroy using a throwaway local test, a lock contention, a manual start of the Terraform job).
  - Verify the archived manifests against the allow-list, run Gitleaks on them, and confirm no apply or deployment happened and no plan file or directory of the tested builds remains on the host, including after an aborted run. A stale directory is only reported, and the administrator procedure removes it after checking the owning build.
  - Walk through the rollback procedure with the administrator against the change record, without altering production.
  - Update `docs/ci-cd-security-controls.md` and move controls from planned to verified only with evidence.

- [ ] 6G Jenkins authorization hardening (on the roadmap, proposed, needs a separate administrator approval; not implemented)
  - **Current gap:** "logged-in users can do anything", no permission matrix, so every authenticated user can build, configure, replay and delete any job and use job credentials.
  - **Proposal:** project-based matrix authorization (the matrix-auth plugin is installed). Preserve administrator access with at least two named administrators, build and verify the matrix from a second session before ending the first, and document a host-level lockout recovery.
  - **Least privilege:** ordinary users get read only. `Build`, `Configure`, `Replay`, `Delete` and `Cancel` on `erudition-release` and `erudition-terraform` go only to named administrators. The CI jobs that publish images get the same review. Credential view, create, update, delete and domain permissions go only to administrators.
  - **Verification:** non-administrator test identities attempt each denied action and each must fail. The intended operators and administrators must succeed. Record the results in the change record.
  - **Recovery:** a secure pre-change copy of the global configuration outside the repository, restored by the rollback, followed by an administrator access re-test.
  - Not assumed by 6A to 6F. Until it is done, every logged-in user can start a release plan.
  - **Must be completed and verified before any deployment capability is introduced (R17).**

- [ ] Prerequisites for any deployment capability or any approved `terraform apply` for application infrastructure (R17). Both are required.
  - **Image protection:** design and approve a Terraform change that protects every deployed image digest and rollback candidate from ECR lifecycle expiration (for example a larger retention count or a protected tag prefix), and verify it.
  - **Authorization:** complete and verify Phase 6G.
  - No `terraform apply` that starts tasks from these images is requested until both exist and are verified.

## Proposed Jenkins job configuration (6D and 6E, administrator action)

| Job | Script | Parameters | Settings |
|---|---|---|---|
| `erudition-release` (new) | `Jenkinsfile.release` from `main` | `APP_IMAGE_TAG`, `API_IMAGE_TAG`, `INFRA_GIT_SHA`, `DRY_RUN` | No triggers, no concurrent builds |
| `erudition-terraform` (existing) | `Jenkinsfile.terraform` from `main` | `APP_IMAGE_TAG`, `API_IMAGE_TAG`, `INFRA_GIT_SHA`, `APP_IMAGE_DIGEST`, `API_IMAGE_DIGEST`, `REQUEST_SHA256` (integrity only), `RELEASE_ID` | Started only by `erudition-release`, enforced by the upstream cause check. Binds the new `ecs-dev-release-terraform-tfvars` credential (proposed). The existing `ecs-dev-terraform-tfvars` credential is unchanged and kept for rollback. |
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
- The request checksum is integrity only. Jenkins currently lets every logged-in user start, change and replay jobs, so the upstream cause check and the checksum do not restrict who can run a release plan until 6G is approved and done. 6G is also a prerequisite for any deployment capability.
- The transient plan file has documented cleanup limits for forced termination and host failure (R8.5).
- A prefix collision is recovered only with a new commit that has a unique seven-character prefix. Rebuilding the same commit does not help.
- 6B makes `api_image_tag` required, so it is held on a local branch and lands with 6D and 6E in one push (R16). The compatible steps that may come first are 6C and the new credential. The existing credential is not edited.
- The cutover and its rollback touch Jenkins job configurations and credentials, which are not in Git. The pre-cutover record must be complete before the push, and it is never committed.
- A future `terraform apply` procedure, post-apply verification and approval gate need their own specification.
