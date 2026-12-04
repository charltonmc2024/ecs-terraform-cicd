# Design Document

> **Amendment A3 (Terraform ownership, 2026-12-04).** The administrator decided (D-A of `.kiro/specs/independent-release-coordination`) that Terraform owns the ECS task definitions and the application image versions, and that any deployment requires a manually approved `terraform apply`. As a result Track B (the ECS-native Release_Track), Requirement 7 and its `lifecycle.ignore_changes`, the Release_Role, the guard script `release/release_guard.py` and the tasks that implement them are **withdrawn and must not be implemented**. The Terraform code has no `ignore_changes`, and none is to be added. Track A (the Infrastructure_Track) is the governing model, as in `.kiro/specs/05-cicd`. The approval gate, deployment health verification and rollback ideas stay as input for a later specification of the manual apply and its post-apply verification. Controls that belong to CI (`.kiro/specs/ci-security-gates`) are unaffected. The rest of this document is kept for history and is not an implementation plan where it conflicts with this amendment.


> Status: planned work. See the "Implementation status" table in `requirements.md` for what is implemented.

> **Amendment A1 (fail-closed vulnerability gates).** The typed Scan_Acknowledgement, the `SCAN_ACK` input parameter, the `RELEASE_SCAN_WAIT_MIN` parameter, the guard subcommands `evaluate-scan`, `check-scan-ack`, `scan-wait-minutes` and the HIGH-only advisory behavior are SUPERSEDED. HIGH or CRITICAL findings, and any incomplete, invalid, stale, or unavailable scan, abort the release with no acknowledgement path. The scan wait is a fixed 5-minute elapsed-time deadline. Validation, freshness, pagination, and identity rules are defined in `.kiro/specs/ci-security-gates/design.md`. Wherever this document still mentions an acknowledgement or an exception, this amendment overrides it.

## Overview

This design implements **Phase 1 - Development Continuous Deployment** for the Next.js ECS Fargate service in `ecs-terraform/envs/dev`. It is the design for `requirements.md` in this spec directory. Nothing described here is implemented yet. Requirements 17.1 and 17.2 forbid changes to the Jenkinsfile, Terraform modules, and IAM policies until this design is approved and implementation starts.

Two tracks are kept apart:

- **Infrastructure_Track (Track A).** Terraform creates and changes infrastructure. The Administrator reviews a complete plan and runs `terraform apply` manually. Jenkins never applies or destroys. `Jenkinsfile.terraform` stays unchanged (init, validate, plan only).
- **Release_Track (Track B).** After the existing CI stages, the root `Jenkinsfile` runs additive stages that register one new task definition revision (the live revision with only the container image replaced by a digest-pinned reference), wait for administrator approval, update the Next.js service, and verify the result. The Release_Track runs no Terraform command and has no access to Terraform state, the backend bucket, `backend.config`, or tfvars.

**The release pipeline performs no `terraform plan`, `terraform apply`, or `terraform destroy`, and has no Terraform state access.** The Release_Role has no S3 state permissions, and the release stages never receive the `ecs-dev-terraform-backend` or `ecs-dev-terraform-tfvars` credentials.

### Design decisions at a glance

| Topic | Decision | Requirement |
|---|---|---|
| Release mechanism | ECS-native: `describe-services` → `describe-task-definition` → `register-task-definition` → `update-service` | 5, 6 |
| Image reference | `<repository_url>@sha256:<digest>`; the `sha-<7hex>` tag is metadata only | 3, 6 |
| Baseline | Live task definition referenced by the service (resolves N2) | 5 |
| Guard logic | One stdlib-only Python 3 script, unit and property tested, invoked from the Jenkinsfile (implementation phase) | 4, 5, 10, 11 |
| Approval | Scripted `input` with `submitter` from a global variable, after the diff, before any write | 10 |
| Rollback | Circuit breaker first; manual administrator-run CLI runbook using the same guard script (resolves N9, RESOLVED) | 12 |
| Contract | Non-secret JSON in the repo with real dev values (names and patterns, no account IDs), verified at runtime against live ECS, ECR, and the Jenkins configuration on every release (resolves N10, RESOLVED) | 5 |
| Digest form | One canonical form `sha256:` + 64 lowercase hex, produced by one normalize function used by CI export and CD | 3, 6, 11 |
| Terraform boundary | `ignore_changes` on task definition `container_definitions` and service `task_definition`, `desired_count`; circuit breaker enabled; `skip_destroy = true` (provider support verified) | 7, 12 |
| Circuit breaker | Enabled with rollback on the live service is a release precondition; otherwise abort before any write (RESOLVED) | 12 |
| Concurrency | `disableConcurrentBuilds()` plus a pre-deployment baseline recheck after approval and before any write (RESOLVED) | 5, 10 |
| IAM | New `JenkinsEcsReleaseDevRole`, separate Roles Anywhere profile and certificate CN; `JenkinsECRPushDevRole` unchanged; every pipeline AWS call is mapped to an allowed action and simulated | 13 |
| CI changes | Exactly two approved changes to existing CI: (a) the digest export line, (b) `--provenance=false` on the existing `docker build`, conditional on the Manifest_Verification (Requirement 22) | 1, 22 |
| Vulnerability scan gate | Read-only ECR basic scan findings read by digest. HIGH or CRITICAL findings, an incomplete, invalid, stale, or unavailable scan, or a timeout fail closed. No acknowledgement or exception exists. Fixed 5-minute elapsed-time deadline (amendment A1, `ci-security-gates`) | 18 |
| Failure and E2E testing | Phase 1 acceptance test plan (14 Administrator-run scenarios) plus a controlled IAM negative test, complementing policy simulation | 13, 19, 20 |
| Dev cost | One Next.js task in steady state, no new paid service, `desired_count`, `min_capacity`, and `max_capacity` all 1 (N11, RESOLVED) | 21 |

### Ownership boundary

| Attribute | Owner | Notes |
|---|---|---|
| VPC, subnets, NAT, endpoints, security groups | Terraform (Administrator apply) | Release_Role has no access |
| ALB, listener, target group, CloudFront, VPC Origin | Terraform | Release only reads target health |
| ECS cluster | Terraform | |
| ECR repositories, lifecycle policies, `force_delete=false` | Terraform | Release_Role is read-only on the app repo |
| ECS IAM roles | Administrator (`iam-policies/ecs-roles/dev`) | Read through data sources |
| Task definition family existence, CPU, memory, roles, secrets, env, ports, logs | Terraform (intentional changes only) | Validated by the Configuration_Contract |
| Next.js container **image** in the live task definition | Jenkins Release_Track | Terraform ignores `container_definitions` after creation |
| Service `task_definition` reference | Jenkins Release_Track | Terraform ignores it after creation |
| Service `desired_count` | Administrator via documented procedure, and Application Auto Scaling at runtime | Terraform ignores it; Release_Track never changes it |
| Autoscaling target and policy | Terraform | `autoscaling.tf`; Release_Role denied |
| Circuit breaker setting | Terraform | Only automatic rollback mechanism |
| API service and task definition | Terraform, out of scope | Release_Role denied |
| Terraform state (`ecs-dev/terraform.tfstate`) | Administrator and `Jenkinsfile.terraform` plan job | Not reachable from release stages |

## Architecture

### Two tracks

```mermaid
flowchart LR
    subgraph A[Infrastructure_Track - manual apply]
        TF[Administrator: terraform fmt/init/validate/plan] --> REV[Review full plan] --> APPLY[Administrator: terraform apply saved plan]
        JT[Jenkinsfile.terraform<br/>init, validate, plan only] -.optional plan review.-> REV
    end
    subgraph B[Release_Track - root Jenkinsfile]
        CI[CI stages unchanged<br/>JenkinsECRPushDevRole] --> PRE[Release Preconditions] --> BASE[Capture baseline] --> CON[Contract validation] --> CAND[Build candidate and diff] --> APR[Approval] --> REG[Register and update service] --> VER[Verify]
    end
    APPLY -->|creates healthy service once| PRE
    ECR[(ECR app repo)] --> CI
    CI -->|digest| PRE
    VER --> ECS[(ECS app service)]
    APPLY --> ECS
```

### Pipeline stage flow

```mermaid
flowchart TD
    A[Checkout SCM] --> B[Verify Checkout] --> C[Build Next.js] --> D[Prepare Image Tag] --> E[Build Docker Image] --> F[Docker Smoke Test] --> G[AWS Authentication] --> H[Push Docker Image to ECR<br/>+ export IMAGE_DIGEST] --> I[Prepare Terraform Image Tag]
    I --> R0{main branch and<br/>CI succeeded?}
    R0 -- no --> END1[Skip release stages]
    R0 -- yes --> R1[Release Preconditions]
    R1 --> R2[Capture Live Baseline<br/>record Previous_Known_Good_Revision]
    R2 --> R3[Validate Configuration_Contract]
    R3 --> R4[Build Candidate and Diff<br/>no registration]
    R4 --> R5{image equal?}
    R5 -- yes --> R8[Verify]
    R5 -- no --> RS[Scan Gate - read only, fail closed<br/>ECR scan findings by digest<br/>HIGH, CRITICAL, stale, or unknown blocks]
    RS --> R6[Release Approval<br/>input, submitter, 60 min<br/>shows baseline identity, hash, scan summary]
    R6 -- rejected or timeout --> ABORT[Abort, no write]
    R6 -- approved --> RC[Pre-Deployment Concurrency Check<br/>re-describe, re-validate, compare to approved baseline]
    RC -- baseline changed --> ABORT2[Abort, no write]
    RC -- unchanged --> R7[Register and Update Service]
    R7 --> R8
    R8 -- pass --> OK[SUCCESS]
    R8 -- fail --> DIAG[Failure Diagnostics] --> FAIL[FAIL build, no auto rollback]
```

### Release sequence

```mermaid
sequenceDiagram
    participant J as Jenkins
    participant G as release_guard.py
    participant ECR as ECR
    participant ECS as ECS
    participant ELB as ELBv2
    participant Adm as Administrator
    J->>ECR: describe-images (tag) -> digest
    J->>G: check tag format, digest equality
    J->>ECS: describe-services
    J->>G: check preconditions and scope
    J->>ECS: describe-task-definition (service revision)
    J->>J: record and archive previous ARN
    J->>G: validate contract, build candidate, diff
    J->>Adm: input (tag, digest, baseline ARN, revision, content hash, diff)
    Adm-->>J: approve
    J->>ECS: describe-services, describe-task-definition (recheck)
    J->>ECR: describe-images (recheck tag to digest)
    J->>G: validate contract, compare-baseline, check-approver
    J->>ECS: register-task-definition (candidate, tags)
    J->>ECS: update-service (cluster, service, new ARN only)
    loop until timeout
        J->>ECS: describe-services, list-tasks, describe-tasks
        J->>ELB: describe-target-health
    end
    J->>G: evaluate verification
```

### Role usage by stage

| Stages | AWS profile | Role |
|---|---|---|
| Checkout through Push Docker Image to ECR, Prepare Terraform Image Tag | `jenkins-rolesanywhere` | `JenkinsECRPushDevRole` (unchanged) |
| Release Preconditions through Verify, Failure Diagnostics | `jenkins-rolesanywhere-release` (proposed) | `JenkinsEcsReleaseDevRole` (new) |
| Jenkinsfile.terraform plan job | existing credentials | unchanged |

Release stages use `withEnv` to set `AWS_PROFILE=jenkins-rolesanywhere-release` with the same `AWS_CONFIG_FILE=/var/lib/jenkins/.aws/config`. The Administrator adds that profile to the config file on the Jenkins host. The profile references the Roles Anywhere trust anchor, profile, and role ARN and a separate certificate with a distinct CN. No credential value appears in the repository or logs.

## Components and Interfaces

### 1. Jenkinsfile changes (additive)

There are exactly two approved changes to existing CI stages: (a) exporting the digest and (b) adding `--provenance=false` to the existing `docker build` (see "Single-manifest image build" below, conditional on Requirement 22). Everything else is new stages after `Prepare Terraform Image Tag`.

**Canonical digest form (one definition for CI and CD).** The canonical digest is the string `sha256:` followed by exactly 64 lowercase hexadecimal characters, matching `^sha256:[0-9a-f]{64}$`. The existing CI check uses `^sha256:[0-9a-fA-F]{64}$`, which also accepts upper-case hex. ECR returns lower-case, but CI and CD must not depend on that. The design keeps the CI regex exactly as is (so the verification behavior, the exit code, and the error message do not change) and adds the canonicalization after the check passes. The release guard exposes one function, `normalize_digest(value)`, which strips surrounding whitespace, requires the `sha256:` prefix (lower-case) and exactly 64 hex characters of either case, and returns the lower-cased form. It raises an error for anything else. Every digest comparison in CI export, ECR tag lookup, and ECS `imageDigest` verification calls this one function, so a digest is never compared as raw text.

**Digest export (CI change (a) of two).** At the end of the `sh` block in `Push Docker Image to ECR`, after the existing digest regex check passes and the `Verified ECR image digest` line is printed, one added command writes the canonical digest to a workspace file: `printf '%s' "$IMAGE_DIGEST" | tr 'A-F' 'a-f' > .release/image-digest.txt`. Only the hex letters can be upper-case, and the `sha256:` prefix is already lower-case by the regex, so `tr` on `A-F` produces the canonical form. In a following `script` step, the pipeline reads the file and calls `release_guard.py normalize-digest` to validate it again (defense in depth) before setting `env.IMAGE_DIGEST`. The shell variable `IMAGE_DIGEST` stays as is. The duplicate-tag lookup, the skip-push branch, the push retry loop, the `RETRY_STATUS` handling, and the regex check keep their exact code and exit codes. The new line runs after all of them and cannot change their outcome. The added code is `mkdir -p .release && printf ... > .release/image-digest.txt || { echo "ERROR: could not record verified digest"; exit 1; }`, so a write failure fails the stage regardless of the shell's `-e` setting (this is an explicit error exit, not failure suppression). This resolves Requirement 3, criteria 2 and 3. A test compares the stage text before and after the change and permits only the added line (and, in the Build Docker Image stage, only the `--provenance=false` option).

**Single-manifest image build (CI change (b) of two, Requirement 1.6 to 1.8).** In the `Build Docker Image` stage the existing line `docker build -t "$IMAGE_NAME" .` becomes `docker build --provenance=false -t "$IMAGE_NAME" .`. No other line of that stage changes.

*Root cause.* The Jenkins host runs Docker Engine 29.9.3 with the containerd image store (snapshotter) and buildx 0.38.1. This combination adds a provenance attestation to every build by default. The pushed tag therefore resolves to an OCI image index with two children: the `linux/amd64` image manifest and an attestation manifest with platform `unknown/unknown`. ECR basic scanning does not scan such an index (`describe-image-scan-findings` returns `ScanNotFoundException`). The existing tags `sha-6dda6c5` and `sha-4864693` are indexes of this kind. ECR tags are immutable in dev, so they cannot be rewritten, and a single-manifest image needs a new commit (Requirement 22, criterion 14). The index digest is also not the digest of the image manifest, which would make the digest-pinned deployment and the ECS `imageDigest` comparison ambiguous.

*Effect.* With the flag the tag resolves directly to one image manifest. The tag digest, the ECR digest, the pushed digest, and (to be proven by Part B) the digest ECS reports are then the same value, so `normalize-digest` and `check-digest` stay unchanged. The CI smoke test and a local `docker run` are unaffected, because the flag changes only the attestation that is pushed, not the image content or how it is loaded locally. Duplicate-tag detection, the push retry loop, and the digest regex verification keep their code and exit codes. The CI-unchanged test (Testing Strategy) permits exactly the two changes.

*Alternatives.* (1) The environment variable `BUILDX_NO_DEFAULT_ATTESTATIONS=1`: rejected for Phase 1 because it is less explicit in the Jenkinsfile and depends on the host or job environment. (2) Tolerate indexes and have the guard resolve the `linux/amd64` platform manifest digest: the fallback if Requirement 22 fails. It needs `ecr:BatchGetImage` for the Release_Role, still leaves the scan gate without scan data for indexes, and would need a design revision first.

*Gating.* The change is made only after Part A of the Manifest_Verification passes (Requirement 1.8). Part B (ECS) needs a running service, so the recommended sequence is in the Implementation Order: make the CI changes first, build a new commit through CI only, provision with that post-fix image, then run Part B before the Verify logic is finalized. If Part B fails, the design is revised before the Verify stage is implemented (Requirement 22.13). Amendment A1 note: the flag was added to the Jenkinsfile (commit `98cacc0`, 2026-11-26) and tested before the Part A record existed. The gate is therefore recorded as unverified, not as passed. The record of Part A is still required before Task 1.

**Pipeline options (RESOLVED).** `disableConcurrentBuilds()` serializes runs of the pipeline job, which also serializes the release (Requirement 10.10). The Lockable Resources plugin is not assumed. Trade-off: it serializes CI as well, which is acceptable for a single-service dev project. It does not serialize against the Administrator's manual rollback, a Terraform apply, or autoscaling; the Pre-Deployment Concurrency Check covers those. Amendment A2 note: the Jenkinsfiles also declare `disableConcurrentBuilds()` and timeouts, and the upstream pipeline uses `agent none` with a `CI` stage so the executor is released while the downstream job is awaited. That release was observed in `erudition-app-ci` #21. Concurrent-build queueing and abort propagation have not been tested.

**Branch gate.** Release stages use `when { expression { env.BRANCH_NAME == 'main' || env.GIT_BRANCH in ['main','origin/main'] } }` so the gate works for multibranch and single-branch jobs (Requirement 10.9). Open question: the job type is not verified here.

**Configuration source (Requirement 3.7).** The new stages read these values from Jenkins global environment variables set by the Administrator from `terraform output` (no state access from Jenkins):

| Variable | Meaning | Source |
|---|---|---|
| `AWS_REGION` | Region | already set in `withEnv` |
| `RELEASE_ECS_CLUSTER` | Cluster name | `ecs_cluster_name` output |
| `RELEASE_ECS_SERVICE` | Service name | `ecs_service_name` output |
| `RELEASE_TASK_FAMILY` | Task definition family | new `app_task_definition_family` output (see below) |
| `RELEASE_ECR_REPOSITORY_URL` | Repository URL | `ecr_repository_url` output |
| `RELEASE_APPROVER_USER_ID` | Approver (Approver_User_ID) | Jenkins global configuration |
| `RELEASE_VERIFY_TIMEOUT_MIN` | Verification timeout, default 10 | pipeline parameter |
| `RELEASE_SCAN_WAIT_MIN` | REMOVED (amendment A1). The scan deadline is a fixed constant of 300 seconds and is not a parameter | not applicable |

The release guard compares every one of these configured values to the Configuration_Contract (cluster name, service name, family, repository URL), not to a derived prefix. Any mismatch fails before any write. This is a typo and mix-up guard, since both the configuration and the contract come from the Administrator and the pull request. Real protection comes from the Release_Role scoping and the runtime verification against live AWS state.

**Existing CI hardcoding (RESOLVED: preserved for Phase 1).** The `Push Docker Image to ECR` stage hardcodes the ECR registry (including an account ID) and repository name (`eruditiontx-app-ecs-dev-app`). The design does not touch them, so the two approved CI changes remain the digest export and `--provenance=false`. The release cross-checks them against the approved contract without reading the Jenkinsfile variables:
1. The contract names the repository (`eruditiontx-app-ecs-dev-app`). The registry host is built at runtime as `<account>.dkr.ecr.<region>.amazonaws.com` from `aws sts get-caller-identity` and the contract region, so no account ID is stored in the repository.
2. `RELEASE_ECR_REPOSITORY_URL` must equal `<runtime registry host>/<contract repository name>`.
3. The release looks the tag up in that contract repository (`describe-images`). CI verified the digest in the repository it pushed to. If CI pushed to a different repository than the contract names, the tag is absent or resolves to a different canonical digest in the contract repository, and the release fails before any write.
4. The live task definition's current image must start with that same repository URL (contract rule `image_repository`).
Moving the CI registry and repository values to configuration remains a separate, later CI change that needs its own approval. Open follow-up only.

**Terraform output addition (DECIDED: include, implementation phase).** Add `app_task_definition_family` to `modules/backend/outputs.tf` (value `aws_ecs_task_definition.app.family`) and re-export it from `envs/dev/outputs.tf`. Justification: it removes a derived or hand-typed family name from the Administrator's Jenkins configuration and from the contract-generation step, it exposes no secret and no account-specific identifier, and the project output rules allow outputs required by operators and CI/CD. The container name equals the family in the current module (`${local.name_prefix}-app` for both), and the contract asserts this equality rather than adding a second output. Nothing else is added. The target group ARN is not needed, because the verifier reads it from `describe-services` `loadBalancers[].targetGroupArn`. The log group name is read from the baseline task definition `logConfiguration.options["awslogs-group"]`. The backend `ecs_log_group_name` output is not re-exported by `envs/dev` and no new output is added for it; the contract log group is checked against the live task definition.

### 2. Release stages

Each stage uses the release profile, no `set -x`, and no `|| true`. The exit status of each required AWS CLI call is logged (Requirement 12.13). Working files are written under `.release/` in the workspace and removed in `post { always }` except the archived non-secret artifacts.

**Release Preconditions**
1. Read the approver variable. Fail closed if missing, empty, or whitespace (Requirement 10.2). This check runs first so the build fails early rather than after the diff.
2. `guard check-tag`: `IMAGE_TAG` matches `^sha-[0-9a-f]{7,40}$` (Requirement 3.4). `guard normalize-digest` validates `env.IMAGE_DIGEST` and returns the canonical form (`^sha256:[0-9a-f]{64}$`, see Components, section 1). Upper-case hex input is lower-cased, anything else fails.
3. `aws ecr describe-images --repository-name <contract repository> --image-ids imageTag=$IMAGE_TAG` returns the digest. `guard check-digest` normalizes both digests with the same function and requires equality, and fails if the tag is absent (Requirement 3.5, 3.6). The dev tfvars sets `image_tag_mutability = "IMMUTABLE"`, so a tag cannot be re-pointed after the push, but the module default is `MUTABLE`. The release therefore does not rely on immutability. It compares digests, and the digest-pinned task definition image makes later tag changes irrelevant.
4. `guard check-scope`: the configured cluster, service, family, and repository URL equal the Configuration_Contract values (Requirement 4.3, 4.4).
5. `aws ecs describe-services` for the cluster and service. `guard check-service` requires: the service exists with status `ACTIVE`, `desiredCount >= 1`, `runningCount == desiredCount`, exactly one deployment (the primary) with `rolloutState == COMPLETED` (Requirement 2.8), and `deploymentCircuitBreaker.enable == true` and `deploymentCircuitBreaker.rollback == true`. Without the circuit breaker a failed deployment is retried indefinitely and no automatic rollback exists, so the release aborts instead (decision 5, RESOLVED). On failure the stage prints which condition failed and that Initial_Provisioning, the Terraform circuit-breaker apply, or Administrator recovery is needed (Requirement 2.9). No ECS write call has been made at this point.

**Capture Live Baseline (resolves N2)**
- `describe-services` is the source of truth. The service's `taskDefinition` field (a full revision ARN) is `PREVIOUS_TASK_DEFINITION_ARN`.
- `aws ecs describe-task-definition --task-definition <that ARN>` yields the baseline JSON.
- The pipeline does not call `list-task-definitions`. The live service revision is the only baseline, so the latest family revision is not needed (decision: `ecs:ListTaskDefinitions` is not granted, see IAM). A revision registered by Terraform but not referenced by the service is ignored.
- The pipeline computes the **baseline identity**: the task definition ARN, its revision number, and the `baseline_hash`. `baseline_hash` is the SHA-256 (lower-case hex) of the canonical JSON of the baseline task definition with the read-only fields removed (UTF-8, keys sorted, no insignificant whitespace). The hash is computed by `guard baseline-fingerprint` and is printed. It is not a secret and does not reveal environment values.
- Before any write, the pipeline records the previous ARN, its image reference, the baseline identity, the Git SHA, tag, canonical digest, and build number in `.release/release-record.json` and prints them. It archives that file (Requirement 5.9).

**Validate Configuration_Contract (runtime verification)**
`guard validate-contract --baseline baseline.json --service service.json --contract release/contract/dev-app.contract.json --account-id <from sts> --region <region>` checks the task definition and the live service against the contract fields in the Data Models section. The contract file holds names and patterns only. Identifiers that exist only after provisioning (role ARNs, target group ARN, registry host) are never stored; the guard builds them from the runtime account and region, or reads them from the live service, and compares them. It fails listing field names only, with no environment values or secret references printed (Requirement 5.3, 14.4).

**Build Candidate and Diff**
- `guard build-candidate` copies the baseline, removes read-only fields (`taskDefinitionArn`, `revision`, `status`, `requiresAttributes`, `compatibilities`, `registeredAt`, `registeredBy`, `deregisteredAt`), and replaces only the image of the single container named `<family>` (the app container) with `<RELEASE_ECR_REPOSITORY_URL>@<digest>`.
- `guard diff` compares baseline and candidate field by field. It fails if any path other than `containerDefinitions[<app>].image` differs, and prints the differing field names (Requirement 5.7, 5.8). Environment values and secret references never appear in the diff output; if present in a diff the output shows only the key name.
- `guard decide` returns `SKIP` when the baseline image string already equals the digest reference, otherwise `PROCEED` (Requirement 10.11). On `SKIP` the pipeline goes directly to Verify. The verifier then expects the digest of the live tasks to equal the verified digest.
- Release metadata tags for `register-task-definition --tags`: `ReleaseGitSha`, `ReleaseImageTag`, `ReleaseImageDigest`, `ReleaseBuildNumber`, `ReleaseBy=jenkins`. None is a secret. These are also written to the release record. Tag values meet ECS limits (digest `sha256:`+64 hex is 71 characters; limit is 256).

**Scan Gate (read-only, fail closed; Requirement 18, amendment A1)**
Runs only on the `PROCEED` path (a `SKIP` deploys nothing new), after Build Candidate and Diff and before the approval. The gate uses the canonical digest from Release Preconditions and reads findings by digest, never by tag.
1. `aws ecr describe-image-scan-findings --repository-name <contract ecr_repository_name> --image-id imageDigest=<canonical digest>` with default CLI pagination, connect and read timeouts, and an outer `timeout`, under a 300-second monotonic deadline for the whole gate.
2. The evaluator (`ci-security-gates`, `scan-evaluate`) passes only for a valid, consistent, fresh `COMPLETE` response with zero HIGH and zero CRITICAL. `IN_PROGRESS` and `ScanNotFoundException` are pending only until the deadline. Every other status, error, malformed response, stale timestamp, or access denial fails the build.
3. The stage writes the summary (status, counts, CRITICAL and HIGH CVE identifiers only) to `.release/scan-summary.txt` (archived, non-secret) and prints it. It never prints descriptions, URIs, package names, attribute values, or account IDs.
4. Dry run (`RELEASE_DRY_RUN=true`): the same read and display run, the output states the gate outcome, and no approval or write call follows.
There is no acknowledgement, exception, or override. A failed gate ends the build before the approval step.

**Release Approval**
Scripted code, because declarative `input` cannot read a runtime variable for `submitter`. A single prompt and a single submitter check apply:

```groovy
timeout(time: 60, unit: 'MINUTES') {
    def result = input(
        message: "Approve release ${env.IMAGE_TAG} to ${env.RELEASE_ECS_SERVICE}?",
        submitter: env.RELEASE_APPROVER_USER_ID,
        submitterParameter: 'APPROVED_BY')
}
```

Before the `input`, the stage prints the Git SHA, tag, canonical digest, previous ARN, the **baseline identity** (task definition ARN, revision, `baseline_hash`, and the service's primary deployment id), and the redacted diff (Requirement 10.5), followed by the scan summary (Requirement 18.8). The approved baseline identity is stored in `.release/approved-baseline.json` as the object the recheck compares against. After approval the stage logs the approver and timestamp (Requirement 10.8). The timeout and a rejection both end in `error` with no write having occurred. A task definition has not been registered at this stage. This is the key ordering rule: the approval comes after the local diff and before `register-task-definition` (Requirement 10.3). The approval cannot override the scan gate, because the gate has already ended the build if it failed.

**Pre-Deployment Concurrency Check (new stage, after approval and before any write)**
The approval can wait up to 60 minutes. During that time an Administrator rollback, a Terraform apply, autoscaling, or another run could change the service. ECS has no compare-and-swap for `update-service`, so the pipeline narrows the window by re-reading live state immediately before the writes, in the same stage as the writes. Steps:
1. Re-run the digest checks: `describe-images` for the tag, `normalize-digest`, equality with `env.IMAGE_DIGEST`.
2. Re-run `describe-services` and `describe-task-definition` for the service's current revision.
3. Re-run `guard check-scope`, `check-service` (including the circuit breaker and the no-in-progress-deployment condition), and `validate-contract` on the fresh data.
4. Re-run `guard check-approver` on `RELEASE_APPROVER_USER_ID`, and require that the `APPROVED_BY` value returned by `input` equals it (binding between the approving user and the configured approver, checked again after the wait).
5. `guard compare-baseline --approved .release/approved-baseline.json --current <fresh>` is a pure function that compares the approved baseline identity with the fresh one and returns the list of changed field names, or an empty list. The compared fields are: the service `taskDefinition` ARN, the task definition revision, `baseline_hash` (which also covers the content of the task definition), the set of deployment ids with each `rolloutState` and `status`, `desiredCount`, `runningCount`, and the circuit breaker `enable` and `rollback` values.
6. If any check fails or `compare-baseline` returns a non-empty list, the build aborts, prints the changed field names (no values), and performs no write. The administrator must re-run the pipeline to get a new approval.

Residual risk: a change between step 5 and the `update-service` call (seconds) cannot be excluded because ECS offers no conditional update. `disableConcurrentBuilds()`, the scoped Release_Role, and the post-update verification (which fails if the primary deployment is not the new ARN) cover it.

**Residual race windows (Requirement 10.12).** `disableConcurrentBuilds()` and the recheck narrow, but do not close, these windows.

| Window | Compensating control | Residual risk |
|---|---|---|
| Between the last recheck step and `update-service` (seconds). ECS has no conditional update | Recheck runs immediately before the write; Verify fails unless the primary deployment is the new ARN | A change inside the gap can be overwritten or can mix with the release. Detected afterwards, not prevented |
| Administrator manual rollback running at the same time | Runbook runs `baseline-fingerprint` and `compare-baseline` just before its `update-service` and forbids starting while a release run is active; the pipeline recheck detects a service change during approval | The last writer wins if both pass their checks in the same seconds |
| Terraform apply running at the same time (circuit breaker, scaling, service) | `ignore_changes` leaves image, revision, and desired count alone; the recheck compares circuit breaker and deployments; applies are Administrator-run and sequenced by the Administrator | An apply that changes other service attributes during the window is seen only by the next contract validation |
| Application Auto Scaling changing `desiredCount` | Release never passes a desired count; recheck compares `desiredCount` and `runningCount`; Verify requires `runningCount == desiredCount >= 1` | A scale event during Verify can delay or fail verification (retry the run) |
| Another Jenkins job, controller, or executor | `disableConcurrentBuilds()` covers only this job on one controller; the recheck detects any service change made through another path | A second controller releasing in the same seconds is not prevented |
| ECR scan changing after the gate read | A scan that is not complete, valid, and fresh already fails the gate. A finding published after the gate read is not seen by this run, so the deployment phase re-reads and re-evaluates the scan immediately before the writes | A HIGH or CRITICAL finding that appears between the last read and the write is not blocked for this run |

**Register and Update Service**
1. `aws ecs register-task-definition --cli-input-json file://candidate.json --tags ...`. The captured response gives `NEW_TASK_DEFINITION_ARN`. Failure stops the build before `update-service` (Requirement 5.10).
2. `guard check-update-args` builds the argument list `--cluster <c> --service <s> --task-definition <new ARN>`. It rejects any extra flag such as `--desired-count`, `--network-configuration`, `--load-balancers`, `--deployment-configuration`, or `--force-new-deployment`. A new task definition ARN already starts a new deployment, so `--force-new-deployment` is not needed (Requirement 6.4).
3. `aws ecs update-service` with exactly those arguments.

**Verify (ECS_Verifier)**
The stage polls instead of using `aws ecs wait services-stable`, because that waiter has a fixed upper bound (about 10 minutes, 15 second interval) and cannot honor `RELEASE_VERIFY_TIMEOUT_MIN`. The loop runs until the deadline and every 15 seconds does the following:
1. `describe-services` → primary deployment `rolloutState`, `runningCount`, `desiredCount`, `deployments[].taskDefinition`, `events`.
2. `list-tasks --cluster --service-name --desired-status RUNNING` then `describe-tasks` → `containers[].imageDigest` and `containers[].image` for each task.
3. `describe-target-health --target-group-arn <from service loadBalancers>` → each target state.
4. `guard evaluate-verification` returns one of three outcomes:
   - `DEPLOYED`: primary deployment's `taskDefinition == NEW_TASK_DEFINITION_ARN`, `rolloutState == COMPLETED`, only one deployment, `runningCount == desiredCount >= 1`, every running task's `imageDigest`, after `normalize-digest`, equals the canonical `IMAGE_DIGEST`, every target `healthy`. A task whose `imageDigest` is absent or not normalizable counts as not matching (PENDING until the deadline).
   - `ROLLED_BACK`: the circuit breaker triggered. Evidence: the primary deployment `taskDefinition` is not the new ARN while the new ARN's deployment is `FAILED`, or the service now references the previous ARN after the update. The build fails.
   - `PENDING`: any other condition. The loop continues until the deadline, then fails as `TIMEOUT`.
5. `desiredCount == 0` fails immediately (Requirement 11.7).
6. Optional HTTP check: if `RELEASE_CLOUDFRONT_URL` is set and `RELEASE_HTTP_CHECK=true`, `curl` must return 200-399. It is off by default and never required for success (Requirement 11.9, 11.10).

Both `ROLLED_BACK` and `TIMEOUT` fail the build. The build log states which one occurred so an operator can tell "circuit breaker rolled back automatically" from "deployment never became healthy".

**Failure Diagnostics** (in `post { failure }` for release stages)
- Last 10 service events (message text only).
- Stopped tasks of the service (`list-tasks --desired-status STOPPED`, `describe-tasks` → `stoppedReason`, container `reason`, exit codes).
- Target health `Reason` and `Description` codes.
- Log group name and the log stream names of the failed tasks (`app/<container>/<task id>`, from the contract stream prefix `app`) as pointers, confirmed with `logs describe-log-streams` on the app log group. The pipeline never calls `GetLogEvents`, `FilterLogEvents`, or `StartQuery`, and prints no log content (Requirement 12.6, decision in the IAM section).
- Previous_Known_Good_Revision ARN and the archived release record.
- Nothing is rolled back by Jenkins (Requirement 12.3). The failure path contains no `update-service` call.

The final line of every build prints the Git SHA, tag, digest, new ARN, previous ARN, build number, and result (Requirement 12.11).

### 3. Release guard script

Location (proposed): `release/release_guard.py`, contract at `release/contract/dev-app.contract.json`, tests at `release/tests/`. Language: Python 3, standard library only, since `python3` is already used by the Jenkinsfile. It reads JSON from files, never calls AWS, and never logs values; the Jenkinsfile makes all AWS CLI calls and passes JSON. This makes every guard a pure function, so it can be unit and property tested without AWS. It is implemented in the implementation phase, not now.

| Subcommand | Input | Output |
|---|---|---|
| `normalize-digest` | digest string | canonical digest on stdout, or exit 1. The single function used by every other subcommand that handles a digest |
| `check-tag` | tag | exit 0/1, reason |
| `check-digest` | ECR digest, CI digest | exit 0/1 (compares canonical forms) |
| `check-scope` | configured names, contract | exit 0/1, mismatched names |
| `check-approver` | variable value | exit 0/1 |
| `check-service` | describe-services JSON | exit 0/1, failed condition (existence, status, counts, single completed deployment, circuit breaker enable and rollback) |
| `validate-contract` | baseline, service JSON, contract, account, region | exit 0/1, violated field names |
| `baseline-fingerprint` | baseline task definition, service JSON | baseline identity JSON: ARN, revision, `baseline_hash`, deployments, `desiredCount`, circuit breaker values |
| `compare-baseline` | approved identity, current identity | list of changed field names, empty when unchanged |
| `build-candidate` | baseline, image ref | candidate JSON |
| `diff` | baseline, candidate | changed paths (names only) |
| `decide` | baseline, image ref | `SKIP` or `PROCEED` |
| `check-update-args` | argument list | exit 0/1 |
| `evaluate-verification` | services, tasks, targets JSON, expected ARN and digest | `DEPLOYED`, `ROLLED_BACK`, `PENDING`, `FAILED` and reasons |
| `redact` | task definition JSON | JSON with environment values and secret references removed |
| `evaluate-scan` | REMOVED (amendment A1). Scan evaluation is implemented once in `release/ci_gates.py` (`ci-security-gates`) and reused | not applicable |
| `format-scan-summary` | same scan JSON | status, severity counts, CRITICAL and HIGH finding names only (no descriptions, URIs, packages, or attributes) |
| `check-scan-ack` | REMOVED (amendment A1). No acknowledgement exists | not applicable |

### 4. Terraform changes (implementation phase only)

Changes are in `modules/backend/ecs.tf` and the ECR resource. They follow the smallest-change rule and are applied by the Administrator after a reviewed plan.

```hcl
resource "aws_ecs_task_definition" "app" {
  # ... existing arguments unchanged ...
  skip_destroy = true  # provider support verified, see below

  lifecycle {
    ignore_changes = [container_definitions]
  }
}

resource "aws_ecs_service" "app" {
  # ... existing arguments unchanged ...
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  lifecycle {
    ignore_changes = [task_definition, desired_count]
  }
}
```

ECR repositories: `force_delete = false` (Requirement 9.1). The current source sets `force_delete = false` on both repositories (commit `e014d01`). Whether Terraform state already holds `false` has not been verified, so the first plan after this commit shows whether an in-place update is needed.

New outputs: `app_task_definition_family` in `modules/backend/outputs.tf` and `envs/dev/outputs.tf`.

Dev tfvars during Initial_Provisioning: `desired_count = 1`, `min_capacity = 1`, `api_desired_count = 0` (Requirement 8). The current `terraform.tfvars` still holds the bootstrap values `desired_count = 0` and `min_capacity = 0`. The first infrastructure deployment is a separate, manually approved Administrator action (see Prerequisites below), and Jenkins never performs it.

**First infrastructure deployment (documented prerequisite, not a pipeline step).** Before the first release the Administrator: (1) reviews the plan for the stale-state check (Requirement 2.7); (2) pushes one verified `sha-<7hex>` image through CI so the tag exists in ECR; (3) sets `desired_count = 1`, `min_capacity = 1` and keeps `api_desired_count = 0` in the reviewed tfvars; (4) runs `terraform plan` with `TF_VAR_image_tag` set to that tag, reviews it, and runs `terraform apply` of the saved plan manually; (5) confirms the service is stable, tasks healthy, and circuit breaker enabled; (6) runs `generate-contract` and confirms the contract (see Data Models); (7) configures the Jenkins global variables from `terraform output`. No release runs until these steps are complete.

**Verified provider support for `skip_destroy`.** The dev root pins `aws = "~> 6.67.0"` in `envs/dev/versions.tf` and the dev root lock file `envs/dev/.terraform.lock.hcl` resolves `6.67.0`. The backend module declares `>= 6.67.0, < 7.0.0`; its own module-level lock file shows `6.73.0`, which is irrelevant when the module is used from the root (the root lock file governs). The provider documentation at tag `v6.67.0` for `aws_ecs_task_definition` lists `skip_destroy` as an optional argument with default `false`, described as retaining the old revision when the resource is destroyed or replacement is necessary. The same page documents `track_latest`, which is `false` by default. The argument is therefore supported in the pinned version and no alternative is needed. Source: [aws_ecs_task_definition documentation, provider v6.67.0](https://github.com/hashicorp/terraform-provider-aws/blob/v6.67.0/website/docs/r/ecs_task_definition.html.markdown) (content rephrased for compliance with licensing restrictions). Implementation must still run `terraform validate` and `terraform plan` to confirm the plan shows only an in-place update (the attribute is not a replacement trigger) before the Administrator applies.

**Limitations of `skip_destroy = true`**
- It affects only destroy and replacement. It does not stop Terraform from registering a new revision on replacement or on `-replace`, and it does not stop anyone from registering revisions out of band.
- On `terraform destroy` the revisions stay `ACTIVE` (not deregistered). They cost nothing but clutter the family. The Cleanup_Runbook therefore includes an Administrator step to list and deregister remaining revisions and then delete them if desired. Jenkins does not.
- It takes effect only after it is stored in state by an apply. A destroy run before that apply deregisters revisions as before.
- The retained revisions are not a rollback guarantee. Revisions can still be deregistered manually, and the Release_Role cannot deregister them by design.
- If a future provider major version changes the behavior, the pinned `~> 6.67.0` constraint and the plan review catch it; a provider upgrade requires re-verifying this argument.

**Limitations of `lifecycle.ignore_changes` (container_definitions, task_definition, desired_count)**
- It does not stop out-of-band changes. It only stops Terraform from reporting and reverting them. A change made in the console or CLI to the image, environment, secrets, service revision, or desired count is invisible to `terraform plan`.
- State and live diverge on purpose. After the first release the state holds the Terraform-built revision, while the service runs a Jenkins-registered revision. `terraform show` is not evidence of what runs. The release record and `describe-services` are.
- `ignore_changes` on `container_definitions` hides intentional edits made in code. A change to environment variables, secrets, ports, or log options in `ecs.tf` produces no plan difference until the documented intentional-change procedure (`-replace`) is used. Reviewers must not read an empty plan as "the code change had no effect".
- `ignore_changes` on `desired_count` with Application Auto Scaling means a count of zero, or any count, set by hand or by scaling is not corrected by Terraform. The release precondition (`desiredCount >= 1`) and the autoscaling minimum (`min_capacity = 1`) are the controls.
- Replace and destroy still apply to the resource itself. A change to `family`, `cpu`, `memory`, `network_mode`, or the role ARNs replaces the task definition resource. Because the service ignores `task_definition`, the service keeps running the old revision until the Administrator points it at the new one.
- Provider dependence: the semantics of `ignore_changes` come from Terraform core, but which nested attributes exist and how the provider normalizes `container_definitions` come from the provider version. A provider upgrade needs a plan review of both resources.
- `ignore_changes` does not apply to the first create. The initial revision and service reference come from the code and from `var.image_tag`.

**Why `ignore_changes` is needed.** The task definition currently builds the image from `var.image_tag`. After a release the live task definition has a different image than Terraform's configuration. Without `ignore_changes`, the next `terraform plan` would propose replacing the task definition and re-pointing the service to it, undoing the release. Ignoring `container_definitions` and `task_definition` stops that.

**`skip_destroy = true` trade-offs.**

| | With `skip_destroy = true` | Without |
|---|---|---|
| Old revisions after a Terraform replacement | Stay ACTIVE, so the previous known-good ARN stays valid for manual rollback | Terraform deregisters the replaced revision (service may still run it, but rollback target disappears) |
| `terraform destroy` | Leaves task definition revisions behind (inactive-state cleanup is manual and free) | Deregisters them |
| Cost | none | none |
| Decision (RESOLVED) | Use it, now that provider support is verified, so rollback targets survive an administrator-run replace | |

Because `container_definitions` is ignored, changing `var.image_tag` no longer creates a new revision. `image_tag` is then used only at initial creation. The `image_tag` variable stays required (it is validated and used for the first revision); documentation states it is not a deployment input after Initial_Provisioning. `Jenkinsfile.terraform`'s `TF_VAR_image_tag` remains valid and harmless.

**What `ignore_changes` hides, and how hidden drift is still detected (Requirements 7.10, 7.11, 7.12)**

Scope: `ignore_changes` is applied to exactly three attributes and nothing else: `aws_ecs_task_definition.app` `container_definitions`, `aws_ecs_service.app` `task_definition`, and `aws_ecs_service.app` `desired_count`. No other attribute and no other resource (including the API task definition and service) is ignored. A review of the edit confirms this by reading the `lifecycle` blocks in `plan` and in the diff.

| Ignored attribute | What it hides from `terraform plan` | How hidden drift is still detected | Detected by |
|---|---|---|---|
| `aws_ecs_task_definition.app.container_definitions` | Image changes (intended), and any edit to environment, secrets, ports, log options, or other container settings, whether made in the `.tf` code or live | The release validates the live baseline's non-image fields (environment set, secrets set, ports, log options, roles, CPU, memory, privileged mode, capabilities, extra containers) against the contract on every release and again after approval. A deviation fails the release before any write | Contract validation at release time |
| `aws_ecs_service.app.task_definition` | The service pointing at a revision other than the one in state | Contract validation reads the live service (launch type, public IP, load balancer, circuit breaker) and the live revision it references; the release record keeps the previous ARN; CloudTrail shows who changed the reference | Contract validation at release time, release record |
| `aws_ecs_service.app.desired_count` | Manual or autoscaled count changes | Release preconditions fail when `desiredCount` is below 1 or differs from `runningCount`; the Terraform-owned autoscaling minimum (`min_capacity`) and the Drift_Check cover scaling configuration | Release preconditions, Administrator Drift_Check |

Terraform-owned attributes that are not ignored (task `cpu`, `memory`, `family`, `network_mode`, roles, the service load balancer and network configuration, autoscaling targets and policies, the circuit breaker, ECR, ALB) are detected by the Administrator Drift_Check, which shows them as a plan difference.

Ownership boundary reminder: Terraform owns the infrastructure and the initial task definition and service; Jenkins owns only the image, the service's task definition reference, and (with Application Auto Scaling) the running count after creation; the Administrator owns every Terraform apply and every intentional container configuration change.

Attributes outside the container definitions (task `cpu`, `memory`, `family`, `network_mode`, roles) are **not** ignored, so a Terraform change to them still plans a replacement. Replacing the task definition resource creates a new revision from the Terraform configuration, whose `container_definitions` come from code. The service does not follow it (service `task_definition` is ignored). This is covered in the procedure below.

**Intentional container configuration change procedure (Requirement 7.4, 7.5, 7.6).** Administrator-run:
1. Edit the container definition in `modules/backend` (for example an environment variable). Also update `release/contract/dev-app.contract.json` in the same pull request.
2. Run the plan with `-replace=module.backend.aws_ecs_task_definition.app`. With `ignore_changes` on `container_definitions`, `-replace` is the supported way to force a new revision from the code. Review that the plan replaces only the task definition and does not touch the service (the service ignores `task_definition`).
3. Because the image in the new Terraform-built revision comes from `var.image_tag`, set `image_tag` to the currently deployed `sha-<7hex>` tag so the new revision has the correct application version.
4. Apply the reviewed saved plan manually. This registers a new revision; `skip_destroy = true` keeps the old one.
5. Point the service at the new revision using the next release. Preferred: run the pipeline once. The baseline is the service's old revision (with the old configuration), the contract now describes the new configuration, so validation would fail. Therefore for a contract-changing edit the Administrator first runs an administrator `aws ecs update-service --task-definition <new ARN>` (a one-off command with the approved credentials and a documented checklist), then verifies the service is stable and conforms to the contract (`guard validate-contract` run by hand against `describe-task-definition`).
6. Subsequent releases use the new live revision as the baseline.

Alternatives considered:
- Temporarily remove `ignore_changes`, apply, then restore it. Rejected as the default because the plan then also tries to revert the image and service reference to Terraform's values, which can roll the release back unintentionally.
- Drop `ignore_changes` and make Terraform own releases. Rejected (see Decisions): releases would need a saved plan and state access.
- Leave the service on the old revision after the apply. Risk: the new Terraform revision is registered but unused, so the intended configuration change is not in effect. Step 5 closes this gap.

**Terraform-driven change interplay.** A release always derives from the live service revision. If an administrator registers a new revision through Terraform and points the service at it, the next release uses it as baseline. If a revision exists but the service does not reference it, the release ignores it (logged warning). The live service revision is always the baseline.

**Drift check procedure (Requirement 7.7).** After a release, the Administrator runs `terraform plan` in `ecs-terraform/envs/dev` against the remote backend (state key `ecs-dev/terraform.tfstate` in bucket `<app_name>-<environment>-tfstate-<account_id>`, region `us-east-1`, `use_lockfile`, encrypted, versioned, supplied only through the `ecs-dev-terraform-backend` backend configuration credential) with the same `backend.config` and tfvars as `Jenkinsfile.terraform`. Expected result: no changes to `aws_ecs_task_definition.app` or `aws_ecs_service.app`. Any proposed replacement of either is a stop condition: stop, review the plan and the live service, and do not apply until the cause is understood. The plan output is reviewed, not archived (Requirement 15.8).

When to run (Requirements 7.13, 7.14): after every intentional infrastructure change in the Dev_Root, before each Administrator-applied Terraform change (to start from a known clean plan), and at least monthly while dev is in use. The run is Administrator-only; Jenkins never runs it. The result (clean, or the stop-condition description) is noted in the runbook log.

**Autoscaling and `desired_count`.** `aws_appautoscaling_target` owns `ecs:service:DesiredCount` between `min_capacity` and `max_capacity`, with CPU target tracking. Terraform's `desired_count` on the service conflicts with autoscaling after creation, so it is ignored. The Release_Track never passes a desired count. If the Administrator wants to change the baseline count, they change `min_capacity` through Terraform (`desired_count` is only used at creation; Requirement 8.5). A scale to zero by hand requires `min_capacity = 0`, which is the cleanup procedure's lighter option.

### 5. IAM (`iam-policies/jenkins/dev`)

New files only; `JenkinsECRPushDevRole` and its policies are unchanged (Requirement 13.1). Existing files hardcode the account ID; the new files must use `data "aws_caller_identity"` and `data "aws_region"` (Requirement 13.15). Policy documents are generated with `data "aws_iam_policy_document"` and attached with `aws_iam_policy` plus `aws_iam_role_policy_attachment`, which matches the existing `aws_iam_policy` pattern.

**Role.** `JenkinsEcsReleaseDevRole` (proposed). The trust policy follows the existing Roles Anywhere pattern: principal `rolesanywhere.amazonaws.com`, actions `sts:AssumeRole`, `sts:SetSourceIdentity`, `sts:TagSession`, conditions `ArnEquals aws:SourceArn` for the trust anchor (referenced, not hardcoded) and `StringEquals aws:PrincipalTag/x509Subject/CN` set to a distinct CN (for example `jenkins-ecs-release`). A new Roles Anywhere profile is created for this role by the Administrator. Session duration stays short (1 hour or less).

**Permissions**

| Sid | Actions | Resource | Why / limitation |
|---|---|---|---|
| RegisterTaskDefinition | `ecs:RegisterTaskDefinition` | `*` | AWS supports no resource scoping. Compensating controls: `iam:PassRole` limit, family guard, contract validation, approval. Any family can be registered by a compromised build. |
| TagTaskDefinition | `ecs:TagResource` | `arn:aws:ecs:<region>:<account>:task-definition/<family>:*` with condition `ecs:CreateAction = RegisterTaskDefinition` | Needed only for `--tags` on register. If the condition on a not-yet-existing ARN misbehaves in testing, fall back to writing metadata only in the release record (open item for simulation). |
| ReadTaskDefinition | `ecs:DescribeTaskDefinition` | `*` | Describe on task definitions is not resource-scopable. Read-only. |
| ReadService | `ecs:DescribeServices` | service ARN `arn:aws:ecs:<region>:<account>:service/<cluster>/<service>` | Scoped |
| ReadTasks | `ecs:ListTasks`, `ecs:DescribeTasks` | `*` with condition `ecs:cluster = <cluster ARN>` (ListTasks), task ARNs of the cluster (DescribeTasks) | Cluster-scoped via condition |
| UpdateService | `ecs:UpdateService` | service ARN of the Next.js service only | Can point the service at any revision in the account; guards and approval compensate. |
| EcrRead | `ecr:DescribeImages` | app repository ARN (name from the contract, account and region from data sources) | Read-only tag-to-digest check (initial and recheck). `ecr:BatchGetImage` and `ecr:GetAuthorizationToken` are not granted because no release call uses them (CI uses them under the CI role). |
| EcrScanRead | `ecr:DescribeImageScanFindings` | app repository ARN only | Read-only scan gate (Requirement 13.19, 18). The `-api` repository is not covered and is denied. |
| ElbRead | `elasticloadbalancing:DescribeTargetHealth` | `*` | Describe actions are not resource-scopable. Read-only. The target group ARN comes from `describe-services`, so `DescribeTargetGroups` is not granted. |
| LogsPointers | `logs:DescribeLogStreams` | app log group ARN (`log-group:<name>:*`) | Used only to confirm the stream names printed as pointers. |
| PassRole | `iam:PassRole` | Next.js task role and execution role ARNs (from `data.aws_iam_role` by name) | Condition `iam:PassedToService = ecs-tasks.amazonaws.com`. Compensating control for RegisterTaskDefinition. |
| STS identity | none required | | `sts:GetCallerIdentity` needs no permission. |

**Decisions on the three previously excluded permissions (RESOLVED, based on what the pipeline calls).**

| Permission | Decision | Justification |
|---|---|---|
| `ecr:GetAuthorizationToken` | Not granted | The release stages run no `docker login`, `docker pull`, or `docker push`. The digest check uses `ecr:DescribeImages`. The CI role keeps its own token permission. Adding it later requires a pipeline step that needs it. |
| `logs:GetLogEvents` (and `FilterLogEvents`, `StartQuery`) | Not granted | The failure diagnostics print log group and stream names as pointers only, because Requirement 12.6 forbids printing log content that may contain Sensitive_Values. If a future decision adds a log tail, Requirement 12.6 must be amended first and `logs:GetLogEvents` scoped to the app log group (`log-group:<name>:*`) added in the same change, with the mapping table updated. `logs:DescribeLogStreams` is granted, because it is the call that confirms the pointers. |
| `ecs:ListTaskDefinitions` | Not granted | The baseline is the revision referenced by the service, so no pipeline step lists revisions. The Administrator rollback runbook lists revisions under the Administrator's own credentials, not the Release_Role. |

**ECR permission set (Requirement 13.10, 13.19; aligned).** The updated Requirement 13.10 grants `ecr:DescribeImages` and `ecr:DescribeImageScanFindings` on the app repository ARN only, and no `ecr:BatchGetImage` or `ecr:GetAuthorizationToken`, because `describe-images` returns the image digest and the Release_Track performs no pull or push. This matches the permission table, the mapping table, and the simulation plan below, and resolves the earlier inconsistency. Per Requirement 13.10, `ecs:ListTasks` is not task-scoped and is restricted with the `ecs:cluster` condition, and `ecs:DescribeTasks` is restricted the same way; policy simulation confirms the exact resource form of `ListTasks` and falls back as noted in the mapping section if it differs. `logs:DescribeLogStreams` is limited to the app log group (Requirement 13.12), `ecs:TagResource` to task definition ARNs with the `ecs:CreateAction` condition, and `ecs:DescribeTaskDefinition`, `ecs:RegisterTaskDefinition`, and `elasticloadbalancing:DescribeTargetHealth` are on `*` because AWS does not support resource scoping for them.

**Permission mapping: every pipeline AWS call to an allowed action.** This table is the single source for the IAM policy, the static check of the Jenkinsfile, and the policy simulation. A pipeline call without a row here fails the static check; an IAM action without a row fails the policy review.

| Stage | AWS CLI call | IAM action | Resource scope |
|---|---|---|---|
| Preconditions, contract validation, recheck | `sts get-caller-identity` | none required | not applicable |
| Preconditions, recheck | `ecr describe-images` | `ecr:DescribeImages` | app repository |
| Scan Gate | `ecr describe-image-scan-findings` | `ecr:DescribeImageScanFindings` | app repository |
| Preconditions, baseline, recheck, Verify, diagnostics | `ecs describe-services` | `ecs:DescribeServices` | Next.js service |
| Baseline, recheck | `ecs describe-task-definition` | `ecs:DescribeTaskDefinition` | `*` (not scopable) |
| Register | `ecs register-task-definition` | `ecs:RegisterTaskDefinition` | `*` (not scopable) |
| Register (with `--tags`) | same call | `ecs:TagResource` | task definition family ARNs, `ecs:CreateAction` condition |
| Register | `iam:PassRole` evaluated by ECS on both role ARNs | `iam:PassRole` | execution role and task role, `iam:PassedToService` condition |
| Update | `ecs update-service` | `ecs:UpdateService` | Next.js service |
| Verify, diagnostics | `ecs list-tasks` (RUNNING and STOPPED) | `ecs:ListTasks` | `*` with `ecs:cluster` condition |
| Verify, diagnostics | `ecs describe-tasks` | `ecs:DescribeTasks` | tasks of the cluster |
| Verify, diagnostics | `elbv2 describe-target-health` | `elasticloadbalancing:DescribeTargetHealth` | `*` |
| Diagnostics | `logs describe-log-streams` | `logs:DescribeLogStreams` | app log group |
| Optional HTTP check | `curl` to CloudFront | none (not an AWS API call) | not applicable |

The mapping is validated three ways. (1) A static test extracts every `aws <service> <operation>` token from the release stages of the Jenkinsfile and requires each to appear in this table's call column (and no operation appears that is absent from the policy). (2) `aws iam simulate-principal-policy` runs every action and resource in this table and requires `allowed` (see the simulation plan). (3) The dry run in dev exercises each call once. The `ecs:cluster` condition and the `ecs:CreateAction` condition are confirmed by simulation, and if either cannot be expressed as designed the fallbacks are documented in that table's notes (omit tags, or scope `ListTasks` to `*` with read-only risk accepted and recorded).

**Explicit denies (defense in depth).**
- `ecs:UpdateService` with `NotResource` set to the Next.js service ARN.
- `ecs:CreateService`, `ecs:DeleteService`, `ecs:CreateCluster`, `ecs:UpdateCluster`, `ecs:DeleteCluster`, `ecs:DeregisterTaskDefinition`, `ecs:DeleteTaskDefinitions`, `ecs:RunTask`, `ecs:StartTask`.
- `application-autoscaling:*`.
- `iam:*` write actions except the allowed conditional `PassRole`: `iam:Create*`, `Update*`, `Delete*`, `Put*`, `Attach*`, `Detach*`.
- `ecr:DeleteRepository`, `ecr:BatchDeleteImage`, `ecr:PutLifecyclePolicy`, `ecr:PutImage`, `ecr:SetRepositoryPolicy`.
- `s3:*` on the Terraform state bucket and `dynamodb`/lock resources (bucket name from a variable, not hardcoded).

**Documented limitations (Requirement 13.16, 13.17).**
- `ecs:UpdateService` scoped to the Next.js service can still point it at any registered task definition revision in the account. The pipeline guards, approval, and contract validation control that, not IAM.
- `ecs:RegisterTaskDefinition` on `*` lets a holder of the credentials register a definition in any family. `PassRole` limits which roles a registered definition can use, so a rogue definition cannot gain new privileges, but it can still run with the two permitted roles.
- IAM cannot constrain which container image is used. The digest check is pipeline-side only; a modified pipeline could bypass it.
- Describe and list actions on `*` expose read-only metadata, including task definition environment values and secret ARNs to anyone holding the credentials.
- Host-level: the Release_Role credential material (certificate and key for Roles Anywhere) sits on the same Jenkins host as the CI certificate. Separation is of IAM permissions, not of host isolation.

**Policy simulation plan (Requirement 13.18).** Using `aws iam simulate-principal-policy` against the role (Administrator-run, read-only), cases:

| Expectation | Cases |
|---|---|
| Allowed (one case per row of the mapping table) | RegisterTaskDefinition on `*`; TagResource on a task definition ARN in the family with `ecs:CreateAction=RegisterTaskDefinition`; DescribeTaskDefinition on `*`; DescribeServices and UpdateService on the Next.js service; ListTasks with the cluster condition; DescribeTasks in the cluster; DescribeImages and DescribeImageScanFindings on the app repo; DescribeTargetHealth; DescribeLogStreams on the app log group; PassRole on each of the two ECS roles with `iam:PassedToService=ecs-tasks.amazonaws.com` |
| Denied | UpdateService and DescribeServices on the API service and on any other service; PassRole on any other role; PassRole with another service; application-autoscaling register/put/delete; ecs cluster modification; DeregisterTaskDefinition; DeleteService; iam write actions; ecr delete/put actions and repository policy; DescribeImages and `ecr:DescribeImageScanFindings` on the `-api` repository; `ecr:GetAuthorizationToken`; `ecr:BatchGetImage`; `logs:GetLogEvents` and `logs:FilterLogEvents` on the app log group; `ecs:ListTaskDefinitions`; S3 read on the state bucket; `ecs:RunTask` |

The simulation is Administrator-run and read-only. Any "Allowed" case that simulates as denied means a pipeline call would fail at runtime, so the policy is corrected before the first release. Any "Denied" case that simulates as allowed is a security defect.

**Controlled negative test (Requirement 13.20, 13.21, 13.22).** Policy simulation evaluates the policy documents. The negative test complements it by making real calls under the real Release_Role credentials and confirming that AWS denies them. It is Administrator-run, uses the `jenkins-rolesanywhere-release` profile on the Jenkins host, and uses only fictitious or harmless names, so it cannot change a real resource even if the policy is wrong. IAM authorization is evaluated before request validation, so a correct policy returns `AccessDenied`, while an over-permissive policy returns a different error (not found or validation error) for these fictitious targets. The name `negtest` marks every fictitious value; `<state bucket>` comes from the Administrator's records.

| # | Call (fictitious or harmless target) | Expected | If allowed instead |
|---|---|---|---|
| 1 | `ecs update-service` on the API service name with `--task-definition negtest-nonexistent:1` | `AccessDenied` (explicit deny, `NotResource` is the Next.js service) | Error is `InvalidParameter` for the missing task definition. The call cannot change the service. Defect |
| 2 | `ecs update-service` on a fictitious service `negtest-svc` with `--task-definition negtest-nonexistent:1` | `AccessDenied` | `ServiceNotFound` or a validation error. Defect |
| 3 | `ecr delete-repository --repository-name negtest-repo` | `AccessDenied` | `RepositoryNotFoundException`. Defect |
| 4 | `application-autoscaling register-scalable-target` for resource id `service/negtest-cluster/negtest-svc`, dimension `ecs:service:DesiredCount` | `AccessDenied` | A validation error for the missing resource. Defect. If a target was created, the Administrator deregisters it |
| 5 | `ecs deregister-task-definition --task-definition negtest-nonexistent:1` | `AccessDenied` | Invalid or not-found error. Defect |
| 6 | `iam create-role --role-name negtest-role` with a harmless trust document | `AccessDenied` | A role `negtest-role` exists. Defect. The Administrator deletes it immediately |
| 7 | `s3api get-object` on `<state bucket>`, key `negtest/none.tfstate` | `AccessDenied` (explicit deny; the same result appears for a missing key without list permission, so this case is also confirmed by the simulation) | Not applicable, a read of a nonexistent key changes nothing. Defect if `NoSuchKey` |
| 8 | `ecr describe-image-scan-findings` on repository `negtest-repo-api` with a fictitious digest | `AccessDenied` (repository not in the allowed ARN) | `RepositoryNotFoundException` or `ImageNotFound`. Defect |

Rules: any result other than the expected denial is recorded as a defect and the policy is corrected, then the whole table is run again, before the Release_Role is used for a release. The Administrator records the date, the profile, each command, and each result in the runbook log. The test never targets a real resource name, never uses real IDs, and prints no credentials.

### 6. Manual rollback procedure (resolves N9, RESOLVED)

Decision: **Administrator-run CLI runbook using the same guard script**, documented in a runbook in the implementation phase. Jenkins performs no rollback.

| Option | Pros | Cons |
|---|---|---|
| A. Approval-gated pipeline parameter (`ROLLBACK_TASK_DEFINITION_ARN`) in the root Jenkinsfile | Same audit trail and approver mechanism in Jenkins | Needs `when` conditions on CI stages, which changes CI structure; keeps the release credentials active for a flow that ran seldom; increases the risk of accidental rollback via a parameter |
| B. Administrator CLI runbook (selected) | CI stages stay unchanged; deliberate, human-run; reuses the guard functions | Audit trail is CloudTrail plus the runbook output rather than Jenkins |
| C. Separate rollback Jenkinsfile job | Clean separation | A second pipeline to maintain; more IAM surface |

Procedure (B):
1. Identify the target from the archived release record of the failed or earlier build (`previous_task_definition_arn`), or from `list-task-definitions` run under the Administrator's own credentials.
2. `release_guard.py check-scope` and `check-service` (the service must be healthy unless the rollback is a recovery; recovery from an unhealthy service needs an explicit `--recovery` flag that skips only the healthy-state check and prints a warning). Because Jenkins pipeline runs are serialized but this runbook is not, the Administrator also runs `baseline-fingerprint` before and `compare-baseline` immediately before the `update-service` call, so a release in progress is detected, and does not start a rollback while a Jenkins release run is active.
3. `describe-task-definition` for the target. `validate-contract` runs against it. `guard` extracts its image and requires the digest-pinned format, or a tag whose digest resolves in ECR.
4. Display the plan (current ARN, target ARN, image). The Administrator must type the target ARN to confirm.
5. `aws ecs update-service --cluster --service --task-definition <target ARN>` with only those arguments.
6. Run the same Verify logic with the target's own digest as the expected value.
7. The pre-rollback revision ARN is recorded as the new "previous" in the output.

The runbook runs under the Administrator's own credentials, not the Release_Role. This keeps the Release_Role certificate used by Jenkins only, and the Administrator's identity appears in CloudTrail for the rollback. In Step 6, the digest comparison uses `normalize-digest` on the target's pinned digest.

### 7. Cleanup procedure outline (Requirement 16)

The Cleanup_Runbook is an implementation-phase deliverable and is not written now. Outline:
1. **Light option:** set `min_capacity = 0` through Terraform (reviewed apply), then scale the service to zero. Fargate task charges stop; NAT, ALB, and CloudFront charges continue. Restoring `desiredCount >= 1` is required before the next release (Requirement 2.8).
2. **Full option, ordered:** (a) record the resources and the state key; (b) `terraform plan -destroy` for `envs/dev` and review it; (c) lift ECR protection deliberately: set `force_delete = true` in a reviewed apply, so the repository can be deleted with its images; (d) apply the destroy manually, then list the remaining task definition revisions of the family (they stay `ACTIVE` because of `skip_destroy = true`) and deregister them under Administrator credentials; (e) handle the bootstrap resources (state bucket) only after the dev state is empty, and only by an explicit administrator decision; (f) manually remove Roles Anywhere profiles and Jenkins roles if no longer needed.
3. **Recurring-cost resources to confirm removed:** NAT Gateway and Elastic IP, ALB, Fargate tasks, CloudFront distribution, CloudWatch Logs groups with retention, observability and security resources if enabled.
4. **Verification:** list NAT gateways, load balancers, ECS services and tasks, CloudFront distributions, Elastic IPs, VPC endpoints (interface endpoints are billable), and log groups; confirm none remain; confirm the Cost Explorer shows no ongoing daily charges the next day.
5. Jenkins never runs any of these steps.

### 8. Vulnerability scanning: assessment and findings handling (Requirement 18)

**Assessment of ECR basic scanning for Phase 1.** `modules/backend/ecr.tf` already sets `scan_on_push = true` on both repositories. That setting is preserved and unchanged. Basic scanning has no additional charge. Limitations:
- It focuses on operating-system packages of the image, so gaps remain for application dependencies such as npm packages.
- Results arrive asynchronously after the push, so the gate must wait or treat the scan as unknown.
- Results are advisory unless the pipeline enforces them. The fail-closed scan gate (amendment A1) enforces them: HIGH or CRITICAL findings and any unknown, invalid, or stale result block the release.
Conclusion: with the fail-closed gate and the npm audit gate of `ci-security-gates`, basic scanning is a sufficient Phase 1 baseline for dev. Not introduced without explicit approval: ECR enhanced scanning (Amazon Inspector), Amazon GuardDuty, and any third-party scanner (paid or additional tooling).

**Findings handling procedure** (documented in the implementation phase):
1. Triage: read the CRITICAL and HIGH names shown at approval; check whether each applies to the running package set and whether a fixed version exists.
2. Fix: rebuild the image from an updated base image or updated dependencies through CI, which produces a new tag and digest and a new scan; release that.
3. No exceptions: there is no acknowledgement or exception procedure (amendment A1). A blocked image is fixed by a new commit and a new build.

### 9. Manifest verification procedure (Requirement 22)

Status: **prepared only, not executed.** The Administrator runs it in two parts. It changes no Jenkins configuration, Jenkinsfile, Terraform module, or IAM policy, and it never pushes to, modifies, or deletes anything in the app repository (the Next.js repository and its lifecycle rules are never used for the test). Results are recorded in a results template (digests, media types, scan status, severity counts only; no secrets, no account IDs, no secret references).

**Scope and safety**
- Isolated target (Requirement 22 allows "a scratch repository or other isolated target"): the existing, unused `<name_prefix>-api` ECR repository (0 images, tag mutability `IMMUTABLE`, `scan_on_push = true`, same lifecycle rules as the app repository). Rationale: no new AWS resource, no IAM or permissions boundary change, and no Terraform state impact (images are not Terraform-managed). The execution role's permissions boundary (`JenkinsTerraformDevECSPermissionsBoundary`) allows ECR pull only on `<name_prefix>-app` and `<name_prefix>-api` (`ecr:GetAuthorizationToken` is allowed on `*`), so Fargate tasks can pull from the API repository, whereas a new `<name_prefix>-oci-verify` repository would be unpullable and a boundary exception would be an unapproved IAM change. The FastAPI service stays at desired count 0 and its task definition and service are not touched. The CI role and the Release_Role have no access to this repository. Lifecycle rule 2 covers only `sha-` tags, so the verification tags are not auto-expired and the cleanup below is mandatory. The repository itself is never created, modified, or deleted (Terraform ownership, `force_delete = false`).
- The Next.js repository `<name_prefix>-app` is untouched during Part A and Part B: no push, no scan, no tag, no delete, and no read (Requirement 22.17). Any comparison with existing images (for example `sha-6dda6c5` or `sha-4864693`, which are OCI image indexes) uses only the data already recorded in the Task 0 assessment, documented and not re-read.
- **Explicit-approval gates (Requirement 22.18).** There are exactly eight gates, G1 to G8. Before each gated action the Administrator reviews the exact command shown in the runbook and records one line in the results template, in the format `APPROVED <action> <target> <UTC timestamp>`. No line means no action. A line approves exactly one action on exactly one target, a retried action needs a new line, and an optional gate that is skipped is recorded as `not used`.

  | Gate | Step | Action | Target written in the line | Lines needed |
  |---|---|---|---|---|
  | G1 | A4 | `push` | `oci-verify-default,oci-verify-noprov` | one for the run (both tags) |
  | G2 | A6b | `start-image-scan` | `oci-verify-noprov` (Y) | one, Y only |
  | G3 | A6b | `start-image-scan` | `oci-verify-default` (X) | one, X only, a line separate from G2 |
  | G4 | CL3 | `delete-artifacts` | the two Test_Tags and their child digests | one for the cleanup run |
  | G5 | B2 | `register-task-definition` | revision label (`R-noprov`, `R-index`, `R-platform`) | one per revision |
  | G6 | B3 | `run-task` | revision label and number | one per task |
  | G7 | B5a | `stop-task` | revision label and number | one per task still running; a task that stopped by itself is recorded as `not needed: task stopped itself` |
  | G8 | B5b | `deregister-task-definition` | revision label and number | one per revision |

  Example: `APPROVED start-image-scan oci-verify-noprov 2026-01-01T12:10:00Z`. This replaces the earlier four-action wording (push, scan, run task, delete).
- **Identity verification (Requirement 22.20).** Before Part A (step A0.1) and again before Part B (step B0), the Administrator verifies the identity in use and records only the principal type (IAM user or assumed role) and yes/no answers. No account ID, ARN, principal name, or credential is recorded. A Jenkins-named principal or a selected Jenkins AWS profile is a STOP: the run does not start and the technical verdict is INCONCLUSIVE.
- **Two separate records per part (Requirement 22.9, 22.10).** The technical verdict (PASS, FAIL, INCONCLUSIVE) and the cleanup status (PENDING, DEFERRED, COMPLETED) are recorded independently, for Part A and for Part B. Cleanup never changes a verdict, and a COMPLETED cleanup never turns FAIL or INCONCLUSIVE into PASS. The X outcomes (image X, the default build) are observations and never cause FAIL.
- Runs from the Administrator workstation. Record `docker version`, `docker buildx version`, and the snapshotter from `docker info` (expected: containerd image store, Engine 29.9.3, buildx 0.38.1, the same as the Jenkins host). If they differ, the result does not represent CI and the run is repeated on the Jenkins host under the Administrator's direction.
- Tags: `oci-verify-default` (image X) and `oci-verify-noprov` (image Y), deliberately not `sha-` tags. Both are built from the same commit of `ecs-application` with the unchanged Dockerfile.
- Administrator credentials only. Registry host and account ID come from `aws sts get-caller-identity` at run time and are not written into any file.

**Part A: ECR format and scan (runnable before task 1; no Jenkins change, no running ECS service needed)**

Order (Requirement 22.19): the runbook and the results template are prepared first as documentation only, then the Administrator executes Part A. Approval gates apply at A4 (G1, push), A6b (G2 and G3, one `start-image-scan` line per image), and cleanup (G4).

| Step | Action | Record |
|---|---|---|
| A0 | A0.1 identity check (principal type and yes/no answers only; a Jenkins principal or profile is a STOP). A0.2 target check: `<name_prefix>-api` has mutability `IMMUTABLE`, `scan_on_push` true, 0 images, and neither Test_Tag exists. Anything else is a STOP | principal type, yes/no answers, repository settings, image count |
| A1 | `docker version`, `docker buildx version`, `docker info` (snapshotter line) | versions, snapshotter |
| A2 | Build X with the current CI command (`docker build -t <api repository>:oci-verify-default .`, default attestations). Build Y with `docker build --provenance=false -t <api repository>:oci-verify-noprov .` | build exit status |
| A3 | `docker buildx imagetools inspect` for each tag (after push, A4) | index or single manifest, children |
| A4 | Gate G1. Log in to ECR with Administrator credentials. Push X and Y to the `<name_prefix>-api` repository | pushed digest from each push output |
| A5 | For each tag: `aws ecr batch-get-image --accepted-media-types ...` and read `mediaType`. For an index, list the children (digest, `platform`, annotation `vnd.docker.reference.type`) and classify each digest as index digest, `linux/amd64` platform manifest digest, or attestation digest. Also `aws ecr describe-images` for `imageManifestMediaType`, `artifactMediaType`, and `imageDigest` | media types, classified digests, ECR digest vs pushed digest |
| A6 | Scan behavior. Poll `aws ecr describe-image-scan-findings` every 15 seconds for up to 5 minutes for each tag, and for X also for each child digest by `imageDigest`. A6b (optional, one gate per image): if no scan result exists after the wait, `aws ecr start-image-scan` may be run once per image, Y under G2 and X under G3, then polled again for up to 5 minutes. `start-image-scan` is a write call, allowed only in this Administrator-run procedure; ECR allows one manual scan per image digest per 24 hours. A failure of the X scan call (for example an unsupported-image error) is recorded by error name and is an observation | status (`COMPLETE`, `IN_PROGRESS`, `FAILED`, `UNSUPPORTED_IMAGE`, `ScanNotFoundException`, or no description) and severity counts only |
| A7 | Fill the expectations matrix below. Y rows are criteria, X rows are observations | match or mismatch per Y row; observed value per X row |
| A8 | Decide the Part A technical verdict (PASS, FAIL, INCONCLUSIVE) from the criteria below, then record the Part A cleanup status separately | verdict, cleanup status |

Expectations matrix (A7):

| Image | Expected manifest | Expected ECR digest relation | Expected scan |
|---|---|---|---|
| X (default attestations) | OCI image index with two children: `linux/amd64` image manifest and an attestation manifest (`unknown/unknown`) | Tag digest is the index digest, not the platform manifest digest | No result (`ScanNotFoundException`) or not `COMPLETE` |
| Y (`--provenance=false`) | One image manifest (OCI or Docker media type), no index, no attestation child | Tag digest equals the pushed digest and the manifest digest | `COMPLETE` within 5 minutes |

**Part A technical verdict (A8, Requirement 22.10).** The verdict depends only on these criteria, where X is the default build and Y is the `--provenance=false` build:
- **Y1:** Y resolves to a single image manifest with no attestation child.
- **Y2:** the digest ECR holds for the Y tag equals the digest printed by `docker push`.
- **Y3:** the ECR basic scan of Y reaches `COMPLETE` within the 5-minute wait, optionally after the single approved manual scan of Y (G2).
- **O1:** the X observations (kind, index, platform and attestation digests, scan outcome) are recorded, or the reason they could not be recorded is recorded.

PASS if and only if Y1, Y2, Y3, and O1 all hold. FAIL when the steps ran and Y1, Y2, or Y3 is not met. INCONCLUSIVE when a step or precondition could not complete, so that a criterion could not be judged: an identity STOP, a non-empty repository or an existing Test_Tag, a build or push failure, an unexpected API error that persists after one retry, or X observations missing without a recorded reason. The X outcome (index format, attestation child, scan result, or a `start-image-scan` error) is an observation and never causes FAIL (Requirement 22.14).

**Part B: ECS running digest (only after the first Administrator-applied infrastructure deployment, task 8)**

Part B uses one-off Fargate tasks that are separate from the App_Service. It starts with B0, which repeats the identity check (a Jenkins principal or profile is a STOP) and reads the runtime values. Each `register-task-definition` needs a G5 line, each `run-task` a G6 line, each `stop-task` of a still-running task a G7 line, each `deregister-task-definition` a G8 line, and the test image cleanup a G4 line (all in the format `APPROVED <action> <target> <UTC timestamp>`):
- Throwaway task definition family `<name_prefix>-oci-verify`: same CPU and memory as the app, the app's execution role (no task role), no secrets, no load balancer, no log group needed. The command is `node -e "setTimeout(()=>{},120000)"` (if the image sets an `ENTRYPOINT`, override `entryPoint` in the container definition). The image is pinned by digest (`<api repository URL>@sha256:<digest>`).
- Run with `aws ecs run-task` in the dev cluster, Fargate, `assignPublicIp DISABLED`, using the subnets and security group read from the live App_Service `networkConfiguration` (not hardcoded). The app's execution role (AmazonECSTaskExecutionRolePolicy plus the permissions boundary) can already pull from the `-api` repository, so no IAM change or temporary permission is needed.
- Image pull goes through the NAT Gateway in dev (or through ECR VPC endpoints when present). No new network resource is created.

| Step | Image pinned by digest | Record |
|---|---|---|
| B0 | Identity check and runtime values (service network configuration, role names) | principal type and yes/no answers; no account ID |
| B1 | Throwaway task definition template | none |
| B2 | G5 per revision: `R-noprov` (Y single manifest), `R-index` (X by its index digest), optional `R-platform` (X by its `linux/amd64` platform manifest digest) | revision numbers |
| B3 | G6 per task: `run-task` for each revision, launch failures recorded and not retried silently | tasks started, launch failure reason or call error name (account IDs masked), whether it reached RUNNING |
| B4 | `describe-tasks` for each started task | `lastStatus`, `stopCode`, `stoppedReason`, container `reason`, `exitCode` (account IDs masked), `containers[].image`, `containers[].imageDigest`; compare with the pushed, index, platform, and attestation digests |
| B5 | B5a: G7 `stop-task` only for a task still running (a task that stopped by itself is recorded as such). B5b: G8 `deregister-task-definition` per revision. B5c: confirm no `oci-verify` task remains | stop and deregister results |
| B6 | Decide the Part B technical verdict and record the Part B cleanup status separately | verdict, cleanup status |

**Part B technical verdict (B6, Requirement 22.10).** Criteria: **P1** the Y task was launched; **P2** ECS reported a `containers[].imageDigest` for it; **P3** that digest equals the digest Y was pushed with; **O2** the X results are recorded, whatever they are. PASS if and only if P1, P2, P3, and O2 all hold. FAIL when Y launched and the reported digest differs from the pushed digest, or when the Y launch failed because of the image itself. INCONCLUSIVE when the Y launch failed for an environmental or unclear reason (network, permissions, capacity, a B0 STOP, or a failed `run-task` call); the Administrator stops and decides with the user before any retry. Launch failures, stopped reasons, and container reasons are recorded with account IDs masked as `<account>`. The X results, including launch failures and pull errors, never change the verdict.

Cost and cleanup of Part B: a few minutes of one 0.25 vCPU Fargate task per revision, plus the pull through NAT. A task that is still running is stopped under G7 once its `describe-tasks` result is recorded (the test container normally ends by itself after about 120 seconds), and the throwaway task definition revisions are deregistered under G8.

**Decision matrix**

| Outcome | Verdict | Consequence |
|---|---|---|
| Part A: Y is a single manifest, ECR digest equals the pushed digest, scan `COMPLETE`, X recorded | Part A PASS | Resolve the Part A cleanup status (COMPLETED, or DEFERRED with all Requirement 22.21 items). Task 1 may then start and the Administrator may approve the CI change (`--provenance=false`). |
| Part A: Y single manifest but its scan is `UNSUPPORTED_IMAGE`, `FAILED`, or never completes | Part A FAIL | Stop. Every release would fail closed at the scan gate. Decide between a fix of the image or repository settings and enhanced scanning (Amazon Inspector), which needs explicit approval and is a paid service. There is no acknowledgement alternative (amendment A1). |
| Part A: Y is still an index or has an attestation child, `--provenance` is not accepted by `docker build`, or the Y ECR digest differs from the pushed digest | Part A FAIL | Stop. The flag does not achieve a single manifest on this host or the registry behaves unexpectedly. Use the fallback (the guard resolves the platform manifest digest) only after a design revision. |
| Part A: identity STOP, non-empty repository or existing Test_Tag, persistent build, push, or API error | Part A INCONCLUSIVE | Stop and resolve the cause (switch credentials and restart at A0.1, or ask). Task 1 does not start. |
| Part A: X scans `COMPLETE`, or X shows any other unexpected result | no effect | Observation only. Record it in the notes. |
| Part B: Y task launched, ECS digest equals the pushed digest, X recorded | Part B PASS | Keep this design and finalize the guard digest comparison. Part B is complete only after its cleanup status is COMPLETED. |
| Part B: ECS reports a digest for Y that differs from the pushed digest, or Y fails to launch because of the image | Part B FAIL | Revise the Verify logic to compare against the digest ECS reports, as proven by the test, before tasks 4.x and 12.7 are implemented (Requirement 22.13). |
| Part B: Y launch failure for an environmental or unclear reason, or a B0 STOP | Part B INCONCLUSIVE | Stop and decide with the user before any retry. |
| Part B: ECS reports the platform manifest digest for X (index) only, and Y passes | no effect | Not relevant for the release path. Record it. |

**Cleanup (mandatory, narrowly scoped; Requirements 22.9, 22.16, 22.21). Recorded as a status separate from the verdict.** Lifecycle rule 2 covers only `sha-` tags, so the test images are removed by hand under Administrator credentials (the Release_Role is denied ECR deletes), after the G4 line `APPROVED delete-artifacts <target> <UTC timestamp>` is recorded.
- Status values, recorded separately for Part A and Part B: `PENDING` (no cleanup decision made; not an acceptable end state), `DEFERRED` (see below), `COMPLETED`. COMPLETED means the cleanup below was done within its exact scope, the G4 line is recorded, and the repository was verified to hold no image. For Part B, COMPLETED additionally means every test task is stopped (G7 recorded, or recorded as having stopped by itself) and every throwaway task definition revision is deregistered (G8).
- Scope: only the exact tags `oci-verify-default` and `oci-verify-noprov`, and the manifests those tags reference: for the default build the image index, its `linux/amd64` platform child manifest, and its attestation child manifest; for the `--provenance=false` build the single manifest. Deletion uses `aws ecr batch-delete-image` with explicit `imageTag=` or `imageDigest=` identifiers only.
- Pre-delete safety check, for each digest to delete: run `aws ecr describe-images --image-ids imageDigest=<digest>` and confirm that `imageTags` contains only the two test tags or is empty (an untagged child of the test index), and that no other tag references it. Children are found by listing the index and comparing digests. If any digest carries a non-test tag, stop and do not delete it.
- Banned: deleting all images, `delete-repository`, any lifecycle policy change, and any filter or bulk deletion. Layers shared between images are not a concern, because `batch-delete-image` removes manifests and ECR reference-counts layers.
- Afterwards confirm with `aws ecr describe-images` that the `-api` repository holds no test image. The repository is not deleted. For Part B the Administrator also confirms that no running `oci-verify` task, temporary log group, or service remains. Record the cleanup status in the results template (Part A section 9.2, Part B section 10.5).
- **DEFERRED (Requirement 22.21).** Valid only when all of these are recorded: the Administrator's approval of the deferral with the Administrator name and the UTC time; the reason for retention; the exact retained image tags and digests; the intended cleanup checkpoint; the name of the Administrator responsible for the cleanup; and confirmation that no unrelated image was pushed to the `-api` repository while the cleanup is deferred. A deferral of the Part A cleanup (normally because Part B needs the images) does not waive the cleanup after Part B: the Part B cleanup (test images, tasks, and throwaway revisions) must reach COMPLETED at or after Part B, and Part B is not complete until it does.

**Ordering (confirmed; Requirements 1.8 to 1.10, 22.1, 22.15, 22.19, 22.22):**
1. Prepare the runbook and results template (documentation only).
2. The Administrator executes Part A (identity check A0.1 first, gates G1 to G3 as used). The Part A technical verdict must be PASS.
3. The Administrator records the Part A cleanup status: COMPLETED, or DEFERRED with every Requirement 22.21 item. PENDING blocks the next step.
4. **Task 1 gate (Requirement 22.22).** Task 1 (guard script) starts only when the Part A technical verdict is PASS and the Part A cleanup status is COMPLETED, or DEFERRED with all Requirement 22.21 items recorded. FAIL, INCONCLUSIVE, and PENDING all block Task 1. The verdict and the cleanup status stay separate records, so PASS with DEFERRED cleanup is valid, and a COMPLETED cleanup never turns FAIL or INCONCLUSIVE into PASS.
5. The Administrator explicitly approves the CI change (`--provenance=false`), and it is made in the Jenkinsfile.
6. Jenkins runs on a new commit and creates a new immutable single-manifest `sha-<7hex>` image.
7. That image is used for the first Administrator-controlled Terraform deployment.
8. Part B runs after the ECS service is running and before the release Verify logic is finalized (B0 identity check first). Part B is not a precondition of the CI change. Part B is complete only when its technical verdict is recorded and its cleanup status is COMPLETED, including the cleanup deferred from Part A.
Until Part B reports, the guard digest comparison functions are written against single-manifest equality (tag digest equals manifest digest equals ECS-reported digest) and are finalized afterwards. If Part B fails, the design and Verify logic are revised first (Requirement 1.10), and `--provenance=false` stays unless the user decides otherwise.

## Data Models

### Configuration_Contract (resolves N10, RESOLVED)

Decision: a **non-secret JSON file in the repository** (`release/contract/dev-app.contract.json`), reviewed in pull requests, **verified at runtime against AWS on every release**. The file stores names, patterns, and non-secret literal values taken from the Terraform source. It never stores an account ID, role ARN, secret ARN, target group ARN, or ECR registry host. Those are built at runtime from `aws sts get-caller-identity` and the contract region, or read from the live service, and compared with the contract rules. Rejected alternatives: deriving the contract from Terraform outputs needs state access that Jenkins must not have; storing it only in Jenkins configuration makes it unreviewable.

**Real values.** They come from `modules/backend/ecs.tf`, `locals.tf`, `logs.tf`, `ecr.tf`, `iam-lookups.tf`, `variables.tf` defaults, and `envs/dev/terraform.tfvars` (read-only review). `name_prefix = "${app_name}-${environment}"` with `app_name = "eruditiontx-app"` and `environment = "ecs-dev"` gives `eruditiontx-app-ecs-dev`.

| Contract field | Real value | Source |
|---|---|---|
| `name_prefix` | `eruditiontx-app-ecs-dev` | `locals.tf`, `terraform.tfvars` |
| `region` | `us-east-1` | `terraform.tfvars` (`aws_region`) |
| `cluster_name` | `eruditiontx-app-ecs-dev-cluster` | `ecs.tf` |
| `service_name` | `eruditiontx-app-ecs-dev-svc` | `ecs.tf` |
| `family` | `eruditiontx-app-ecs-dev-app` | `ecs.tf` |
| `container_name` | `eruditiontx-app-ecs-dev-app` (equal to `family`) | `ecs.tf` |
| `container_count` | `1` | `ecs.tf` |
| `ecr_repository_name` | `eruditiontx-app-ecs-dev-app` | `ecr.tf` |
| `ecr_registry_host` | runtime: `<account>.dkr.ecr.us-east-1.amazonaws.com` | not stored |
| `network_mode` | `awsvpc` | `ecs.tf` |
| `requires_compatibilities` | `["FARGATE"]` | `ecs.tf` |
| `cpu` / `memory` | `"256"` / `"512"` (module defaults `task_cpu`, `task_memory`; not overridden in tfvars) | `variables.tf` |
| `execution_role_name` | `eruditiontx-app-ecs-dev-ecs-execution` | `iam-lookups.tf` |
| `task_role_name` | `eruditiontx-app-ecs-dev-ecs-task` | `iam-lookups.tf` |
| `port_mappings` | `[{"containerPort": 3000, "protocol": "tcp"}]` | `container_port = 3000` in `terraform.tfvars` |
| `essential` | `true` | `ecs.tf` |
| `log_configuration` | driver `awslogs`; `awslogs-group` = `eruditiontx-app-ecs-dev-app`; `awslogs-region` = `us-east-1`; `awslogs-stream-prefix` = `app` | `logs.tf`, `ecs.tf` |
| `environment` (exact set) | `DB_NAME` = `teacher_student_db`; `STAFF_ADMIN_DB_NAME` = `admin_staff_mongodb` | `terraform.tfvars` (`db_name`, `staff_admin_db_name`); non-secret database names |
| `secrets` (exact set) | empty list. `app_secret_arn` and `staff_admin_secret_arn` are `null` in the current tfvars, so no secret is injected into the Next.js task | `locals.tf`, `terraform.tfvars` |
| `service.launch_type` | `FARGATE` | `ecs.tf` |
| `service.assign_public_ip` | `DISABLED` | `ecs.tf` |
| `service.load_balancer` | one entry: container `eruditiontx-app-ecs-dev-app`, port `3000` | `ecs.tf` |
| `service.deployment_circuit_breaker` | `enable = true`, `rollback = true` | implementation change |
| `forbid` | privileged mode, `linuxParameters.capabilities.add`, additional containers, volumes, host or bridge network mode | design |

The secrets row deserves a note. The current dev tfvars holds a FastAPI secret ARN (`api_mongodb_secret_arn`). It belongs to the API service, which is out of scope, and it is not copied into the contract or this document. If a secret is later added to the Next.js task, the contract's `secrets` set and name pattern change in the same pull request as the Terraform change.

```json
{
  "contract_version": 1,
  "name_prefix": "eruditiontx-app-ecs-dev",
  "region": "us-east-1",
  "cluster_name": "eruditiontx-app-ecs-dev-cluster",
  "service_name": "eruditiontx-app-ecs-dev-svc",
  "family": "eruditiontx-app-ecs-dev-app",
  "container_name": "eruditiontx-app-ecs-dev-app",
  "container_count": 1,
  "ecr_repository_name": "eruditiontx-app-ecs-dev-app",
  "network_mode": "awsvpc",
  "requires_compatibilities": ["FARGATE"],
  "cpu": "256",
  "memory": "512",
  "execution_role_name": "eruditiontx-app-ecs-dev-ecs-execution",
  "task_role_name": "eruditiontx-app-ecs-dev-ecs-task",
  "port_mappings": [{"containerPort": 3000, "protocol": "tcp"}],
  "log_configuration": {
    "logDriver": "awslogs",
    "options": {
      "awslogs-group": "eruditiontx-app-ecs-dev-app",
      "awslogs-region": "us-east-1",
      "awslogs-stream-prefix": "app"
    }
  },
  "environment": {
    "DB_NAME": "teacher_student_db",
    "STAFF_ADMIN_DB_NAME": "admin_staff_mongodb"
  },
  "secrets": [],
  "service": {
    "launch_type": "FARGATE",
    "assign_public_ip": "DISABLED",
    "load_balancer": {"container_name": "eruditiontx-app-ecs-dev-app", "container_port": 3000},
    "deployment_circuit_breaker": {"enable": true, "rollback": true}
  },
  "forbid": ["privileged", "linuxParameters.capabilities.add", "extra_containers", "volumes", "host_network"]
}
```

**Runtime verification (every release, and again in the concurrency check).** `validate-contract` receives the live `describe-services` and `describe-task-definition` JSON plus the runtime account and region, and checks:
- The configured cluster, service, family, and repository URL (Jenkins variables) equal the contract.
- The service's `loadBalancers`, `launchType`, `networkConfiguration.awsvpcConfiguration.assignPublicIp`, and circuit breaker values equal the contract. The target group ARN is not in the contract; it is taken from the live service and only required to be present.
- The baseline task definition's `family`, container name, `cpu`, `memory`, `networkMode`, `requiresCompatibilities`, port mappings, log options, environment set, and secrets set equal the contract. The task and execution role ARNs equal `arn:aws:iam::<runtime account>:role/<contract role name>`. No IAM read permission is granted, so role existence is proven indirectly: the live service already runs with those ARNs.
- The container image starts with `<runtime registry host>/<contract ecr_repository_name>` followed by `:` or `@`.
- The ECR tag lookup uses the contract repository name (Release Preconditions, step 3), which cross-checks the CI push target.
- Violations list field names only. Environment values and secret references are never printed.

**Generating and confirming the contract (implementation step).** Values that cannot be known before provisioning are confirmed afterwards, by the Administrator, outside Jenkins:
1. The implementation phase writes the contract from the real values in the table above.
2. After the first infrastructure deployment, the Administrator runs `release_guard.py generate-contract` locally with Administrator credentials. It reads `terraform output` (`ecs_cluster_name`, `ecs_service_name`, `ecr_repository_url`, `app_task_definition_family`) and the live `describe-services` and `describe-task-definition`, and writes a draft contract to a temporary file. It never writes secret values.
3. The Administrator diffs the draft against the committed contract. Any difference is resolved by correcting the contract or the infrastructure, then confirmed in the pull request.
4. The Administrator records the confirmation in the release runbook. **No release runs until this confirmation exists.**
5. After every intentional container configuration change (procedure above), the same generate-and-diff step repeats.

### Candidate task definition

Fields kept from `describe-task-definition` `taskDefinition`: `family`, `taskRoleArn`, `executionRoleArn`, `networkMode`, `containerDefinitions`, `volumes`, `placementConstraints`, `requiresCompatibilities`, `cpu`, `memory`, `runtimePlatform`, `ephemeralStorage`, `pidMode`, `ipcMode`, `proxyConfiguration`, `inferenceAccelerators`, `enableFaultInjection` (when present). Removed: `taskDefinitionArn`, `revision`, `status`, `requiresAttributes`, `compatibilities`, `registeredAt`, `registeredBy`, `deregisteredAt`. Changed: `containerDefinitions[app].image` only. Fields absent in the baseline stay absent in the candidate.

### Release record (`.release/release-record.json`, archived, non-secret)

```json
{
  "build_number": "<n>",
  "git_commit_sha": "<40 hex>",
  "image_tag": "sha-<7hex>",
  "image_digest": "sha256:<64 lowercase hex, canonical>",
  "image_reference": "<repository_url>@sha256:<64 lowercase hex>",
  "baseline_task_definition_arn": "<arn>",
  "baseline_revision": "<n>",
  "baseline_hash": "<64 lowercase hex>",
  "cluster": "<name>",
  "service": "<name>",
  "family": "<name>",
  "previous_task_definition_arn": "<arn>",
  "previous_image_reference": "<ref>",
  "new_task_definition_arn": "<arn or null>",
  "approved_by": "<user id or null>",
  "approved_at": "<utc timestamp or null>",
  "scan_status": "<COMPLETE | FAILED | UNSUPPORTED_IMAGE | UNKNOWN | other>",
  "scan_critical_count": "<n>",
  "scan_high_count": "<n>",
  "scan_gate_result": "<PASS, recorded only when the gate passed>",
  "outcome": "DEPLOYED | SKIPPED_SAME_IMAGE | ROLLED_BACK | TIMEOUT | FAILED | ABORTED"
}
```

ARNs here contain the account ID. They appear in the private Jenkins build artifacts, not in the repository, and are not secrets. They are not printed with environment values or secret references.

### Archived artifacts

| Artifact | Content | Secret-free |
|---|---|---|
| `release-record.json` | as above | yes |
| `release-diff.txt` | changed field paths only | yes |
| `verification-summary.txt` | deployment state, counts, digest match, target states | yes |

Not archived: baseline and candidate JSON (they contain environment values and secret references), Terraform plan files, and plan JSON (Requirement 15.8). They are deleted in `post { always }` (Requirement 14.5).

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid executions of a system-essentially, a formal statement about what the system should do. Properties serve as the bridge between human-readable specifications and machine-verifiable correctness guarantees.*

Scope: these properties cover the release guard script, which consists of pure functions over JSON and strings. The Jenkinsfile structure, IAM policies, Terraform configuration, and AWS service behavior are not suitable for property-based testing and are covered in the Testing Strategy.

**Property reflection.** Starting from the prework: the candidate-image-only property absorbs the "read-only fields stripped and others preserved" round trip and the field-by-field diff check, so those are one property. The digest-reference format and the "no mutable tag" check are one property. The tag format and tag derivation are separate (derivation from a commit, validation of a given string). Service precondition and verification evaluation stay separate because they check different JSON and different states. Redaction covers requirements 12.4 and 14.4. Digest normalization (Property 16) is separate from the tag-and-digest check (Property 3) because it is a property of one function, while Property 3 is about the comparison that uses it. The scan gate adds Properties 19 and 21 (decision, summary content; the acknowledgement-binding Property 20 is removed by amendment A1); they stay separate because they test three different functions. The concurrency check adds Properties 17 and 18; it is a design-level control with no dedicated requirement, so those properties cite the requirements it protects (5.1, 5.2, 10.3, 10.4, 10.10, 12.1).

### Property 1: Image tag derivation

*For any* 40-character lowercase hex commit SHA, the derived image tag is `sha-` followed by the first 7 characters, and it matches `^sha-[0-9a-f]{7,40}$`.

**Validates: Requirements 1.5, 3.4**

### Property 2: Tag format validation

*For any* string, `check-tag` accepts it if and only if it matches `^sha-[0-9a-f]{7,40}$`, and `latest` or any other mutable-looking tag is rejected.

**Validates: Requirements 3.4, 6.7**

### Property 3: Tag and digest verification

*For any* pair of a CI digest and an ECR-resolved digest (or absent ECR result), `check-digest` accepts if and only if both are present, both normalize successfully to the canonical form `^sha256:[0-9a-f]{64}$`, and the canonical forms are equal. In particular, two digests that differ only in the case of hex letters are accepted as equal, and a pair that differs in any hex digit is rejected.

**Validates: Requirements 3.5, 3.6**

### Property 4: Digest-pinned image reference

*For any* repository URL and any valid digest (in either hex case), the reference built by `build-candidate` equals `<repository_url>@<canonical digest>`, contains no tag separator after the repository path, and matches `^[^@:\s]+(:[0-9]+)?(/[^@\s]+)@sha256:[0-9a-f]{64}$`.

**Validates: Requirements 6.1, 6.7**

### Property 5: Candidate differs from baseline only in the image

*For any* valid baseline task definition (including read-only fields) and valid image reference, the candidate contains none of the read-only fields, every non-read-only field of the baseline outside the app container image is identical in the candidate, the app container image equals the new reference, and `diff` reports exactly one changed path, `containerDefinitions[app].image`, unless the image was already equal, in which case it reports none.

**Validates: Requirements 5.6, 5.7, 5.8**

### Property 6: Any extra difference is rejected

*For any* valid candidate and any single mutation of a non-image field (a role, CPU, memory, environment entry, secret entry, port, log option, added container, or privileged flag), `diff` reports that field and the guard rejects the candidate.

**Validates: Requirements 5.7, 5.8**

### Property 7: Contract validation

*For any* baseline that satisfies the contract, `validate-contract` accepts it. *For any* baseline derived from a satisfying one by violating one contract field (family, container name, task role, execution role, network mode, compatibilities, CPU, memory, ports, log configuration, environment set, secret reference, extra container, privileged mode, or added Linux capability), it rejects it and the output names that field and contains no environment value or secret reference. The same holds for the live-service fields of the contract (launch type, public IP assignment, load balancer container and port, circuit breaker values, and a container image outside the contract repository).

**Validates: Requirements 5.2, 5.3, 5.4, 5.5**

### Property 8: Scope guard

*For any* configured cluster, service, family, and repository URL and any contract, `check-scope` accepts if and only if all four equal the contract values (and the repository URL equals the runtime registry host and the contract repository name).

**Validates: Requirements 4.1, 4.2, 4.3, 4.4**

### Property 9: Service precondition

*For any* describe-services result, `check-service` accepts if and only if the service exists and is active, `desiredCount >= 1`, `runningCount == desiredCount`, the primary deployment `rolloutState == COMPLETED` with no other in-progress deployment, and the circuit breaker is present with `enable == true` and `rollback == true`; otherwise it rejects and names the failed condition. A service with the circuit breaker missing or disabled is always rejected.

**Validates: Requirements 2.8, 2.9**

### Property 10: Approver fails closed

*For any* string value of the approver variable (including absent, empty, and whitespace-only), `check-approver` accepts if and only if the value contains at least one non-whitespace character.

**Validates: Requirements 10.1, 10.2**

### Property 11: Skip decision

*For any* baseline and candidate image reference, `decide` returns `SKIP` if and only if the baseline app container image string equals the candidate reference.

**Validates: Requirements 10.3, 10.11**

### Property 12: Service update arguments

*For any* cluster, service, and task definition ARN, the argument list built for `update-service` contains exactly those three options. *For any* list containing a desired count, network configuration, load balancer, deployment configuration, or force-new-deployment option, `check-update-args` rejects it.

**Validates: Requirements 6.3, 6.4, 6.5**

### Property 13: Verification outcome

*For any* combination of service state, running task digests, and target health, `evaluate-verification` returns `DEPLOYED` if and only if the primary deployment references the expected new ARN with `rolloutState == COMPLETED` and no other deployment, `runningCount == desiredCount >= 1`, every running task digest, after normalization, equals the expected canonical digest (so a digest that differs only in hex case still matches), and every target is `healthy`. It returns `ROLLED_BACK` when the service references a revision other than the expected new ARN after the update, and never returns `DEPLOYED` when `desiredCount` is 0.

**Validates: Requirements 11.2, 11.3, 11.4, 11.5, 11.6, 11.7, 12.1**

### Property 14: Redaction

*For any* task definition containing environment values and secret references, the output of `redact`, `diff`, and failure diagnostics contains none of the environment values or secret reference strings.

**Validates: Requirements 12.4, 14.2, 14.4**

### Property 15: Rollback target validation

*For any* rollback target task definition, the rollback guard accepts it if and only if its family equals the expected family, `validate-contract` accepts it, and its app image is digest-pinned.

**Validates: Requirements 12.9**

### Property 16: Digest normalization

*For any* string `d`, `normalize-digest(d)` succeeds if and only if, after trimming surrounding whitespace, `d` is `sha256:` followed by exactly 64 hexadecimal characters of either case. When it succeeds, the result matches `^sha256:[0-9a-f]{64}$`. *For any* accepted `d`, `normalize(normalize(d)) == normalize(d)` (idempotent), and `normalize(d) == normalize(d')` whenever `d'` equals `d` with the case of any hex letters changed (case-insensitive equivalence). *For any* input with a missing or wrong-case prefix (`SHA256:`, `sha1:`, none), a non-hex character, fewer or more than 64 hex characters, or an empty value, it is rejected.

**Validates: Requirements 1.3, 3.2, 3.5, 3.6, 11.4**

### Property 17: Baseline change detection

*For any* approved baseline identity (task definition ARN, revision, `baseline_hash`, deployment ids with `rolloutState` and `status`, `desiredCount`, `runningCount`, circuit breaker `enable` and `rollback`), `compare-baseline(approved, approved)` returns no changed fields. *For any* current identity that differs from the approved one in at least one of those fields, it returns a non-empty list that names exactly the differing fields and no value. `baseline_hash` is deterministic (the same task definition content in any key order, with any read-only fields present or absent, gives the same hash) and any change to a non-read-only field changes it.

**Validates: Requirements 5.1, 5.2, 10.3, 10.10**

### Property 18: Recheck gate

*For any* combination of fresh `describe-services` data, fresh task definition, tag-to-digest result, approver variable, and `APPROVED_BY` value, the pre-deployment concurrency check allows the write if and only if the baseline comparison is empty, `check-scope`, `check-service` (including no in-progress deployment and the circuit breaker), and `validate-contract` accept, the tag digest still equals the approved canonical digest, the approver variable is non-blank, and `APPROVED_BY` equals it.

**Validates: Requirements 5.2, 10.1, 10.2, 10.4, 10.10**

### Property 19: Scan gate decision (amended A1)
*For any* scan result (status, severity counts, findings, timestamps), the gate passes if and only if the status is `COMPLETE`, the response is valid and consistent, the freshness policy holds, and the HIGH and CRITICAL counts are both zero. Every other input, including a missing scan (`ScanNotFoundException`) after the deadline, a malformed response, or an error, fails. There is no input that makes the gate pass through an acknowledgement.
**Validates: Requirements 18.4, 18.5, 18.7**
### Property 20: Removed (amendment A1)
The acknowledgement property is removed together with the acknowledgement mechanism. No prior approval, exception, or typed text can pre-approve a release.

### Property 21: Scan summary content

*For any* scan result, the output of `format-scan-summary` contains the status, the CRITICAL and HIGH counts equal to the counts in the input, and exactly the names of the CRITICAL and HIGH findings, and contains no description, URI, package name, or attribute value from the input.

**Validates: Requirements 18.4, 18.9**

## Error Handling

| Condition | Behavior | Writes performed |
|---|---|---|
| CI stage fails | Release stages are skipped | none |
| Approver variable missing or blank | Fail at Release Preconditions | none |
| Tag invalid, tag absent in ECR, or ECR digest differs from CI digest | Fail | none |
| Cluster, service, or family name mismatch | Fail | none |
| Service missing, `desiredCount` 0, not stable | Fail with "Initial_Provisioning or Administrator recovery required" | none |
| Contract violated | Fail, list field names | none |
| Candidate differs beyond image | Fail, list field names | none |
| Scan has HIGH or CRITICAL findings, status is not `COMPLETE` (including a failed or timed-out read, or `AccessDenied` on the scan call), or the response is invalid or stale | Abort with no write. No acknowledgement path | none |
| Approval rejected, timed out, or given by a user other than the approver | Abort | none |
| Approval rejected or 60 min timeout | Abort | none |
| Concurrency check finds a changed baseline (service revision, deployment ids or state, desired count, circuit breaker, task definition hash), an in-progress deployment, a contract violation, a digest change, or an approver mismatch | Abort, list changed field names, require a new run and approval | none |
| Circuit breaker missing or disabled on the live service | Abort at Release Preconditions | none |
| Digest not in canonical form or not normalizable | Abort at Release Preconditions | none |
| ECR repository, registry host, or configured names differ from the contract | Abort at Release Preconditions | none |
| `register-task-definition` fails | Fail | none beyond possible partial registration of an unused revision |
| `update-service` fails | Fail, no success reported | one unused task definition revision remains registered |
| Deployment fails, circuit breaker rolls back | Verify returns `ROLLED_BACK`, build fails, diagnostics printed | ECS rolled back to last steady deployment |
| Verification timeout | Build fails with `TIMEOUT`, diagnostics printed | none by Jenkins; ECS may still be converging, so the log tells the operator to re-check |
| Jenkins aborts or crashes mid-release | Post step deletes temporary files; the release record may be incomplete | The operator reads service events and the previous ARN from the archived record |
| Unexpected AWS CLI error (throttling, access denied) | Fail the stage, log exit status | none unless it happens after update-service |

Notes:
- Registered but unused task definition revisions remain after a failed update. They are harmless and kept (`skip_destroy`, no deregister permission).
- Jenkins never issues a second `update-service` to roll back. The circuit breaker is the only automatic rollback. A failed rollback by ECS appears in service events and diagnostics.
- A missing or disabled circuit breaker is a precondition failure (decision 5, RESOLVED), not a runtime condition. The Terraform circuit-breaker apply is therefore a prerequisite of the first release, and the check runs again in the concurrency check so a change during the approval wait is caught.

## Testing Strategy

Property-based testing applies only to the guard script. Terraform, IAM, Jenkinsfile structure, and AWS behavior use other methods, because they are declarative configuration or depend on external services.

### Guard script (unit and property tests)

- Library: `hypothesis` with `pytest` for the property tests, installed as a dev dependency only; the script itself uses only the standard library. Do not implement property testing from scratch.
- Each correctness property (1-21) is implemented as a single property test with at least 100 iterations (`max_examples=100`).
- Tag each test with a comment: `Feature: ecs-continuous-deployment, Property <n>: <property text>`.
- Generators: random task definitions (container lists, environment, secrets, ports, log options, read-only fields), random describe-services, describe-tasks, and target-health structures, random strings for tags, digests (valid lowercase, valid upper-case, wrong prefix, non-hex, wrong length, whitespace-padded), and approver values; random baseline identities with single-field mutations for `compare-baseline`; random task definitions with shuffled key order for `baseline_hash`.
- Scan generators: random `describe-image-scan-findings` shapes (any status, severity counts, findings, timestamps, pagination token) covered by the `ci-security-gates` evaluator tests.
- Scan unit examples: HIGH-only `COMPLETE` fails; CRITICAL fails; no scan record fails after the deadline; stale findings fail; the dry-run path performs only the read.
- Unit tests (examples): a golden baseline from a sanitized fixture of the real task definition shape with fake values; first baseline in tag form; empty `containerDefinitions`; two containers; digest in upper case; unknown extra fields preserved in the candidate; the contract file loads and a fixture built from the real contract values validates; a baseline with a service that has no `deploymentCircuitBreaker` block is rejected.

### Pipeline checks

- **Static review of the Jenkinsfile** (script or lint): no `terraform` command in release stages; no `|| true`; no `set -x`; `input` precedes `register-task-definition` and `update-service` textually and in flow; no `update-service` in any `post` block; branch gate present; release stages use the release profile only.
- **Dry-run mode** (`RELEASE_DRY_RUN=true`, a pipeline parameter default false): runs every stage through Build Candidate and Diff, prints the intended `register-task-definition` and `update-service` commands, and performs neither. The approval step is skipped in dry run. Replay in Jenkins and then compare with CI behavior.
- **CI unchanged verification:** a text comparison of the `Push Docker Image to ECR` stage before and after the change permits only the added digest-export command and the `--provenance=false` option in the Build Docker Image stage. Then run a build before and after on the same commit and compare stage order, ECR duplicate-tag behavior (a second run on the same tag skips the push), the retry path (simulated push failure still reaches the `RETRY_STATUS` logic), and the digest check output. The runtime differences are the extra `.release/image-digest.txt` file (content must match `^sha256:[0-9a-f]{64}$`) and the pushed tag resolving to a single image manifest (no index, no attestation child) with a completed ECR scan.
- **Permission mapping check:** a script extracts every `aws <service> <operation>` from the release stages of the Jenkinsfile and compares the set to the call column of the permission mapping table and to the actions in the role policy. Any difference fails the check. The result is then confirmed by policy simulation.
- **Concurrency check test:** in dry run and on dev, change the service (for example update a tag on the service or register a new revision) while the approval is pending, then approve; the build must abort with the changed field names and no write.
- **Verification on dev:** after Administrator provisioning, a release with the same image exercises `SKIP`; a release of a new commit exercises the full path; a deliberately failing image (for example a container that exits) exercises the circuit-breaker path and the diagnostics.

- **Scan gate check:** the static Jenkinsfile test also asserts that the scan call is read-only (`describe-image-scan-findings` only), that the gate precedes the approval, and that the scan call appears in the permission map.
- **Manifest verification:** Part A and Part B of the Manifest_Verification (section 9) are Administrator-run before the CI flag change is relied on and before the Verify logic is finalized. Each part records a technical verdict and a separate cleanup status. Task 1 is gated on a Part A PASS with cleanup COMPLETED or validly DEFERRED (Requirement 22.22). The gate and verdict rules are documentation and procedure checks, not property-tested.
- **Acceptance and negative tests:** the Administrator-run Phase 1 acceptance test plan (below) and the controlled IAM negative test (IAM section) are required before Phase 1 is declared complete.

### Terraform

- `terraform fmt -check -recursive`, `terraform init -lockfile=readonly`, `terraform validate`, and `terraform plan` run in `ecs-terraform/envs/dev` through the existing workflow. `terraform apply` is never run by the implementation tasks or by Jenkins; the Administrator reviews the plan.
- Plan expectations: for a configuration already deployed with the old code, the change shows the service in-place update (circuit breaker) and no replacement; for clean-slate it shows resources to add. `force_delete` change on the ECR repositories shows as an in-place update.
- Drift check after each release: plan shows no change for the app service or task definition.

### IAM

- Policy simulation covers every row of the permission mapping table (including `ecr:DescribeImageScanFindings` on the app repository) as an expected `allowed` case, plus the denied cases above, including the excluded permissions and the `-api` repository. The controlled negative test then confirms the denials with real calls. Run by the Administrator after applying the role. The Terraform side is checked with `terraform validate` and plan review; the plan must show no change to `JenkinsECRPushDevRole`.
- Review checklist from `aws-security.md`: no wildcards beyond those documented, no `AdministratorAccess`, no hardcoded account ID, no state bucket access.

### Not property-tested (and why)

| Area | Reason | Method |
|---|---|---|
| Terraform lifecycle, circuit breaker, ECR flag | Declarative IaC | `validate`, plan review, drift check |
| IAM role and policies | Declarative; behavior is AWS-evaluated | Policy simulation, review |
| Jenkins stage ordering and approval gate | Pipeline structure | Static review, dry run, replay |
| ECS and ELB behavior | External services | Integration run on dev |
| Cleanup and rollback runbooks | Human procedure | Walkthrough on dev (after approval) |

## Phase 1 Acceptance Test Plan (Requirements 19, 20)

All scenarios are Administrator-run on the dev Next.js service only, with evidence recorded in the runbook log (build number, log excerpt without values, archived release record). None changes Foundational_Infrastructure. Scenarios that exercise pure guard rules are also covered by unit and property tests, so the live run confirms wiring, and the tests cover the input space.

| # | Scenario | Trigger | Expected result | Evidence | Also covered by |
|---|---|---|---|---|---|
| E1 | Successful release | Release a new commit and approve | Verify returns `DEPLOYED`; service on the new ARN and digest | Release record, verification summary | Property 13 |
| E2 | Rejected approval | Click abort at the prompt | Build aborted; no task definition registered; no service update | Console log, task definition list unchanged | Static check that `input` precedes writes |
| E3 | Approval timeout | Let the 60-minute timeout elapse (a short test timeout may be set in a dry-run copy of the job) | Aborted with no write | Console log, unchanged service | Static check |
| E4 | Non-approver | A different Jenkins user opens the prompt | Not accepted | Prompt refusal, console log | Properties 10, 18, 20 |
| E5 | Duplicate tag, same digest | Re-run the build on the same commit | Existing duplicate-tag path preserved; release continues or takes the SKIP path | Console log, release record | Property 11 |
| E6 | Digest mismatch | A recorded CI digest altered in a test copy of the job so it differs from the ECR digest of the tag | Rejected before any registration | Console log | Properties 3, 16 |
| E7 | Existing tag with different content | Push a different image under an existing tag | Fails at ECR (tags are immutable in dev tfvars) | ECR error in log | Integration only |
| E8 | Same-image SKIP | Release the already deployed digest | `SKIP`; Verify confirms the running digest; no registration | Release record outcome `SKIPPED_SAME_IMAGE` | Property 11 |
| E9 | Circuit-breaker failure | Failing-image method below | Service returns to the previous revision; Verify returns `ROLLED_BACK`; build fails with diagnostics | Service events, release record, verification summary | Property 13 |
| E10 | Baseline changed during approval | While the prompt waits, register a new revision with a tag change or point the service elsewhere (Administrator) | Recheck aborts, lists changed fields, no write | Console log | Properties 17, 18 |
| E11 | Dry run | `RELEASE_DRY_RUN=true` | Stages through scan gate pass; intended commands printed; no ECS write; scan read and displayed | Console log; CloudTrail shows no write calls | Static check |
| E12 | HIGH or CRITICAL, incomplete, invalid, or stale scan | Use an image whose scan has HIGH or CRITICAL findings, or read before the scan completes with the deadline reached | The build aborts at the scan gate before the approval; no acknowledgement path exists | Console log, release record scan fields | Property 19 (amended) |
| E13 | CI unchanged | Compare stage text and run behavior before and after | Only the digest-export line and the `--provenance=false` option differ | Diff report | Stage-text comparison test |
| E14 | Manual rollback drill | Run the rollback runbook to a previous known-good revision | Guard checks pass; Verify passes for the target digest | Runbook log | Property 15 |

**Safe failing-release method (E9, Requirement 19).** The release gate runs only on `main`, so the failing image is built by CI from a purpose-built commit on `main`, which is reverted afterwards. The image must pass the CI Docker smoke test but fail the ALB target health check (for example the health endpoint answers an error status), so no other resource is involved and only the dev Next.js service is touched. Prerequisites: a healthy service at `desiredCount` 1 with the circuit breaker enabled; the purpose-built image pushed by CI (the ECR lifecycle policy retires it later); a reviewed commit that does not change task configuration. The exact change depends on the application's health path and the smoke test, which implementation must confirm. Behavior: ECS starts replacement tasks, the target never becomes healthy, the circuit breaker's failure threshold is reached, and ECS rolls the service back to the last steady revision (the pre-release revision). The health check grace period, the ALB health check interval and thresholds, and the circuit breaker threshold determine how long this takes (minutes). Cost impact: one or two extra Fargate tasks for those minutes, minimal. The Verify timeout (default 10 minutes) must exceed that time, otherwise the run reports `TIMEOUT` instead of `ROLLED_BACK`, and the Administrator extends the parameter for the drill. E1 must also pass in the same session to confirm `DEPLOYED` is not reported for the failing case.

## Cost Controls (Requirement 21)

- Steady state is one Next.js task (`desired_count = 1`, `min_capacity = 1`, `max_capacity = 1`) and the API service at 0.
- No new paid service. ECR basic scanning is free. No Inspector, GuardDuty, or other paid security service is introduced (Requirement 18.13). The scan, negative test, and acceptance steps use only existing services.
- A rolling release temporarily runs a second task for a few minutes. The cost is minimal and is recorded here as expected (Requirement 21.3).
- Application log retention is already 7 days in the backend module. Archived Jenkins artifacts (release record, diff, scan summary, verification summary) are small and non-secret.
- **N11 (RESOLVED).** Dev runs `desired_count = 1`, `min_capacity = 1`, and `max_capacity = 1`, so Application Auto Scaling cannot exceed one task (single-task dev cost target). The backend `max_capacity` default is 2; a new Dev_Root `max_capacity` variable (explicit type, description, validation) is passed to the backend module and set to 1 in `envs/dev/terraform.tfvars`. Plan-only workflow: `fmt`, `validate`, `plan`, Administrator review and manual apply. The Release_Track never changes scaling settings (Requirement 21.5).
- **`max_capacity = 1` does not prevent two tasks during a rolling deployment (Requirements 8.7, 21.6).** Application Auto Scaling governs scale-out only. The rollout is governed by the ECS deployment configuration, so a second Next.js task during a release is expected and costs a few minutes of one 0.25 vCPU task. Verification expects `runningCount` to return to the desired count of 1 with a single completed deployment.
- **Rolling deployment is independent of the autoscaling maximum.** The `aws_ecs_service.app` resource sets no `deployment_maximum_percent` or `deployment_minimum_healthy_percent`, so ECS rolling-update defaults apply: maximum 200 percent and minimum healthy 100 percent. During a release ECS therefore starts the new task before stopping the old one and temporarily runs two tasks even with `max_capacity = 1`. The extra cost is a few minutes of one 0.25 vCPU task. The values are not changed by this feature.

## Decisions and Alternatives

| Decision | Alternatives rejected | Reason |
|---|---|---|
| ECS-native release | Terraform-based release (`terraform apply` with `image_tag`) | Needs a saved plan, backend and tfvars credentials, and state access in Jenkins, and would run `apply` automatically. The destroy/replace plan guard then applied to every release, which no longer applies to releases (it stays in the Infrastructure_Track). |
| Digest-pinned image reference | Tag reference | The tag is mutable if the ECR repository were mutable; the digest guarantees the verified image is the one that runs. |
| Live service revision as baseline | Latest family revision | A rollback or unapplied Terraform revision would make the latest revision wrong. |
| Separate Release_Role | Extend `JenkinsECRPushDevRole` | Keeps CI permissions unchanged and limits CI blast radius. |
| `ignore_changes` plus procedure | Terraform owns releases; remove Terraform ownership of the service | Keeps infrastructure in Terraform while avoiding revert. |
| Approval before registration | Approval after registration | Avoids registering revisions that are never used and meets Requirement 10.3. |
| Poll loop for verification | `aws ecs wait services-stable` | The waiter's fixed bound cannot honor the configurable timeout. |
| CLI manual rollback | Pipeline parameter, rollback job | Keeps CI structure unchanged; see the table above. |
| Logs read limited to `DescribeLogStreams` | `GetLogEvents` | Log content can contain sensitive values; Requirement 12.6 prints pointers only. |
| Canonical lowercase digest, one normalize function | Tighten the CI regex; compare raw strings | Tightening the CI regex changes verified CI behavior; normalizing after the existing check keeps it intact. |
| Recheck after approval | Trust the approved baseline | The approval can wait 60 minutes and ECS has no conditional update. |
| Release stage cross-checks the CI-hardcoded ECR target through the contract | Edit the CI stage to use configuration | Keeps CI changes to the two approved ones (digest export, `--provenance=false`). |
| Administrator credentials for manual rollback | Release_Role for rollback | Keeps the Release_Role used only by Jenkins. |

## Decisions and Open Items

**Resolved (approved decisions).**
1. Manual rollback is an Administrator CLI runbook that reuses the guard script (N9).
2. The Configuration_Contract is a repository JSON file with real dev values, verified at runtime against live ECS, ECR, and Jenkins configuration on every release, and confirmed by the Administrator before the first release (N10).
3. `skip_destroy = true` on the Next.js task definition. Provider support is verified for the pinned `~> 6.67.0` provider (lock file `6.67.0`). Limitations are documented in the Terraform section.
4. `disableConcurrentBuilds()` serializes the pipeline.
5. An enabled circuit breaker with rollback on the live service is a release precondition.
6. IAM permissions are limited to what the pipeline calls, with a mapping table and policy simulation. `ecr:GetAuthorizationToken`, `logs:GetLogEvents`, `ecs:ListTaskDefinitions`, `ecr:BatchGetImage`, and `elasticloadbalancing:DescribeTargetGroups` are not granted (consistent with Requirement 13.10).
7. The CI-hardcoded ECR registry and repository are preserved for Phase 1 and cross-checked against the contract.
8. `app_task_definition_family` output is added to `modules/backend` and `envs/dev`.
9. Digests use one canonical lowercase form, produced by one normalize function.
10. A pre-deployment concurrency check runs after approval and before any write.
11. N2 (live service revision is the baseline), N9, and N10 from the requirements are resolved by this design.
12. Sequencing of Requirements 1.8 to 1.10 and 22 is confirmed: Part A passes (technical verdict PASS, cleanup COMPLETED or validly DEFERRED) with no Jenkins change, the Administrator approves `--provenance=false`, Jenkins builds a new single-manifest image, it is used for the first Terraform deployment, and Part B runs after the service is running and before Verify is finalized.
13. Part A and Part B use exactly eight approval gates, G1 to G8 (push; `start-image-scan` of Y; `start-image-scan` of X as a separate line; `delete-artifacts`; `register-task-definition`; `run-task`; `stop-task` for tasks still running; `deregister-task-definition`), each recorded as `APPROVED <action> <target> <UTC timestamp>` before the action. Each part has an identity check (A0.1, B0), a technical verdict (PASS, FAIL, INCONCLUSIVE; Y1, Y2, Y3, O1 for Part A and P1, P2, P3, O2 for Part B; X outcomes are observations only), and a separate cleanup status (PENDING, DEFERRED, COMPLETED). Cleanup is limited to the two test tags and their referenced manifests, by explicit identifiers, after a per-digest safety check. DEFERRED needs all Requirement 22.21 items, including a named responsible Administrator, and a deferral of the Part A cleanup does not waive the Part B cleanup. Task 1 starts only after Part A PASS with cleanup COMPLETED or validly DEFERRED (Requirement 22.22). The `-app` repository is never touched.

**Awaiting user decision or confirmation.**
- **N11 and N12 are resolved** (see Cost Controls and the scan gate). No design decision awaits the user except the sequencing note below.
- None. The sequencing of Requirement 1.8 and Requirement 22 is confirmed and resolved: Part A (no Jenkins change) passes first, the Administrator then approves the `--provenance=false` CI change, Jenkins runs on a new commit to create a new immutable single-manifest image, that image is used for the first Administrator-controlled Terraform deployment, and Part B runs after the ECS service is running and before the Verify logic is finalized (see the Ordering list in section 9).

**Remaining open items (need confirmation during implementation, no design change expected).**
- The exact failing-but-safe image change for scenario E9 depends on the application's health path and the CI smoke test.
- Jenkins job type (multibranch or single branch). The branch expression covers both, but is unverified.
- Whether the `ecs:CreateAction` condition on `ecs:TagResource` and the `ecs:cluster` condition on `ecs:ListTasks` work as designed. Policy simulation decides; fallbacks are recorded in the permission mapping section.
- The first-time contract confirmation by the Administrator after the first infrastructure deployment (an Administrator action, not a design decision).
- The hardcoded ECR registry and repository in the CI stage remain. Moving them to configuration is a separate, later CI change.
- The requirements document has no dedicated criteria for the digest canonical form or for the pre-deployment concurrency check. This design cites the nearest requirements. If you want dedicated criteria, requirements.md would be updated in a separate approved step; it is not changed here.

**Remaining risks.**
- The release certificate and key share the Jenkins host with the CI certificate; IAM separation does not isolate the host.
- `RegisterTaskDefinition` on `*` and `UpdateService` on any revision remain residual risks, documented in the IAM section.
- ECS has no conditional `update-service`, so a change in the seconds between the concurrency check and the update cannot be excluded. The post-update verification detects it.
- `ignore_changes` on `desired_count` and `container_definitions` can hide changes; the documented procedure, the contract validation, and the drift check mitigate this.
- The backend module lock file shows provider `6.73.0` while the dev root lock file shows `6.67.0`. The root lock file governs, and implementation must confirm `terraform init -lockfile=readonly` succeeds in `envs/dev` after the Terraform edits.

## Safety and Implementation Order (design level)

Nothing in this design is applied now: no AWS calls, no `terraform apply` or `destroy`, no commits, and no edits to `requirements.md`, `.config.kiro`, the Jenkinsfile, Terraform modules, IAM policies, or application code. Only this `design.md` was updated.

Jenkins never modifies Terraform state or Foundational_Infrastructure: the Release_Role has no state bucket, IAM write, autoscaling, network, ALB, or cluster permissions, and the release stages run no Terraform command.

When implementation is approved, the suggested order is:
0. Prepare the Manifest_Verification runbook and results template first (documentation only, no AWS calls), then the Administrator executes Part A (identity check A0.1, then the target `<name_prefix>-api` repository, gates G1 to G3 as used, no Terraform or IAM changes). Record the Part A technical verdict and the Part A cleanup status separately. If the verdict is FAIL or INCONCLUSIVE, stop and revise the design or resolve the cause. Task 1 does not start until the verdict is PASS and the cleanup status is COMPLETED, or DEFERRED with all Requirement 22.21 items (a PENDING status blocks it).
1. Add the guard script (`normalize-digest` first, since every other check depends on it), the real-value contract file, and the property and unit tests. Run them. No AWS access is needed.
2. Prepare the IAM definitions (`JenkinsEcsReleaseDevRole`, distinct certificate CN, distinct Roles Anywhere profile and AWS profile; `JenkinsECRPushDevRole` untouched). The Administrator reviews and applies them, then runs the policy simulation covering every row of the permission mapping table (including `ecr:DescribeImageScanFindings`) and the denied cases, followed by the controlled negative test.
3. Prepare the Terraform changes in `modules/backend` and `envs/dev`: `ignore_changes`, `skip_destroy = true`, circuit breaker, `force_delete = false`, the `app_task_definition_family` output, and the `max_capacity` variable pass-through (value 1). Run `terraform fmt`, `init -lockfile=readonly`, `validate`, and `plan`. The Administrator reviews the plan (no replacement of the service or task definition on a clean slate or in-place update only) and applies it manually.
3a. After Part A passes and the Administrator explicitly approves the CI change, make the two CI changes in the root `Jenkinsfile` (digest export and `--provenance=false`, no release stages yet) and build one new commit through CI. This produces a single-manifest `sha-<7hex>` image. Recommendation: provision with this post-fix image, not with `sha-6dda6c5` or `sha-4864693` (index images that ECR cannot scan and that make the digest ambiguous). If the Administrator provisions with `sha-4864693` for convenience, the first Jenkins release replaces it and no Verify result relies on it.
4. First infrastructure deployment, a separate manual Administrator action: stale-state review, the post-fix CI image in ECR, `desired_count = 1`, `min_capacity = 1`, `max_capacity = 1`, `api_desired_count = 0`, saved plan review, manual apply, and a healthy-service check.
4a. Run Part B of the Manifest_Verification (ECS running digest; identity check B0, gates G4 to G8 as used) before the first release and before the Verify stage logic and the guard digest comparison functions are finalized. Record the Part B technical verdict and cleanup status separately; Part B is not complete until its cleanup (including any test images deferred from Part A) is COMPLETED. The guard functions are written against single-manifest equality and finalized after Part B.
5. Administrator runs `generate-contract`, diffs it against the committed contract, and confirms the result. Configure the Jenkins global variables from `terraform output` and add the release profile to the Jenkins host.
6. Add the remaining Jenkinsfile changes (the two CI changes are already in place from step 3a): `disableConcurrentBuilds()`, then the release stages including the scan gate and the concurrency check. Run the CI-unchanged comparison, the permission mapping check, and the static review. Start in dry-run mode, then enable the approval-gated path.
7. After the first release, run the drift check, then write the runbooks (rollback, intentional change, drift check, cleanup, findings handling).
8. Run the Phase 1 acceptance test plan (E1-E14, including the safe failing release and the rollback drill) and record the evidence. The `max_capacity = 1` Terraform edit (N11) is part of step 3 (plan only, Administrator apply).
