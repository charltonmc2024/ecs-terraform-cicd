# Implementation Plan: CI Security Gates and Immutable Image Rerun Safety

## Overview

Implements `requirements.md` and `design.md` in small, independently verifiable tasks. Labels: **[AGENT]** edits files and runs local checks only. **[ADMIN]** touches AWS, Jenkins, or Terraform state and is run by the Administrator or only after explicit approval.

## Safety rules

- No Terraform import, apply, or state change, no AWS write, no Jenkins build, no image push, no commit or push without a separate explicit approval for that exact action.
- Every Terraform plan uses `-target`, is saved outside the repository, and passes the allowlist check (design section 3.4). The Pending_IAM_Resources (already deployed, see requirements.md) are never altered.
- Never modify `ecr-push-policy-updated.json`, the Terraform_Profile, `ecs-terraform/*`, `ecs-application/*`, or `Jenkinsfile.terraform`.
- Never run `StartImageScan`. Never repeat the OCI experiments without approval.
- No account IDs, profile IDs, ARNs, or secrets in committed files.

## Approval checkpoints

| ID | Action |
|---|---|
| CP1 | Plan and specification approval (local file edits only) |
| CP2 | Read-only AWS calls and `terraform state list` (done for Task 1) |
| CP3 | `terraform plan` with state read and lock |
| CP4 | `terraform import` apply (state write) |
| CP5 | Apply of policy creation and profile update (AWS write) |
| CP6 | Live verification calls with Jenkins credentials (AWS read) |
| CP7 | Pull policy creation (AWS write), only if EXISTING_Mode is enabled |
| CP8 | Linkage mechanism creation (AWS write) |
| CP9 | Each Jenkins build trigger |
| CP10 | Each Git commit and push |

## Tasks

- [x] 1. [ADMIN] Read-only evidence collection (CP2, completed)
  - Profiles, retained image metadata, scan response, raw manifest, state addresses collected outside the repository.
  - _Requirements: 2, 5, 6, 7_

- [ ] 2. [AGENT] Security specification work (corrections applied, awaiting final review)
  - Create this spec. Amend `ecs-continuous-deployment` to remove the scan acknowledgement and exception mechanism.
  - Acceptance: D1 and D6 approved, D4 and D5 reconciled, D2 pending. Review of the linkage comparison and the D3 evidence results.
  - _Requirements: 6, 7, 8, 9_

- [ ] 3. [ADMIN] Read-only host and linkage pre-flight (CP2)
  - D3 commands (IAM group, policy entities, ECR repository policy) were prepared for the Administrator in the Task 2 correction report. Their results are required before the linkage decision.
  - Docker engine mode and image identity fields on the Jenkins host, using a local image only (`docker info`, `docker image inspect`). No AWS calls.
  - Membership and attached policies of `jenkins-ecr-pushers`, and the App_Repository's repository policy.
  - Acceptance: results recorded without account IDs. The design section 5 table is confirmed or corrected.
  - _Requirements: 5.1, 8.4, 8.5_

- [ ] 4. [AGENT] Gate library and unit tests
  - Create `release/ci_gates.py` (`npm-audit-evaluate`, `scan-evaluate`, `manifest-check`, `identity-check`, `freshness-check`) and `release/tests/test_ci_gates.py` with sanitized fixtures, including one derived from the observed `sha-f01d063` scan.
  - Acceptance: `python3 -m unittest discover release/tests` passes. Deadline tests use an injected clock.
  - _Requirements: 4, 5, 6, 7, 10_

- [ ] 5. [AGENT] IAM Terraform code (no plan, no AWS)
  - New files in `iam-policies/jenkins/dev/`: managed scan-read policy, import-faithful profile with `prevent_destroy`, variables for the repository name and the profile ID and name. Pull policy is written but not planned.
  - Acceptance: `terraform fmt -check` and `terraform validate` pass. No hardcoded account ID or ARN in new files. No edit to existing files except `variables.tf`.
  - _Requirements: 2_

- [ ] 6. [ADMIN] Targeted import plan and import (CP3, CP4)
  - Saved plan outside the repository, allowlist check, zero-diff review, then import on approval.
  - Acceptance: state contains the profile. `get-profile` is unchanged. Terraform_Profile hash unchanged. Jenkins policy resources absent from the plan.
  - _Requirements: 2.4, 2.6, 2.8, 2.9_

- [ ] 7. [ADMIN] Baseline permission verification (CP6)
  - Positive call on `sha-f01d063` as Jenkins before the change, expecting an access denial.
  - _Requirements: 3.1, 3.2_

- [ ] 8. [ADMIN] Add the managed policy to the profile (CP3, CP5)
  - Targeted plan and apply. Re-verify per Requirement 3, including `get-profile` comparison.
  - Acceptance: the positive call succeeds with `COMPLETE`. Policy inspection and simulation show no `StartImageScan` and no `-api` repository access.
  - _Requirements: 2.2, 3_

- [ ] 9. [AGENT] Jenkinsfile gates before push
  - Options, clean-tree check, stage split, Audit_Gate, library self-test stage, Resolve Remote Image State with EXISTING_Mode failing closed.
  - Acceptance: `Jenkinsfile` has no change to the existing push, retry, or digest logic beyond the design. Local syntax review passes.
  - _Requirements: 4, 8.1, 8.6, 8.8_

- [ ] 10. [AGENT] Jenkinsfile identity and Scan_Gate
  - Engine-aware identity, smoke test by local identity, post-push checks, Scan_Gate with the deadline, archive of `image-identity.json`. Requires Tasks 3, 4, and 8.
  - _Requirements: 5, 6, 7_

- [ ] 11. [ADMIN] First NEW_Mode build and negative checks (CP9)
  - One build of a new commit. Local negative run of the Audit_Gate against a fixture project with a known HIGH advisory.
  - _Requirements: 4, 5, 6, 10_

- [ ] 12. [AGENT] and [ADMIN] Linkage mechanism and EXISTING_Mode (decisions D1, D2; CP7, CP8)
  - Implement the approved linkage option, the pull policy, EXISTING_Mode verification, and the forged-record negative test.
  - Until this task is verified, EXISTING_Mode stays fail-closed.
  - _Requirements: 8_

- [ ] 13. [AGENT] Runbook and future improvements
  - `release/docs/ci-security-gates-runbook.md`: IAM procedure, verification steps, rerun procedure, rollback, freshness policy, pusher-group risk, future improvements.
  - _Requirements: 11, 12_

- [ ] 14. [DEFERRED] Inline policy removal and role attachment of the managed policy
  - Out of scope for this phase. Needs a separate approval.
