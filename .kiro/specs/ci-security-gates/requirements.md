# Requirements Document: CI Security Gates and Immutable Image Rerun Safety

## Introduction

This feature hardens the existing Jenkins CI pipeline (`Jenkinsfile`) for the development environment only. It adds fail-closed security gates (npm dependency audit and ECR basic vulnerability scan), engine-aware image digest identity verification, and safe handling of reruns for immutable image tags. It also fixes the IAM Roles Anywhere session-policy restriction that blocks `ecr:DescribeImageScanFindings` for `JenkinsECRPushDevRole`.

This feature does NOT implement continuous deployment. ECS desired count, autoscaling, task definitions, networking, and every production resource are out of scope. The deployment feature is `ecs-continuous-deployment`, which this feature amends only where its now-SUPERSEDED scan-acknowledgement mechanism conflicts with the fail-closed rule (see that spec's Requirement 18).

Status: decisions D1 (24-hour freshness) and D6 (conditional profile import) are approved; D2 (linkage mechanism) has L1 provisionally preferred but is NOT approved for implementation. Items marked **(PROPOSED)** still need an explicit user decision. No implementation, Terraform plan, import, apply, Jenkins build, push, or commit has been performed for this feature.

### Evidence base

Evidence is separated into three classes. Account IDs, profile IDs, and ARNs are deliberately not recorded in this repository.

- **Observed in this task (read-only files collected by the Administrator on 2026-11-30, stored outside the repository):**
  - Profile `JenkinsECRPushDevProfile`: enabled, `durationSeconds` 3600, `acceptRoleSessionName` false, one role, exactly one managed session policy (`JenkinsECRPushDevPolicy`), no inline session policy, no tags, three `attributeMappings` (`x509Issuer` `*`; `x509SAN` `DNS`, `URI`, `Name/*`; `x509Subject` `*`). No `requireInstanceProperties` value is returned.
  - Profile `JenkinsTerraformDevProfile`: enabled, 3600 seconds, `acceptRoleSessionName` false, one role, no managed policy, no inline session policy, no tags, the same three attribute mappings.
  - Image `sha-f01d063` in the app repository: `ACTIVE`, one tag, media type `application/vnd.oci.image.manifest.v1+json`. The raw manifest is a single OCI image manifest (schema version 2, 10 layers, no `manifests` array), and its SHA-256 equals the ECR image digest. Pushed 2026-11-27 16:59:58 (UTC-06:00).
  - Scan of that digest: `COMPLETE`, `findingSeverityCounts` is an empty object, `findings` is an empty array, `imageScanCompletedAt` and `vulnerabilitySourceUpdatedAt` are both present (2026-11-27 17:00:07 UTC-06:00, nine seconds after the push). No pagination token was returned. The scan is historical, not a fresh scan, and was retrieved with `--no-paginate`.
  - Terraform state of `iam-policies/jenkins/dev` contains exactly: `data.aws_iam_role.jenkins`, `aws_iam_policy.jenkins_ecr_push`, `aws_iam_role.jenkins_ecr_push`, `aws_iam_role_policy.jenkins_ecr_scan_read`, `aws_iam_role_policy_attachment.jenkins_ecr_push`. The Roles Anywhere profile and the six IAM resources named below were not in state at that time (historical observation, superseded by the verified state in the Glossary entry for Pending_IAM_Resources).
- **Reported by the Administrator (historical, not re-observed in this task):** the earlier OCI experiments showed that a default Docker build produced an OCI image index with an attestation, that `--provenance=false` produced a single OCI image manifest, and that ECR basic scanning scanned the single-manifest image to `COMPLETE`. The test images were cleaned up. The formal results record (`release/docs/oci-verification-results-template.md` filled in) is not in the repository. Whether it exists elsewhere is an open item.
- **Reported by the Administrator (verified project facts):** Jenkins authentication through IAM Roles Anywhere works. `DescribeImageScanFindings` fails under the Jenkins session credentials because the profile's session policy does not allow it. At the time of that report, the six pending IAM resources were the `networking`, `networking_tags` and `routing` policies and their three role attachments. `main.tf` now also defines the `terraform_plan_read` policy and attachment, so it defines four policies and four attachments in total. All four pairs have since been verified as deployed (see the Pending_IAM_Resources glossary entry). The managed policy `JenkinsECRPushDevPolicy` is also attached to the IAM group `jenkins-ecr-pushers`.
- **Reported by the Administrator and confirmed by read-only Git history in this task:** the `--provenance=false` build flag was approved, implemented, committed (commit `98cacc0`, 2026-11-26, "fix(ci): disable build provenance for ECR basic scanning"), and tested through the pipeline (the retained image `sha-f01d063` was pushed the next day). The Administrator states that the deployment spec's Part A gate was not independently established as complete. That formal completion is NOT claimed by this feature.
- **Documentation finding (read-only search, this task):** the repository contains only the OCI runbook (`release/docs/oci-verification.md`) and the blank results template (`release/docs/oci-verification-results-template.md`). No filled-in results record, technical verdict, cleanup status, or approval-gate lines were found in the repository, `/tmp`, or `.agents/tasks`. The `release/` directory is untracked in Git. No evidence has been inferred or created to fill that gap.
- **Not verified:** the membership of `jenkins-ecr-pushers`, any ECR repository policy, the Docker engine image store on the Jenkins host, and whether the provider preserves profile attribute mappings on update. These are tracked as open items in `design.md`.

## Glossary

- **CI_Pipeline**: the pipeline in the repository-root `Jenkinsfile`.
- **App_Repository**: the ECR repository for the Next.js image (`<name_prefix>-app`).
- **Image_Digest**: the canonical `sha256:` plus 64 lowercase hex characters digest of the image manifest stored in ECR.
- **Push_Profile**: the Roles Anywhere profile `JenkinsECRPushDevProfile`. **Terraform_Profile**: `JenkinsTerraformDevProfile`.
- **Session_Policy_Intersection**: the effective permission of a Roles Anywhere session, which is the intersection of the role's identity policies and the profile's managed and inline session policies.
- **Scan_Gate**: the CI stage that evaluates the ECR basic scan findings of an Image_Digest.
- **Audit_Gate**: the CI stage that runs `npm audit --audit-level=high` over all dependencies.
- **NEW_Mode / EXISTING_Mode**: pipeline modes selected when the `sha-<7 hex>` tag is absent from, or already present in, the App_Repository.
- **Trusted_Source_Linkage**: a verifiable record that binds one Image_Digest to one full Git commit, one source tree hash, and one CI build, written by a principal whose write permission is distinct from the permission to push images.
- **Scan_Freshness_Policy**: the rules that decide whether scan findings are recent and consistent enough to be relied on (Requirement 7).
- **Pending_IAM_Resources**: the name is kept for traceability. It means every `aws_iam_policy.jenkins[...]` and `aws_iam_role_policy_attachment.jenkins[...]` instance defined in `iam-policies/jenkins/dev/main.tf` (four policies and four attachments). Six of them (the `networking`, `networking_tags` and `routing` pairs) were reported unapplied earlier on 2026-11-30. Verified read-only against AWS and Terraform state on 2026-11-30: all four managed policies and all four attachments are deployed, the live policy documents are identical to the repository JSON files, and an administrator-run `terraform plan` of this root returned exit code 0 (no changes), which also confirms that the parameterized Roles Anywhere trust policy matches the live `JenkinsECRPushDevRole`. No IAM role-lifecycle permissions (`iam:CreateRole`, `iam:DeleteRole`, `iam:UpdateAssumeRolePolicy`, `iam:AttachRolePolicy`, `iam:DetachRolePolicy`) are attached to or inline on `JenkinsTerraformDevRole`. Its only IAM action is `iam:GetRole` in the plan-read policy. This feature must not alter them.

## Requirements

### Requirement 1: Scope and preserved resources

1. THE feature SHALL apply to the development environment only and SHALL NOT create staging or production resources.
2. THE feature SHALL NOT change ECS desired count, autoscaling, task definitions, networking, or any production infrastructure.
3. THE feature SHALL NOT modify `JenkinsECRPushDevPolicy`, SHALL NOT remove `ecr:BatchGetImage` from it, and SHALL NOT modify or reference the Terraform_Profile.
4. THE feature SHALL NOT apply, delete, or alter the Pending_IAM_Resources.
5. THE feature SHALL NOT introduce Trivy, Grype, Amazon Inspector, or another paid or third-party scanner.
6. THE feature SHALL preserve the existing seven-character `sha-<7 hex>` tag convention and SHALL document longer SHA tags as a future improvement.
7. THE feature SHALL NOT repeat the OCI experiments without a separate explicit approval.
8. Every Terraform import, state write, and AWS modification SHALL require a separate explicit approval recorded before it runs. A plan or specification approval SHALL NOT authorize them.

### Requirement 2: Roles Anywhere remediation

1. THE feature SHALL create a customer-managed policy named `JenkinsECRScanReadDevManagedPolicy` allowing only `ecr:DescribeImageScanFindings` on the App_Repository ARN, built from data sources and variables with no hardcoded account ID or ARN.
2. THE feature SHALL add that policy to the Push_Profile's managed session policies while preserving the existing `JenkinsECRPushDevPolicy` ARN, role ARNs, duration, enabled state, `acceptRoleSessionName`, and attribute mappings.
3. THE existing inline role policy `JenkinsECRScanReadDevPolicy` SHALL remain in place in this phase. Its removal is deferred and needs a separate approval after the managed policy is verified.
4. THE Push_Profile SHALL be brought under Terraform management by import, in two phases: an import with the exact live configuration whose plan shows no change, then a separate change that adds the new managed policy ARN.
5. THE feature SHALL provide a dedicated managed policy `JenkinsECRPullDevManagedPolicy` allowing only `ecr:GetDownloadUrlForLayer` on the App_Repository, scoped the same way, as a DESIGN artifact. Creating it in AWS SHALL need a separate approval and SHALL happen only when EXISTING_Mode is to be enabled.
6. Every Terraform plan for this feature SHALL use `-target` for exactly the intended resources, SHALL be saved outside the repository, and SHALL be checked against an allowlist of resource addresses and actions. A plan that contains any address outside the allowlist, in particular any Pending_IAM_Resource, SHALL be rejected.
7. IF the allowlist approach cannot be made reliable, THEN THE implementer SHALL stop and ask before using an alternative Terraform root.
8. Terraform SHALL manage the profile with `lifecycle { prevent_destroy = true }`.
9. THE import SHALL preserve all existing certificate attribute mappings. Because the documented provider resource has no attribute-mapping argument, THE change process SHALL (a) require the import plan to show zero changes to the profile, and (b) capture `get-profile` JSON immediately before and after every approved apply and compare the complete documents. Every field except `updatedAt` SHALL be identical after the import apply, and after the policy-add apply only `managedPolicyArns` SHALL differ (the new ARN appended, existing ARNs preserved). `attributeMappings`, `durationSeconds`, `enabled`, `acceptRoleSessionName`, and `roleArns` SHALL be unchanged. Any other difference SHALL stop the work and trigger the rollback of `design.md` section 3.5.

### Requirement 3: Effective permission verification

1. Verification SHALL use real Jenkins session credentials obtained through the existing Roles Anywhere profile, on the Jenkins host, with fresh credentials.
2. THE positive check SHALL call `describe-image-scan-findings` by digest against the real retained image `sha-f01d063` in the App_Repository and SHALL expect success with a `COMPLETE` result. A before-change run SHALL expect an access denial.
3. THE feature SHALL NOT execute `StartImageScan`, including as a negative test.
4. Negative permission conclusions (no `StartImageScan`, no access to the `-api` repository, no other repository) SHALL be established by policy inspection and IAM simulation of the managed policies, the role policies, and the profile document. THE feature SHALL NOT rely on a live negative call, because request validation can precede or mask authorization in some API paths.
5. IAM simulation does not model Roles Anywhere session policies. THE verification record SHALL state this limit and SHALL combine simulation with the live positive call and with inspection of the profile document.
6. The shared push permissions SHALL be re-verified with read-only calls after each change. Terraform_Profile SHALL be compared by `get-profile` hash before and after.

### Requirement 4: Audit_Gate

1. THE CI_Pipeline SHALL install with `npm ci` and then run `npm audit --audit-level=high --json` over all dependencies, including development dependencies, with no `--omit` option.
2. HIGH and CRITICAL vulnerabilities SHALL block the pipeline. Lower severities SHALL be reported and SHALL NOT block.
3. THE gate SHALL fail closed when `npm audit` exits non-zero for any reason, when its output is not valid JSON, when required fields (`auditReportVersion`, `metadata.vulnerabilities`) are missing, when a top-level error is reported, when any count is not a nonnegative integer, or when it does not finish within a defined time limit. One retry is allowed only for a reported registry or transport error.
4. THE pipeline SHALL contain no ignore list, no exception file, no acknowledgement, and no override for this gate.

### Requirement 5: Image identity and digest verification

1. THE CI_Pipeline SHALL NOT assume that the local Docker image ID equals the manifest digest. THE pipeline SHALL record the engine mode (containerd image store or classic graph driver) from `docker info` and SHALL verify identity with the comparison defined for that mode in `design.md`. An unrecognized mode or a missing descriptor SHALL fail the build.
2. THE exact image that passes the smoke test SHALL be the image that is pushed. The smoke test SHALL run from an immutable local identity (not a tag) and SHALL verify that the running container's image equals it.
3. After the push, THE pipeline SHALL require agreement between the locally recorded pushed digest, the ECR `describe-images` digest, the ECR raw manifest, and the engine-specific local identity. It SHALL also require that the ECR manifest is a single image manifest (no `manifests` array, a config, at least one layer). Any disagreement SHALL fail the build.
4. THE SHA-256 of the raw manifest returned by `batch-get-image` SHALL equal the Image_Digest. This was observed for `sha-f01d063` and is adopted as a required check.
5. Digests SHALL be compared in one canonical lowercase form.

### Requirement 6: Scan_Gate

1. THE Scan_Gate SHALL read findings by digest, never by tag, with default CLI pagination, and SHALL fail if any pagination token remains in the response.
2. THE gate SHALL pass only when all of these hold: status is `COMPLETE`; the response repository and digest equal the requested ones; `imageScanFindings` is present with both timestamps; every entry of `findingSeverityCounts` is a nonnegative integer with a known severity name; the HIGH and CRITICAL counts equal the number of HIGH and CRITICAL entries in `findings`; HIGH is 0 and CRITICAL is 0; and the Scan_Freshness_Policy holds. An empty `findingSeverityCounts` with an empty `findings` list is valid for a `COMPLETE` scan.
3. THE gate SHALL fail closed on `FAILED`, `UNSUPPORTED_IMAGE`, an unknown status, a malformed or truncated response, access denial, any other CLI error, and timeout. `IN_PROGRESS` and `ScanNotFoundException` SHALL be treated as pending only until the deadline.
4. THE wait SHALL be enforced by an actual elapsed-time deadline of 300 seconds measured by a monotonic clock from the start of the gate. Each AWS CLI call SHALL have connect and read timeouts, and its remaining allowance SHALL never exceed the time left to the deadline. A call that hangs SHALL NOT extend the wait. The 300-second limit SHALL NOT be configurable by a parameter.
5. THE gate SHALL print the status, the counts, and the CVE identifiers of HIGH and CRITICAL findings, and SHALL print no secrets or account IDs.

### Requirement 7: Scan freshness policy (APPROVED, D1)

1. THE maximum scan freshness window SHALL be 24 hours. BOTH `imageScanCompletedAt` and `vulnerabilitySourceUpdatedAt` SHALL each be no more than 24 hours before the evaluation time. Stale findings SHALL fail closed.
2. THE window SHALL apply in NEW_Mode and in EXISTING_Mode, and again immediately before any later use of the findings.
3. A scan SHALL also be rejected when a required timestamp is missing, unparseable, or has no timezone, when either timestamp is more than five minutes in the future, when `imageScanCompletedAt` precedes the digest's `imagePushedAt`, or when the image is not `ACTIVE`.
4. In NEW_Mode the scan SHALL have completed at or after this build's push of the digest.
5. THE pipeline SHALL NOT approve findings outside the window and SHALL NOT rescan. A rescan needs `ecr:StartImageScan`, which this feature does not grant. An older image requires a new commit and build.
6. THE clock source SHALL be the Jenkins host clock in UTC, injected into the evaluation function for testing.
7. THE retained image `sha-f01d063` (scan completed 2026-11-27) is outside the window as of 2026-11-30 and SHALL NOT be accepted for reuse on that basis.

### Requirement 8: Immutable tag handling and trusted source linkage

1. THE pipeline SHALL resolve the remote state of the tag before building. If the tag does not exist, it SHALL run NEW_Mode. If it exists, it SHALL run EXISTING_Mode. Any lookup error or ambiguity SHALL fail the build.
2. EXISTING_Mode SHALL NOT approve an existing remote image because its tag matches.
3. EXISTING_Mode SHALL require all of: a verified Trusted_Source_Linkage for the digest; a successful pull and smoke test of the exact remote digest; the manifest and identity checks of Requirement 5; the Audit_Gate; and the Scan_Gate with the reuse freshness window.
4. OCI labels alone SHALL NOT be accepted as proof of provenance, because any principal that can push to the App_Repository can write any label. The `jenkins-ecr-pushers` group also holds the shared push policy, so Jenkins SHALL NOT be assumed to be the sole pusher.
5. THE Trusted_Source_Linkage SHALL bind the Image_Digest to the full 40-character commit, the `git rev-parse HEAD:ecs-application` tree hash, the build number, and the repository. It SHALL be written only after the NEW_Mode gates pass, by a principal with a write permission that the shared push policy and the `jenkins-ecr-pushers` group do not carry, and it SHALL be verified on reuse. The mechanism is a design decision: L1 is provisionally preferred for development and is NOT approved for implementation (see `design.md` section 8).
6. UNTIL a Trusted_Source_Linkage mechanism is implemented and verified, including a negative test in which an image pushed without a valid linkage record is rejected, EXISTING_Mode SHALL fail closed for every existing remote image.
7. IF the identity of an existing remote image cannot be established, THEN THE pipeline SHALL fail.
8. The pipeline SHALL disable concurrent builds and set a build timeout so that two builds cannot race on one tag.
9. A seven-character tag collision with a different commit SHALL fail through the linkage check.
10. An image that fails a gate SHALL remain in ECR under its immutable tag. Removing it is an Administrator action with explicit identifiers and is never done by Jenkins.

### Requirement 9: No exceptions or overrides

1. THE feature SHALL NOT provide any vulnerability exception, acknowledgement, approval-based override, skip flag, or parameter that lowers a gate.
2. THE ecs-continuous-deployment `Scan_Acknowledgement` mechanism is superseded and SHALL NOT be implemented.

### Requirement 10: Testing and evidence

1. Pure evaluation logic SHALL live in a standard-library script with unit tests that need no AWS access and no network, using sanitized fixtures.
2. THE unit tests SHALL cover at least: clean, HIGH and CRITICAL results; moderate-only audit; invalid JSON; truncated JSON; missing fields; negative, non-integer, boolean, and string counts; unknown severity; count versus findings mismatch; digest or repository mismatch; pagination token present; every non-`COMPLETE` status; pending then timeout; deadline enforcement with a hanging call; stale, future, missing, and reordered timestamps; non-`ACTIVE` image; manifest index versus single manifest; digest mismatch; the engine-mode identity table; and linkage present, missing, and mismatched.
3. THE fixture for a clean scan SHALL be derived from the observed `sha-f01d063` response, sanitized of account IDs.
4. THE acceptance results SHALL be recorded without account IDs, ARNs, or credentials.

### Requirement 11: Approval checkpoints and rollback

1. THE implementation SHALL stop for explicit approval at each checkpoint listed in `tasks.md` and SHALL NOT combine a read approval with a write approval.
2. THE feature SHALL document a rollback for every AWS or state change before that change is approved, as defined in `design.md`.

### Requirement 12: Documentation

1. THE feature SHALL document the Scan_Freshness_Policy, the linkage mechanism, the pusher-group risk, the limits of basic scanning (operating system packages, point-in-time results), and these future improvements: 12-character or full SHA tags, an approved rescan capability, repository push restriction, scheduled drift plans, and the deployment-phase Part A and Part B verifications.
