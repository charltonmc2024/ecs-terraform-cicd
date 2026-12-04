# CI/CD security controls (DEV)

Status of the Jenkins pipelines for the development environment. It is derived from `Jenkinsfile`, `Jenkinsfile.terraform`, `Jenkinsfile.api` and the Terraform in this repository. It separates three states: controls implemented in code, controls verified by a real run, and controls that are only planned. A control is listed as runtime-verified only when a recorded run or AWS check shows it working.

Three pipelines exist:

- `Jenkinsfile` builds, tests and pushes the Next.js image to ECR, then starts the `erudition-terraform` job.
- `Jenkinsfile.terraform` runs `terraform init`, `validate` and `plan` for `ecs-terraform/envs/dev`. Neither of those two pipelines runs `terraform apply`.
- `Jenkinsfile.api` tests, builds and publishes the FastAPI image (`ecs-mongodb-api`) to the DEV API ECR repository. The job `erudition-api-ci` has run twice successfully (see Runtime-verified). It does not trigger Terraform and does not deploy.

**Release ownership (decided 2026-12-04):** Terraform owns the ECS task definitions and the application image versions. A deployment needs a manually approved `terraform apply`, which no pipeline runs today. The ECS-native Release_Track of `.kiro/specs/ecs-continuous-deployment` is withdrawn (Amendment A3). Independent frontend, backend and infrastructure release versions are specified in `.kiro/specs/independent-release-coordination` and are planned, not implemented (see "Release coordination" below).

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

### FastAPI pipeline (`Jenkinsfile.api`), implemented and run in Jenkins (builds #1 and #2)

| Control | Where |
|---|---|
| Top-level `agent none`, `disableConcurrentBuilds()`, 30 minute overall and 20 minute CI-stage timeouts, one SCM checkout | `Jenkinsfile.api` |
| Repository, branch, `GIT_COMMIT` and ancestor-of-`origin/main` checks, plus a tool and file check, before any build | stage "Verify Checkout and Tools" |
| Unit tests in a throwaway container from the same digest-pinned `python:3.14-slim` image the Dockerfile uses. Dependencies install with `--require-hashes --only-binary=:all:`, then `pip check` and pytest with JUnit output. The container runs as the Jenkins user with all capabilities dropped and no database settings. At least 76 tests must run. | stage "Python Dependencies and Unit Tests" |
| Image tag `sha-<7 lowercase hex>` from the checked-out commit, validated, with a build-specific local image name | stage "Prepare Immutable Image Tag" |
| `docker build --pull --no-cache --provenance=false`, with checks for the non-root user, port 8080 and a HEALTHCHECK | stage "Docker Build" |
| Smoke test in a uniquely named container with a synthetic per-build key, `API_PREFIX=/v1`, no `MONGODB_URI`, no published ports, bounded waits and trap cleanup. It requires a healthy HEALTHCHECK, UID 10001, and HTTP 200 (`/health`), 401 (`/v1/ready` without key), 503 (`/v1/ready` with key) and 404 (`/ready`). | stage "Container Smoke Test" |
| Roles Anywhere profile, with the STS account compared to a Jenkins credential and the assumed role name checked. No static keys. | stages "AWS Authentication" and "Publish Image to ECR" |
| ECR lookup that treats only `ImageNotFoundException` as a missing tag. Any other error fails the build. Push only when the tag is absent, with a temporary mode-700 `DOCKER_CONFIG`, bounded retries, and the pushed manifest digest compared with the digest ECR reports. Target repository `eruditiontx-app-ecs-dev-api` only. | stage "Publish Image to ECR" |
| Cleanup of containers and images labelled with this build and of the work directory, even after a failure | stage `post` |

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

### FastAPI pipeline `erudition-api-ci` (2026-12-02)

Evidence comes from the Jenkins build logs of `erudition-api-ci` #1, #2 and #3, and from independent administrator checks of ECR and the Jenkins host. Builds #1 and #2 built commit `e6be695`. Build #3 built commit `241b89c`. Build #4 is recorded separately below.

| Control | Evidence |
|---|---|
| New immutable image published | #1 (120 s, SUCCESS): the tag `sha-e6be695` was absent (`MISSING`), the image was pushed, and the digest reported by ECR equalled the manifest digest from the push output. Digest `sha256:e56c6c85c74fa699b60d94c6f110fdb20fa99549ef2ec03b923a9ae248966f05`. Publish mode `PUSHED_NEW`. |
| Immutable image reuse | #2 (81 s, SUCCESS), same commit: the tag was found (`EXISTS`), no login and no push happened, and the same digest was reported. Publish mode `REUSED_EXISTING`, with the log note that the published image is not verified to match this build. |
| Independent ECR verification after builds #1 and #2 (administrator) | Exactly one image in `eruditiontx-app-ecs-dev-api`, tag `sha-e6be695`, digest unchanged after build #2, image size 59,423,487 bytes. |
| Second image published (build #3, 61 s, SUCCESS) | Commit `241b89c`: the tag `sha-241b89c` was absent, the image was pushed (`PUSHED_NEW`), and the digest ECR reported equalled the push digest: `sha256:170d7d99903f29e29ee124b95c4cb32796cfbc9b03f1319bd1460a691fb5d730`. 76 tests passed on Python 3.14.10, the smoke checks returned 200, 401, 503 and 404 at UID 10001, and the pipeline authenticated as `JenkinsECRPushDevRole`. |
| Cleanup no longer logs the account ID (build #3) | The log contains no 12-digit number, and the cleanup block shows `set +e +x`. Build #1's log had shown the account ID in a `docker rmi` trace line. |
| GroovyLint diagnostics | The four `GStringExpressionWithinString` warnings are resolved by four line-scoped suppression comments (administrator-reported, after the editor linter showed no diagnostics). |
| Final independent verification (administrator) | Exactly two images in `eruditiontx-app-ecs-dev-api`, `sha-e6be695` and `sha-241b89c`, both digests independently verified. No ECS deployment and no Terraform apply occurred. |
| Unit tests in the pinned container | Both builds: Python 3.14.10 from `python:3.14-slim@sha256:f57c4c23…0a604`, the image extracted from the Dockerfile, 76 tests, 0 failures, 0 errors, and "Recording test results" (JUnit published). |
| Container smoke test | Both builds: healthy on attempt 3, UID 10001, and HTTP 200 (`/health`), 401 (`/v1/ready` without key), 503 (`/v1/ready` with the synthetic key), 404 (`/ready`). |
| Roles Anywhere authentication in the pipeline | Both builds authenticated as `JenkinsECRPushDevRole` and passed the expected-account check against the `erudition-aws-account-id` credential. |
| Revision and checkout | Both builds verified `HEAD` equal to the Jenkins revision on `origin/main`. Each log shows two checkouts: Jenkins loading the Jenkinsfile into the `@script` directory, and one workspace checkout. |
| Timeouts applied | Both logs show the 30 minute and 20 minute timeouts being set. Expiry itself was not exercised. |
| No Terraform trigger, no deployment | Neither build started another job. |
| Cleanup | Administrator verification found no leftover build containers or images, and the temporary Docker credentials and workspace directory were removed. |

**Build #4, an accidental manual rerun.** The administrator confirmed that `erudition-api-ci` #4 was an unintentional manual rerun of commit `241b89c`. It finished SUCCESS with `ECR tag status: EXISTS` and `REUSED_EXISTING`, and reported the same digest as build #3. It is not a planned test and is not counted as regression evidence. Its full console log has not been independently reviewed. Only the revision, tag, publish mode, digest and result lines were read.

### FastAPI container hardening, IAM and Roles Anywhere (2026-12-02)

| Control | Evidence |
|---|---|
| Hash-locked Python dependencies, a digest-pinned base image, UID 10001, port 8080 and a stdlib HEALTHCHECK | Local run only, not in Jenkins. This was first verified on Python 3.12, then re-verified on Python 3.14 (see the next row). |
| Python 3.14 runtime for the FastAPI demo API (CPython 3.14.10, standard build, base `python:3.14-slim@sha256:f57c4c23…0a604`). It aligns the demo API with the `eruditiontx-services-mvp` backend, which targets Python 3.14. | Local run only, not in Jenkins. With the unchanged locked versions (30 packages, wheels only, 7 with `cp314`/`abi3` wheels), 76 tests passed with 1 warning (the same Starlette `httpx` deprecation), `pip check` was clean, and the image built (251 MB, 249 MB on 3.12). It ran as UID 10001 with `--network none`, became healthy, and returned 200, 401, 503 and 404 on the smoke checks. Regenerating both lockfiles with pip 26.3 and pip-tools 7.7.0 on Python 3.14 gave the same packages, versions and hashes, and a second regeneration was identical. |
| `JenkinsECRPushDevPolicy` allows the seven push actions on the API repository and keeps the existing frontend statement | An administrator applied the saved plan (0 added, 1 changed, 0 destroyed). The live policy equals the repository JSON, and a fresh plan returned exit code 0 with no changes. IAM simulation allowed all seven actions on both repositories and denied image deletion, repository create and delete, unrelated repositories, API scan-read and IAM lifecycle actions. |
| The Jenkins session authenticates as `JenkinsECRPushDevRole` and can read both repositories | Reported by the administrator from the Jenkins host with the `jenkins-rolesanywhere` profile: STS succeeded, the frontend repository had 1 image and the API repository 0, and ECR authorization token retrieval passed. This was a manual check, not a pipeline run. |

## Implemented in code, not yet runtime-verified

The FastAPI pipeline controls above ran in builds #1 to #3 (plus the accidental rerun #4) only on their success paths. These remain unexercised in Jenkins:

| Control | Notes |
|---|---|
| Failure paths of the FastAPI pipeline: failing tests, a failing smoke check, an ECR lookup error other than `ImageNotFoundException`, a failed login, a failed push and retry, a digest mismatch, a wrong account or a wrong role | Checked only locally with stubbed `aws` and `docker` commands and an image without a HEALTHCHECK. Not run in Jenkins. |
| Queueing of a second `erudition-api-ci` build, abort handling (the `TERM` trap that removes temporary files), and timeout expiry | Not tested in Jenkins. The abort trap was checked locally by terminating a stubbed run. |
| Masking of the account ID inside `withCredentials` | The pipeline avoids printing the account ID. Masked output was not observed, because no step printed it. |

Earlier items, unchanged:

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
| Dependency vulnerability gate (`pip-audit`) and image scan gate (Trivy) for the FastAPI image | Deferred to the shared CI security phase |
| ECR scan-result gate for the API repository. It needs `ecr:DescribeImageScanFindings` on the API repository, which is currently denied. | Future IAM change to `JenkinsECRScanReadDevPolicy` |
| Independent release coordination: `APP_IMAGE_TAG`, `API_IMAGE_TAG` and `INFRA_GIT_SHA`, the `erudition-release` job, ECR digest preflight, a sanitized release manifest, and removal of the frontend Terraform trigger. Terraform stays plan-only. | `.kiro/specs/independent-release-coordination` (Phase 6A documents it, 6B to 6F are not started) |
| Cleanup of the legacy IAM user `jenkins-ecr-ci`, its MFA device and the group `jenkins-ecr-pushers`. The user has no usable credentials, and the group still carries the ECR push policy. | Deferred IAM cleanup |
| `npm audit` gate | `.kiro/specs/ci-security-gates` |
| ECR scan-result gate. The scan runs on push, but no stage reads the findings. | `.kiro/specs/ci-security-gates` |
| Content or digest comparison when an image tag already exists | `.kiro/specs/ci-security-gates` |
| OCI manifest and ECR scan verification (runbook prepared, not executed) | `release/docs/oci-verification.md` |
| Manually approved `terraform apply`, and post-apply deployment verification. The ECS-native release track is withdrawn (Amendment A3). | A new specification, not yet written |
| `terraform fmt -check` and a plan review step in the Terraform job | not specified yet |

## Things to know when operating the pipelines
- **Existing-tag reuse is not an identity check.** Build #2 reused the image published by build #1. The pipeline checks that the tag exists and reports its digest, but it does not prove the image built in that run equals the published one. A rebuild of the same commit is not bit-for-bit reproducible, so a content comparison remains planned.
- Each new commit on `main` changes the immutable tag a build produces (`sha-` plus the first seven characters of the commit). Both API images, `sha-e6be695` and `sha-241b89c`, are kept as published, and a rerun on an existing commit reuses its image.
- **ECR retention.** Each repository keeps its 10 newest `sha-` images and expires untagged images after 7 days. A deployed image that has ten newer images behind it can be expired, which would break a task replacement or a rollback to it. Protecting deployed images and rollback candidates, and completing Jenkins authorization hardening (Phase 6G), are both prerequisites for approving any ECS deployment. Neither is implemented yet.
- The Jenkins Terraform job runs the script from `main` while it checks out the commit named by its parameter, so the two can differ. The planned manifest records both revisions.
- **Jenkins authorization (observed read-only 2026-12-04).** Security is on with Jenkins' own user database and sign-up disabled, and the strategy is "logged-in users can do anything" with no project permissions. Any logged-in user can therefore start, configure and replay any job, including the Terraform job. Phase 6G proposes a fix and needs a separate administrator approval.
- `Jenkinsfile.api` needs a Jenkins string credential `erudition-aws-account-id` holding the expected AWS account ID, and a pipeline job that uses it. Keep exactly one job on this file.
- When the `sha-<7 hex>` tag already exists in the API repository, `Jenkinsfile.api` reuses the published image and pushes nothing. It does not prove the new build is identical to it, and a rebuild of the same commit is not bit-for-bit reproducible. A content comparison is still planned.
- `JenkinsECRPushDevPolicy` is shared by `JenkinsECRPushDevRole`, the Roles Anywhere profile `JenkinsECRPushDevProfile` and the group `jenkins-ecr-pushers`. A change to it reaches all three.
- The ECR push policy hardcodes the AWS account ID in its repository ARNs.

- The pipeline definitions are read from the `main` branch on GitHub, so protect that branch.
- The "AWS Authentication" stage prints `aws sts get-caller-identity`, which includes the account ID and role session ARN. Restrict who can read console output.
- `terraform plan` no longer saves a plan file. An older `tfplan-ci` in the Jenkins workspace is removed by the next Terraform pipeline run. Logged-in Jenkins users can browse workspaces, so leftover files there are not private.
- `disableConcurrentBuilds()` serializes runs of one job only. A second Jenkins job that uses the same `Jenkinsfile` is not covered, so disable duplicate jobs.
- ECR tag immutability rejects overwriting an existing tag. It does not remove the race between two builds that check for the same tag and push it at the same time.
- The AWS CLI profiles `jenkins-rolesanywhere` and `jenkins-terraform` are defined in `/var/lib/jenkins/.aws/config` on the Jenkins host. That file and the certificate material are not in this repository.

## Release coordination (planned, Phase 6A documentation only)

Nothing in this section is implemented. The full requirements, design and tasks are in `.kiro/specs/independent-release-coordination`.

| Topic | Decision |
|---|---|
| Parameters | `APP_IMAGE_TAG` and `API_IMAGE_TAG` (exactly `sha-` plus seven lowercase hex characters), and `INFRA_GIT_SHA` (40 lowercase hex characters). All are required, and `latest` is rejected. |
| Validation | Format first, then Git ancestry of `origin/main`, exactly one commit per tag prefix (an ambiguous prefix fails), and a release-contract marker so that older infrastructure revisions are rejected. |
| ECR checks | Both repositories must be `IMMUTABLE`. Each tag is resolved to a single-manifest digest in its own repository before planning, again before the plan, and again after it. Any difference fails. Needs `ecr:DescribeImages` on the two repositories for the Terraform role (design approved, change not made). The ECR push profile is not used. |
| Source revision | Reported as a tag-derived revision. Verified provenance is not part of this phase. |
| Plan | Plan-only, no apply, and the saved plan is never applied. A transient binary plan file is allowed in a mode-0700 directory with a mode-0600 file under `umask 077`. The directory is unique to the build (`release-plan.<job>-<build>.<random>`). The build validates the path before deleting it (parent, name, owner, mode, not a symbolic link) and removes only its own directory, never by wildcard. Other `release-plan.*` directories are reported as stale and are never deleted automatically. The administrator removes a stale one only after confirming its owning build has ended. The file is never archived or printed, only a sanitized summary is kept, and any parse or validation error fails the build. A forced kill, an agent crash, a host failure or a filesystem snapshot can leave a copy until the administrator removes it. Any planned destroy or replacement fails the release. Raw plan JSON is never archived. |
| Manifest | A sanitized, allow-listed JSON record with tags, digests, source revisions, the infrastructure revision, plan counts and the verdict, archived and fingerprinted in Jenkins. It never holds account IDs, ARNs, URLs, credentials or attribute values. |
| Scenarios | Frontend-only, backend-only, combined, infrastructure-only and rollback releases all use all three parameters. A rollback is a new release of earlier values and is limited by ECR retention and the destruction guard. |
| Jobs | A new `erudition-release` job calls `erudition-terraform` after releasing its executor. The frontend job stops starting Terraform in the same change that changes the Terraform job's parameters. `Jenkinsfile.api` does not change. |
| Integrity and trust | The request SHA-256 is an integrity check, not authentication. The Terraform job validates every input itself, re-resolves digests from ECR, and requires an upstream cause from `erudition-release`. Jenkins currently allows every logged-in user to start, change and replay any job, so these checks do not restrict who can run a release plan. A project-based permission matrix is recommended and needs separate approval. |
| Preparation | The Terraform variable change, `Jenkinsfile.release` and the Terraform job and frontend changes are prepared on a local branch and reach `main` in one push. Only changes that add something and remove nothing may come first: the IAM permission, and a new Secret File credential. |
| Tfvars credential | The existing `ecs-dev-terraform-tfvars` credential is not changed and keeps `api_image_tag` until the cutover is verified, so it stays available for rollback. The new release contract proposes a separate Secret File credential, provisionally `ecs-dev-release-terraform-tfvars`, which needs administrator approval and has not been created. It must not contain `image_tag` or `api_image_tag`, and the job checks the key names only. Both image tags come from the release parameters and `-var` overrides. |
| Cutover rollback | Before the cutover the administrator pauses the affected jobs, verifies no active builds, and records the Git revision, job configurations with their parameter definitions, credential bindings and credential content hashes in a secure record outside the repository. Rollback uses a normal `git revert` (never a force-push), restores the job configurations and parameters, confirms the original credential hash, keeps `erudition-release` disabled, and verifies the legacy contract (a baseline plan-only run and the frontend trigger stage) before jobs resume. Job exports and credential contents are never committed, logged or archived. |
| Ambiguous tag prefix | A release fails if a seven-character prefix matches more than one object. Rebuilding the same commit does not help. Under the current tagging contract the recovery is a new commit with a unique prefix and a new build. |
| Deployment prerequisites | Both are required before any deployment capability or any approved `terraform apply` for application infrastructure: (1) deployed image digests and rollback candidates are protected from ECR lifecycle expiration, which needs its own Terraform change and approval, and (2) Phase 6G, Jenkins authorization hardening, is completed and verified. |
| Phases | 6B Terraform variable hardening, 6C IAM, 6D release job, 6E cutover, 6F runtime verification, 6G Jenkins authorization hardening. Each needs separate approval. 6B, 6D and 6E land together, and 6G must be finished before any deployment capability. |
| Phase 6G (proposed) | Replace "logged-in users can do anything" with project-based matrix authorization. At least two named administrators keep full control, and the matrix is verified from a second session before the first ends. Ordinary users get read only. `Build`, `Configure`, `Replay`, `Delete` and `Cancel` on the release and Terraform jobs, and the credential permissions, go only to administrators. Non-administrator test identities verify each denial, and a secure pre-change copy of the global configuration supports recovery. It needs a separate administrator approval and is not implemented. |

Acceptance criteria and test cases are listed in the specification. Until they are met and evidenced, none of these controls belongs in the runtime-verified tables.

## Configuration examples

| Purpose | Example file |
|---|---|
| Terraform backend for `envs/dev` (Jenkins credential `ecs-dev-terraform-backend`) | `ecs-terraform/backend.config.example` |
| Terraform variables for `envs/dev` (Jenkins credential `ecs-dev-terraform-tfvars`) | `ecs-terraform/envs/dev/terraform.tfvars.example` |
| Jenkins IAM root, including the Roles Anywhere trust values | `iam-policies/jenkins/dev/terraform.tfvars.example` |

Copy an example, remove the `.example` suffix, replace the placeholders, and keep the result out of Git. Real values stay in ignored local files or in Jenkins credentials.
