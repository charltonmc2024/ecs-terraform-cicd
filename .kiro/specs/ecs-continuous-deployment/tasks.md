# Implementation Plan: ECS Continuous Deployment (Phase 1, dev)

> **Amendment A3 (Terraform ownership, 2026-12-04).** The administrator decided (D-A of `.kiro/specs/independent-release-coordination`) that Terraform owns the ECS task definitions and the application image versions, and that any deployment requires a manually approved `terraform apply`. As a result Track B (the ECS-native Release_Track), Requirement 7 and its `lifecycle.ignore_changes`, the Release_Role, the guard script `release/release_guard.py` and the tasks that implement them are **withdrawn and must not be implemented**. The Terraform code has no `ignore_changes`, and none is to be added. Track A (the Infrastructure_Track) is the governing model, as in `.kiro/specs/05-cicd`. The approval gate, deployment health verification and rollback ideas stay as input for a later specification of the manual apply and its post-apply verification. Controls that belong to CI (`.kiro/specs/ci-security-gates`) are unaffected. The rest of this document is kept for history and is not an implementation plan where it conflicts with this amendment.


> Status: planned work. See the "Implementation status" table in `requirements.md` for what is implemented.

## Overview

This plan implements the approved `requirements.md` and `design.md`. It follows the design's implementation order: administrator gate, guard script and contract, Terraform edits, IAM, Jenkins configuration, Jenkinsfile stages, documentation, and final supervised checkpoints.

Guard script language: Python 3, standard library only, in `release/release_guard.py`. Tests use `pytest` and `hypothesis` (dev dependencies only, `release/requirements-dev.txt`).

Task labels:
- **[AGENT]** tasks write or edit files and run local, read-only validation.
- **[ADMIN]** tasks are administrator-run checkpoints. The agent never executes them. They are the only tasks that touch AWS, Jenkins configuration, or `terraform apply`.

## Open decisions before start

- **N11 (RESOLVED):** dev runs `desired_count = 1`, `min_capacity = 1`, `max_capacity = 1` (`api_desired_count` stays 0). Task 6.7 is a normal required task. The Release_Track never changes scaling.
- **N12 (SUPERSEDED by amendment A1):** the typed Scan_Acknowledgement, exception records, review-by dates, and the `RELEASE_SCAN_WAIT_MIN` parameter are removed. HIGH and CRITICAL findings and any incomplete, invalid, stale, or unavailable scan block the release, with a fixed 5-minute elapsed-time deadline. Scan evaluation is implemented once, in `release/ci_gates.py` of the `ci-security-gates` spec. Tasks 4.8, 4.9, 12.4, 12.11, and 14.5 are amended below.
- **Requirement 13.10 (RESOLVED):** `requirements.md` now matches the design (`ecr:DescribeImages` and `ecr:DescribeImageScanFindings` on the app repository only, no `ecr:BatchGetImage`, no `ecr:GetAuthorizationToken`). Tasks 9.2, 9.4, and 9.5 follow Requirements 13.10 and 13.12.
- **Requirement 22 gate:** Task 1 starts only when the Part A technical verdict (task 0.3, prepared by task 0.2) is PASS AND the Part A cleanup status is COMPLETED, or DEFERRED with every Requirement 22.21 item recorded (Requirement 22.22). A verdict of FAIL or INCONCLUSIVE, or a cleanup status of PENDING, blocks Task 1. PASS with a DEFERRED cleanup is valid. Part B (task 8.3) must be reviewed before the guard digest comparison (task 4.1) and the Verify stage (task 12.7) are considered done (task 12.12). If Part A is FAIL or INCONCLUSIVE, STOP and ask the user (design section 9 decision matrix).
- **Remaining open items (no plan change expected):** Jenkins job type (multibranch or single branch) for the branch gate; confirmation by IAM policy simulation that the `ecs:cluster` condition on `ecs:ListTasks`/`ecs:DescribeTasks` and the `ecs:CreateAction` condition on `ecs:TagResource` work as designed (fallbacks are in the design); the exact failing-but-safe image for scenario E9.

## Safety Rules

- No automatic `terraform apply` or `terraform destroy`, by the agent or by Jenkins. Every Terraform and IAM task is `fmt`, `validate`, and `plan` only. The Administrator reviews the plan and applies.
- No secrets in source, tfvars, contract, release records, or logs. No `set -x`, no `|| true` on required commands, no environment values or secret references in diffs or artifacts.
- Existing CI behavior is preserved. The only changes to existing CI stages are the digest-export line in `Push Docker Image to ECR` and the `--provenance=false` option in `Build Docker Image` (design, Components section 1), and the second only after the Part A technical verdict is PASS, the Part A cleanup status is COMPLETED or validly DEFERRED (Requirement 22.22), and the Administrator explicitly approves the CI modification (task 5.5). The `ci-security-gates` spec authorizes additional CI changes (npm audit gate, identity checks, scan gate, rerun handling) under its own approval checkpoints.
- The OCI verification (tasks 0.2, 0.3, and 8.3; 0.2 is documentation only) uses only the existing `<name_prefix>-api` ECR repository. It never uses the Next.js (`-app`) repository, never changes Jenkins, Terraform, or IAM. Every write action needs one of the eight approval gates G1 to G8 (table in Notes) recorded as `APPROVED <action> <target> <UTC timestamp>` before it runs. Each part records a technical verdict and, separately, a cleanup status (PENDING, DEFERRED, COMPLETED). The repository itself is never deleted. Existing ECR tags are immutable and cannot be rewritten.
- The Release_Track scan gate makes read calls only (`describe-image-scan-findings`). Release stages never lift ECR protection and never change scaling settings.
- The negative test script refuses to run unless every target name equals the fictitious constants, so it cannot touch a real resource.
- `JenkinsEcsReleaseDevRole` is separate from `JenkinsECRPushDevRole`, which stays untouched.
- Jenkins never touches Terraform state or foundational infrastructure. Release stages run no Terraform command and receive no backend or tfvars credentials.
- Work only in `ecs-terraform/envs/dev`, `ecs-terraform/modules/backend`, `iam-policies/jenkins/dev`, `release/`, the root `Jenkinsfile`, and this spec. No staging or production resources. No commit or push without an explicit request.
- Do not modify `requirements.md`, `design.md`, `.config.kiro`, or `Jenkinsfile.terraform`, except for amendment A1 (fail-closed vulnerability gates) made during the `ci-security-gates` specification work.

## Tasks

- [ ] 0. Prerequisites gate (0.1 COMPLETED and REVIEWED; 0.2 runbook preparation first, then 0.3 Part A verification)
  - [x] 0.1 [ADMIN] Read-only state assessment and plan preparation (COMPLETED, REVIEWED and accepted by the user)
    - Run by the Administrator. The agent may run the read-only checks only if read access to the remote backend is already available, and must stop and ask otherwise. Strictly read-only: no `apply`, no `destroy`, no `state rm`, `state mv`, `import`, `taint`, or `force-unlock`, and no saved plan file committed or archived.
    - Outcome recorded: exactly the 4 expected state records (ECR repositories and their lifecycle policies) and nothing else; no backend lock or stale lock; state key `ecs-dev/terraform.tfstate` confirmed; provider `aws` `6.67.0` resolved and init with `-lockfile=readonly` succeeds; prerequisites present; no colliding resources; no stale records for previously deleted application resources.
    - Checks that were made: (a) remote state records for `ecs-dev/terraform.tfstate` (`terraform state list`); (b) presence of a backend lock or lockfile for that key (`use_lockfile`); (c) the state key and backend settings used by `envs/dev` match `ecs-dev/terraform.tfstate` in bucket `<app_name>-<environment>-tfstate-<account_id>`, supplied only through the `ecs-dev-terraform-backend` backend configuration credential (no account ID or bucket name is written in this plan); (d) provider lock and version; (e) no stale records.
    - Plan preparation (kept for the Administrator): the variables and credentials needed are the `backend.config` file credential `ecs-dev-terraform-backend`, the tfvars file credential `ecs-dev-terraform-tfvars`, `TF_VAR_image_tag`, and the AWS authentication profile. The commands, plan only and no apply, are `terraform fmt -check -recursive`, `terraform init -lockfile=readonly` (with the backend config), `terraform validate`, and `terraform plan -input=false`.
    - Report only resource addresses and counts, never values, secret references, or plan files.
    - _Requirements: 2.1, 2.3, 2.5, 2.7, 2.10, 15.1, 17.1, 17.2_

  - [ ] 0.2 [AGENT] Prepare the OCI verification runbook and results template (docs only; execution order: this task runs FIRST, before 0.3)
    - Documentation only. Create `release/docs/oci-verification.md` with the exact command procedure of design section 9 for Part A (steps A1 to A8) and for Part B (task 8.3). It must contain: exact commands with placeholders only (`<api repository>`, `<registry host>`, `<name_prefix>`, `<digest>`, `<UTC timestamp>`), no account IDs, no secrets, no real ARNs; the approval-gate line `APPROVED <action> <target> <UTC timestamp>` printed beside the exact command for each of the eight gates G1 to G8 (see the gate table in Notes), the identity check A0.1 and B0, and the technical verdict and cleanup status definitions (Requirement 22.9, 22.10, 22.21); the expectations table (X default build: OCI image index with a `linux/amd64` manifest and an attestation child, tag digest equals the index digest, no scan result or scan not `COMPLETE`; Y `--provenance=false` build: one image manifest, no index, no attestation child, ECR digest equals the pushed digest, scan `COMPLETE` within 5 minutes); the Part A PASS/FAIL criteria (Requirement 22.10); the decision matrix of design section 9; and the exact-scope cleanup (only the tags `oci-verify-default` and `oci-verify-noprov` and the manifests they reference, explicit `imageTag=`/`imageDigest=` identifiers only, the per-digest pre-delete safety check with `aws ecr describe-images --image-ids imageDigest=<digest>` confirming only test tags or no tag, no bulk or filter deletion, no repository deletion, no lifecycle change).
    - Create the results template `release/docs/oci-verification-results-template.md` with empty fields for every recorded value: docker, buildx, and snapshotter versions; the `APPROVED <action> <target> <UTC timestamp>` lines for G1 to G8, the identity check answers, the technical verdict and the cleanup status as separate fields; the media types; the classified index, platform, and attestation digests; ECR digest against pushed digest per tag; scan status and severity counts per image; the Part B reported digests (`containers[].image` and `containers[].imageDigest`); the PASS or FAIL result; and the cleanup confirmation with the per-digest safety-check result. No secrets, no account IDs, no secret references.
    - This task makes no AWS calls and no Jenkins, Terraform, IAM, or application source change. It does not touch the Next.js `<name_prefix>-app` repository. Its completion is the prerequisite of task 0.3.
    - Acceptance: both files exist, contain placeholders only and no 12-digit account ID, the runbook contains the approval-gate lines G1 to G8, the expectations table, the PASS/FAIL/INCONCLUSIVE criteria, the decision matrix, and the exact-scope cleanup with the pre-delete safety check, and the template has a field for every value the runbook records.
    - _Requirements: 22.1, 22.2, 22.3, 22.8, 22.9, 22.16, 22.17, 22.18, 22.19_
    - _Design: Components section 9_

  - [ ] 0.3 [ADMIN] OCI manifest and ECR scan verification, Part A (Requirement 22; depends on 0.2)
    - Status note (amendment A1): the Administrator reports that these experiments were run and the test images cleaned up. The filled-in results record, the technical verdict, and the cleanup status are not in the repository. This task stays open until that record is attached or the Administrator records the verdict. The `ci-security-gates` feature does not repeat the experiments.
    - Run by the Administrator after task 0.2 is complete, using `release/docs/oci-verification.md`. It changes nothing in Jenkins, Terraform, IAM, or application source, and it uses only the existing `<name_prefix>-api` ECR repository (0 images, immutable tags, `scan_on_push`). It never reads, pushes to, scans, tags, or modifies the Next.js `<name_prefix>-app` repository, and it never creates, modifies, or deletes the `-api` repository itself or its lifecycle policy. Administrator credentials only. The registry host and account ID come from `aws sts get-caller-identity` at run time and are not written to any file.
    - A0.1 identity verification (Requirement 22.20): before anything else verify the identity in use and record only the principal type (IAM user or assumed role) and yes/no check answers. Do not record account IDs, ARNs, principal names, or credentials. If the identity is a Jenkins-named principal or a Jenkins AWS profile is selected, STOP: the run does not start and the technical verdict is INCONCLUSIVE. A0.2 then checks that the `-api` repository has immutable tags, `scan_on_push` true, 0 images, and neither Test_Tag; anything else is a STOP.
    - Approval gates (Requirement 22.18): before each gated action record the line `APPROVED <action> <target> <UTC timestamp>` in the results file copied from `release/docs/oci-verification-results-template.md`, after reviewing the exact command. No line means no action, one line approves one action on one target, and a retry needs a new line. The Part A gates are: G1 `push` of `oci-verify-default,oci-verify-noprov` (A4, one line for both tags); G2 `start-image-scan` of `oci-verify-noprov` (image Y, A6b); G3 `start-image-scan` of `oci-verify-default` (image X, A6b), a line separate from G2 that names the test image; G4 `delete-artifacts` of the two Test_Tags and their child digests (cleanup). G2 and G3 are optional and recorded as `not used` if skipped. G5 to G8 belong to Part B (task 8.3).
    - A1: record `docker version`, `docker buildx version`, and the image store (snapshotter) line of `docker info`. Expected: containerd image store, Engine 29.9.3, buildx 0.38.1, the same as the Jenkins host. If they differ, repeat the run on the Jenkins host under the Administrator's direction.
    - A2: from the same commit of `ecs-application` with the unchanged Dockerfile, build image X with the current CI command (`docker build -t <api repository>:oci-verify-default .`, default attestations) and image Y with `docker build --provenance=false -t <api repository>:oci-verify-noprov .`.
    - A3 and A4 (gate G1): push X and Y to the `<name_prefix>-api` repository with the tags `oci-verify-default` and `oci-verify-noprov` (not `sha-` tags). Record the pushed digest of each from the push output, and run `docker buildx imagetools inspect` for each tag.
    - A5: for each tag run `aws ecr batch-get-image` (read `mediaType`) and `aws ecr describe-images` (`imageManifestMediaType`, `artifactMediaType`, `imageDigest`). For an index, list the children (digest, `platform`, attestation annotation) and classify each digest as the ECR image index digest, the `linux/amd64` platform manifest digest, or the attestation manifest digest, and keep the index digest distinct from the platform manifest digest. Record the ECR digest against the pushed digest.
    - A6 (gates G2 and G3 only if a scan is started): poll `aws ecr describe-image-scan-findings` every 15 seconds for a maximum of 5 minutes for each tag, and for X also for each child digest. If no scan result exists after the wait, run the one optional `aws ecr start-image-scan` per image (a write call allowed only in this Administrator procedure, once per image digest per 24 hours), Y after its G2 line and X after its own G3 line, then poll again for a maximum of 5 minutes. Record the status (`COMPLETE`, `IN_PROGRESS`, `FAILED`, `UNSUPPORTED_IMAGE`, `ScanNotFoundException`, or none) and the severity counts only.
    - A7: fill in the results file (versions, snapshotter, media types, classified digests, ECR digest against pushed digest, scan status and counts, no secrets, no account IDs).
    - A8 technical verdict (Requirement 22.10), recorded as PASS, FAIL, or INCONCLUSIVE and SEPARATELY from the cleanup status. The criteria are: Y1, Y resolves to a single image manifest with no attestation child; Y2, the digest ECR holds for the Y tag equals the digest printed by `docker push`; Y3, Y's basic scan reaches `COMPLETE` within the 5-minute wait (optionally after the approved scan of Y, G2); O1, the X observations are recorded, or the reason they could not be recorded is recorded. PASS if and only if Y1, Y2, Y3, and O1 all hold. FAIL when the steps ran and Y1, Y2, or Y3 is not met. INCONCLUSIVE when a step or precondition could not complete (identity STOP, non-empty repository or existing Test_Tag, build or push failure, a persistent unexpected API error, or X observations missing without a recorded reason). The X outcomes (index format, attestation child, scan result, or a `start-image-scan` error) are observations only and never cause FAIL. Cleanup is not a verdict criterion, and a COMPLETED cleanup never turns FAIL or INCONCLUSIVE into PASS.
    - Cleanup and cleanup status (gate G4): with Administrator credentials, scoped to exactly the tags `oci-verify-default` and `oci-verify-noprov` and the manifests those tags reference (for X the index, its `linux/amd64` child, and its attestation child, found by listing the index; for Y the single manifest). Before deleting each digest run `aws ecr describe-images --image-ids imageDigest=<digest>` and confirm that its tags are only the two test tags or none; if any digest carries another tag, stop and do not delete it. Delete with `aws ecr batch-delete-image` using explicit `imageTag=` or `imageDigest=` identifiers only, after the G4 line. No broad or filter-based cleanup, no repository deletion, no lifecycle policy change. Afterwards confirm with `aws ecr describe-images` that the `-api` repository holds no test image. Lifecycle rule 2 covers only `sha-` tags. Record the cleanup status as PENDING (no decision yet, not an acceptable end state), DEFERRED, or COMPLETED. DEFERRED is valid only with all of the following recorded (Requirement 22.21): the Administrator's approval with name and UTC time; the reason for retention; the exact retained image tags and digests; the intended cleanup checkpoint; the NAMED Administrator responsible for the cleanup; and confirmation that no unrelated image was pushed to the `-api` repository while the cleanup is deferred. A deferred Part A cleanup does not waive the Part B cleanup (task 8.3).
    - **Task 1 gate (Requirement 22.22) and decision matrix:** Task 1 starts only when the technical verdict is PASS AND the cleanup status is COMPLETED or DEFERRED with all Requirement 22.21 items. PASS with DEFERRED cleanup is valid. FAIL, INCONCLUSIVE, or PENDING blocks Task 1 and task 5.5: STOP and ask the user. Outcomes per design section 9: Y single manifest with a scan that is `UNSUPPORTED_IMAGE`, `FAILED`, or never completes (FAIL) means every release would fail closed at the scan gate, so fix the image or repository settings, or decide on enhanced scanning (paid, needs explicit approval); there is no acknowledgement alternative (amendment A1); Y still an index or with an attestation child (FAIL) means the flag does not achieve a single manifest on this host and the design is revised first (fallback: the guard resolves the platform manifest digest); INCONCLUSIVE means resolve the cause and rerun.
    - Acceptance: the results file is complete; every approval line is recorded (or `not used`); the identity check answers are recorded without identifiers; the technical verdict (PASS, FAIL, or INCONCLUSIVE with Y1, Y2, Y3, O1) is recorded; the cleanup status (PENDING, DEFERRED, or COMPLETED) is recorded separately, and for DEFERRED all six Requirement 22.21 items are recorded including the named responsible Administrator; the user is told the verdict and the cleanup status.
    - _Requirements: 22.1, 22.2, 22.3, 22.4, 22.5, 22.6, 22.8, 22.9, 22.10, 22.11, 22.14, 22.16, 22.17, 22.18, 22.19, 22.20, 22.21, 22.22, 1.8_
    - _Design: Components section 9 (Manifest verification, Part A, decision matrix)_

- [ ] 1. Guard script: digest, tag, and approver functions (starts only after the task 0.3 Task 1 gate: Part A verdict PASS and cleanup COMPLETED or validly DEFERRED)
  - [ ] 1.1 [AGENT] Create the guard script skeleton and the core validators
    - Task 1 gate (Requirement 22.22). Prerequisite: the task 0.3 (Part A) technical verdict is PASS AND the Part A cleanup status is COMPLETED, or DEFERRED with all Requirement 22.21 items recorded. A verdict of FAIL or INCONCLUSIVE, or a cleanup status of PENDING, blocks this task. PASS with a DEFERRED cleanup is valid. If the gate is not met, do not start; stop and ask the user.
    - Create `release/release_guard.py` (stdlib only, JSON in and out, no AWS calls, no value logging) with a subcommand dispatcher and exit-code convention (0 accept, 1 reject with a reason naming fields only).
    - Create `release/requirements-dev.txt` with `pytest` and `hypothesis`.
    - Implement `normalize-digest` (trim whitespace, require lowercase `sha256:` prefix and exactly 64 hex characters of either case, return lowercase), `derive-tag` (`sha-` plus first 7 characters of a 40-hex commit SHA), `check-tag` (`^sha-[0-9a-f]{7,40}$`), `check-digest` (both normalized, equal, ECR result present), and `check-approver` (at least one non-whitespace character).
    - Every digest comparison in the script calls `normalize-digest`.
    - Acceptance: running each subcommand from the shell with valid and invalid input returns the documented exit code and prints no secret-like values.
    - _Requirements: 1.3, 1.5, 3.2, 3.4, 3.5, 3.6, 6.7, 10.1, 10.2, 11.4_
    - _Design: Components section 1 (canonical digest form), Components section 3 (guard script table)_

  - [ ] 1.2 [AGENT] Write unit tests for the core validators
    - Create `release/tests/test_core_validators.py`.
    - Cover: upper-case digest normalized to lowercase, wrong prefix (`SHA256:`, `sha1:`), 63 and 65 hex characters, non-hex character, whitespace-padded digest, empty values, `latest` rejected as a tag, short and 41-character tags, blank and absent approver, ECR tag absent.
    - Acceptance: `pytest release/tests/test_core_validators.py` passes.
    - _Requirements: 3.4, 3.5, 3.6, 6.7, 10.2_

  - [ ]* 1.3 [AGENT] Write property test for digest normalization
    - Create `release/tests/test_prop_digest_normalization.py` with `hypothesis`, at least 100 examples, tagged `Feature: ecs-continuous-deployment, Property 16`.
    - **Property 16: Digest normalization**
    - **Validates: Requirements 1.3, 3.2, 3.5, 3.6, 11.4** (design: Properties section, Property 16)

  - [ ]* 1.4 [AGENT] Write property test for image tag derivation
    - Create `release/tests/test_prop_tag_derivation.py`.
    - **Property 1: Image tag derivation**
    - **Validates: Requirements 1.5, 3.4**

  - [ ]* 1.5 [AGENT] Write property test for tag format validation
    - Create `release/tests/test_prop_tag_validation.py`.
    - **Property 2: Tag format validation**
    - **Validates: Requirements 3.4, 6.7**

  - [ ]* 1.6 [AGENT] Write property test for tag and digest verification
    - Create `release/tests/test_prop_tag_digest.py`.
    - **Property 3: Tag and digest verification**
    - **Validates: Requirements 3.5, 3.6**

  - [ ]* 1.7 [AGENT] Write property test for approver fail-closed
    - Create `release/tests/test_prop_approver.py`.
    - **Property 10: Approver fails closed**
    - **Validates: Requirements 10.1, 10.2**

- [ ] 2. Configuration contract and contract validation
  - [ ] 2.1 [AGENT] Create the repository configuration contract with the real dev values
    - Create `release/contract/dev-app.contract.json` with exactly the JSON and values from the design (Data Models, Configuration_Contract): `eruditiontx-app-ecs-dev` prefix, `us-east-1`, cluster, service, family, container name, ECR repository name, `awsvpc`, `FARGATE`, `256`/`512`, role names, port 3000, `awslogs` options, the two non-secret environment entries, empty `secrets`, service settings, circuit breaker, and the `forbid` list.
    - Do not store account IDs, role ARNs, secret ARNs, target group ARNs, or the registry host.
    - Acceptance: the file is valid JSON, contains no `arn:aws` string and no 12-digit account ID, and loads in the guard script.
    - _Requirements: 5.2, 5.4, 14.2, 14.6_
    - _Design: Data Models, Configuration_Contract (N10 resolution)_

  - [ ] 2.2 [AGENT] Implement `check-scope` and `validate-contract`
    - Extend `release/release_guard.py`.
    - `check-scope`: configured cluster, service, family, and repository URL equal the contract values, and the repository URL equals `<runtime registry host>/<contract repository name>`.
    - `validate-contract`: inputs are baseline task definition JSON, describe-services JSON, the contract, runtime account ID, and region. Check the baseline fields, role ARNs built from the runtime account, image repository prefix, the live-service fields (launch type, public IP, load balancer container and port, circuit breaker enable and rollback), privileged mode, added Linux capabilities, extra containers, and volumes. Output violated field names only.
    - Acceptance: a fixture built from the contract values validates. Each single-field violation is rejected and named, with no environment values or secret references in the output.
    - _Requirements: 4.1, 4.2, 4.3, 4.4, 5.2, 5.3, 5.4, 5.5, 14.4_
    - _Design: Components section 2 (Validate Configuration_Contract), Data Models (runtime verification)_

  - [ ] 2.3 [AGENT] Write unit tests for the contract and scope checks
    - Create `release/tests/test_contract.py` with a sanitized fixture of the task definition and service shape using fake values.
    - Cover the committed contract file loading and validating against a fixture built from its own values, a missing `deploymentCircuitBreaker` block rejected, a second container rejected, privileged mode rejected, and an image from another repository rejected.
    - Acceptance: `pytest release/tests/test_contract.py` passes.
    - _Requirements: 4.3, 4.4, 5.2, 5.3, 5.5_

  - [ ]* 2.4 [AGENT] Write property test for contract validation
    - Create `release/tests/test_prop_contract.py`.
    - **Property 7: Contract validation**
    - **Validates: Requirements 5.2, 5.3, 5.4, 5.5**

  - [ ]* 2.5 [AGENT] Write property test for the scope guard
    - Create `release/tests/test_prop_scope.py`.
    - **Property 8: Scope guard**
    - **Validates: Requirements 4.1, 4.2, 4.3, 4.4**

- [ ] 3. Candidate build, image-only diff, and baseline identity
  - [ ] 3.1 [AGENT] Implement candidate, diff, decide, redact, and update-argument checks
    - Extend `release/release_guard.py`.
    - `build-candidate`: copy the baseline, remove `taskDefinitionArn`, `revision`, `status`, `requiresAttributes`, `compatibilities`, `registeredAt`, `registeredBy`, `deregisteredAt`, replace only the app container image with `<repository_url>@<canonical digest>`. Fields absent in the baseline stay absent.
    - `diff`: report changed field paths only (never values). `decide`: `SKIP` if the baseline image equals the reference, otherwise `PROCEED`. `redact`: remove environment values and secret references. `check-update-args`: accept only `--cluster`, `--service`, `--task-definition`.
    - Acceptance: a golden fixture produces a candidate whose only diff is `containerDefinitions[app].image`. Extra flags such as `--desired-count` and `--force-new-deployment` are rejected.
    - _Requirements: 5.6, 5.7, 5.8, 6.1, 6.3, 6.4, 6.5, 6.7, 10.11, 14.4_
    - _Design: Components section 2 (Build Candidate and Diff, Register and Update Service), Data Models (Candidate task definition)_

  - [ ] 3.2 [AGENT] Implement `baseline-fingerprint` and `compare-baseline`
    - Extend `release/release_guard.py`.
    - `baseline-fingerprint`: output the baseline identity JSON (task definition ARN, revision, `baseline_hash`, deployment ids with `rolloutState` and `status`, `desiredCount`, `runningCount`, circuit breaker `enable` and `rollback`). `baseline_hash` is SHA-256 of canonical JSON (sorted keys, no insignificant whitespace, read-only fields removed).
    - `compare-baseline`: pure function returning the names of changed fields, or an empty list. Never prints values.
    - Acceptance: the same content in different key order gives the same hash. Changing any compared field returns exactly that field name.
    - _Requirements: 5.1, 5.2, 5.9, 10.3, 10.10_
    - _Design: Components section 2 (Capture Live Baseline, Pre-Deployment Concurrency Check). The requirements have no dedicated concurrency criteria; these are the nearest requirements._

  - [ ] 3.3 [AGENT] Write unit tests for candidate, diff, and baseline identity
    - Create `release/tests/test_candidate_baseline.py`.
    - Cover: two containers (only the app image changes), empty `containerDefinitions` rejected, unknown extra fields preserved, upper-case digest input yields a lowercase reference, `SKIP` on equal image, hash stable across key order and read-only fields, each compared identity field detected.
    - Acceptance: `pytest release/tests/test_candidate_baseline.py` passes.
    - _Requirements: 5.6, 5.7, 5.8, 10.11_

  - [ ]* 3.4 [AGENT] Write property test for the digest-pinned image reference
    - Create `release/tests/test_prop_image_reference.py`.
    - **Property 4: Digest-pinned image reference**
    - **Validates: Requirements 6.1, 6.7**

  - [ ]* 3.5 [AGENT] Write property test for image-only candidate difference
    - Create `release/tests/test_prop_candidate_diff.py`.
    - **Property 5: Candidate differs from baseline only in the image**
    - **Validates: Requirements 5.6, 5.7, 5.8**

  - [ ]* 3.6 [AGENT] Write property test for rejection of extra differences
    - Create `release/tests/test_prop_extra_difference.py`.
    - **Property 6: Any extra difference is rejected**
    - **Validates: Requirements 5.7, 5.8**

  - [ ]* 3.7 [AGENT] Write property test for the skip decision
    - Create `release/tests/test_prop_skip_decision.py`.
    - **Property 11: Skip decision**
    - **Validates: Requirements 10.3, 10.11**

  - [ ]* 3.8 [AGENT] Write property test for service update arguments
    - Create `release/tests/test_prop_update_args.py`.
    - **Property 12: Service update arguments**
    - **Validates: Requirements 6.3, 6.4, 6.5**

  - [ ]* 3.9 [AGENT] Write property test for redaction
    - Create `release/tests/test_prop_redaction.py`.
    - **Property 14: Redaction**
    - **Validates: Requirements 12.4, 14.2, 14.4**

  - [ ]* 3.10 [AGENT] Write property test for baseline change detection
    - Create `release/tests/test_prop_baseline_change.py`.
    - **Property 17: Baseline change detection**
    - **Validates: Requirements 5.1, 5.2, 10.3, 10.10** (nearest requirements; design Property 17)

- [ ] 4. Service precondition, verification, recheck gate, rollback guard, contract generation
  - [ ] 4.1 [AGENT] Implement service, verification, recheck, and rollback-target checks
    - Extend `release/release_guard.py`.
    - `check-service`: service exists and is active, `desiredCount >= 1`, `runningCount == desiredCount`, exactly one deployment with `rolloutState == COMPLETED`, circuit breaker present with `enable` and `rollback` true. Output the failed condition and the "Initial_Provisioning or Administrator recovery required" message.
    - `evaluate-verification`: return `DEPLOYED`, `ROLLED_BACK`, `PENDING`, or `FAILED` per the design rules (primary deployment is the new ARN, single completed deployment, counts equal and at least 1, every running task digest equal after normalization, every target healthy, `desiredCount == 0` fails).
    - `check-recheck`: allow the write only if `compare-baseline` is empty, scope, service, and contract checks accept, the tag digest still equals the approved canonical digest, the approver variable is non-blank, and `APPROVED_BY` equals it.
    - `check-rollback-target`: family equals the expected family, contract validation accepts, and the app image is digest-pinned. Support the `--recovery` flag that skips only the healthy-state check and prints a warning.
    - Digest comparison basis: until Part B (task 8.3) reports, write the running-task digest comparison against single-manifest equality (tag digest equals manifest digest equals the digest ECS reports). It is confirmed or adjusted in task 12.12 and is not considered final before that.
    - Acceptance: fixtures for each outcome return the expected result and name the failing condition.
    - _Requirements: 2.8, 2.9, 10.4, 11.2, 11.3, 11.4, 11.5, 11.6, 11.7, 12.1, 12.9_
    - _Design: Components section 2 (Release Preconditions, Pre-Deployment Concurrency Check, Verify), Components section 6 (manual rollback)_

  - [ ] 4.2 [AGENT] Implement `generate-contract` and `verify-contract`
    - Extend `release/release_guard.py`.
    - `generate-contract`: reads files holding `terraform output` JSON (`ecs_cluster_name`, `ecs_service_name`, `ecr_repository_url`, `app_task_definition_family`) and live `describe-services` and `describe-task-definition` JSON (supplied by the Administrator), writes a draft contract to a path given on the command line. It never makes AWS calls itself and never writes secret values.
    - `verify-contract`: compares a draft or live data with the committed contract and prints differing field names only.
    - Acceptance: a fixture-based round trip generates a draft equal to the committed contract. A changed field is reported by name.
    - _Requirements: 5.2, 5.3, 7.5, 14.2_
    - _Design: Data Models (Generating and confirming the contract)_

  - [ ] 4.3 [AGENT] Write unit tests for the service, verification, recheck, rollback, and generation checks
    - Create `release/tests/test_service_verify.py` and `release/tests/test_generate_contract.py`.
    - Cover: no circuit breaker block rejected, two deployments rejected, `desiredCount` 0 rejected, task digest missing counts as `PENDING`, digest differing only in case matches, `ROLLED_BACK` evidence, recheck failure for each input, rollback target with a tag image rejected.
    - Acceptance: `pytest release/tests` passes.
    - _Requirements: 2.8, 2.9, 11.2, 11.3, 11.4, 11.7, 12.9_

  - [ ]* 4.4 [AGENT] Write property test for the service precondition
    - Create `release/tests/test_prop_service_precondition.py`.
    - **Property 9: Service precondition**
    - **Validates: Requirements 2.8, 2.9**

  - [ ]* 4.5 [AGENT] Write property test for the verification outcome
    - Create `release/tests/test_prop_verification.py`.
    - **Property 13: Verification outcome**
    - **Validates: Requirements 11.2, 11.3, 11.4, 11.5, 11.6, 11.7, 12.1**

  - [ ]* 4.6 [AGENT] Write property test for rollback target validation
    - Create `release/tests/test_prop_rollback_target.py`.
    - **Property 15: Rollback target validation**
    - **Validates: Requirements 12.9**

  - [ ]* 4.7 [AGENT] Write property test for the recheck gate
    - Create `release/tests/test_prop_recheck_gate.py`.
    - **Property 18: Recheck gate**
    - **Validates: Requirements 5.2, 10.1, 10.2, 10.4, 10.10** (nearest requirements; design Property 18)

  - [ ] 4.8 [SUPERSEDED by amendment A1] Scan gate subcommands
    - Superseded. The scan evaluator, severity validation, freshness policy, and deadline are implemented in `release/ci_gates.py` by the `ci-security-gates` spec (its Task 4). The deployment guard reuses that evaluator and adds no `evaluate-scan`, `check-scan-ack`, or `scan-wait-minutes` subcommand and no acknowledgement logic.
    - _Design: amended Scan Gate; `.kiro/specs/ci-security-gates/design.md` section 6_

  - [ ] 4.9 [SUPERSEDED by amendment A1] Scan gate unit tests
    - Superseded by the evaluator tests in `release/tests/test_ci_gates.py` (`ci-security-gates` Task 4). No acknowledgement tests are written.

  - [ ]* 4.10 [AGENT] Write property test for the scan gate decision
    - Create `release/tests/test_prop_scan_decision.py`.
    - **Property 19: Scan gate decision**
    - **Validates: Requirements 18.4, 18.5, 18.7**

  - [ ]* 4.11 [SUPERSEDED by amendment A1] Property test for acknowledgement binding
    - Removed together with the acknowledgement mechanism (Property 20 is removed). Not implemented.

  - [ ]* 4.12 [AGENT] Write property test for scan summary content
    - Create `release/tests/test_prop_scan_summary.py`.
    - **Property 21: Scan summary content**
    - **Validates: Requirements 18.4, 18.9**

- [ ] 5. Checkpoint and CI single-manifest image (numbers 5.2 to 5.4 are intentionally unused)
  - [ ] 5.1 Checkpoint - Guard script complete
    - Ensure all guard tests pass (`pytest release/tests`, including any optional property tests that were implemented), ask the user if questions arise.

  - [ ] 5.5 [AGENT] Add `--provenance=false` to the Build Docker Image stage
    - Status note (amendment A1): the flag is already present in the `Jenkinsfile` (commit `98cacc0`, 2026-11-26), approved by the Administrator, and was tested. This task's preconditions (Part A PASS and cleanup status recorded) were not independently established first. Do not edit the Jenkinsfile for this task. Keep it open until the Part A record exists or the Administrator records a decision. It is not marked complete.
    - Conditional on two things, both recorded before the edit starts: (1) the task 0.3 (Part A) technical verdict is PASS and the Part A cleanup status is COMPLETED or DEFERRED with all Requirement 22.21 items (the Task 1 gate, Requirement 22.22), and (2) the Administrator explicitly approved the CI modification (`--provenance=false`) in writing in the conversation or the results file (Requirements 1.8 and 22.15). **Approval checkpoint:** ask the user for that approval and wait for it; if either condition is missing, do not start. Part B (task 8.3) is not a precondition of this change.
    - In the root `Jenkinsfile`, `Build Docker Image` stage, change only `docker build -t "$IMAGE_NAME" .` to `docker build --provenance=false -t "$IMAGE_NAME" .`. No other line of any CI stage changes (the digest-export line is added later in task 12.1).
    - Acceptance: `git diff Jenkinsfile` shows only that flag on that one line, the stage text is otherwise unchanged, and the extracted shell block of the stage passes a `bash -n` style syntax check. Do not commit.
    - _Requirements: 1.6, 1.7, 1.8, 22.11_
    - _Design: Components section 1 (Single-manifest image build)_

  - [ ] 5.6 [ADMIN] Run CI on a new commit to produce the first post-fix single-manifest image
    - The Administrator commits the 5.5 change and runs the CI pipeline on that new commit (existing tags `sha-6dda6c5` and `sha-4864693` are OCI image indexes and ECR tags are immutable, so they cannot be rewritten and a new commit is required).
    - Read-only checks only: record the new `sha-<7hex>` tag, confirm with `docker buildx imagetools inspect` or `aws ecr batch-get-image` that the tag resolves to one image manifest with no index and no attestation child, record its digest, and record the ECR basic scan status with `aws ecr describe-image-scan-findings` (status and counts only, wait at most 5 minutes). Confirm the CI stages behaved as before (duplicate-tag path, push, digest check).
    - Recommendation: provision the first deployment (task 8.1) with this post-fix image, not with `sha-6dda6c5` or `sha-4864693`. If the Administrator uses an index image anyway, the first Jenkins release replaces it and no Verify result relies on it.
    - Acceptance: the manifest type and scan status are recorded and reported to the user.
    - _Requirements: 1.6, 1.7, 22.10, 22.14_
    - _Design: Implementation Order step 3a_

- [ ] 6. Terraform edits in `modules/backend` and `envs/dev` (fmt, validate, plan only)
  - [ ] 6.1 [AGENT] Add `ignore_changes` and `skip_destroy` to the Next.js task definition
    - Edit `ecs-terraform/modules/backend/ecs.tf`: on `aws_ecs_task_definition.app` add `skip_destroy = true` and `lifecycle { ignore_changes = [container_definitions] }`. Leave the API task definition and all other arguments unchanged.
    - The provider support (`~> 6.67.0`) is already verified in the design. Do not run `terraform apply`.
    - Acceptance: `terraform validate` succeeds. A plan against the current state shows no replacement of the task definition.
    - _Requirements: 7.1, 7.9, 12.2_
    - _Design: Components section 4 (Terraform changes, skip_destroy and ignore_changes limitations)_

  - [ ] 6.2 [AGENT] Add the circuit breaker and `ignore_changes` to the Next.js service
    - Edit `ecs-terraform/modules/backend/ecs.tf`: on `aws_ecs_service.app` add `deployment_circuit_breaker { enable = true, rollback = true }` and `lifecycle { ignore_changes = [task_definition, desired_count] }`.
    - Acceptance: `terraform validate` succeeds. The service shows at most an in-place update, never a replacement.
    - _Requirements: 7.1, 7.9, 12.1, 12.2_
    - _Design: Components section 4_

  - [ ] 6.3 [AGENT] Set `force_delete = false` on both ECR repositories
    - Source status: `force_delete = false` is set on both repositories in commit `e014d01`. This task stays open until the plan is reviewed. Read the current `ecs-terraform/modules/backend/ecr.tf` first, and do not touch other arguments or the lifecycle policies.
    - Acceptance: the plan shows an in-place update of `force_delete` only. No ECR replacement or destroy.
    - _Requirements: 9.1, 9.5, 2.10_
    - _Design: Components section 4 (ECR repositories)_

  - [ ] 6.4 [AGENT] Add the `app_task_definition_family` output
    - Add the output (value `aws_ecs_task_definition.app.family`) to `ecs-terraform/modules/backend/outputs.tf` and re-export it in `ecs-terraform/envs/dev/outputs.tf`. No other outputs. No sensitive values.
    - Acceptance: `terraform validate` succeeds and the output is listed in the plan.
    - _Requirements: 3.7, 7.9_
    - _Design: Components section 1 (Terraform output addition)_

  - [ ] 6.5 [AGENT] Validate the Terraform edits (plan only) and write the plan review notes
    - In `ecs-terraform/envs/dev` run `terraform fmt -recursive`, `terraform init -lockfile=readonly`, `terraform validate`. Run `terraform plan -input=false` only if the backend credentials are available to the agent. Otherwise stop and ask the Administrator to run the plan. Never run `terraform apply` or `destroy`.
    - Review the plan for unexpected destroy or replacement, unrelated changes, and hardcoded identifiers. Report the findings to the user. Do not save or commit the plan file.
    - Acceptance: fmt and validate pass. Any plan shows only in-place updates and added outputs, with no replacement or destroy of the service, task definition, or ECR repositories.
    - _Requirements: 7.2, 7.3, 15.1, 17.1, 17.4_
    - _Design: Testing Strategy (Terraform)_

  - [ ] 6.6 [AGENT] Confirm the `ignore_changes` scope is exactly three attributes
    - Review the diff and the plan output of tasks 6.1 and 6.2: `lifecycle.ignore_changes` appears on exactly `aws_ecs_task_definition.app` (`container_definitions`) and `aws_ecs_service.app` (`task_definition`, `desired_count`), and nowhere else, including the API task definition and service. Report the file and line of each `ignore_changes` block and fail the check if any other attribute or resource is ignored. Read-only review, no apply.
    - Acceptance: the report lists exactly the three attributes.
    - _Requirements: 7.1, 7.10_
    - _Design: Components section 4 (ignore_changes scope table)_

  - [ ] 6.7 [AGENT] Set dev capacity for initial provisioning (`max_capacity = 1`, N11 RESOLVED)
    - Add a `max_capacity` variable (explicit type, description, validation, default `null` or `1` as the design allows) to `ecs-terraform/envs/dev/variables.tf`, pass it to the backend module input in `envs/dev/main.tf`, and set `max_capacity = 1` in `envs/dev/terraform.tfvars`. In the same file set `desired_count = 1` and `min_capacity = 1` for the initial provisioning, and keep `api_desired_count = 0`. Do not put secrets in `terraform.tfvars`.
    - Plan only: `fmt`, `validate`, `plan`, then the Administrator reviews and applies in task 8.1.
    - The Release_Track and Release_Role never change `desired_count`, `min_capacity`, `max_capacity`, or any scaling policy.
    - Note: `max_capacity = 1` only caps Application Auto Scaling scale-out. It does not prevent ECS from temporarily running two Next.js tasks during a rolling deployment, because the service deployment configuration is unchanged (default `maximumPercent` 200 and `minimumHealthyPercent` 100). Do not add deployment-configuration arguments to the service. The Verify logic (tasks 4.1 and 12.7) must therefore expect `runningCount` to return to 1 with a single completed deployment, and must not fail on a transient second task during the rollout.
    - Acceptance: `terraform validate` passes and the plan shows only the expected autoscaling target change or addition (and the initial service count), with no replacement or destroy.
    - _Requirements: 8.1, 8.2, 8.3, 8.4, 8.6, 21.1, 21.4, 21.5_
    - _Design: Cost Controls (N11)_

- [ ] 7. Checkpoint - Terraform plan reviewed (administrator-run)
  - [ ] 7.1 [ADMIN] Review the Terraform plan and approve the edits
    - The Administrator reviews the full plan for `envs/dev` and confirms there is no unexpected replacement or destroy. The agent does not apply. Ask the user if questions arise.
    - _Requirements: 2.3, 15.4, 15.5_

- [ ] 8. First infrastructure deployment and contract confirmation (administrator-run)
  - [ ] 8.1 [ADMIN] Apply the reviewed plan and bring up the first healthy service
    - Per the design's "First infrastructure deployment": use the post-fix single-manifest `sha-<7hex>` image recorded in task 5.6 (not `sha-6dda6c5` or `sha-4864693`, which are OCI image indexes), use the reviewed tfvars from task 6.7 (`desired_count = 1`, `min_capacity = 1`, `max_capacity = 1`, `api_desired_count = 0`), run `terraform plan` with `TF_VAR_image_tag` set to that tag against `ecs-dev/terraform.tfstate` (backend supplied by `ecs-dev-terraform-backend`), apply the saved plan manually, and confirm the service is stable, tasks healthy, and the circuit breaker enabled.
    - This is the first Administrator-controlled Terraform deployment and it uses the new image produced by task 5.6 (Requirement 22.15). No agent or Jenkins step may perform this task.
    - _Requirements: 2.1, 2.2, 2.3, 8.1, 8.2, 8.6_

  - [ ] 8.2 [ADMIN] Generate and confirm the contract
    - Run `release_guard.py generate-contract` with Administrator credentials and the live describe output, diff the draft against `release/contract/dev-app.contract.json`, and resolve any difference. Record the confirmation. No release runs until it exists.
    - _Requirements: 5.2, 5.4_
    - _Design: Data Models (Generating and confirming the contract)_

  - [ ] 8.3 [ADMIN] OCI verification, Part B (ECS running digest)
    - Run by the Administrator after 8.1 and 8.2 (the ECS service must be running), using the Part B section of `release/docs/oci-verification.md`, before the first release and before task 4.1 (digest comparison) and task 12.7 (Verify stage) are finalized. Uses the images from Part A if they still exist (Part A cleanup DEFERRED); otherwise confirm with A0.2 that the Test_Tags are gone and the `-api` repository is empty, rebuild X and Y, and push them again under a new G1 line. Never uses the Next.js repository and changes nothing in Jenkins, Terraform, or IAM, and the App_Service and the FastAPI service are not touched.
    - B0 identity re-verification (Requirement 22.20): record only the principal type and yes/no check answers (no account IDs, ARNs, principal names, or credentials), and read the runtime values (service network configuration, role names). A Jenkins-named principal or Jenkins AWS profile is a STOP and the Part B technical verdict is INCONCLUSIVE.
    - Create a throwaway task definition family `<name_prefix>-oci-verify` (same CPU and memory as the app, the app's execution role, no task role, no secrets, no load balancer, command `node -e "setTimeout(()=>{},120000)"`, `entryPoint` overridden if the image sets one), image pinned by digest `<api repository URL>@sha256:<digest>`. Run one-off Fargate tasks with `aws ecs run-task` in the dev cluster, `assignPublicIp DISABLED`, using the subnets and security group read from the live App_Service `networkConfiguration` (not hardcoded).
    - B1/B2 images and revisions: `R-noprov` (image Y pinned by digest), `R-index` (X pinned by its index digest), and optional `R-platform` (X pinned by its `linux/amd64` platform manifest digest).
    - Approval gates (Requirement 22.18), each recorded as `APPROVED <action> <target> <UTC timestamp>` in the results file before the action, with the exact command reviewed: G1 `push` only if a re-push of the Test_Tags is needed; G5 `register-task-definition`, one line per revision (`R-noprov`, `R-index`, `R-platform`); G6 `run-task`, one line per task, naming the revision label and number (a retry needs a new line); G7 `stop-task`, one line per task that is still running (a task that stopped by itself is recorded as `not needed: task stopped itself`); G8 `deregister-task-definition`, one line per revision; G4 `delete-artifacts` for the test image cleanup. G2 and G3 are not used in Part B unless images must be recreated and rescanned, in which case each needs its own line.
    - B3/B4 record per task: `lastStatus`, `stopCode`, `stoppedReason`, container `reason` and `exitCode`, launch failures and call error names (all with account IDs masked as `<account>`), `containers[].image`, and `containers[].imageDigest`; compare each reported digest with the pushed digest, the index digest, the platform manifest digest, and the attestation digest and note which one ECS reports. Launch failures are recorded results and are not retried silently; ask before any retry.
    - Part B technical verdict (Requirement 22.10), recorded separately from the Part B cleanup status. Criteria: P1, the Y task launched; P2, ECS reported a `containers[].imageDigest` for it; P3, that digest equals the digest Y was pushed with; O2, the X results are recorded. PASS if and only if P1, P2, P3, and O2 all hold. FAIL when Y launched and the reported digest differs from the pushed digest, or when the Y launch failed because of the image itself (Requirement 22.13: STOP, ask the user, and revise the design before tasks 4.1 and 12.7 are finalized). INCONCLUSIVE when the Y launch failed for an environmental or unclear reason or B0 stopped the run: stop and decide with the user before any retry. The X results never change the verdict.
    - Part B cleanup and cleanup status (PENDING, DEFERRED, COMPLETED). COMPLETED requires all of: every started task stopped (G7 recorded, or `task stopped itself`) and no oci-verify task remains; every throwaway revision of `<name_prefix>-oci-verify` deregistered under G8 and shown INACTIVE; the test images (the two Test_Tags and the manifests they reference, including any retained from a DEFERRED Part A cleanup) removed by exact scope under G4 with the per-digest safety check of task 0.3, by explicit `imageTag=`/`imageDigest=` identifiers only; and the `-api` repository confirmed to hold no test image. No broad cleanup, no repository deletion, no lifecycle change. A DEFERRED Part A cleanup does NOT waive this cleanup: Part B is not complete until its cleanup status is COMPLETED. A DEFERRED Part B cleanup needs all six Requirement 22.21 items (approval with name and UTC, reason, exact retained tags and digests, intended checkpoint, named responsible Administrator, confirmation that no unrelated image was pushed to the `-api` repository).
    - Gating of later tasks (unchanged): Part B gates the finalization of tasks 4.1 and 12.7 through task 12.12. It does not gate task 5.5.
    - Acceptance: the Part B results are recorded with account IDs masked; every approval line is recorded or marked `not used` or `not needed`; the technical verdict (P1, P2, P3, O2) and the cleanup status are recorded separately; Part B is reported complete only when the cleanup status is COMPLETED (or validly DEFERRED, in which case it is reported as not complete); the user is told the verdict.
    - _Requirements: 22.7, 22.8, 22.9, 22.10, 22.12, 22.13, 22.16, 22.17, 22.18, 22.20, 22.21_
    - _Design: Components section 9 (Part B, decision matrix, cleanup)_

- [ ] 9. IAM definitions for `JenkinsEcsReleaseDevRole` (fmt, validate, plan only)
  - [ ] 9.1 [AGENT] Define the release role and trust policy
    - In `iam-policies/jenkins/dev` add new files only (follow the existing file layout). Define `JenkinsEcsReleaseDevRole` with the Roles Anywhere trust pattern: principal `rolesanywhere.amazonaws.com`, `sts:AssumeRole`, `sts:SetSourceIdentity`, `sts:TagSession`, `ArnEquals aws:SourceArn` for the trust anchor (referenced by variable or data source), and `StringEquals aws:PrincipalTag/x509Subject/CN` set to a distinct CN (`jenkins-ecs-release`). Session duration 1 hour or less.
    - Use `data.aws_caller_identity` and `data.aws_region`. No hardcoded account ID. Do not edit `JenkinsECRPushDevRole` or its policies.
    - Acceptance: `terraform validate` passes and the plan adds only the new role.
    - _Requirements: 13.1, 13.2, 13.4, 13.15_
    - _Design: Components section 5 (Role)_

  - [ ] 9.2 [AGENT] Define the allow policy from the permission mapping table
    - Add the policy with `data.aws_iam_policy_document`, `aws_iam_policy`, and `aws_iam_role_policy_attachment`. Include exactly the allowed rows of the design's permission table, aligned with the verified mapping in Requirements 13.10 and 13.12: `ecs:RegisterTaskDefinition` on `*` (not scopable), `ecs:TagResource` scoped to the family's task definition ARNs with the `ecs:CreateAction = RegisterTaskDefinition` condition, `ecs:DescribeTaskDefinition` on `*` (not scopable), `ecs:DescribeServices` and `ecs:UpdateService` scoped to the Next.js service ARN, `ecs:ListTasks` (not task-scoped) and `ecs:DescribeTasks` both restricted with the `ecs:cluster` condition for the Dev_Cluster, `ecr:DescribeImages` and `ecr:DescribeImageScanFindings` on the app repository ARN only, `elasticloadbalancing:DescribeTargetHealth` on `*` (not scopable), `logs:DescribeLogStreams` only (no log content actions) on the app log group, and `iam:PassRole` for the two Next.js ECS roles with `iam:PassedToService = ecs-tasks.amazonaws.com`. If simulation (task 10.1) shows that the `ecs:CreateAction` or `ecs:cluster` condition cannot work as designed, use the design's documented fallback.
    - Do not grant `ecr:GetAuthorizationToken`, `ecr:BatchGetImage`, `logs:GetLogEvents`, `ecs:ListTaskDefinitions`, `elasticloadbalancing:DescribeTargetGroups`, or any state or backend access. No `AdministratorAccess`.
    - Acceptance: `terraform validate` passes. The policy contains no hardcoded account ID or ARN literal.
    - _Requirements: 13.5, 13.6, 13.7, 13.10, 13.11, 13.12, 13.13, 13.14, 13.15, 13.19_
    - _Design: Components section 5 (Permissions, decisions on excluded permissions)_

  - [ ] 9.3 [AGENT] Add the explicit deny statements
    - Add the explicit denies from the design: `ecs:UpdateService` with `NotResource` the Next.js service, ECS create, delete, and cluster actions, `ecs:DeregisterTaskDefinition`, `ecs:DeleteTaskDefinitions`, `ecs:RunTask`, `ecs:StartTask`, `application-autoscaling:*`, IAM write actions, ECR delete, put, and policy actions, and state bucket and lock access (bucket name from a variable).
    - Acceptance: `terraform validate` passes. The deny list matches the design.
    - _Requirements: 4.5, 4.6, 8.4, 9.2, 13.8, 13.9, 13.13_
    - _Design: Components section 5 (Explicit denies)_

  - [ ] 9.4 [AGENT] Create the permission mapping file and the static mapping check
    - Create `release/permission-map.json` (one row per pipeline AWS call and IAM action, from the design's mapping table, including `ecr describe-images` mapped to `ecr:DescribeImages` and `ecr describe-image-scan-findings` mapped to `ecr:DescribeImageScanFindings`, both on the app repository only; `ecs list-tasks` and `ecs describe-tasks` with the `ecs:cluster` condition; `ecs register-task-definition --tags` mapped to `ecs:RegisterTaskDefinition` and `ecs:TagResource`; `logs describe-log-streams` mapped to `logs:DescribeLogStreams` only; no row for `ecr:BatchGetImage` or `ecr:GetAuthorizationToken`) and `release/scripts/check_release_jenkinsfile.py`. The script extracts every `aws <service> <operation>` token from the release stages of the Jenkinsfile and fails when a call has no row in the map or an allowed IAM action has no matching call.
    - Create `release/tests/test_permission_map.py` with fixtures proving the check passes on a conforming sample and fails on an unmapped call.
    - Acceptance: `pytest release/tests/test_permission_map.py` passes.
    - _Requirements: 13.5, 13.7, 13.10, 13.12, 13.18, 13.19_
    - _Design: Components section 5 (Permission mapping, validated three ways)_

  - [ ] 9.5 [AGENT] Create the read-only IAM policy simulation script
    - Create `release/scripts/simulate_release_policy.sh` that runs `aws iam simulate-principal-policy` for every allowed row and every denied case in the design's simulation plan (denied: API service actions, other roles for `PassRole`, autoscaling, cluster changes, deregister, delete, IAM writes, ECR deletes, the `-api` repository, `ecr:GetAuthorizationToken`, `ecr:BatchGetImage`, `logs:GetLogEvents`, `ecs:ListTaskDefinitions`, state bucket reads, `ecs:RunTask`, and `ecr:DescribeImageScanFindings` and `ecr:DescribeImages` on the `-api` repository). Allowed rows include `ecr:DescribeImages` and `ecr:DescribeImageScanFindings` on the app repository, `ecs:TagResource` with the `ecs:CreateAction` condition, `ecs:ListTasks` and `ecs:DescribeTasks` with the `ecs:cluster` condition, and `logs:DescribeLogStreams` on the app log group. The denied set explicitly includes `ecr:DescribeImages` and `ecr:DescribeImageScanFindings` on the `-api` repository and `ecr:BatchGetImage` and `ecr:GetAuthorizationToken` on the app repository. Read-only. Account, region, and role ARN come from arguments or `sts get-caller-identity`. No credentials in the file. The agent does not run it.
    - Acceptance: `bash -n` passes and the script prints PASS or FAIL per case with a nonzero exit if any case differs from expectation.
    - _Requirements: 13.10, 13.12, 13.18, 13.19_
    - _Design: Components section 5 (Policy simulation plan)_

  - [ ] 9.6 [AGENT] Validate the IAM changes (plan only)
    - In `iam-policies/jenkins/dev` run `terraform fmt -recursive`, `terraform init`, `terraform validate`, and `terraform plan` only if credentials are available to the agent (otherwise ask the Administrator to run it). Never apply.
    - Acceptance: the plan adds only the new role, policy, and attachment. It shows no change to `JenkinsECRPushDevRole` and no unexpected destroy.
    - _Requirements: 13.1, 13.3, 17.2_

  - [ ] 9.7 [AGENT] Write the controlled negative test script
    - Create `release/scripts/negative_test_release_role.sh` implementing the 8 cases of the design's controlled negative test table: `ecs update-service` on the API service name, `ecs update-service` on a fictitious service, `ecr delete-repository` on a fictitious repository, `application-autoscaling register-scalable-target` on a fictitious resource id, `ecs deregister-task-definition` on a fictitious family, `iam create-role` with a harmless document, `s3api get-object` on the state bucket with a fictitious key, and `ecr describe-image-scan-findings` on a fictitious `-api` repository. Targets are `negtest`-prefixed constants defined at the top of the script.
    - The script must refuse to run (exit nonzero, no AWS call) unless every target name equals the fictitious constants (the API service name and state bucket name are read from arguments, never from the script, and are used only in calls that are expected to be denied). It uses the release profile only, prints no credentials, expects `AccessDenied` for each case, and records any other result as a defect with a nonzero exit.
    - Acceptance: `bash -n` passes. Running with a non-constant target name exits before any AWS call. The agent does not run it against AWS.
    - _Requirements: 13.20, 13.21, 13.22_
    - _Design: Components section 5 (Controlled negative test)_

- [ ] 10. Checkpoint - IAM applied and simulated (administrator-run)
  - [ ] 10.1 [ADMIN] Review the IAM plan, apply it, and run the simulation
    - The Administrator reviews the IAM plan, applies it manually, runs `release/scripts/simulate_release_policy.sh`, and records the results. Any allowed case that simulates as denied, or denied case that simulates as allowed, is fixed through tasks 9.2 or 9.3 before continuing. If the `ecs:CreateAction` or `ecs:cluster` condition cannot work as designed, use the design's documented fallback. Ask the user if questions arise.
    - _Requirements: 13.3, 13.18, 13.19_

  - [ ] 10.2 [ADMIN] Run the controlled negative test
    - After the IAM apply and simulation, the Administrator runs `release/scripts/negative_test_release_role.sh` under the Release_Role credentials (`jenkins-rolesanywhere-release`). Every case must return `AccessDenied`. Any other result is a defect: correct the policy through task 9.2 or 9.3, apply, and run the whole test again before the Release_Role is used for a release. Record the date, the profile, each case, and each result.
    - _Requirements: 13.20, 13.21, 13.22_

- [ ] 11. Jenkins configuration for the release role
  - [ ] 11.1 [AGENT] Write the Jenkins release configuration guide
    - Create `release/docs/jenkins-release-config.md`: the `jenkins-rolesanywhere-release` profile entry for `/var/lib/jenkins/.aws/config` using placeholders for the trust anchor, profile, and role ARNs, the separate certificate CN `jenkins-ecs-release`, and the global environment variables (`RELEASE_ECS_CLUSTER`, `RELEASE_ECS_SERVICE`, `RELEASE_TASK_FAMILY`, `RELEASE_ECR_REPOSITORY_URL`, `RELEASE_APPROVER_USER_ID`) with their `terraform output` sources.
    - Include no real ARNs, certificates, keys, or credentials.
    - Acceptance: the file contains placeholders only and no 12-digit account IDs.
    - _Requirements: 3.7, 10.1, 13.4, 14.1_
    - _Design: Architecture (Role usage by stage), Components section 1 (Configuration source)_

  - [ ] 11.2 [ADMIN] Configure Jenkins
    - The Administrator creates the Roles Anywhere profile and the second certificate, adds the AWS profile on the Jenkins host, and sets the global variables from `terraform output`. The approver variable must be non-empty. Nothing is committed to the repository.
    - _Requirements: 10.1, 13.4, 14.1_

- [ ] 12. Jenkinsfile additive release stages
  - [ ] 12.1 [AGENT] Add the digest export, concurrency option, and parameters
    - In the root `Jenkinsfile` add exactly one line to `Push Docker Image to ECR` after the existing digest verification: the `mkdir -p .release && printf '%s' "$IMAGE_DIGEST" | tr 'A-F' 'a-f' > .release/image-digest.txt || { echo "ERROR: could not record verified digest"; exit 1; }` command from the design. Add a following `script` step that reads the file, calls `release_guard.py normalize-digest`, and sets `env.IMAGE_DIGEST`.
    - Add `disableConcurrentBuilds()` and the parameters `RELEASE_DRY_RUN` (default false) and `RELEASE_VERIFY_TIMEOUT_MIN` (default 10). Do not change any other existing CI line. The `--provenance=false` option was already added in task 5.5 and is not touched here.
    - Acceptance: a diff of the stage shows only the added lines. The existing regex check, duplicate-tag, retry, and exit codes are unchanged.
    - _Requirements: 1.1, 1.2, 1.3, 3.1, 3.2, 3.3, 10.10, 11.8_
    - _Design: Components section 1 (Digest export, Pipeline options). The requirements have no dedicated criteria for the canonical digest form; these are the nearest requirements._

  - [ ] 12.2 [AGENT] Add Release Preconditions, Capture Live Baseline, and Validate Contract stages
    - Add stages after `Prepare Terraform Image Tag`, gated to the `main` branch (`BRANCH_NAME` or `GIT_BRANCH`) and CI success, using `withEnv` to set `AWS_PROFILE=jenkins-rolesanywhere-release`. No `set -x`, no `|| true`, no Terraform command, no backend or tfvars credentials.
    - Preconditions: approver check first (fail closed), `check-tag`, `normalize-digest`, ECR `describe-images` and `check-digest`, `check-scope`, `describe-services`, `check-service`. Baseline: record the service task definition ARN, `describe-task-definition`, `baseline-fingerprint`, write `.release/release-record.json`, print and archive it before any write. Contract: `validate-contract` with the runtime account ID from `sts get-caller-identity`.
    - Log the exit status of each required AWS call without values.
    - Acceptance: with the guard script and fixtures, the stage logic fails on each precondition violation before any ECS write call.
    - _Requirements: 1.4, 2.4, 2.8, 2.9, 3.4, 3.5, 3.6, 3.7, 4.3, 4.4, 5.1, 5.2, 5.3, 5.9, 10.2, 10.9, 12.12, 12.13_
    - _Design: Components section 2 (Release Preconditions, Capture Live Baseline, Validate Configuration_Contract)_

  - [ ] 12.3 [AGENT] Add the Build Candidate and Diff stage with dry-run handling
    - Add the stage: `build-candidate`, `diff`, `decide`. On `SKIP` go straight to Verify. Archive `release-diff.txt` with changed paths only. When `RELEASE_DRY_RUN` is true, print the intended `register-task-definition` and `update-service` commands and skip the approval, the write stages, and every ECS write call.
    - Acceptance: in dry run the pipeline text contains no reachable `register-task-definition` or `update-service` execution.
    - _Requirements: 5.6, 5.7, 5.8, 10.11, 14.4_
    - _Design: Components section 2 (Build Candidate and Diff), Testing Strategy (Dry-run mode)_

  - [ ] 12.11 [AGENT] Add the fail-closed Scan Gate stage (amended A1)
    - In the root `Jenkinsfile` add a stage after Build Candidate and Diff and before Release Approval, on the `PROCEED` path only. Read-only: `describe-image-scan-findings` by canonical digest, default CLI pagination, under the fixed 300-second elapsed-time deadline with CLI timeouts. No pipeline parameter controls the wait. Call the shared evaluator from `release/ci_gates.py`. Any result other than a valid, fresh, `COMPLETE` scan with zero HIGH and zero CRITICAL fails the build before the approval. Write and print `.release/scan-summary.txt` (status, counts, CVE identifiers only).
    - Dry run (`RELEASE_DRY_RUN` true): same read and display, state the gate outcome, perform no approval and no write call.
    - Acceptance: no acknowledgement parameter and no exception path appear in the `Jenkinsfile`.
    - _Design: amended Scan Gate_

  - [ ] 12.4 [AGENT] Add the Release Approval stage (amended A1)
    - Add the scripted `input` with `submitter: env.RELEASE_APPROVER_USER_ID`, `submitterParameter: 'APPROVED_BY'`, `timeout(time: 60, unit: 'MINUTES')`, placed before any write. Before it, print the Git SHA, tag, digest, previous ARN, baseline identity, the redacted diff, and the scan summary. Write `.release/approved-baseline.json`. Log the approver and the time after approval. Rejection and timeout abort with no write. There is no `SCAN_ACK` parameter and no exception record.
    - Acceptance: the `input` step appears textually and in flow before `register-task-definition` and `update-service`, and after the Scan Gate stage.

  - [ ] 12.5 [AGENT] Add the Pre-Deployment Concurrency Check stage
    - After approval and before any write, re-run the ECR digest check, `describe-services`, `describe-task-definition`, `check-scope`, `check-service`, `validate-contract`, `check-approver`, `APPROVED_BY` equality, and `compare-baseline` against `.release/approved-baseline.json`, using `check-recheck`. Abort with the changed field names and no write on any change.
    - Acceptance: a fixture-driven run with a changed baseline aborts before the write stage.
    - _Requirements: 5.1, 5.2, 10.3, 10.4, 10.10, 12.1_
    - _Design: Components section 2 (Pre-Deployment Concurrency Check), Properties 17 and 18. The requirements have no dedicated criteria for the recheck; these are the nearest requirements._

  - [ ] 12.6 [AGENT] Add the Register and Update Service stage
    - `register-task-definition --cli-input-json file://candidate.json --tags` with the release metadata tags (`ReleaseGitSha`, `ReleaseImageTag`, `ReleaseImageDigest`, `ReleaseBuildNumber`, `ReleaseBy`). Capture the new ARN. `check-update-args`, then `update-service` with exactly `--cluster`, `--service`, `--task-definition`. Registration failure stops before update. Update failure fails the build.
    - Acceptance: no extra flag is possible in the command and the build fails on either error.
    - _Requirements: 5.10, 6.1, 6.2, 6.3, 6.4, 6.5, 6.6, 6.7_
    - _Design: Components section 2 (Register and Update Service)_

  - [ ] 12.7 [AGENT] Add the Verify stage
    - Poll every 15 seconds up to `RELEASE_VERIFY_TIMEOUT_MIN` with `describe-services`, `list-tasks`, `describe-tasks`, and `describe-target-health` (target group from the service `loadBalancers`), evaluated by `evaluate-verification`. `ROLLED_BACK`, `TIMEOUT`, and `FAILED` fail the build with distinct log lines. The optional CloudFront HTTP check runs only when `RELEASE_HTTP_CHECK=true` and `RELEASE_CLOUDFRONT_URL` is set, and is never required.
    - The running-task digest comparison is written against single-manifest equality and is not considered done until task 12.12 confirms or adjusts it against the Part B results (task 8.3).
    - Acceptance: the stage never uses `aws ecs wait`, and `desiredCount` 0 fails immediately.
    - _Requirements: 11.1, 11.2, 11.3, 11.4, 11.5, 11.6, 11.7, 11.8, 11.9, 11.10_
    - _Design: Components section 2 (Verify)_

  - [ ] 12.12 [AGENT] Confirm or adjust the digest comparison against Part B results (finalize after Part B)
    - Read the Part B results in the results file copied from `release/docs/oci-verification-results-template.md` (task 8.3). Confirm that the running-task digest comparison in `evaluate-verification` (task 4.1) and in the Verify stage (task 12.7) matches the digest ECS actually reports for a digest-pinned single-manifest image. If it does, record that in the results file and in the task notes.
    - If ECS reports a different digest than the one pushed for the single-manifest image, do not adjust silently: STOP and ask the user, because Requirement 22.13 requires a design revision first. After the user approves a revision, adjust the comparison, the unit tests (`release/tests/test_service_verify.py`), and the optional property test of task 4.5.
    - Tasks 4.1 and 12.7 are not considered done until this task completes.
    - Acceptance: `pytest release/tests` passes and the Verify stage text still never uses `aws ecs wait`.
    - _Requirements: 11.4, 22.12, 22.13_
    - _Design: Components section 9 (Part B, ordering)_

  - [ ] 12.8 [AGENT] Add failure diagnostics, release record artifacts, cleanup, and the final log line
    - In `post`: on failure print the last 10 service events, stopped-task reasons, target health reason codes, log group and stream names as pointers (`logs describe-log-streams` only), and the previous ARN. No `update-service` in any `post` block, and no log content printed.
    - Archive `release-record.json` (including the scan fields), `release-diff.txt`, `scan-summary.txt`, and `verification-summary.txt`. Delete baseline and candidate JSON and other working files in `post { always }`. Always print the final line (Git SHA, tag, digest, new ARN, previous ARN, build number, result).
    - Acceptance: the archived files contain no environment values, secret references, or credentials.
    - _Requirements: 12.3, 12.4, 12.5, 12.6, 12.7, 12.11, 14.2, 14.3, 14.5, 18.9_
    - _Design: Components section 2 (Failure Diagnostics), Data Models (Release record, Archived artifacts)_

  - [ ] 12.9 [AGENT] Extend the static Jenkinsfile checks
    - Extend `release/scripts/check_release_jenkinsfile.py` and `release/tests/test_permission_map.py` to assert for the release stages: no `terraform` command, no `|| true`, no `set -x`, `input` precedes `register-task-definition` and `update-service`, the scan gate stage precedes `input` and makes only the read call `describe-image-scan-findings`, no `update-service` in any `post` block, the branch gate is present, only the release profile is used, and the CI-unchanged check (a stage-text comparison against the committed baseline of `Push Docker Image to ECR` that permits only the added digest-export lines and, in `Build Docker Image`, only the `--provenance=false` option).
    - Acceptance: the tests pass on a conforming sample and fail on a violating sample for each rule.
    - _Requirements: 1.1, 2.4, 2.5, 10.3, 12.3, 12.12, 14.3, 18.3, 18.15_
    - _Design: Testing Strategy (Pipeline checks)_

  - [ ] 12.10 [AGENT] Run the static checks and the CI-unchanged review
    - Run `python3 release/scripts/check_release_jenkinsfile.py Jenkinsfile` and `pytest release/tests`. Produce a `git diff` review of `Jenkinsfile` and report that only the permitted digest-export lines and the `--provenance=false` option changed in existing CI stages. Do not commit.
    - Acceptance: all checks pass and the report is shown to the user.
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 13.18_

- [ ] 13. Checkpoint - Jenkinsfile reviewed
  - Ensure all tests and static checks pass, ask the user if questions arise.

- [ ] 14. Documentation (docs only)
  - [ ] 14.1 [AGENT] Write the manual rollback runbook
    - Create `release/docs/rollback-runbook.md`: the Administrator CLI procedure from the design (identify the target from the release record, `check-scope`, `check-service` with `--recovery` when needed, `baseline-fingerprint` and `compare-baseline` before the call, `validate-contract` on the target, confirm by typing the target ARN, `update-service` with only the three arguments, run the Verify logic with the target digest, record the pre-rollback ARN). Run under Administrator credentials, never the Release_Role.
    - Acceptance: every command uses placeholders and matches the guard script subcommands.
    - _Requirements: 12.8, 12.9, 12.10_
    - _Design: Components section 6_

  - [ ] 14.2 [AGENT] Write the intentional container configuration change procedure
    - Create `release/docs/container-config-change.md`: edit the module and contract in one pull request, plan with `-replace=module.backend.aws_ecs_task_definition.app`, set `image_tag` to the deployed tag, administrator applies the saved plan, administrator points the service at the new revision, confirm with `validate-contract`, and the note that an empty plan does not mean a code change took effect.
    - Acceptance: the document states the plan-only rule for the agent and the manual apply.
    - _Requirements: 7.4, 7.5, 7.6_
    - _Design: Components section 4 (Intentional container configuration change procedure)_

  - [ ] 14.3 [AGENT] Write the drift-check procedure
    - Create `release/docs/drift-check.md`: after a release, the Administrator runs `terraform plan` in `ecs-terraform/envs/dev` with the same backend config and tfvars as `Jenkinsfile.terraform` (state key `ecs-dev/terraform.tfstate` in bucket `<app_name>-<environment>-tfstate-<account_id>`, supplied only through the `ecs-dev-terraform-backend` backend configuration credential, with no account ID or bucket name written in the document). Expected: no change to `aws_ecs_task_definition.app` or `aws_ecs_service.app`. A proposed replacement is a stop condition. Plan output is reviewed, not archived.
    - Acceptance: the document lists the expected and the stop conditions.
    - _Requirements: 7.2, 7.3, 7.7, 15.8_
    - _Design: Components section 4 (Drift check procedure)_

  - [ ] 14.4 [AGENT] Write the dev cleanup runbook
    - Create `release/docs/cleanup-runbook.md`: ordered steps. Light option (`min_capacity = 0` through a reviewed apply, scale to zero, and the reminder to restore `desiredCount >= 1` before the next release). Full option (record resources, review `terraform plan -destroy`, deliberately lift ECR protection with a reviewed apply, manual destroy, manual deregistration of the revisions retained by `skip_destroy`, bootstrap and state handling only after the dev state is empty, remove Roles Anywhere profiles and Jenkins roles if unused). Recurring-cost list and a verification step that no billable resource remains (NAT Gateway and Elastic IP, ALB, ECS tasks, CloudFront, interface VPC endpoints, log groups). Administrator-run only.
    - Acceptance: the steps are ordered, and the document states Jenkins never runs any of them.
    - _Requirements: 16.1, 16.2, 16.3, 16.4, 16.5, 16.6, 16.7, 16.8, 16.9, 9.3, 9.4_
    - _Design: Components section 7_

  - [ ] 14.5 [AGENT] Write the scan findings handling procedure and basic-scanning assessment (amended A1)
    - Create `release/docs/scan-findings.md`: the assessment of ECR basic scanning with its limitations (OS packages and not necessarily npm dependencies, asynchronous results, point-in-time findings that cannot be refreshed without `ecr:StartImageScan`); triage and the fix by a rebuild from a new commit; the fixed 5-minute deadline and the fail-closed treatment of `ScanNotFoundException`, invalid, and stale results; Phase 2 options requiring explicit approval (ECR enhanced scanning with Amazon Inspector, any third-party scanner). There is no exception procedure. State that no paid service is introduced.
    - _Requirements: 18.1, 18.2, 18.5, 18.6, 18.7, 18.10, 18.11, 21.2_

  - [ ] 14.6 [AGENT] Write the `ignore_changes` ownership and what-it-hides document
    - Create `release/docs/ignore-changes-ownership.md`: the ownership boundary table, the exactly-three-attributes scope, for each ignored attribute what it hides from `terraform plan` and how a hidden change is still detected, and that the Release_Guard contract validation detects non-image changes at release time while the Drift_Check detects Terraform-owned attributes that diverge.
    - _Requirements: 7.10, 7.11, 7.12_
    - _Design: Components section 4 (What ignore_changes hides)_

  - [ ] 14.7 [AGENT] Write the residual race windows and IAM limitations document
    - Create `release/docs/race-windows.md`: the race windows that remain after `disableConcurrentBuilds()` and the post-approval baseline recheck, each with its compensating control (the seconds before `update-service`, a concurrent manual rollback, a Terraform apply, Application Auto Scaling, another Jenkins job or controller, an ECR scan completing after approval). Include the IAM limitations: `ecs:UpdateService` can point the service at any revision, and `ecs:RegisterTaskDefinition` on `*` allows any family, with the compensating controls.
    - _Requirements: 10.12, 13.16, 13.17_
    - _Design: Components section 2 (Residual race windows), Components section 5 (Documented limitations)_

  - [ ] 14.8 [AGENT] Write the acceptance test plan and results template
    - Create `release/docs/acceptance-test-plan.md`: one section per scenario E1 to E14 and the manual rollback drill, with trigger, expected result, evidence to attach (build number, log excerpt without values, archived release record), and an empty result and date field. Include the safe failing-release method for E9 and the controlled negative test results section. Results are filled in by the Administrator in task 16.8.
    - _Requirements: 19.1, 19.2, 19.3, 19.4, 19.5, 20.1_
    - _Design: Phase 1 Acceptance Test Plan_

  - [ ] 14.9 [AGENT] Write the cost notes
    - Create `release/docs/cost-notes.md`: steady state is one Next.js task with the API at 0; a rolling release runs a second task temporarily; dev sets `desired_count`, `min_capacity`, and `max_capacity` to 1 (decision N11, resolved), and a rolling release still runs a second task temporarily because the ECS rolling-update defaults (200 percent maximum, 100 percent minimum healthy) are unchanged; the Release_Track never changes scaling; no new paid service is added.
    - _Requirements: 21.1, 21.2, 21.3, 21.4, 21.5_

  - [ ] 14.10 [AGENT] Extend the drift-check procedure with cadence
    - Extend `release/docs/drift-check.md` (task 14.3): run after every intentional change to the Dev_Root, before each Administrator-applied Terraform change, and at least monthly while dev is in use; the expected output is no change to `aws_ecs_task_definition.app` or `aws_ecs_service.app`; a proposed replacement is a stop condition.
    - _Requirements: 7.13, 7.14_

- [ ] 15. Checkpoint - Documentation reviewed
  - Ensure all tests pass and the documents match the implemented subcommands, ask the user if questions arise.

- [ ] 16. Final verification (administrator-run)
  - [ ] 16.1 [ADMIN] Dry-run replay
    - Run the pipeline with `RELEASE_DRY_RUN=true`. Confirm every stage through Build Candidate and Diff passes, the intended commands are printed, and no ECS write call occurs. Record the dry run as E11, including that the scan is read and displayed. Also confirm, by changing the service during a pending approval in a non-dry run on dev, that the concurrency check aborts without a write (E10).
    - _Requirements: 1.1, 5.7, 10.3, 10.10, 18.15, 20.11, 20.12_

  - [ ] 16.2 [ADMIN] Supervised first real release (E1, E8)
    - The Administrator watches a real release of a new commit through the scan gate, approval, registration, update, and Verify, and confirms `DEPLOYED`. Then releases the same image again and confirms the `SKIP` path. Record each result.
    - _Requirements: 1.1, 1.2, 6.1, 10.3, 10.11, 11.2, 11.4, 11.5, 19.3, 20.2, 20.9_

  - [ ] 16.5 [ADMIN] Approval and digest scenarios (E2 to E7)
    - Run and record: rejected approval (E2), approval timeout (E3, a shortened timeout in a dry-run copy of the job is allowed), a user other than the Approver_User_ID (E4), a rebuild of the same commit with the identical digest (E5, existing duplicate-tag path preserved), a CI digest altered in a test copy so it differs from ECR (E6, rejected before any registration), and a push of an existing tag with different content (E7, fails at ECR because tags are immutable). Confirm no task definition is registered and no service update occurs in E2, E3, E4, and E6.
    - _Requirements: 20.3, 20.4, 20.5, 20.6, 20.7, 20.8_

  - [ ] 16.6 [ADMIN] Failure and scan scenarios (E9, E12)
    - E9: use the design's safe failing-release method (an image built by CI from a purpose-built reverted commit that passes the CI smoke test and fails ALB target health, dev App_Service only, no Foundational_Infrastructure change, Verify timeout above the rollback time). Confirm the circuit breaker rolls back and Verify returns `ROLLED_BACK` and fails the build, with diagnostics printed. E12: release an image whose scan reports HIGH or CRITICAL findings, or read before the scan completes with the deadline reached, and confirm the build aborts at the scan gate with no acknowledgement path. Record each result.
    - _Requirements: 19.1, 19.2, 19.5, 18.6, 18.7, 18.8, 18.10, 20.10, 20.13_

  - [ ] 16.7 [ADMIN] CI unchanged and manual rollback drill (E13, E14)
    - E13: compare the `Push Docker Image to ECR` stage text and run behavior before and after, and confirm only the digest-export lines and the `--provenance=false` option differ. E14: run the manual rollback runbook (task 14.1) to a previous known-good revision under Administrator credentials, confirm the guard checks and Verify pass for the target digest, and record the result.
    - _Requirements: 1.1, 12.8, 12.9, 19.4, 20.14_

  - [ ] 16.3 [ADMIN] Post-release drift check
    - Run the drift-check procedure. Terraform must show no revert or replacement of the service, task definition reference, image, or desired count.
    - _Requirements: 7.2, 7.3, 7.7_

  - [ ] 16.4 [ADMIN] Review the policy simulation results
    - Confirm the saved simulation results from task 10.1 and the negative test results from task 10.2 against the final policy and that the release ran with only the permitted calls (CloudTrail review of denied or unexpected actions).
    - _Requirements: 13.18, 13.16, 13.17, 13.20, 13.22_

  - [ ] 16.8 [ADMIN] Record all results
    - Fill in `release/docs/acceptance-test-plan.md` with the date, build number, evidence, and result for E1 to E14 (E10 and E11 from task 16.1), the manual rollback drill, the controlled negative test (task 10.2), and the drift check (task 16.3). Any failed scenario is a defect to fix before Phase 1 is declared complete.
    - _Requirements: 19.1, 19.2, 19.3, 19.4, 20.1_

- [ ] 17. Final checkpoint - Phase 1 complete
  - Ensure all tests pass and the administrator checkpoints are recorded, ask the user if questions arise.

## Notes

- Tasks marked with `*` are optional property tests and can be skipped for a faster MVP. Unit tests are required.
- Each property test uses `hypothesis` with at least 100 examples and a comment `Feature: ecs-continuous-deployment, Property <n>`.
- The design has no dedicated requirements for the canonical digest form or the concurrency recheck. Tasks that implement them cite the nearest requirements and the design section or property.
- Terraform, IAM, and Jenkins structure are validated by `validate`, plan review, static checks, dry run, and policy simulation rather than property tests.
- `max_capacity = 1` does not stop ECS from temporarily running two Next.js tasks during a rolling deployment (default `maximumPercent` 200, `minimumHealthyPercent` 100); the Verify logic expects `runningCount` to return to 1 with one completed deployment (tasks 6.7, 4.1, 12.7).
- N11 and N12 are resolved. Task 6.7 is a required task, and N12 is superseded by amendment A1: tasks 12.4 and 12.11 implement the fail-closed gate (fixed 5-minute deadline, `ScanNotFoundException` as pending until the deadline, no acknowledgement, no exceptions), and tasks 4.8, 4.9, and 4.11 are superseded.
- Task 0.1 is completed and reviewed (4 expected state records only, no lock, key `ecs-dev/terraform.tfstate`, provider 6.67.0, prerequisites present, no colliding resources). No later task is marked done. Parent task 0 stays open until 0.2 and 0.3 complete (0.2 runbook preparation runs first, then 0.3 Part A execution). Task 5 uses the numbers 5.1, 5.5, and 5.6 (5.2 to 5.4 are intentionally unused).
- Requirement 22 gates: Task 1 starts only after the Part A technical verdict (0.3, after 0.2 prepares the runbook) is PASS AND the Part A cleanup status is COMPLETED, or DEFERRED with all Requirement 22.21 items (Requirement 22.22). PENDING, FAIL, and INCONCLUSIVE block Task 1; PASS with DEFERRED cleanup is valid. The same condition plus the explicit Administrator approval of the CI change is required before task 5.5. Part B does not gate task 5.5; Part B (8.3) must be reviewed through task 12.12 before tasks 4.1 and 12.7 are considered done, and Part B is complete only when its own cleanup status is COMPLETED (a deferred Part A cleanup does not waive it). If either part fails, STOP and ask the user (design section 9 decision matrix). Verdicts (PASS, FAIL, INCONCLUSIVE) and cleanup statuses (PENDING, DEFERRED, COMPLETED) are separate records for each part.
- Approval gates for the OCI verification use the line format `APPROVED <action> <target> <UTC timestamp>` recorded before the action:

  | Gate | Step | Action | Target | Lines |
  |---|---|---|---|---|
  | G1 | A4 (Part B only if re-push) | `push` | `oci-verify-default,oci-verify-noprov` | one per run |
  | G2 | A6b | `start-image-scan` | `oci-verify-noprov` (Y) | one, Y only |
  | G3 | A6b | `start-image-scan` | `oci-verify-default` (X) | one, X only, separate from G2 |
  | G4 | CL3 | `delete-artifacts` | the two Test_Tags and their child digests | one per cleanup run |
  | G5 | B2 | `register-task-definition` | revision label | one per revision |
  | G6 | B3 | `run-task` | revision label and number | one per task |
  | G7 | B5a | `stop-task` | revision label and number | one per task still running; otherwise record `task stopped itself` |
  | G8 | B5b | `deregister-task-definition` | revision label and number | one per revision |
- The agent never runs the OCI verification, the negative test, the policy simulation, or any E1-E14 scenario. Those are Administrator-run (tasks 0.3, 5.6, 8.3, 10.1, 10.2, 16.x). Task 0.2 (docs only) is the first task to execute; it is agent-run and needs no further plan approval.

### Task sequence

0.1 (done) -> 0.2 prepare Part A/Part B runbook and results template (agent, docs only, first) -> 0.3 execute Part A (admin, depends on 0.2; records the technical verdict and the cleanup status separately) -> Task 1 gate (Requirement 22.22: verdict PASS AND cleanup COMPLETED or DEFERRED with all 22.21 items; PENDING, FAIL, INCONCLUSIVE block) -> 1 to 4 guard script and contract (agent) -> 5.1 checkpoint -> Administrator approval of the CI change recorded (requires the same Task 1 gate: verdict PASS and cleanup COMPLETED or validly DEFERRED) -> 5.5 CI flag `--provenance=false` (agent) -> 5.6 Jenkins run on a new commit gives the new immutable single-manifest image (admin) -> 6 Terraform edits including `max_capacity` and capacity values (agent, plan only) -> 7 plan review (admin) -> 8.1 first Administrator-controlled deployment using the 5.6 image, 8.2 contract confirmation, 8.3 verification Part B after the service is running (admin; verdict and cleanup status recorded separately, complete only when its cleanup is COMPLETED; does not gate 5.5; gates the finalization of 4.1 and 12.7 through 12.12) -> 9 IAM (agent) -> 10 IAM apply, simulation, negative test (admin) -> 11 Jenkins configuration -> 12 Jenkinsfile release stages including 12.12 (agent) -> 13 checkpoint -> 14 documentation -> 15 checkpoint -> 16 final verification (admin) -> 17 final checkpoint.
- The agent never runs `terraform apply` or `destroy`, never runs AWS-changing commands, and never commits or pushes.

## Task Dependency Graph

Wave 1 (task 0.3) must finish with a Part A technical verdict of PASS and a cleanup status of COMPLETED, or DEFERRED with all Requirement 22.21 items, before wave 2 (task 1.1) starts (Requirement 22.22). Waves order the tasks but do not record this condition: a PENDING cleanup status, or a FAIL or INCONCLUSIVE verdict, blocks wave 2 even though wave 1 has run.

```json
{
  "waves": [
    { "id": 0, "tasks": ["0.2"] },
    { "id": 1, "tasks": ["0.3"] },
    { "id": 2, "tasks": ["1.1"] },
    { "id": 3, "tasks": ["1.2", "1.3", "1.4", "1.5", "1.6", "1.7"] },
    { "id": 4, "tasks": ["2.1"] },
    { "id": 5, "tasks": ["2.2"] },
    { "id": 6, "tasks": ["2.3", "2.4", "2.5"] },
    { "id": 7, "tasks": ["3.1"] },
    { "id": 8, "tasks": ["3.2"] },
    { "id": 9, "tasks": ["3.3", "3.4", "3.5", "3.6", "3.7", "3.8", "3.9", "3.10"] },
    { "id": 10, "tasks": ["4.1"] },
    { "id": 11, "tasks": ["4.2"] },
    { "id": 12, "tasks": ["4.3", "4.4", "4.5", "4.6", "4.7", "4.8"] },
    { "id": 13, "tasks": ["4.9", "4.10", "4.11", "4.12"] },
    { "id": 14, "tasks": ["5.1"] },
    { "id": 15, "tasks": ["5.5"] },
    { "id": 16, "tasks": ["5.6"] },
    { "id": 17, "tasks": ["6.1", "6.3", "6.4"] },
    { "id": 18, "tasks": ["6.2", "6.7"] },
    { "id": 19, "tasks": ["6.5"] },
    { "id": 20, "tasks": ["6.6"] },
    { "id": 21, "tasks": ["7.1"] },
    { "id": 22, "tasks": ["8.1"] },
    { "id": 23, "tasks": ["8.2"] },
    { "id": 24, "tasks": ["8.3"] },
    { "id": 25, "tasks": ["9.1", "9.4"] },
    { "id": 26, "tasks": ["9.2", "9.5"] },
    { "id": 27, "tasks": ["9.3", "9.7"] },
    { "id": 28, "tasks": ["9.6"] },
    { "id": 29, "tasks": ["10.1"] },
    { "id": 30, "tasks": ["10.2"] },
    { "id": 31, "tasks": ["11.1"] },
    { "id": 32, "tasks": ["11.2"] },
    { "id": 33, "tasks": ["12.1", "12.9"] },
    { "id": 34, "tasks": ["12.2"] },
    { "id": 35, "tasks": ["12.3"] },
    { "id": 36, "tasks": ["12.11"] },
    { "id": 37, "tasks": ["12.4"] },
    { "id": 38, "tasks": ["12.5"] },
    { "id": 39, "tasks": ["12.6"] },
    { "id": 40, "tasks": ["12.7"] },
    { "id": 41, "tasks": ["12.12"] },
    { "id": 42, "tasks": ["12.8"] },
    { "id": 43, "tasks": ["12.10"] },
    { "id": 44, "tasks": ["13"] },
    { "id": 45, "tasks": ["14.1", "14.2", "14.3", "14.4", "14.5", "14.6", "14.7", "14.8", "14.9"] },
    { "id": 46, "tasks": ["14.10"] },
    { "id": 47, "tasks": ["15"] },
    { "id": 48, "tasks": ["16.1"] },
    { "id": 49, "tasks": ["16.2"] },
    { "id": 50, "tasks": ["16.5"] },
    { "id": 51, "tasks": ["16.6"] },
    { "id": 52, "tasks": ["16.7"] },
    { "id": 53, "tasks": ["16.3"] },
    { "id": 54, "tasks": ["16.4"] },
    { "id": 55, "tasks": ["16.8"] },
    { "id": 56, "tasks": ["17"] }
  ]
}
```
