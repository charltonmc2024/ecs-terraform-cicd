# Requirements Document

> **Amendment A3 (Terraform ownership, 2026-12-04).** The administrator decided (D-A of `.kiro/specs/independent-release-coordination`) that Terraform owns the ECS task definitions and the application image versions, and that any deployment requires a manually approved `terraform apply`. As a result Track B (the ECS-native Release_Track), Requirement 7 and its `lifecycle.ignore_changes`, the Release_Role, the guard script `release/release_guard.py` and the tasks that implement them are **withdrawn and must not be implemented**. The Terraform code has no `ignore_changes`, and none is to be added. Track A (the Infrastructure_Track) is the governing model, as in `.kiro/specs/05-cicd`. The approval gate, deployment health verification and rollback ideas stay as input for a later specification of the manual apply and its post-apply verification. Controls that belong to CI (`.kiro/specs/ci-security-gates`) are unaffected. The rest of this document is kept for history and is not an implementation plan where it conflicts with this amendment.


## Introduction

This feature is **Phase 1 - Development Continuous Deployment**. It extends the existing Jenkins pipeline so that the CI-verified Docker image (tagged `sha-<7 hex>` from the Git commit) is released to the Next.js ECS Fargate service in the development environment, with administrator approval and health verification. The target is the development environment only (`ecs-terraform/envs/dev` for infrastructure).

The feature defines two separate tracks:

- **Track A, Infrastructure_Track.** Terraform provisions and changes infrastructure. An administrator runs `terraform apply` manually after reviewing the complete plan. Initial provisioning and the initial health verification of the Next.js service are administrator responsibilities. Terraform plan review, the destroy/replacement guard, and manual approval are retained for every infrastructure change. Jenkins never runs `terraform apply` automatically and never runs `terraform destroy`.
- **Track B, Release_Track.** Routine application deployment is ECS-native and automated in the repository-root `Jenkinsfile` after CI, gated by administrator approval. The Release_Track requires an existing, healthy Next.js ECS service. It registers a new task definition revision derived from the live one with only the container image changed (pinned by digest), then updates the Next.js ECS service. The Release_Track runs no Terraform command and has no access to Terraform state.

Terraform and the Release_Track both touch the Next.js service and task definition. Explicit ownership boundaries therefore prevent Terraform from reverting Jenkins-managed revisions (Requirement 7).

Failure handling follows one rule: the ECS deployment circuit breaker (enabled during implementation) attempts automatic rollback first. Jenkins never automatically re-points the service to a previous revision. On failure, Jenkins prints diagnostics and preserves the previous known-good task definition ARN. Recovery beyond the circuit breaker is a documented, administrator-approved manual rollback procedure (Requirement 12).

### Implementation status (implemented versus planned)

This feature is a specification. Almost all of it is planned, not built.

| Area | Status |
|---|---|
| CI stages through ECR push (immutable `sha-<7hex>` tag, `--provenance=false`, duplicate-tag detection, digest format check) | Implemented in `Jenkinsfile` |
| `Trigger Terraform Pipeline` stage that starts the `erudition-terraform` job with `IMAGE_TAG` | Implemented (`64ddcb8`) and runtime-verified: `erudition-app-ci` #20 started `erudition-terraform` #6 for commit `649e634` with `sha-649e634`. Both succeeded and no apply ran. |
| Reliability hardening of both Jenkinsfiles (see Amendment A2) | Implemented. Executor release, single checkout, source pinning, rejection of an unknown commit, and plan-file removal are runtime-verified (`erudition-app-ci` #21, `erudition-terraform` #7 to #9). Concurrent-build queueing, abort propagation and timeout expiry are not yet tested. |
| Jenkins IAM root (`iam-policies/jenkins/dev`): four managed policies, four attachments, Roles Anywhere trust with parameterized trust anchor and certificate identity | Deployed. Live policies match the repository, and the administrator-run plan returned exit code 0. No obsolete role-lifecycle permissions are present. |
| `Jenkinsfile.terraform` plan-only job (init, validate, plan; no apply) | Implemented. Reliability changes are described in Amendment A2 below. |
| ECR `force_delete = false` in `modules/backend/ecr.tf` | Source committed (`e014d01`). State and plan not verified. |
| OCI verification runbook and blank results template | Planned. The runbook and template are prepared, but verification has not been executed and no results record exists in the repository. |
| Release_Track, guard script (`release/release_guard.py`), configuration contract, approval gate, ECS_Verifier | Planned, not started |
| `JenkinsEcsReleaseDevRole` and its policy | Planned, not started |
| Circuit breaker, `ignore_changes`, and `max_capacity` Terraform changes | Planned, not started |
| Rollback, drift, cleanup, and cost runbooks; unit and property tests | Planned, not started |

**Amendment A2 (Jenkins reliability hardening).** Requirement 1.7, Requirement 15.7, Assumption 10 and decision U9 describe the Release_Track scope. They do not cover the separately approved reliability changes below, which are implemented. Their runtime verification status is listed after the changes:
- `Jenkinsfile` uses `agent none` at the top level. One `CI` stage with `agent any` holds an executor only while CI runs. The trigger stage has no agent, so waiting for the downstream job holds no executor. `wait: true` and `propagate: true` are unchanged. Timeouts are 40 minutes overall, 20 for the `CI` stage and 15 for the trigger stage, and `disableConcurrentBuilds()` is declared.
- `Jenkinsfile.terraform` declares `disableConcurrentBuilds()` and a 15 minute timeout. It pins the workspace to the commit named by `IMAGE_TAG`, after checking that the commit is an ancestor of `origin/main`. It saves no plan file, removes any leftover `tfplan-ci` in a `post` step, uses `umask 077` and `-lock-timeout=120s`, and passes `-var="image_tag=..."` after `-var-file` so the tfvars file cannot override the tag.
- The explicit `git` checkout stages are removed. Each job relies on the single default SCM checkout.

Runtime-verified (builds of 2026-12-02): the executor is released before the downstream wait, each job performs one checkout, the downstream build planned the commit named by `IMAGE_TAG`, an unknown commit was rejected before Terraform ran, no plan file is saved, and no apply or destroy ran. Not yet tested: queueing of concurrent builds, abort propagation, timeout expiry, and the negative cases of the revision checks other than an unknown commit.

### Current State (repository assessment)

- `Jenkinsfile` (repo root) runs the CI stages: checkout, Next.js build, Prepare Image Tag (`IMAGE_TAG=sha-<7hex>`), Docker build, smoke test, AWS authentication through IAM Roles Anywhere profile `jenkins-rolesanywhere`, ECR push with duplicate-tag detection, retry, and image digest regex verification, then Prepare Terraform Image Tag and a Trigger Terraform Pipeline stage (added in commit `64ddcb8`) that starts the `erudition-terraform` job with `IMAGE_TAG` and waits for it. The trigger stage was verified by an integration run (`erudition-app-ci` #20, `erudition-terraform` #6). The image digest exists only in a shell variable and is not carried forward. The ECR registry and repository names are hardcoded in the Jenkinsfile.
- `Jenkinsfile.terraform` is a separate job with an `IMAGE_TAG` parameter. It runs init (`-lockfile=readonly`, file credential `ecs-dev-terraform-backend`), validate, and plan (file credential `ecs-dev-terraform-tfvars`; no plan file is saved after Amendment A2). It has no fmt check, no plan inspection, no approval, no apply, and no verification. Its release-related behavior is preserved by this feature, and Amendment A2 records the separate reliability changes.
- `ecs-terraform/envs/dev` composes the modules `network`, `backend`, `edge`, `observability`, and `security`. The backend is S3 with `use_lockfile`. Verified backend facts (the Dev_State): bucket `<app_name>-<environment>-tfstate-<account_id>` (resolves to `eruditiontx-app-ecs-dev-tfstate-<account_id>`), region `us-east-1`, object key `ecs-dev/terraform.tfstate`, lock object `ecs-dev/terraform.tfstate.tflock`, `encrypt = true`, bucket versioning enabled, SSE AES256. The key `dev/terraform.tfstate` does not exist and is not used. The other Terraform roots use the keys `iam-policies/ecs-roles/dev/terraform.tfstate` and `iam-policies/jenkins/dev/terraform.tfstate` in the same bucket. The bucket name and key are supplied only through the `ecs-dev-terraform-backend` backend configuration, never hardcoded in the pipeline. `backend.config` is gitignored and supplied through a Jenkins file credential. The `image_tag` variable is validated against `^sha-[0-9a-f]{7,40}$`.
- `modules/backend/ecs.tf` defines the Next.js (`app`) and FastAPI (`api`) task definitions and services. The Next.js image is `ecr_repository_url:image_tag`. No `deployment_circuit_breaker` is configured, and no `ignore_changes` protects Jenkins-managed revisions. ECS IAM roles are managed by an administrator in `iam-policies/ecs-roles/dev` and are only read through data sources.
- Only the ECR repositories and lifecycle policies are currently in remote state. `terraform.tfvars` currently sets `desired_count=0`, `min_capacity=0`, and `api_desired_count=0` (bootstrap values).
- Image format finding (root cause). Docker Engine 29.x with the containerd image store adds provenance attestations by default. The current tags (for example `sha-6dda6c5` and `sha-4864693`) are therefore OCI image indexes with two children: a `linux/amd64` image manifest and an attestation manifest with platform `unknown/unknown`. ECR reports no scan status for them (`ScanNotFoundException`). ECR tags are immutable in dev, so existing tags cannot be rewritten. The first release image must come from a new commit built with `--provenance=false` (Requirement 22).
- Historical evidence update (amendment A1, see `ci-security-gates`). The Administrator reports that the OCI experiments were completed: the default build produced an OCI image index with an attestation, `--provenance=false` produced a single OCI image manifest that ECR basic scanning scanned to `COMPLETE`, and the test images were cleaned up. This is historical and was not re-observed. The formal results record is not in the repository. A read-only check on 2026-11-30 of the retained app image `sha-f01d063` showed a single OCI image manifest whose raw SHA-256 equals the ECR digest, and a `COMPLETE` scan with empty severity counts and no findings (scan completed 2026-11-27, so not a fresh scan).
- Reconciliation of the `--provenance=false` change (amendment A1). The Administrator reports, and read-only Git history confirms, that the flag was approved, implemented, and committed (commit `98cacc0`, 2026-11-26) and tested through the pipeline. This was done before the Part_A gate of Requirements 1.8 and 22.1 was formally completed. The formal gate is NOT established: no filled-in results record, technical verdict, cleanup status, or approval-gate lines exist in the repository. The change is therefore recorded as present and tested, and Part_A is recorded as unverified. No criterion of Requirements 1.8, 22.10, 22.15, or 22.22 is marked complete by this note.
- Jenkins IAM (`iam-policies/jenkins/dev`) defines `JenkinsECRPushDevRole`, with Roles Anywhere trust pinned to the trust anchor and to the certificate issuer and subject (supplied through variables). Its permissions cover ECR push on the `-app` repository only. The EC2 networking, routing, tag-management, and plan-read policies are attached to the existing `JenkinsTerraformDevRole` (`main.tf` defines four policies and four attachments), and some of their statements allow `Delete*` actions. No ECS, ELB, or CloudWatch Logs permissions are present. Account IDs are hardcoded in several of those policy files. Verified read-only against AWS and Terraform state on 2026-11-30: all four managed policies and all four attachments are deployed, the live policy documents are identical to the repository JSON files, and an administrator-run `terraform plan` of this root returned exit code 0 (no changes), which also confirms that the parameterized Roles Anywhere trust policy matches the live `JenkinsECRPushDevRole`. No IAM role-lifecycle permissions (`iam:CreateRole`, `iam:DeleteRole`, `iam:UpdateAssumeRolePolicy`, `iam:AttachRolePolicy`, `iam:DetachRolePolicy`) are attached to or inline on `JenkinsTerraformDevRole`. Its only IAM action is `iam:GetRole` in the plan-read policy.
- ECR repositories: `ecs-terraform/modules/backend/ecr.tf` now sets `force_delete = false` on both repositories (commit `e014d01`), which satisfies the source side of Requirement 9. The value held in Terraform state and the resulting plan have not been verified here.
- `modules/cicd` is empty.

## Glossary

- **Jenkins_Pipeline**: The Jenkins pipeline defined by the repository-root `Jenkinsfile`, containing the CI_Stages and the Release_Track stages in the same run.
- **CI_Stages**: The existing stages from checkout through ECR push and digest verification.
- **Release_Track**: Track B. The ECS-native, automated application deployment stages in the Jenkins_Pipeline that run after the CI_Stages.
- **Infrastructure_Track**: Track A. The Terraform workflow for provisioning and changing infrastructure, ending in a manual `terraform apply` by the Administrator.
- **Dev_Root**: The Terraform root module at `ecs-terraform/envs/dev`.
- **Initial_Provisioning**: The one-time manual Terraform creation of the development infrastructure, including the first healthy Next.js service, performed by the Administrator.
- **Foundational_Infrastructure**: Network (VPC, subnets, route tables, NAT Gateway, Elastic IP, VPC endpoints, security groups), ALB and target groups, CloudFront and VPC Origin, ECS cluster, ECR repositories, IAM roles and policies, observability resources, and security resources.
- **Task_Definition_Family**: The ECS task definition family of the Next.js (`app`) service in the development environment.
- **Dev_Cluster**: The ECS cluster of the development environment.
- **App_Service**: The ECS service running the Next.js application (`app`) in the Dev_Cluster.
- **API_Service**: The ECS service running the FastAPI application (`api`).
- **Current_Task_Definition**: The task definition revision currently referenced by the App_Service, as read live from ECS.
- **New_Task_Definition**: The task definition revision registered by the Release_Track, derived from the Current_Task_Definition with only the Next.js container image changed.
- **Configuration_Contract**: The approved configuration of the Next.js task definition, defined in the design phase and consisting of the family name, container names, task role, execution role, network mode and launch compatibility, secret references, environment variables, port mappings, log configuration, CPU, memory, and the absence of privileged mode and added Linux capabilities.
- **Previous_Known_Good_Revision**: The task definition ARN (and its image reference) referenced by the App_Service before the Release_Track update, recorded before the update.
- **Image_Tag**: The immutable Docker image tag in the form `sha-<7 hex>` derived from the Git commit SHA.
- **Image_Digest**: The `sha256:<64 hex>` content digest of the image in ECR identified by the Image_Tag.
- **Digest_Image_Reference**: The image reference in the form `<repository_url>@<Image_Digest>`, which is the image reference deployed by the Release_Track.
- **Release_Metadata**: The non-secret record that associates a release with its Image_Tag, Git commit SHA, and Image_Digest, stored as task definition or service tags, or in the build record.
- **Verified_Image**: An image whose Image_Tag and Image_Digest were confirmed in ECR by the CI_Stages.
- **Release_Role**: The separate least-privilege IAM role used by the Release_Track, defined in `iam-policies/jenkins/dev`. The name `JenkinsEcsReleaseDevRole` is a proposal.
- **CI_Role**: The existing IAM role `JenkinsECRPushDevRole`.
- **Release_Guard**: The set of pre-registration checks of the Release_Track (Requirement 2, Requirement 4, and Requirement 5).
- **ECS_Verifier**: The Release_Track stage that verifies the App_Service after the service update.
- **Verification_Timeout**: The maximum time the ECS_Verifier waits for the App_Service to become stable and healthy.
- **Circuit_Breaker**: The ECS deployment circuit breaker with rollback enabled on the App_Service.
- **Administrator**: The Jenkins administrator identity authorized to approve a release and to run Initial_Provisioning, infrastructure applies, manual rollback, and Cleanup manually.
- **Approver_User_ID**: The Jenkins user ID of the Administrator, read from a Jenkins global configuration value (global environment variable) and used as the `input` step `submitter`.
- **Drift_Check**: The documented, Administrator-run `terraform plan` of the Dev_Root that confirms Terraform does not attempt to revert Jenkins-managed releases.
- **Manual_Rollback_Procedure**: The documented, Administrator-approved procedure that redeploys a previous known-good task definition revision, run through an approval gate and never automatically.
- **Sensitive_Value**: Any credential, secret, secret ARN, connection string, backend configuration content, or tfvars content that must not appear in logs or public artifacts.
- **Cleanup_Procedure**: The manual, administrator-run procedure that removes development resources to minimize AWS charges.
- **Cleanup_Runbook**: The documented form of the Cleanup_Procedure.
- **Scan_Findings**: The ECR basic scan result for one Image_Digest in the app repository, consisting of the scan status, the finding counts by severity, the finding names and CVE identifiers, and the scan timestamps. Findings are usable only under the freshness policy of `ci-security-gates`.
- **Scan_Acknowledgement**: REMOVED by amendment A1. No typed acknowledgement, exception, or override of a vulnerability gate exists. HIGH or CRITICAL findings, and any incomplete, invalid, stale, or unavailable scan, block the release.
- **Negative_Test**: The Administrator-run live test of Requirement 13 that attempts unauthorized actions under the Release_Role credentials against non-existent resource names and confirms that each attempt is denied.
- **Dev_State**: The Terraform remote state of the Dev_Root: S3 bucket `<app_name>-<environment>-tfstate-<account_id>`, object key `ecs-dev/terraform.tfstate`, supplied through the `ecs-dev-terraform-backend` backend configuration.
- **Image_Index**: An OCI image index (or Docker manifest list) that references one or more child manifests. Its digest is the digest of the index document, not of any child image.
- **Platform_Manifest**: A child image manifest of an Image_Index for one platform (for example `linux/amd64`). An attestation manifest has platform `unknown/unknown`.
- **Single_Manifest_Image**: An image whose tag resolves directly to one image manifest, with no Image_Index and no attestation manifest.
- **Manifest_Verification**: The Administrator-run controlled verification of Requirement 22.
- **Verification_Repository**: The existing, unused `<name_prefix>-api` ECR repository, distinct from the app repository, used as the isolated target of the Manifest_Verification. It is never created, modified, or deleted by the Manifest_Verification.
- **Part_A**: The part of the Manifest_Verification that checks the ECR manifest format and the ECR basic scan behavior of a default build and a `--provenance=false` build. It does not modify Jenkins and does not need a running ECS service.
- **Part_B**: The part of the Manifest_Verification that records the digest reported by running ECS tasks for digest-pinned images. It runs after the App_Service infrastructure is deployed and before the release Verify logic is finalized.
- **Test_Tags**: The two image tags `oci-verify-default` and `oci-verify-noprov` pushed to the Verification_Repository by the Manifest_Verification.

## Requirements

### Requirement 1: Preserve the Existing CI Pipeline

**User Story:** As a DevOps engineer, I want the working CI pipeline left intact, so that existing build, tagging, and ECR safeguards keep working after the Release_Track is added.

#### Acceptance Criteria

1. THE Jenkins_Pipeline SHALL execute the CI_Stages in the same order and with the same success and failure criteria as before this feature, except for the two approved changes of criteria 6 and 7.
2. WHEN the ECR push stage finds that the Image_Tag already exists in the ECR repository, THE Jenkins_Pipeline SHALL apply the existing duplicate-tag detection behavior.
3. WHEN the ECR push stage completes, THE Jenkins_Pipeline SHALL verify the Image_Digest against the regular expression `^sha256:[0-9a-f]{64}$` as it does today.
4. IF any CI stage fails, THEN THE Jenkins_Pipeline SHALL NOT start any Release_Track stage.
5. THE Jenkins_Pipeline SHALL derive the Image_Tag in the form `sha-<7 hex>` from the Git commit SHA.
6. THE CI_Stages SHALL build the Next.js image as a Single_Manifest_Image by passing the `--provenance=false` option to the existing `docker build` command in the Build Docker Image stage, so that the pushed Image_Tag resolves to one image manifest and not to an Image_Index with attestation manifests.
7. THE CI_Stages SHALL carry the verified Image_Digest to later stages as one added line in the ECR push stage (Requirement 3, criterion 2), and this line and the option of criterion 6 SHALL be the only changes to existing CI behavior; duplicate-tag detection, push retries, and digest verification SHALL remain unchanged.
8. THE `--provenance=false` change of criterion 6 SHALL be made in the implementation phase only after Part A of the Manifest_Verification of Requirement 22 reports PASS and the Administrator has explicitly approved the CI modification, and Part B of the Manifest_Verification SHALL NOT be a precondition of that change.
9. IF Part A of the Manifest_Verification does not pass, THEN THE Administrator SHALL stop and the design SHALL be revised before the CI modification or any further implementation.
10. IF Part B of the Manifest_Verification later fails, THEN THE design and the release verification logic SHALL be revised before the Verify stage is finalized, and the `--provenance=false` option SHALL remain in place unless the user decides otherwise.

### Requirement 2: Separate Provisioning from Releases and Require a Healthy Service

**User Story:** As a platform owner, I want infrastructure provisioning kept separate from routine releases, and releases to run only against a healthy existing service, so that a release never creates or repairs infrastructure.

#### Acceptance Criteria

1. THE Administrator SHALL perform Initial_Provisioning manually with Terraform after reviewing the complete plan of the Dev_Root.
2. THE Administrator SHALL verify the initial health of the App_Service after Initial_Provisioning and before the first release.
3. THE Infrastructure_Track SHALL apply every Terraform change manually by the Administrator after review of the complete plan.
4. THE Jenkins_Pipeline SHALL NOT run `terraform plan`, `terraform apply`, or `terraform destroy` in any Release_Track stage.
5. THE Jenkins_Pipeline SHALL NOT run `terraform apply` or `terraform destroy` in any stage.
6. THE Release_Track SHALL NOT create, modify, or destroy Foundational_Infrastructure.
7. IF the Dev_Root remote state contains records outside the expected set before Initial_Provisioning (the ECR repositories and lifecycle policies), THEN THE Administrator SHALL stop and review the state before changing, removing, importing, or recreating resources.
8. WHEN the Release_Track starts, THE Release_Guard SHALL confirm that the Dev_Cluster and the App_Service exist, that the App_Service `desiredCount` is at least 1, that `runningCount` equals `desiredCount`, and that the primary deployment has `rolloutState` equal to `COMPLETED`.
9. IF the precondition of criterion 8 is not met, THEN THE Release_Track SHALL fail before any ECS write call and SHALL report which condition failed and that Initial_Provisioning or Administrator recovery is required.
10. THE feature SHALL preserve the existing ECR repositories and the existing Terraform remote state without recreation or state migration.

### Requirement 3: Carry the Verified Image Identity into the Release Track

**User Story:** As a DevOps engineer, I want the exact verified image tag and digest carried into the release within the same run, so that only the image CI verified is deployed.

#### Acceptance Criteria

1. THE Jenkins_Pipeline SHALL run the CI_Stages and the Release_Track in the same Jenkins pipeline run defined by the repository-root `Jenkinsfile`.
2. WHEN the CI_Stages verify the Image_Digest, THE Jenkins_Pipeline SHALL record the Image_Tag and the Image_Digest in pipeline environment variables or a stash so that later stages can read them.
3. THE Jenkins_Pipeline SHALL NOT rely on a shell-local variable to carry the Image_Digest between stages.
4. IF the recorded Image_Tag does not match `^sha-[0-9a-f]{7,40}$`, THEN THE Release_Track SHALL fail before registering a task definition.
5. WHEN the Release_Track starts, THE Release_Track SHALL query ECR for the digest that the Image_Tag resolves to and SHALL compare it with the recorded Image_Digest.
6. IF the ECR digest of the Image_Tag differs from the recorded Image_Digest or the Image_Tag is not found in ECR, THEN THE Release_Track SHALL fail before registering a task definition.
7. THE Jenkins_Pipeline SHALL obtain the ECR registry, repository name, Dev_Cluster name, App_Service name, and Task_Definition_Family name from Terraform outputs, environment configuration, or Jenkins parameters instead of values hardcoded in the Jenkinsfile.

### Requirement 4: Release Scope Guard

**User Story:** As a platform owner, I want the release limited to one task definition family and one service, so that a release cannot change anything else.

#### Acceptance Criteria

1. THE Release_Track SHALL register task definition revisions only in the Task_Definition_Family.
2. THE Release_Track SHALL update only the App_Service in the Dev_Cluster.
3. WHEN the Release_Track starts, THE Release_Guard SHALL confirm that the configured cluster, service, and task definition family names equal the expected development Next.js names derived from the environment configuration.
4. IF the configured cluster, service, or task definition family name differs from the expected development Next.js name, THEN THE Release_Guard SHALL fail the build before any ECS write call.
5. THE Release_Track SHALL NOT modify the desired count, autoscaling, networking configuration, IAM, the ALB, the API_Service, or Terraform state.
6. THE Release_Track SHALL NOT delete or deregister any task definition revision.
7. THE Release_Track SHALL NOT build or deploy an image for the API_Service.
8. THE Release_Track SHALL deploy only the Verified_Image.

### Requirement 5: Configuration Contract and Task Definition Registration

**User Story:** As a security owner, I want each release to use the live task definition as a baseline only when it matches the approved configuration, and to change only the container image, so that a release cannot alter roles, resources, secrets, or configuration.

#### Acceptance Criteria

1. WHEN the Release_Guard passes the checks of Requirement 2 and Requirement 4, THE Release_Track SHALL read the Current_Task_Definition from the live App_Service in ECS and SHALL use it as the baseline of the New_Task_Definition.
2. BEFORE registering the New_Task_Definition, THE Release_Guard SHALL validate the Current_Task_Definition against the Configuration_Contract.
3. IF the Current_Task_Definition violates the Configuration_Contract, THEN THE Release_Guard SHALL fail the build without registering a revision and SHALL list each violated field name without printing environment variable values or secret references.
4. THE Release_Guard SHALL validate the task definition family, the container names, the task role, the execution role, the network mode and launch compatibility, the secret references, the environment variables, the port mappings, the log configuration, the CPU, and the memory.
5. IF the Current_Task_Definition enables privileged mode or adds Linux capabilities, THEN THE Release_Guard SHALL fail the build without registering a revision.
6. THE Release_Track SHALL build the New_Task_Definition by replacing only the image of the Next.js container with the Digest_Image_Reference.
7. BEFORE registering the New_Task_Definition, THE Release_Guard SHALL compare the Current_Task_Definition with the New_Task_Definition field by field.
8. IF the comparison finds any difference other than the Next.js container image, THEN THE Release_Guard SHALL fail the build without registering a revision and SHALL list each differing field name.
9. WHEN the Release_Track starts, THE Release_Track SHALL record the Previous_Known_Good_Revision ARN and its image reference in the build log and in an archived non-secret build artifact before any ECS write call.
10. IF registration of the New_Task_Definition fails, THEN THE Release_Track SHALL fail the build without updating the App_Service.

### Requirement 6: Digest-Pinned Image Reference and Service Update

**User Story:** As a DevOps engineer, I want the deployed image pinned by digest and the service update to change only the task definition reference, so that the running image is exactly the verified one and scaling, networking, and load balancer settings stay as provisioned.

#### Acceptance Criteria

1. THE Release_Track SHALL deploy the Digest_Image_Reference as the Next.js container image.
2. THE Release_Track SHALL retain the Image_Tag, the Git commit SHA, and the Image_Digest as Release_Metadata.
3. WHEN the New_Task_Definition is registered, THE Release_Track SHALL update the App_Service with the explicit New_Task_Definition ARN.
4. THE Release_Track SHALL NOT pass a desired count, network configuration, load balancer configuration, or deployment configuration in the service update call.
5. THE Release_Track SHALL NOT change the desired count, the autoscaling minimum or maximum, or any scaling policy of the App_Service.
6. IF the service update call fails, THEN THE Release_Track SHALL fail the build and SHALL NOT report success.
7. THE Release_Track SHALL NOT use `latest` or any mutable tag as the deployed image reference.

### Requirement 7: Terraform Ownership Boundary and Drift Prevention

**User Story:** As a platform owner, I want Terraform and Jenkins to own distinct attributes of the Next.js service, so that a Terraform plan after a release does not revert or replace the released revision, and intentional infrastructure changes are not hidden.

#### Acceptance Criteria

1. THE Terraform configuration of the App_Service and its task definition SHALL use `lifecycle.ignore_changes` for the task definition `container_definitions` of the Next.js task definition, and for the App_Service `task_definition` and `desired_count`.
2. WHEN the Release_Track has completed a release, THE Drift_Check SHALL NOT propose to revert the task definition reference, the container image, or the desired count of the App_Service.
3. WHEN the Release_Track has completed a release, THE Drift_Check SHALL NOT propose to replace the App_Service or the Next.js task definition.
4. THE feature SHALL deliver a documented procedure for intentional changes to the Next.js container configuration (including environment variables, secrets, ports, log configuration, CPU, and memory), so that `ignore_changes` does not hide an intentional infrastructure change.
5. THE documented procedure of criterion 4 SHALL state how the Administrator applies the change through the Infrastructure_Track and how the Administrator confirms the live Current_Task_Definition conforms to the Configuration_Contract afterwards.
6. WHEN the Administrator changes the Next.js task definition through the Infrastructure_Track, THE Release_Track SHALL derive the next New_Task_Definition from the live Current_Task_Definition of the App_Service.
7. THE feature SHALL deliver a documented Drift_Check procedure that the Administrator runs after a release, using the Dev_State (bucket and key as stated in the Current State section, key `ecs-dev/terraform.tfstate`).
8. THE Release_Role and the Jenkins_Pipeline SHALL NOT have access to Terraform state or the Terraform backend in the Release_Track.
9. THE Terraform module change that implements the ownership boundary SHALL be made in the implementation phase and SHALL NOT be made during the requirements and design phases.
10. THE Terraform configuration SHALL apply `lifecycle.ignore_changes` to exactly three attributes: the Next.js task definition `container_definitions`, the App_Service `task_definition`, and the App_Service `desired_count`, and to no other attribute or resource.
11. THE feature documentation SHALL state, for each of the three ignored attributes, what the attribute hides from `terraform plan` and how a hidden change is still detected.
12. THE feature documentation SHALL state that the Release_Guard Configuration_Contract validation detects, at release time, any non-image change to the live App_Service and the live Current_Task_Definition, and that the Drift_Check detects Terraform-owned attributes that diverge from the configuration.
13. WHEN the Administrator completes an intentional infrastructure change in the Dev_Root, THE Administrator SHALL run the Drift_Check after that change.
14. THE feature documentation SHALL define a recurring Drift_Check cadence for the Dev_Root and SHALL document the expected Drift_Check output (no change proposed for `aws_ecs_task_definition.app` or `aws_ecs_service.app`) and the stop condition when a replacement is proposed.

### Requirement 8: Development Environment Capacity

**User Story:** As a platform owner, I want exactly one Next.js task running in development, so that the application is reachable at the lowest practical cost.

#### Acceptance Criteria

1. THE Dev_Root configuration SHALL set the Next.js `desired_count` to 1 and `min_capacity` to 1, applied by the Administrator during Initial_Provisioning.
2. THE Dev_Root configuration SHALL keep `api_desired_count` at 0.
3. THE Release_Track SHALL NOT alter the desired count, the autoscaling minimum or maximum, or any scaling setting.
4. THE Release_Role SHALL NOT permit changes to autoscaling targets or policies.
5. WHEN the Administrator changes the Next.js desired count through Terraform, THE Administrator SHALL apply the change through the documented procedure of Requirement 7, criterion 4, because `desired_count` is ignored by Terraform after creation.
6. THE Dev_Root configuration SHALL set the Next.js `max_capacity` to 1, so that Application Auto Scaling cannot scale the App_Service above one task.
7. THE `max_capacity` of 1 SHALL NOT prevent ECS from temporarily running two Next.js tasks during a rolling deployment, because the ECS deployment configuration of the App_Service (default `maximumPercent` 200 and `minimumHealthyPercent` 100) governs the rollout independently of Application Auto Scaling.

### Requirement 9: ECR Repository Protection

**User Story:** As a platform owner, I want ECR repositories and their images protected from accidental deletion, so that no routine or mistaken action destroys stored images.

#### Acceptance Criteria

1. THE Terraform configuration SHALL set `force_delete` to `false` on the ECR repositories.
2. THE Release_Role SHALL NOT permit `ecr:DeleteRepository`, `ecr:BatchDeleteImage`, or `ecr:PutLifecyclePolicy`.
3. WHEN the Administrator needs to remove an ECR repository or its images, THE Cleanup_Procedure SHALL define a deliberate, administrator-only step that lifts the protection first.
4. THE Jenkins_Pipeline SHALL NOT lift ECR protection.
5. THE Terraform change that sets `force_delete` to `false` SHALL be made in the implementation phase.

### Requirement 10: Manual Approval Gate for Releases

**User Story:** As a platform owner, I want the Jenkins administrator to approve each release before anything is registered or changed, so that deployments are intentional.

#### Acceptance Criteria

1. THE Jenkins_Pipeline SHALL read the Approver_User_ID from a Jenkins global configuration value (global environment variable).
2. IF the Approver_User_ID is missing or empty, THEN THE Release_Track SHALL abort the build before registering a task definition or updating the App_Service.
3. WHEN the Release_Guard passes and the Digest_Image_Reference differs from the image of the Current_Task_Definition, THE Release_Track SHALL pause at a Jenkins `input` step before registering the New_Task_Definition and before updating the App_Service.
4. THE Release_Track SHALL accept approval only from the user whose ID equals the Approver_User_ID.
5. WHILE the approval step is waiting, THE Release_Track SHALL display the Git commit SHA, Image_Tag, Image_Digest, the Previous_Known_Good_Revision, and the field comparison result computed without registering a revision.
6. IF no approval is given within 60 minutes, THEN THE Release_Track SHALL abort the build without registering a task definition and without updating the App_Service.
7. IF the Administrator rejects the approval, THEN THE Release_Track SHALL abort the build without registering a task definition and without updating the App_Service.
8. WHEN approval is given, THE Release_Track SHALL log the approving user and the approval time.
9. THE Jenkins_Pipeline SHALL run the Release_Track only for builds of the `main` branch.
10. THE Jenkins_Pipeline SHALL serialize Release_Track runs for the App_Service, using a Jenkins lock or disabled concurrent builds.
11. IF the image of the Current_Task_Definition equals the Digest_Image_Reference of the Verified_Image, THEN THE Release_Track SHALL skip registration and the service update and SHALL proceed to the ECS_Verifier.
12. THE feature documentation SHALL list the race windows that remain after `disableConcurrentBuilds()` and the post-approval baseline recheck, and the compensating control for each: the seconds between the recheck and `update-service` (ECS offers no conditional update), a concurrent Administrator manual rollback, a Terraform apply, Application Auto Scaling, another Jenkins job or a separate Jenkins controller or executor not covered by `disableConcurrentBuilds()`, and an ECR scan that completes after the approval.

### Requirement 11: ECS Verification

**User Story:** As a DevOps engineer, I want the pipeline to confirm the deployed service is stable and running the verified image, so that a build succeeds only when the new image is serving.

#### Acceptance Criteria

1. WHEN the service update completes, THE ECS_Verifier SHALL wait for the App_Service to become stable, bounded by the Verification_Timeout.
2. THE ECS_Verifier SHALL confirm that the primary deployment has `rolloutState` equal to `COMPLETED` and that `runningCount` equals `desiredCount`.
3. THE ECS_Verifier SHALL confirm that the Circuit_Breaker did not trigger and that the App_Service references the New_Task_Definition ARN and not a rolled-back revision.
4. THE ECS_Verifier SHALL confirm that the image digest of every running App_Service task equals the CI-verified Image_Digest.
5. THE ECS_Verifier SHALL confirm that every registered target of the App_Service ALB target group is `healthy`, bounded by the Verification_Timeout.
6. IF any check fails or the Verification_Timeout elapses, THEN THE ECS_Verifier SHALL fail the build.
7. IF `desiredCount` of the App_Service is 0, THEN THE ECS_Verifier SHALL fail the build because Phase 1 requires `desired_count` of at least 1.
8. THE Verification_Timeout SHALL be a configurable pipeline parameter with a default of 10 minutes.
9. WHERE the optional CloudFront HTTP check is enabled, THE ECS_Verifier SHALL require an HTTP status code in the 200-399 range from the CloudFront entry point.
10. THE Jenkins_Pipeline SHALL NOT require the CloudFront HTTP check for a successful build in Phase 1.

### Requirement 12: Failure Diagnostics and Rollback

**User Story:** As a DevOps engineer, I want clear diagnostics and a controlled recovery path for failed releases, so that I can recover without Jenkins making unreviewed changes or exposing secrets.

#### Acceptance Criteria

1. WHEN the Circuit_Breaker with rollback is enabled on the App_Service, THE App_Service SHALL attempt an automatic rollback to the last steady deployment when a new deployment fails.
2. THE Terraform change that enables the Circuit_Breaker with rollback in `modules/backend/ecs.tf` SHALL be made in the implementation phase and SHALL NOT be made during the requirements and design phases.
3. THE Jenkins_Pipeline SHALL NOT automatically update the App_Service to the Previous_Known_Good_Revision or to any other revision after a failure.
4. IF the ECS_Verifier fails, THEN THE Release_Track SHALL print the most recent ECS service events for the App_Service.
5. IF the ECS_Verifier fails, THEN THE Release_Track SHALL print the stopped-task reasons and the ALB target health reason codes.
6. IF the ECS_Verifier fails, THEN THE Release_Track SHALL print the CloudWatch log group and stream names for the App_Service tasks as pointers, without printing log content that may contain Sensitive_Values.
7. IF the ECS_Verifier fails, THEN THE Release_Track SHALL print the Previous_Known_Good_Revision ARN and SHALL keep it in the archived non-secret build artifact.
8. THE feature SHALL deliver a documented Manual_Rollback_Procedure that redeploys a previous known-good task definition revision only after Administrator approval through an approval gate.
9. THE Manual_Rollback_Procedure SHALL apply the Release_Guard checks of Requirement 2 and Requirement 4, a Configuration_Contract validation of the target revision, and the ECS_Verifier checks of Requirement 11.
10. THE mechanism of the Manual_Rollback_Procedure (an approval-gated pipeline parameter or an Administrator CLI procedure) SHALL be selected in the design phase.
11. WHEN a build finishes, THE Jenkins_Pipeline SHALL log the Git commit SHA, Image_Tag, Image_Digest, New_Task_Definition ARN, Previous_Known_Good_Revision ARN, build number, and final result.
12. THE Jenkins_Pipeline SHALL NOT use failure-suppression constructs such as `|| true` on required commands.
13. THE Jenkins_Pipeline SHALL log the exit status of each required AWS CLI command without printing Sensitive_Values.

### Requirement 13: Least-Privilege Release Role

**User Story:** As a security owner, I want the Release_Track to use a narrowly scoped role whose limitations are documented, so that a compromised build has limited reach and the residual risk is understood.

#### Acceptance Criteria

1. THE CI_Role SHALL remain unchanged by this feature.
2. THE Release_Role SHALL be defined in `iam-policies/jenkins/dev` and SHALL be a role distinct from the CI_Role.
3. THE Release_Role policy changes SHALL be applied by the Administrator outside the Jenkins pipeline.
4. THE Release_Role SHALL authenticate through IAM Roles Anywhere with short-lived credentials, a trust policy pinned to the trust anchor, and a certificate identity distinct from the CI_Role certificate identity.
5. THE Release_Role SHALL permit `ecs:RegisterTaskDefinition` on resource `*`, because AWS does not support resource scoping for that action.
6. THE Release_Role SHALL limit `iam:PassRole` to the Next.js ECS execution role and task role with the condition `iam:PassedToService` equal to `ecs-tasks.amazonaws.com`, as the compensating control for criterion 5.
7. THE Release_Role SHALL permit `ecs:DescribeTaskDefinition`, `ecs:DescribeServices`, `ecs:DescribeTasks`, `ecs:ListTasks`, and `ecs:UpdateService` scoped to the Dev_Cluster and the App_Service ARNs, except for actions that AWS does not support scoping.
8. THE Release_Role SHALL NOT permit any action on the API_Service or on any ECS service other than the App_Service.
9. THE Release_Role SHALL NOT permit cluster modification, `application-autoscaling` mutation, `ecs:DeregisterTaskDefinition`, `ecs:DeleteTaskDefinitions`, or IAM write actions.
10. THE Release_Role SHALL permit `ecr:DescribeImages` only on the app repository, and SHALL NOT grant `ecr:BatchGetImage` or `ecr:GetAuthorizationToken`, because `ecr describe-images` returns the image digest and the Release_Track performs no image pull or push. The action-to-call mapping of the Release_Track, verified against the AWS Service Authorization Reference, is: `ecs:DescribeServices` (service ARN), `ecs:DescribeTaskDefinition` (resource `*`, not scopable), `ecs:RegisterTaskDefinition` (resource `*`, not scopable), `ecs:TagResource` (task definition ARNs, for tags on registration), `ecs:UpdateService` (App_Service ARN), `ecs:ListTasks` (resource type not task-scoped, restricted with the `ecs:cluster` condition), `ecs:DescribeTasks` (tasks of the Dev_Cluster, restricted with the `ecs:cluster` condition), `ecr:DescribeImages` and `ecr:DescribeImageScanFindings` (app repository ARN), `elasticloadbalancing:DescribeTargetHealth` (resource `*`, not scopable), `logs:DescribeLogStreams` (App_Service log group ARN), and `iam:PassRole` (criterion 6). `sts get-caller-identity` requires no IAM permission.
11. THE Release_Role SHALL permit `elasticloadbalancing:DescribeTargetHealth` and the related describe actions on resource `*`, because AWS does not support resource scoping for describe actions, with read-only access.
12. THE Release_Role SHALL permit only `logs:DescribeLogStreams` scoped to the App_Service log group, for diagnostics only, and SHALL NOT permit `logs:GetLogEvents`, `logs:FilterLogEvents`, or `logs:StartQuery`.
13. THE Release_Role SHALL NOT permit Terraform state, backend, or state bucket access.
14. THE Release_Role SHALL NOT grant `AdministratorAccess`.
15. THE IAM policy definitions SHALL obtain the AWS account ID from data sources or variables instead of hardcoded values.
16. THE feature SHALL document that `ecs:UpdateService` scoped to the App_Service permits pointing the App_Service at any task definition revision that exists in the account, and that the Release_Guard, the approval gate, and the Configuration_Contract validation are the compensating controls.
17. THE feature SHALL document that `ecs:RegisterTaskDefinition` on resource `*` permits registering a revision in any family, and that the Release_Guard family check and the `iam:PassRole` restriction limit the usable result.
18. THE implementation phase SHALL verify, by IAM policy simulation, that the Release_Role cannot modify unrelated ECS services, the API_Service, autoscaling, IAM, or infrastructure.
19. THE Release_Role SHALL permit `ecr:DescribeImageScanFindings` on the app repository only, as a read-only action required by Requirement 18.
20. IN ADDITION to the policy simulation of criterion 18, THE Administrator SHALL run a Negative_Test under the Release_Role credentials that attempts each of the following unauthorized actions and confirms an `AccessDenied` result: `ecs update-service` on the API_Service name, `ecs update-service` on a fictitious service name, `ecr delete-repository` on a fictitious repository name, and `application-autoscaling register-scalable-target` on a fictitious resource identifier.
21. THE Negative_Test SHALL use only non-existent or harmless resource names, so that the test cannot change a real resource even if the Release_Role policy is incorrect.
22. IF any Negative_Test action is not denied, THEN THE Administrator SHALL record the result as a defect and SHALL correct the Release_Role policy before the Release_Track is used.

### Requirement 14: Secret and Sensitive Configuration Protection

**User Story:** As a security owner, I want credentials and sensitive configuration kept out of logs and artifacts, so that the pipeline does not leak secrets.

#### Acceptance Criteria

1. THE Jenkins_Pipeline SHALL supply any backend configuration and sensitive tfvars only through Jenkins file credentials.
2. THE Jenkins_Pipeline SHALL NOT print Sensitive_Values, including secret ARNs, the MongoDB connection URI, and AWS credentials, in build logs.
3. THE Jenkins_Pipeline SHALL NOT enable shell command tracing (`set -x`) in stages that handle Sensitive_Values.
4. WHEN the Release_Track logs or archives a task definition comparison, THE Release_Track SHALL omit environment variable values and secret references.
5. WHEN a build completes or fails, THE Jenkins_Pipeline SHALL delete temporary credential files and task definition working files from the workspace.
6. THE repository SHALL NOT contain committed `terraform.tfstate`, `.terraform/`, saved plan files, or secret values.

### Requirement 15: Infrastructure Track Controls

**User Story:** As a platform owner, I want infrastructure changes reviewed and applied manually, so that routine releases and infrastructure changes remain distinct.

#### Acceptance Criteria

1. THE Infrastructure_Track SHALL run `terraform fmt -check -recursive`, `terraform init` with `-lockfile=readonly`, `terraform validate`, and `terraform plan` with `-input=false` before any infrastructure apply.
2. IF fmt, init, validate, or plan fails in the Infrastructure_Track, THEN THE Infrastructure_Track SHALL stop and SHALL NOT proceed to approval or apply.
3. THE Infrastructure_Track SHALL inspect the saved plan in JSON form for delete and replace actions and SHALL fail the check with a list of each affected resource address when a Protected_Resource (any ECR repository, VPC, NAT Gateway, ALB, CloudFront distribution, ECS cluster, or IAM resource) is deleted or replaced.
4. THE Infrastructure_Track SHALL require approval by the Administrator before any `terraform apply`.
5. THE Infrastructure_Track SHALL apply only the reviewed saved plan file, and the Administrator SHALL run that apply manually.
6. THE Infrastructure_Track plan review SHALL be performed by the preserved `Jenkinsfile.terraform` job or by a manual Administrator run, without redesign of `Jenkinsfile.terraform` by this feature.
7. THE feature SHALL preserve `Jenkinsfile.terraform` unchanged until the Release_Track has been verified, and retirement of `Jenkinsfile.terraform` SHALL be a separately approved later action.
8. THE Infrastructure_Track SHALL use the configured remote backend for the Dev_State (key `ecs-dev/terraform.tfstate`, configured through `ecs-dev-terraform-backend`) and SHALL NOT archive the raw saved plan binary or plan JSON.

### Requirement 16: Development Environment Cleanup Procedure

**User Story:** As a platform owner, I want a defined way to remove the development environment, so that I can stop recurring AWS charges when the environment is not in use.

#### Acceptance Criteria

1. THE Cleanup_Procedure SHALL be performed manually by the Administrator and SHALL NOT be executed by Jenkins.
2. THE feature SHALL deliver a Cleanup_Runbook documenting the Cleanup_Procedure, and the Cleanup_Runbook SHALL NOT be written during the requirements or design phases.
3. THE Cleanup_Procedure SHALL define an ordered sequence of steps.
4. THE Cleanup_Procedure SHALL require review of a destroy plan before any destroy is executed.
5. THE Cleanup_Procedure SHALL identify the recurring-cost resources: NAT Gateway and its Elastic IP, ALB, Fargate tasks, CloudFront distribution, CloudWatch Logs retention, and the optional observability and security resources.
6. THE Cleanup_Procedure SHALL offer scaling the App_Service to zero as a lighter cost-saving step that retains the infrastructure, and SHALL state that the next release requires the Administrator to restore `desiredCount` to at least 1 first (Requirement 2).
7. THE Cleanup_Procedure SHALL define the handling of the ECR repositories, including the deliberate administrator step that lifts ECR protection before deletion.
8. THE Cleanup_Procedure SHALL define the handling of the remote state and bootstrap resources.
9. THE Cleanup_Procedure SHALL include a verification step confirming that no billable development resources remain.

### Requirement 17: Safety and Change Control

**User Story:** As a platform owner, I want no infrastructure or repository changes before the specification is approved, so that implementation follows the reviewed design.

#### Acceptance Criteria

1. THE feature SHALL NOT make AWS changes during the requirements and design phases.
2. THE feature SHALL NOT modify the existing Jenkinsfile, Terraform modules, or IAM policies until the requirements and the design are approved and implementation tasks are explicitly started.
3. THE feature SHALL NOT commit or push changes without an explicit request.
4. THE feature SHALL run Terraform operations only in `ecs-terraform/envs/dev`.
5. THE feature SHALL NOT create `envs/staging`, `envs/prod`, or any staging or production pipeline stage.
6. THE feature SHALL NOT use AWS CodePipeline, GitHub Actions, or any CI/CD platform other than Jenkins.
7. THE feature SHALL NOT use legacy Terraform files outside `ecs-terraform/modules` and `ecs-terraform/envs/dev`.

### Requirement 18: Image Vulnerability Scanning (amended A1: fail closed, no exceptions)

**User Story:** As a security owner, I want the scan results of the exact image being released enforced as a hard gate, so that an image with a HIGH or CRITICAL vulnerability, or with unknown scan status, is never deployed.

**Amendment A1.** This requirement previously allowed a typed Scan_Acknowledgement for CRITICAL findings and for incomplete scans, and allowed HIGH findings to continue. That mechanism is removed. The detailed gate rules (validation, deadline, freshness, pagination) are defined in `.kiro/specs/ci-security-gates` and apply here.

#### Acceptance Criteria

1. THE vulnerability scanning approach SHALL be ECR basic scanning on push, as already enabled by `scan_on_push = true` on both ECR repositories, at no additional cost, together with the npm audit gate of `ci-security-gates`.
2. THE feature documentation SHALL record these limitations of basic scanning: it covers operating-system package vulnerabilities and not necessarily application dependencies such as npm packages, findings appear asynchronously after the push, and findings are a point-in-time result that cannot be refreshed without `ecr:StartImageScan`, which is not granted.
3. THE Release_Track SHALL read the Scan_Findings for the Image_Digest being released by digest and not by tag.
4. THE Release_Track SHALL proceed only when the scan status is `COMPLETE`, the response is valid and consistent, the findings satisfy the freshness policy of `ci-security-gates`, and the HIGH count and the CRITICAL count are both zero.
5. IF the scan status is not `COMPLETE`, including `FAILED`, `UNSUPPORTED_IMAGE`, no scan existing (`ScanNotFoundException`), an elapsed timeout, a malformed, truncated, or inconsistent response, an access denial, or any other error, THEN THE Release_Track SHALL abort the build without registering a task definition and without updating the App_Service.
6. THE scan wait SHALL be at most 5 minutes, enforced by an elapsed-time deadline that includes AWS CLI request timeouts, and SHALL NOT be configurable by a pipeline parameter.
7. THE Release_Track SHALL NOT provide any acknowledgement, exception, override, skip option, or lowered threshold for the scan gate, and SHALL NOT read any stored exception.
8. THE Release_Track SHALL display the scan status, the CRITICAL count, the HIGH count, and the CVE identifiers of CRITICAL and HIGH findings, without displaying secrets or account IDs.
9. WHILE `RELEASE_DRY_RUN` is true, THE Release_Track SHALL read and display the Scan_Findings and the gate outcome without performing any write call.
10. THE feature documentation SHALL define a findings handling procedure covering triage and a fix by rebuilding the image from a new commit with an updated base image or dependencies. There is no exception procedure.
11. THE feature SHALL NOT introduce Amazon Inspector enhanced scanning, Amazon GuardDuty, Trivy, Grype, or any other paid or third-party scanner without explicit approval from the user.

### Requirement 19: Tested Failure Handling

**User Story:** As a platform owner, I want the failure paths exercised in dev before Phase 1 is declared complete, so that recovery is known to work before it is needed.

#### Acceptance Criteria

1. BEFORE Phase 1 is declared complete, THE Administrator SHALL exercise in the dev environment the ECS container and ALB target health checks by releasing a deliberately failing but safe image or task configuration scenario, and SHALL record the result.
2. BEFORE Phase 1 is declared complete, THE Administrator SHALL confirm in that scenario that the Circuit_Breaker performs the automatic rollback and that the ECS_Verifier returns `ROLLED_BACK` and fails the build, and SHALL record the result.
3. BEFORE Phase 1 is declared complete, THE Administrator SHALL confirm that a successful release returns `DEPLOYED` and that the ECS_Verifier does not report `ROLLED_BACK` for it, and SHALL record the result.
4. BEFORE Phase 1 is declared complete, THE Administrator SHALL execute a manual rollback drill with the Manual_Rollback_Procedure (Administrator CLI runbook), confirm the ECS_Verifier checks pass for the target revision, and record the result.
5. THE failure scenario of criterion 1 SHALL use only the dev App_Service and SHALL NOT change Foundational_Infrastructure.

### Requirement 20: End-to-End Tests

**User Story:** As a platform owner, I want the release flow tested end to end in dev, so that each control is shown to work before the pipeline is relied on.

#### Acceptance Criteria

1. THE feature SHALL have Administrator-run end-to-end tests in the dev environment, and the Administrator SHALL record the result of each before Phase 1 is declared complete.
2. THE end-to-end tests SHALL cover a successful release that ends with the ECS_Verifier returning `DEPLOYED`.
3. THE end-to-end tests SHALL cover a rejected approval, which SHALL end the build with no task definition registered and no service update.
4. THE end-to-end tests SHALL cover an approval timeout, which SHALL end the build with no task definition registered and no service update.
5. THE end-to-end tests SHALL cover a user other than the Approver_User_ID attempting to approve, which SHALL NOT be accepted.
6. THE end-to-end tests SHALL cover a build whose Image_Tag already exists in ECR with the identical Image_Digest, and SHALL confirm that the existing duplicate-tag path is preserved and that the release continues or takes the SKIP path correctly.
7. THE end-to-end tests SHALL cover a release attempt whose Image_Tag resolves in ECR to a digest different from the CI-verified Image_Digest, which SHALL be rejected before any task definition is registered.
8. THE end-to-end tests SHALL cover an attempt to push an existing Image_Tag with different content, which SHALL fail at ECR because the repository tags are immutable.
9. THE end-to-end tests SHALL cover a same-image release, which SHALL take the SKIP path of Requirement 10, criterion 11.
10. THE end-to-end tests SHALL cover a deployment failure that triggers the Circuit_Breaker rollback.
11. THE end-to-end tests SHALL cover a change to the App_Service or Current_Task_Definition during the pending approval, which SHALL abort the build without any write call.
12. THE end-to-end tests SHALL cover a dry run (`RELEASE_DRY_RUN` true), which SHALL perform no ECS write call.
13. THE end-to-end tests SHALL cover a release whose scan reports HIGH or CRITICAL findings, a scan status other than `COMPLETE`, an invalid response, or stale findings, which SHALL be blocked with no acknowledgement path (amendment A1).
14. THE end-to-end tests SHALL confirm that the CI_Stages behave as before this feature (Requirement 1).

### Requirement 21: Cost Control

**User Story:** As a platform owner, I want the Phase 1 dev environment to stay at its lowest practical cost, so that continuous deployment adds no avoidable recurring charge.

#### Acceptance Criteria

1. WHILE the App_Service is not scaled out by Application Auto Scaling, THE Dev_Root SHALL run exactly one Next.js task in steady state, with the API_Service at a desired count of 0.
2. THE feature SHALL NOT add a paid AWS service, and the scan, test, and verification steps SHALL use no new billable service.
3. WHEN a release is deployed, THE App_Service MAY run a second Next.js task temporarily during the rolling deployment, and THE feature documentation SHALL record this temporary additional Fargate cost.
4. THE Dev_Root configuration SHALL set the Next.js `desired_count`, `min_capacity`, and `max_capacity` each to 1, through a new Dev_Root `max_capacity` variable passed to the backend module and applied by the Administrator after a reviewed plan (decision N11, resolved).
5. THE Release_Track SHALL NOT change `desired_count`, `min_capacity`, `max_capacity`, or any scaling setting.
6. THE temporary second Next.js task during a rolling deployment (Requirement 8, criterion 7) SHALL be expected, SHALL cost a few minutes of one task, and SHALL be documented in the feature cost notes.

### Requirement 22: OCI Manifest and ECR Scan Verification

**User Story:** As a platform owner, I want the image manifest format, ECR scan behavior, and ECS running digest verified in isolation before the release guard is built on them, so that the digest the pipeline approves is the digest that runs and is scanned.

**Status note (amendment A1).** The Administrator reports that Part_A experiments were run and cleaned up (see Current State). A read-only search found only the runbook and the blank results template in `release/docs`; no filled-in results record, technical verdict, or cleanup status exists in the repository, and `release/` is untracked. Task 0.3 therefore stays open and no verdict is assumed. The Administrator may attach the original record or record the verdict, without repeating the experiments. The `ci-security-gates` feature does not depend on this requirement for its own gates.

#### Acceptance Criteria

1. THE Administrator SHALL run the Manifest_Verification as a documented, controlled procedure in two parts: Part_A before the `--provenance=false` option is added to the Jenkins Docker build stage and before the guard script digest comparison logic is implemented, and Part_B after the App_Service is running and before the release Verify logic is finalized.
2. THE Manifest_Verification SHALL use the Verification_Repository as its isolated target.
3. THE Manifest_Verification SHALL be run by the Administrator, SHALL NOT modify Jenkins, and SHALL NOT modify the Jenkinsfile, Terraform modules, or IAM policies.
4. THE Manifest_Verification SHALL distinguish, for an Image_Index image, the digest of the Image_Index from the digest of its `linux/amd64` Platform_Manifest and from the digest of its attestation manifest, and SHALL record each digest.
5. THE Manifest_Verification SHALL compare, for one image built with default provenance (Image_Index case) and one image built with `--provenance=false` (Single_Manifest_Image case), the Image_Digest reported by ECR for the tag, the Image_Digest pushed by the client, and the manifest media type.
6. THE Manifest_Verification SHALL record, for both cases, the ECR basic scan status (`COMPLETE`, `UNSUPPORTED_IMAGE`, `FAILED`, or `ScanNotFoundException`) observed within a wait of at most 5 minutes after the push.
7. THE Manifest_Verification SHALL record, for an image pinned by digest, the digest reported by running ECS tasks (`containers[].imageDigest` and the pinned image reference) for both cases, and the ECS part SHALL run only after the first Administrator-applied infrastructure deployment, using a temporary task definition or service that is separate from the App_Service and removed afterwards.
8. THE Manifest_Verification SHALL record its results without Sensitive_Values, account IDs, or secret references.
9. WHEN each part of the Manifest_Verification ends, THE Administrator SHALL record a cleanup status for that part, separate from the technical verdict of criterion 10, with exactly one of the values PENDING, DEFERRED, or COMPLETED, and Part_A and Part_B SHALL each have their own cleanup status. COMPLETED SHALL mean that the cleanup of criterion 16 was done within its exact scope (the Test_Tags and the manifests they reference, explicit identifiers only, the per-digest pre-delete check, and approval gate G4 of criterion 18), that the Verification_Repository was verified to hold no image, and, for Part_B additionally, that every test task is stopped (gate G7 recorded, or recorded as having stopped by itself) and every throwaway task definition revision is deregistered (gate G8). PENDING SHALL mean that no cleanup decision has been made, and PENDING SHALL NOT be an acceptable end state. DEFERRED is defined in criterion 21.
10. THE Part_A technical verdict SHALL be exactly one of PASS, FAIL, or INCONCLUSIVE and SHALL depend only on the following criteria, where image X is the default-provenance build and image Y is the `--provenance=false` build: Y1, the Y tag resolves to a single image manifest with no attestation child; Y2, the digest that ECR holds for the Y tag equals the digest printed by `docker push`; Y3, the ECR basic scan of Y reaches `COMPLETE` within the 5-minute wait, optionally after the single approved manual scan of Y; and O1, the X observations are recorded, or the reason they could not be recorded is recorded. THE Part_A verdict SHALL be PASS if and only if Y1, Y2, Y3, and O1 all hold. THE Part_A verdict SHALL be FAIL when the steps ran and Y1, Y2, or Y3 is not met. THE Part_A verdict SHALL be INCONCLUSIVE when a step or precondition could not complete, including an identity check STOP, a non-empty Verification_Repository or an existing Test_Tag, a build or push failure, a persistent unexpected API error, or missing X observations without a recorded reason. THE X outcome (index format, attestation child, scan result, or `start-image-scan` error) SHALL be an observation only and SHALL NOT cause FAIL. THE cleanup status SHALL NOT be a criterion of the verdict, and a COMPLETED cleanup SHALL NOT turn a FAIL or INCONCLUSIVE verdict into PASS. THE Part_B technical verdict SHALL be exactly one of PASS, FAIL, or INCONCLUSIVE and SHALL depend only on: P1, the Y task launched; P2, ECS reported a `containers[].imageDigest` for the Y task; P3, that digest equals the digest the Y image was pushed with; and O2, the X results are recorded. THE Administrator SHALL record launch failures, stopped reasons, and container reasons with account IDs masked. THE Part_B verdict SHALL be PASS if and only if P1, P2, P3, and O2 all hold, FAIL when Y launched and the reported digest differs from the pushed digest or when the Y launch failed because of the image itself, and INCONCLUSIVE when the Y launch failed for an environmental or unclear reason. THE X results of Part_B SHALL NOT change the Part_B verdict.
11. IF the Part_A technical verdict is FAIL or INCONCLUSIVE, THEN THE Administrator SHALL stop, the `--provenance=false` change of Requirement 1 criterion 6 SHALL NOT proceed, and the design SHALL be revised or the cause resolved before further implementation. IF the Part_B technical verdict is FAIL, THEN Requirement 1 criterion 10 and criterion 13 of this requirement SHALL apply, and IF the Part_B verdict is INCONCLUSIVE, THEN THE Administrator SHALL stop and decide with the user before any retry.
12. THE guard script digest comparison logic SHALL be finalized only after the ECS part of the Manifest_Verification reports.
13. IF the digest reported by a running ECS task differs from the digest pushed by the client for a Single_Manifest_Image, THEN THE design SHALL be revised before the release verification (Requirement 11, criterion 4) is implemented.
14. THE Administrator SHALL record the Image_Index result as informational only (existing tags cannot be rewritten), and the first release image SHALL be built from a new commit with `--provenance=false`.
15. WHEN Part_A has passed, THE Administrator SHALL approve the CI modification explicitly, THEN Jenkins SHALL be run on a new commit to produce a new immutable single-manifest image tag, and THE first Administrator-controlled Terraform deployment SHALL use that image.
16. THE Manifest_Verification cleanup SHALL be scoped to the exact Test_Tags and to the manifests that the Test_Tags reference (the index and its child manifests, found by listing the index and comparing digests), SHALL delete only by explicit image identifiers (`imageTag` or `imageDigest`), and SHALL NOT delete all images, delete the Verification_Repository, apply or change lifecycle policies, or bulk delete by filter. BEFORE deleting, THE runbook SHALL require confirmation that every digest to be deleted is referenced only by the Test_Tags and by no other tag.
17. THE Manifest_Verification SHALL NOT write to, push to, scan (`start-image-scan`), tag, or modify the app repository `<name_prefix>-app`, and SHALL avoid reading its images during Part_A, except for a read-only step that the procedure names explicitly.
18. THE Administrator SHALL record, in the results file and immediately before the gated action, one approval line in the format `APPROVED <action> <target> <UTC timestamp>` for each of exactly eight approval gates: G1, `push` of both Test_Tags (one line for the run); G2, `start-image-scan` of `oci-verify-noprov` (image Y); G3, `start-image-scan` of `oci-verify-default` (image X), recorded as a line separate from G2 so that each line identifies the test image; G4, `delete-artifacts` of the Test_Tags and their child manifests; G5, `register-task-definition` (one line per revision); G6, `run-task` (one line per task); G7, `stop-task` (one line per task that is still running, where a task that stopped by itself needs no gate and SHALL be recorded as such); and G8, `deregister-task-definition` (one line per revision). THE runbook SHALL show the exact command to be approved. No line SHALL mean no action, each line SHALL approve exactly one action on exactly one target, a retried action SHALL need a new line, and an optional gate that is skipped SHALL be recorded as `not used`.
19. THE Part_A order SHALL be: the runbook and the results template are prepared first as documentation only, then the Administrator executes Part_A.
20. BEFORE each of Part_A and Part_B, THE Administrator SHALL verify the identity in use without recording account IDs, ARNs, principal names, or credentials, and SHALL record only the principal type and yes/no check answers. IF the identity is a Jenkins-named principal or a Jenkins AWS profile is selected, THEN THE Administrator SHALL stop the run and the technical verdict SHALL be INCONCLUSIVE.
21. THE cleanup status DEFERRED SHALL be valid only when all of the following are recorded: the explicit approval of the deferral by the Administrator with the Administrator name and the UTC time; the reason for retention; the exact retained image tags and digests; the intended cleanup checkpoint; the name of the Administrator responsible for the cleanup; and confirmation that no unrelated image was pushed to the Verification_Repository while the cleanup is deferred. A deferral of the Part_A cleanup SHALL NOT waive the cleanup after Part_B: the Part_B cleanup (the test image cleanup and the Part_B task and revision cleanup of criterion 9) SHALL reach COMPLETED at or after Part_B, and Part_B SHALL NOT be complete until it does.
22. THE implementation of Task 1 (guard script) SHALL NOT start until both of the following hold: the Part_A technical verdict is PASS, and the Part_A cleanup status is COMPLETED or is DEFERRED with every item of criterion 21 recorded. A Part_A cleanup status of PENDING SHALL block Task 1. THE technical verdict and the cleanup status SHALL remain separate records, so that a PASS verdict with DEFERRED cleanup is valid and a COMPLETED cleanup never turns a FAIL or INCONCLUSIVE verdict into PASS.

## Assumptions

1. Phase 1 covers development CD only.
2. Initial_Provisioning, initial service health verification, and every Terraform apply are manual and performed by the Administrator.
3. Routine releases are ECS-native (task definition revision registration and service update) and run under the Release_Role. The CI_Role stays unchanged.
4. The Next.js service runs one Fargate task (`desired_count=1`, `min_capacity=1`, `max_capacity=1`). The API_Service stays at 0 and is out of scope.
5. The approver is the Jenkins Administrator, identified by a user ID held in a Jenkins global configuration value.
6. CI and the Release_Track share one Jenkins pipeline run in the repository-root `Jenkinsfile`.
7. The existing ECR repositories and remote state are preserved.
8. Jenkins never runs `terraform apply` or `terraform destroy`; cleanup is manual.
9. The `-api` ECR repository and API image build remain out of scope.
10. `Jenkinsfile.terraform` is preserved unchanged.
11. Existing CI behavior changes only by the digest-export line and the `--provenance=false` build option (Requirement 1, criteria 6 to 8), the latter subject to Part_A of the Manifest_Verification and Administrator approval (Requirements 1 and 22).

## Out of Scope (Phase 2 and Later)

- Production high availability.
- Advanced deployment strategies such as blue/green and canary.
- Disaster recovery.
- Staging and production environments and pipelines.
- API_Service (FastAPI) build and deployment.
- Custom domains, Route 53, and custom ACM certificates.
- Retirement of `Jenkinsfile.terraform`.
- First-release handling for a service with no running tasks (replaced by the precondition in Requirement 2).
- Automatic Jenkins-driven rollback.
- ECR enhanced scanning (Amazon Inspector), GuardDuty, and any other paid security service (approval required).
- Adding `npm audit` or other dependency scanning to the CI_Stages (optional, separate approval).

## Resolved Architectural Decisions

- **U1 (RESOLVED):** Routine releases use ECS-native task definition registration and service update. Terraform provisions infrastructure only (Requirements 5, 6, 7).
- **U2 (RESOLVED):** ECR repositories use `force_delete=false`. Deletion happens only through a manual Cleanup_Procedure (Requirements 9, 16).
- **U3 (RESOLVED):** The Release_Role is defined in `iam-policies/jenkins/dev`, applied by the Administrator, and separate from the unchanged CI_Role (Requirement 13).
- **U4 (RESOLVED):** The Circuit_Breaker with rollback is added to `modules/backend/ecs.tf` in the implementation phase and is the only automatic rollback mechanism (Requirement 12).
- **U5 (RESOLVED):** `desired_count=1` and `min_capacity=1` are set during manual Initial_Provisioning. `api_desired_count` stays 0. Releases never change scaling settings (Requirements 6, 8).
- **U6 (RESOLVED):** Verification covers primary deployment `COMPLETED`, `runningCount` equal to `desiredCount`, Circuit_Breaker not triggered, running image digest, and ALB target health. The CloudFront HTTP check is optional (Requirement 11).
- **U7 (RESOLVED):** CI and the Release_Track stay in the same repository-root `Jenkinsfile` run (Requirement 3).
- **U8 (RESOLVED):** Approval is restricted to the Approver_User_ID, is mandatory before registration and update, and has a 60-minute timeout (Requirement 10).
- **U9 (RESOLVED):** `Jenkinsfile.terraform` is preserved unchanged (Requirement 15).
- **N1 (RESOLVED):** Terraform uses `ignore_changes` on the Next.js task definition `container_definitions` and on the App_Service `task_definition` and `desired_count`. A documented procedure covers intentional container configuration changes, and the Drift_Check verifies no revert (Requirement 7). Module edits occur in the implementation phase only.
- **N3 (RESOLVED):** The Approver_User_ID comes from a Jenkins global environment variable. The release fails closed when it is missing or empty (Requirement 10).
- **N4 (RESOLVED):** A release requires an existing, healthy App_Service with `desiredCount` of at least 1. Initial provisioning and initial health verification are Administrator responsibilities. No first-release or placeholder-image handling exists (Requirement 2).
- **N5 (RESOLVED):** The deployed image reference is `repository@sha256:digest`. The Git SHA tag is kept as Release_Metadata, and the pipeline verifies before deployment that the tag resolves to the CI digest (Requirements 3, 6).
- **N6 (RESOLVED):** The post-release drift check is a documented, Administrator-run `terraform plan` for Phase 1. The Release_Role and pipeline have no Terraform state access (Requirement 7).
- **N7 (RESOLVED):** The Previous_Known_Good_Revision ARN is recorded before any ECS write call, printed, and archived as a non-secret build artifact (Requirements 5, 12).
- **N8 (RESOLVED):** Rollback beyond the Circuit_Breaker is a documented, Administrator-approved manual procedure. Jenkins never rolls back automatically (Requirement 12).

- **N11 (RESOLVED):** The dev Next.js service uses `desired_count = 1`, `min_capacity = 1`, and `max_capacity = 1`, applied by the Administrator through a reviewed plan. The Dev_Root needs a `max_capacity` variable passed through to the backend module. `api_desired_count` stays 0. The Release_Track never changes any scaling setting (Requirements 8, 21).
- **N12 (SUPERSEDED by amendment A1):** The typed Scan_Acknowledgement, the review-by exception record, and the configurable scan wait are removed. HIGH and CRITICAL findings and any incomplete, invalid, stale, or unavailable scan block the release. The scan wait is a fixed 5-minute elapsed-time deadline (Requirement 18). `ecr:DescribeImageScanFindings` on the app repository remains the Release_Role's scan permission (Requirement 13, criteria 10 and 19).
- **N13 (RESOLVED):** The Dev_State key is `ecs-dev/terraform.tfstate` in bucket `<app_name>-<environment>-tfstate-<account_id>`. The earlier key `dev/terraform.tfstate` was incorrect and does not exist (Current State).
- **N14 (RESOLVED, subject to verification):** CI builds the Next.js image as a Single_Manifest_Image with `--provenance=false`, the second and last approved change to existing CI behavior besides the digest-export line. It proceeds only after Part_A passes and the Administrator approves the CI change. Part_B runs later, after the ECS service is running and before the Verify logic is finalized, and a Part_B failure revises the design without removing the flag unless the user decides otherwise (Requirements 1, 22). Amendment A1 status: the flag is implemented, committed (`98cacc0`), and tested, but its precondition (Part_A PASS and the cleanup status) is not independently established, so N14 remains subject to verification.
- **N15 (RESOLVED):** The Release_Role permission set follows the verified API-to-IAM-action mapping in Requirement 13, criterion 10. `ecr:BatchGetImage` and `ecr:GetAuthorizationToken` are not granted.

## Unresolved Architectural Decisions

- **N2: Locating the Current_Task_Definition.** Requirement 5 uses the live task definition referenced by the App_Service. The design phase specifies the exact lookup call and the handling when the service reference and the latest family revision differ.
- **N9: Manual rollback mechanism.** The design phase selects an approval-gated pipeline parameter or an Administrator CLI procedure (Requirement 12, criterion 10).
- **N10: Configuration_Contract definition.** The design phase defines the exact expected values and storage location of the Configuration_Contract without placing Sensitive_Values in the repository (Requirement 5).
