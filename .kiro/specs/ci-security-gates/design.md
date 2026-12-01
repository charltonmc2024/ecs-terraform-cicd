# Design Document: CI Security Gates and Immutable Image Rerun Safety

Status: D1 (24-hour freshness) and D6 (conditional import) approved. D2 (linkage) has L1 provisionally preferred and is not approved for implementation. Nothing here has been implemented.

## 1. Overview

```text
Checkout -> clean-tree check -> npm ci -> Audit_Gate -> build -> Resolve Remote Image State
   NEW_Mode:      build -> smoke test by local identity -> push -> identity checks -> Scan_Gate -> write linkage -> archive
   EXISTING_Mode: (fail closed until linkage is verified) -> linkage -> pull digest -> smoke test digest -> identity checks -> Audit_Gate -> Scan_Gate (reuse window)
```

Pure decision logic lives in `release/ci_gates.py` (standard library only, no AWS calls, no network). The Jenkinsfile runs the AWS CLI and Docker commands and pipes their JSON into the script. This follows the existing shell-plus-`python3` pattern and keeps every rule unit-testable. The script is separate from the planned `release/release_guard.py` of the deployment spec.

## 2. Evidence summary and its use

| Fact (source class) | Design consequence |
|---|---|
| Push_Profile has one managed session policy and no inline policy (observed) | The profile can be restored exactly from the pre-change snapshot. The new ARN is appended, never replacing. |
| Both profiles have three attribute mappings and empty tags (observed) | The documented `aws_rolesanywhere_profile` has no mapping argument. Attribute mappings are outside Terraform's view. Every apply is followed by a `get-profile` comparison (Requirement 2.9). |
| No `requireInstanceProperties` value is returned (observed) | Leave the argument unset. A zero-diff import plan confirms the provider agrees. |
| `sha-f01d063` is a single OCI manifest whose raw bytes hash to the digest (observed) | The byte-hash check is adopted as a required identity check. |
| Scan `COMPLETE`, empty counts, empty findings, both timestamps present, no token (observed) | An empty counts object is valid for a clean `COMPLETE` scan. Fixtures derive from it. |
| Scan finished nine seconds after the push (one observation) | The 300-second deadline is ample. One sample does not justify a shorter limit. |
| Scan is three days old at 2026-11-30 (observed) | It fails the approved 24-hour window. `sha-f01d063` cannot be reused on its scan. |
| Default build yields an index with attestation, `--provenance=false` yields a single manifest that scans (reported, historical) | The manifest check rejects any index. No new experiment is run. |
| The shared push policy is also attached to `jenkins-ecr-pushers` (reported) | Labels and tags cannot prove who built an image. See section 8. |
| Terraform state holds the role, the push policy and attachment, the inline policy and the data role. The profile and the networking, tag-management and routing resources were absent when observed (historical; all four policy pairs are now verified as deployed) | The profile is a new import. The Jenkins policy resources are not altered by this feature. |

## 3. IAM design

### 3.1 New resources (all in `iam-policies/jenkins/dev/`, new files only)

- `aws_iam_policy.jenkins_ecr_scan_read_managed`: name `JenkinsECRScanReadDevManagedPolicy`; one statement, `ecr:DescribeImageScanFindings`, resource from `data.aws_ecr_repository.app` (name from a variable). No literal account ID or ARN.
- `aws_rolesanywhere_profile.jenkins_ecr_push`: imported. Arguments set to the observed values: `name`, `role_arns` (the existing role through a reference), `managed_policy_arns` (the existing push policy through a reference), `duration_seconds = 3600`, `enabled = true`, `accept_role_session_name = false`. No `session_policy`. No tags. `lifecycle { prevent_destroy = true }`. The profile ID comes from a variable with no default, supplied at plan time and never committed.
- Design only until approved: `aws_iam_policy.jenkins_ecr_pull_managed` (`JenkinsECRPullDevManagedPolicy`, `ecr:GetDownloadUrlForLayer` on the App_Repository) with a role attachment and a profile entry.

### 3.2 Why the pull policy is needed

`ecr-push-policy-updated.json` grants `BatchCheckLayerAvailability` and `BatchGetImage` but not `GetDownloadUrlForLayer`. A `docker pull` of the exact remote digest would be denied. Because the shared policy is not modified, a separate policy is the only route. It is created only if EXISTING_Mode is enabled (Requirement 2.5).

### 3.3 Import and migration sequence

| Step | Change | Approval | Verification |
|---|---|---|---|
| M0 | Save the observed profile JSON outside the repository | done | `get-profile` hash recorded |
| M1 | Import with the exact live configuration. The saved targeted plan must show one import and ZERO changes to the profile | CP4 (state write) | zero-diff plan, allowlist check, full `get-profile` JSON before and after (only `updatedAt` may differ) |
| M2 | Create `JenkinsECRScanReadDevManagedPolicy` and append its ARN to the profile | CP5 (AWS write) | plan shows one create and one in-place update of the profile. Before and after `get-profile` documents are compared in full: only `managedPolicyArns` (new ARN appended, original preserved) and `updatedAt` may differ. All three attribute mappings, duration, flags, and role ARNs must be identical. |
| M3 | Live positive check as Jenkins on `sha-f01d063` | CP6 | success, `COMPLETE` |
| M4 | Policy inspection and simulation for the negatives | none (reads) | Requirement 3.4 |
| M5 (deferred) | Attach the managed policy to the role, later remove the inline policy | separate approvals | not in this phase |

The inline `JenkinsECRScanReadDevPolicy` stays. With it in place, the role side already allows the action, so M2 alone fixes the session side.

### 3.4 Allowlist check

The saved plan is converted with `terraform show -json` and checked by a script: every `resource_changes` address and action must be in the allowlist for that step. Step allowlists:

- M1: `aws_rolesanywhere_profile.jenkins_ecr_push` import only, no change.
- M2: `aws_iam_policy.jenkins_ecr_scan_read_managed` create and `aws_rolesanywhere_profile.jenkins_ecr_push` update.

Reject any `aws_iam_policy.jenkins[...]`, `aws_iam_role_policy_attachment.jenkins[...]`, and any delete, replace, or unlisted address.

### 3.5 Rollback

| Change | Rollback |
|---|---|
| M2 | Restore the saved profile ARN list through Terraform, or an Administrator `update-profile` with the saved list. Then remove the new policy with a separate targeted, allowlisted plan. |
| M1 | `terraform state rm` of the profile address (a state write, separate approval). The live profile is untouched. |
| Attribute mappings lost or changed by an apply | Stop. Restore the three observed mappings from the saved `get-profile` snapshot with the Roles Anywhere `put-attribute-mapping` operation (Administrator, separate approval), then re-compare the full document. |
| Jenkinsfile and scripts | `git revert`. |
| A failed-gate image | Administrator `batch-delete-image` with explicit identifiers. |

## 4. Audit_Gate

`npm audit --audit-level=high --json` runs in `ecs-application/` after `npm ci`, under a stage timeout. `ci_gates.py npm-audit-evaluate` reads the exit status and JSON and passes only when the exit status is 0, `auditReportVersion` and `metadata.vulnerabilities` exist, no top-level `error` exists, each count is an `int` (not `bool`) and at least 0, and `high + critical == 0`. A top-level registry or transport error allows exactly one retry. There is no allowlist file and no exception input.

## 5. Image identity

The pipeline never equates the local image ID with the manifest digest. It records `docker info` mode first.

| Engine mode (from `docker info`) | Local identity | Required comparison |
|---|---|---|
| containerd image store (`io.containerd.snapshotter.v1`) | `docker image inspect` descriptor: media type and digest | Descriptor media type is the OCI image manifest and its digest equals the ECR digest. A descriptor that is an index fails. |
| Classic graph driver | `.Id` is the config digest | `.Id` equals `config.digest` of the ECR manifest, and the pushed digest is taken from `RepoDigests` |
| Anything else or fields missing | none | fail |

Common checks after the push: `RepoDigests` for the ECR repository equals the `describe-images` digest, `sha256(raw batch-get-image manifest) == digest`, and the manifest is a single image manifest (`mediaType` is an OCI or Docker image manifest, no `manifests` key, `config` present, `layers` non-empty). The smoke test runs a container from the recorded local identity and compares the container's reported image with it, then re-reads the identity afterward. Task 3 of `tasks.md` verifies the actual mode on the Jenkins host. The table is not assumed to hold until then.

## 6. Scan_Gate

### 6.1 Deadline and call limits

```text
deadline = monotonic() + 300
loop:
  remaining = deadline - monotonic(); if remaining <= 0: FAIL (timeout)
  run AWS CLI with --cli-connect-timeout 10 --cli-read-timeout min(30, ceil(remaining)) and an outer `timeout` of min(35, ceil(remaining)) seconds
  evaluate; on PENDING sleep min(15, remaining)
```

A hung call is killed by the outer `timeout` and counts as an error, so no call can run past the deadline. No Jenkins parameter changes these values.

### 6.2 Evaluation (`ci_gates.py scan-evaluate`), exit codes

| Exit | Meaning |
|---|---|
| 0 | pass |
| 10 | pending (`IN_PROGRESS`, `ScanNotFoundException`) |
| 1 | HIGH or CRITICAL present |
| 2 | invalid, error, stale, or anything unrecognized |

Validation order: well-formed JSON object; no `nextToken` key at any depth; repository and digest equal the request; status string known; if `COMPLETE`, `imageScanFindings` present with both timestamps; `findingSeverityCounts` is an object whose keys are in `CRITICAL, HIGH, MEDIUM, LOW, INFORMATIONAL, UNDEFINED` and whose values are `int` (rejecting `bool`, floats, strings, negatives); `findings` is a list whose entries have a known severity; for each severity the count equals the number of entries; freshness (section 7); then HIGH and CRITICAL equal zero. Unknown severity names, extra severities, and inconsistencies fail closed. `UNDEFINED` and `INFORMATIONAL` do not block but are printed.

### 6.3 Pagination

The gate uses the AWS CLI's default pagination only. It never uses `--no-paginate` or `--max-items` for the gate, because those can leave a token or truncate. The evidence response was fetched with `--no-paginate`, so the first gate run records whether the default-pagination output has the same shape. The evaluator rejects any response that still carries a token and compares counts to the merged findings list.

## 7. Scan_Freshness_Policy (APPROVED, D1)

Inputs: `now` (UTC, injected), `imageScanCompletedAt`, `vulnerabilitySourceUpdatedAt`, `imagePushedAt`, `imageStatus`.

| Rule | NEW_Mode | EXISTING_Mode |
|---|---|---|
| Timestamps present, timezone-aware, parseable | required | required |
| Neither timestamp is more than 5 minutes after `now` | required | required |
| `now - imageScanCompletedAt <= 24 hours` | required | required |
| `now - vulnerabilitySourceUpdatedAt <= 24 hours` | required | required |
| `imageScanCompletedAt >= imagePushedAt` | required | required |
| `imageScanCompletedAt >= this build's push time` | required | not applicable |
| `imageStatus == ACTIVE` (from `describe-images`) | required | required |

Consequences: `sha-f01d063` (scan completed 2026-11-27) is outside the window as of 2026-11-30, so it cannot be reused on its existing scan. ECR basic scanning exposes no expiry time, so the 24-hour age is the expiry rule. Findings cannot be refreshed without `ecr:StartImageScan`, which this feature does not grant. An older image needs a new commit and build. The window is a constant in `release/ci_gates.py`, not a pipeline parameter.

## 8. Trusted source linkage (L1 provisionally preferred, NOT approved)

### 8.1 Why labels fail

An OCI label is written by the pusher. Any member of `jenkins-ecr-pushers` (membership unverified) or any principal holding the shared push policy can push an image whose labels claim any commit. The seven-character tag adds no proof.

### 8.2 Required properties

1. The record binds digest, full commit, tree hash (`git rev-parse HEAD:ecs-application`), build number, and repository.
2. It is written only after every NEW_Mode gate passes.
3. Its write permission is not part of `JenkinsECRPushDevPolicy` and not held by `jenkins-ecr-pushers`.
4. It is verified on every reuse, with the current checkout's commit and tree hash.
5. A negative test proves an image without a valid record is rejected.

### 8.3 Comparison

| | L1: SSM parameter ledger | L2: L1 plus KMS signature | L3: AWS Signer / Notation signature | L4: ECR repository policy restricting pushers |
|---|---|---|---|---|
| Trust boundary | IAM write permission on one parameter path | IAM plus a KMS key policy | Signing profile and trust policy | Repository policy on `PutImage` and related push actions |
| Who can write | Jenkins CI role only, through a new narrow policy | Jenkins role holds `kms:Sign`. Parameter write as L1 | Principal with signer permission plus ECR push for the signature artifact | Repository policy allows push for the Jenkins role only (an explicit Deny for other principals overrides the group's identity allow) |
| Binds digest to commit and tree | Yes, in the record | Yes, signed | Yes, if the signed payload includes them | No. It narrows who can push but records nothing about source |
| Tamper resistance | IAM only. Parameter version history shows changes. Not cryptographic. Write-once is client behavior, because IAM cannot distinguish a first write from an overwrite | Strong. An edited record fails verification unless the attacker holds `kms:Sign` | Strong, standard artifact signatures | IAM and policy admins only |
| Residual risk | Compromise of the Jenkins role or its certificate, and of administrators. CloudTrail is off in the local dev settings, so history is limited to SSM versions | Compromise of the Jenkins role still signs a false record. Key administration | New tooling on the Jenkins host and its supply chain. Complexity | A bad deny can lock out legitimate pushers. The repository is owned by the backend module. Jenkins compromise remains. Does not prove which commit was built |
| New permissions | `ssm:PutParameter`, `ssm:GetParameter` on the path, on role and profile | L1 plus `kms:Sign`, `kms:GetPublicKey` or `kms:Verify` | Signer and ECR permissions, tooling | Repository policy only |
| Cost | Standard-tier parameters: no charge expected, to be confirmed against current pricing | Customer-managed KMS key (monthly charge plus request fees). The project rules require a clear requirement first | Per-signature charge may apply, to be confirmed | None |
| New paid service | No | Yes | Likely | No |

Assessment: L1 is the lightest option that separates the record writer from the pushers. L4 is a useful complement later but is not a linkage record. L2 and L3 add paid services or tooling and need explicit approval, so they are out of reach in this phase. L1 is provisionally preferred and is NOT approved for implementation.

Until a mechanism is approved, implemented, and verified (including the forged-image negative test), EXISTING_Mode fails closed. The first pipeline version implements that branch only.

### 8.4 Read-only evidence still needed (commands approved for the Administrator to run)

Membership and policy attachments of `jenkins-ecr-pushers`, every entity holding `JenkinsECRPushDevPolicy`, and the ECR repository policy. The commands are given in the task report and are not run by the agent.


## 9. Pipeline changes (`Jenkinsfile`)

- `options { disableConcurrentBuilds(); timeout(...) }`.
- Clean-tree check, full commit and tree hash capture. The seven-character tag logic is unchanged.
- Stage split: `Install Dependencies`, `NPM Audit Gate`, `Build Next.js`.
- `Resolve Remote Image State` using `describe-images` (existing `ecr:DescribeImages`).
- NEW_Mode: build with `--provenance=false` (already present), identity capture, smoke test by local identity, push (existing retry logic kept), identity and manifest checks, Scan_Gate, linkage write (when L1 exists), archive `image-identity.json` (no secrets).
- EXISTING_Mode: fail closed with a clear message until section 8 is implemented and verified.
- Registry and repository names are defined once in `environment {}`. The literal values already in the file are not otherwise changed in this phase.

## 10. Test plan summary

Unit tests (`release/tests/test_ci_gates.py`, `unittest`): the full list is in Requirement 10.2. Deadline tests use an injected clock and a fake runner that blocks. Integration checks run only with approval: the positive live permission call, the first NEW_Mode build, and, only after section 8 exists, the EXISTING_Mode rerun and its forged-record negative test.

## 11. Decisions

| ID | Status |
|---|---|
| D1 | APPROVED: 24-hour maximum, both timestamps, stale findings fail closed (section 7). |
| D2 | PENDING: L1 provisionally preferred, not approved for implementation (section 8.3). |
| D3 | APPROVED as a design: read-only IAM group and repository policy checks. Results pending from the Administrator. |
| D4 | CLOSED: no filled-in OCI results record exists in the repository (see `requirements.md`, Evidence base). Part A formal completion stays unestablished. |
| D5 | CLOSED for documentation: the flag was approved, implemented, committed (`98cacc0`), and tested. Part A gate completion is not claimed. Reconciled in `ecs-continuous-deployment`. |
| D6 | CONDITIONALLY APPROVED: import with zero-change plan, certificate attribute mappings preserved, full before and after profile comparison on every approved apply. |
