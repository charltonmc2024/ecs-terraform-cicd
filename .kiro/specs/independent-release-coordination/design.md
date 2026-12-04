# Design Document: Independent Release Coordination (DEV)

> Status: approved design, implementation not started. See `requirements.md` for the decisions D-A to D-F and the numbered requirements (R1 to R17).

## Overview

A new job `erudition-release` accepts the three release parameters, validates them without AWS, resolves and checks both images in ECR, writes a request record, and then starts the existing `erudition-terraform` job. That job checks out the requested infrastructure revision, re-verifies the images, runs `terraform plan` only, applies a destruction guard, and archives the final sanitized manifest.

Terraform owns the task definitions and image versions (D-A). The coordination layer proves which images a plan was made for. It never deploys.

```text
 frontend CI (Jenkinsfile)      API CI (Jenkinsfile.api)
   publishes sha-<7 hex>          publishes sha-<7 hex>
   (no Terraform trigger)         (no Terraform trigger)
              \                      /
               \   administrator    /
                v                  v
        erudition-release  (Jenkinsfile.release)
          agent: validate, git checks, ECR preflight (digests #1),
                 archive release-request.json
          release executor
          build job: erudition-terraform  (wait, propagate)
                          |
                          v
        erudition-terraform  (Jenkinsfile.terraform)
          validate inputs, pin INFRA_GIT_SHA, contract check,
          init, validate, ECR digests #2, plan (transient file),
          destruction guard, ECR digests #3, final manifest archive
                          |
                          v
        administrator reviews, later runs a manual terraform apply (out of scope)
```

## Components and file changes

| File | Phase | Change |
|---|---|---|
| `Jenkinsfile.release` | 6D | New. Release_Coordinator. |
| `Jenkinsfile.terraform` | 6E | New parameter contract, upstream cause check, input re-validation, source pin to `INFRA_GIT_SHA`, contract check, ECR digest checks, transient plan file with safeguards, destruction guard, final manifest. |
| `Jenkinsfile` | 6E | Remove the `Trigger Terraform Pipeline` stage. The frontend build prints the tag and digest it published. Nothing else changes. |
| `Jenkinsfile.api` | none | Unchanged (R12). |
| `ecs-terraform/envs/dev/release-contract.txt` | 6B (local branch until cutover) | New marker file, content `release_contract=1`. |
| `ecs-terraform/envs/dev/variables.tf` | 6B | `api_image_tag`: remove `default = "latest"`, add `sha-` validation. |
| `ecs-terraform/modules/backend/variables.tf` | 6B | Same change for `api_image_tag`. |
| `ecs-terraform/envs/dev/terraform.tfvars.example` | 6B | Remove `api_image_tag`. `image_tag` is already absent from it. |
| `iam-policies/jenkins/dev/terraform-plan-read-policy.json` | 6C | Add one statement: `ecr:DescribeImages` on the two repository ARNs. Separate approval and administrator apply. |
| `docs/ci-cd-security-controls.md` | 6A, 6F | Evidence and status. |
| Jenkins UI | before and at the cutover | Remove `api_image_tag` from the `ecs-dev-terraform-tfvars` credential content before the cutover (compatible with the current contract). Create `erudition-release` at the cutover. The Terraform job parameters are redefined by the new Jenkinsfile. |

Variable names stay (D-D). Mapping: `APP_IMAGE_TAG` to `TF_VAR_image_tag`, `API_IMAGE_TAG` to `TF_VAR_api_image_tag`. Both are also passed as `-var` after `-var-file`.

## Jenkins parameters

`erudition-release` (user-facing):

| Parameter | Type | Rule |
|---|---|---|
| `APP_IMAGE_TAG` | string, no default | `^sha-[0-9a-f]{7}$` |
| `API_IMAGE_TAG` | string, no default | `^sha-[0-9a-f]{7}$` |
| `INFRA_GIT_SHA` | string, no default | `^[0-9a-f]{40}$` |
| `DRY_RUN` | boolean, default `true` | `true` stops after the request record and does not start Terraform |

`erudition-terraform` (machine-facing, after cutover): the same three, plus `APP_IMAGE_DIGEST`, `API_IMAGE_DIGEST`, `REQUEST_SHA256` and `RELEASE_ID`. A direct manual run fails the upstream cause check and, without the coordinator's values, input validation, so every plan has a coordinator record. The legacy `IMAGE_TAG` parameter is removed.

## Validation contract

**Step 1: input format (no Git, no AWS).** R1 to R3. Reject on first failure. The values `latest`, empty, padded or uppercase fail here.

**Step 2: Git checks (coordinator and again in the Terraform job).**

- `git cat-file -e <INFRA_GIT_SHA>^{commit}` and `git merge-base --is-ancestor <INFRA_GIT_SHA> origin/main`.
- For each tag hex: `git rev-parse --disambiguate=<hex>` must print exactly one object. `git cat-file -t` on it must be `commit`, and it must be an ancestor of `origin/main`.
- Contract check on the pinned tree: `release-contract.txt` exists with `release_contract=1`, and `variables.tf` declares `api_image_tag` without a `default` and with a validation block. The check reads files only. In the coordinator it uses `git show <INFRA_GIT_SHA>:<path>`.

A short prefix can become ambiguous as the repository grows. The failure is intentional and fail-closed. **Recovery:** rebuilding the same commit does not help, because the tag is derived from that commit's prefix and stays the same. Under the current tagging contract the only recovery is a new commit (any change) whose first seven hexadecimal characters are unique in the repository, followed by a new CI build and a new release request. Moving to a longer prefix would change the tagging contract of both pipelines and needs its own approval. The probability is small (a prefix collision needs two objects in the same 28-bit space), but it grows with repository size.

**Step 3: ECR checks (coordinator, then the Terraform job twice).**

1. `describe-repositories` for each repository: `imageTagMutability` equals `IMMUTABLE`. The Terraform role already has `ecr:DescribeRepositories`.
2. `describe-images --image-ids imageTag=<tag>` for each repository, using the Terraform profile in the Terraform job. Results: digest format, `imageManifestMediaType` equals `application/vnd.oci.image.manifest.v1+json`, size, push time.
3. Error classification is the one proven in `Jenkinsfile.api`: only `ImageNotFoundException` means missing, anything else fails and only the error code is printed.
4. Both jobs use the existing `jenkins-terraform` Roles Anywhere profile (the Terraform role) for all ECR reads. D-C adds `ecr:DescribeImages` to that role (Phase 6C), so until 6C is applied neither job can run the checks. The ECR push profile `jenkins-rolesanywhere` SHALL NOT be used as a substitute (R6.6).

Digest set `#1` (coordinator), `#2` (Terraform job before plan, compared with the passed digests) and `#3` (after plan, compared with `#2`). Immutable tags make a change a hard failure. An expired image (lifecycle) shows up as a missing tag.

**Step 4: plan (transient binary plan file, approved with safeguards).**

- `umask 077` is set first. The job creates its work directory with `mktemp -d` under a name of the pattern `release-plan.<random>` and sets mode `0700`. The plan file is created inside it with mode `0600`. The job verifies both modes with `stat` and fails if either differs.
- `terraform plan -input=false -lock-timeout=120s -out=<dir>/plan.bin`, with `-var-file` first, then `-var image_tag=…` and `-var api_image_tag=…`.
- `terraform show -no-color <dir>/plan.bin` prints the reviewer's plan to the console, as today. Terraform masks sensitive values itself. A failed `show` fails the build.
- `terraform show -json <dir>/plan.bin` is piped into a small stdlib-only filter (host `python3`, as the frontend pipeline already uses). The filter outputs only counts and `address action` pairs. The raw JSON is not written to a file, not archived and not printed.
- **Fail closed:** a non-zero exit from `plan`, `show` or the filter, empty output, output that is not valid JSON, a missing `resource_changes` list, a counts total that does not match the plan, or a mode check failure ends the build with `FAILED_PLAN`. Silence is never read as "no changes". Each pipeline step is checked on its own, because dash has no `pipefail`: the JSON is read into a variable or a pipe whose producer status is checked.
- **Destruction guard (R9):** any change whose actions include `delete` fails the build. Replacements appear as `delete` plus `create`, so they fail too. Today's expected plan (creates plus an in-place `force_delete` update on two ECR repositories) passes.
- **Never applied:** the plan file is never passed to `terraform apply`, never copied, archived or handed to another job. A static test fails any Jenkinsfile that contains `terraform apply` or `terraform destroy`.
- **Cleanup:** a `trap` on `EXIT`, plus `TERM`, `INT` and `HUP` converted to an exit, removes the directory. A `post { always }` fallback removes every `release-plan.*` directory under the job's temporary area (including leftovers of earlier runs) with tracing off.
- **Cleanup limits (R8.5):** the cleanup cannot run after `SIGKILL`, an agent or Jenkins crash, a power or host failure, or a full disk. A leftover stays until the next run's fallback removes it. A filesystem snapshot or host backup taken while the file exists keeps a copy. The binary plan can contain variable values, so the Jenkins host and its temporary area are treated as sensitive, and the file lives only for the duration of the plan stage.

**Step 5: manifest.** Written after the plan and the third digest check, archived and fingerprinted. On failure a manifest with a failure verdict and the checks reached so far is still archived (R8.4).

## Request integrity, upstream cause and Jenkins authorization

**The checksum is integrity, not authentication.** `request_sha256` lets the Terraform job detect that the request record it was told about differs from the content the coordinator archived, for example after an accidental parameter edit. Anyone who can start the Terraform job can supply a matching checksum for content of their choosing, so it proves nothing about who made the request.

**Consequence for the Terraform job.** It trusts nothing it receives. It re-validates every parameter (R1 to R5), re-runs the Git and contract checks on its own checkout, and resolves digests from ECR itself. The passed digests are only compared with what ECR returns (R6.5). A forged request therefore cannot make the job plan an image or a revision that fails its own checks.

**Upstream cause check.** Jenkins records why a build started. In the Terraform job, `currentBuild.buildCauses` (sandbox-safe, no script approval needed) lists causes such as `hudson.model.Cause$UpstreamCause` with `upstreamProject` and `upstreamBuild`, or a user cause for a manual start. The job requires an upstream cause whose project is `erudition-release` and fails a manual or other start before any Git or AWS call. Jenkins creates the upstream cause itself when the coordinator's `build` step runs, and a job parameter cannot forge it. The check protects against accidental direct runs. It is not an access control: a person with Build permission on the coordinator still starts the chain, and a person with Configure or Replay permission can change the pipeline.

**Authorization state observed (read-only, 2026-12-04).**

| Item | Finding |
|---|---|
| Security | Enabled, with Jenkins' own user database, and sign-up disabled. |
| Authorization strategy | "Logged-in users can do anything" (`FullControlOnceLoggedIn`). There is no global or project permission matrix. |
| Matrix authorization plugin | Installed but not used. |
| Job-level permissions | None on `erudition-terraform`, `erudition-api-ci` or `erudition-app-ci`. |
| Triggers | None on those jobs. |
| CSRF | Crumb issuer enabled. |

Every logged-in user can therefore build, configure, replay and delete any job, including `erudition-terraform`. The upstream cause check and the request checksum cannot compensate for that.

**Recommendation (needs separate approval, not assumed by Phase 6).** Switch to project-based matrix authorization, grant `Build`, `Configure`, `Replay` and `Delete` on `erudition-release` and `erudition-terraform` only to the administrators, and remove them for everyone else. Review the same permissions on the CI jobs, which can publish images. Until this is done, treat every logged-in Jenkins user as able to start a release plan.

## Release manifest schema (version 1)

```json
{
  "schema": 1,
  "environment": "dev",
  "release_id": "<job>-<build>-<utc timestamp>",
  "created_utc": "2026-12-02T00:00:00Z",
  "verdict": "PLANNED | FAILED_VALIDATION | FAILED_ECR_CHECK | FAILED_DESTRUCTIVE_PLAN | FAILED_PLAN | DRY_RUN",
  "jenkins": {"coordinator_build": 0, "terraform_build": 0},
  "pipeline_script_revision": {"release": "<40 hex>", "terraform": "<40 hex>"},
  "infra": {"git_sha": "<40 hex>", "ancestor_of_origin_main": true, "contract": 1},
  "app": {
    "repository": "<name_prefix>-app", "tag": "sha-xxxxxxx",
    "digest": "sha256:<64 hex>", "media_type": "application/vnd.oci.image.manifest.v1+json",
    "size_bytes": 0, "pushed_at": "<utc>", "tag_immutable_repo": true,
    "tag_derived_revision": "<40 hex>",
    "provenance": {"verified": false, "method": "none"}
  },
  "api": { "...same fields..." : "" },
  "digest_checks": {"coordinator": true, "terraform_pre_plan": true, "terraform_post_plan": true},
  "plan": {"mode": "plan-only", "to_add": 0, "to_change": 0, "to_destroy": 0, "to_replace": 0,
           "destructive_changes": []},
  "request_sha256": "<64 hex>"
}
```

- **Excluded by design:** account ID, registry host, ARNs, Jenkins URLs, credentials, tfvars values, plan JSON and attribute values (R8.2).
- `destructive_changes` holds only `address` and `action` pairs. It is empty on success.
- The coordinator archives `release-request.json` (the same schema with `plan` empty and the coordinator digest check only). Its SHA-256 is passed to the Terraform job, which records it as `request_sha256`. The Terraform job archives the final `release-manifest.json`. The coordinator cannot copy it, because the `copyartifact` plugin is not installed, so it prints the downstream build number and result instead.
- The fingerprint ties each archived file to its build and to the digests inside it.

## Release scenarios

| Scenario | Inputs | Required checks |
|---|---|---|
| Frontend only | New `APP_IMAGE_TAG`. `API_IMAGE_TAG` and `INFRA_GIT_SHA` equal to the last released values. | The API digest equals the previous manifest's. Plan changes only frontend-owned resources. |
| Backend only | New `API_IMAGE_TAG`. The other two unchanged. | The frontend digest equals the previous manifest's. |
| Combined | Both tags new. | One manifest, one plan. |
| Infrastructure only | New `INFRA_GIT_SHA`. Both tags unchanged. | Both digests unchanged. The plan shows only infrastructure changes. |
| Rollback | The previous manifest's three values. | It is a new release with a new manifest, never an edit. The destruction guard still applies, so a rollback that would destroy anything fails and needs a separate administrator procedure. |

Until a deployed baseline and a first manifest exist, "unchanged" values are supplied by the administrator from the last accepted manifest. A later phase may read them automatically.

## Preparation and coordinated cutover (Phases 6B, 6D and 6E)

Jenkins reads both the pipeline scripts and the Terraform code from `main`. A commit that makes `api_image_tag` required, or that changes the Terraform job's parameters, would break the current pipelines the moment it reaches `main`. Those changes are therefore prepared on a local branch (for example `release-coordination`) and land on `main` together.

**Preparation (local branch, nothing pushed to `main`):**

1. 6B: `release-contract.txt`, the `api_image_tag` change in both `variables.tf` files, the tfvars example.
2. 6D: `Jenkinsfile.release`, the manifest filter and its tests.
3. 6E: `Jenkinsfile.terraform` and the trigger removal in `Jenkinsfile`.
4. Local validation per commit: `terraform fmt -check`, `validate` and a local plan with valid tags, the stubbed pipeline tests of the test plan, the static no-apply scan, `git diff --check` and Gitleaks. A rebase onto the current `main` is repeated just before the cutover.

**Changes that may precede the cutover because the current contract accepts them:**

- 6C, the `ecr:DescribeImages` IAM change, applied by the administrator. It only adds a permission.
- Removing `api_image_tag` from the `ecs-dev-terraform-tfvars` credential. The current `main` then uses the default `latest`, which is today's effective value, so nothing changes. After the cutover the variable is required and supplied only by the release flow.

**Cutover runbook:**

1. Confirm no `erudition-app-ci`, `erudition-api-ci`, `erudition-release` or `erudition-terraform` build is running, and that 6C is applied and the credential edit is done.
2. Create the `erudition-release` job (it cannot run before the push, because its script is not on `main` yet).
3. Fast-forward `main` to the prepared branch and push once. The push contains the 6B, 6D and 6E commits together.
4. Run `erudition-release` with `DRY_RUN=true`, then one plan-only release with known-good tags.
5. Verify: no Terraform build starts after a frontend build, a direct manual start of `erudition-terraform` is rejected by the cause check, an `IMAGE_TAG`-only call is rejected, and the manifests archive.
6. **Rollback of the cutover:** one revert push of the cutover commits restores the old contract (including the old variable default and the old trigger). The credential edit and the IAM permission stay valid under the old contract.

## Concurrency, state and failure handling

- `disableConcurrentBuilds()` on both jobs. The S3 state lock with `-lock-timeout=120s` also serializes plans against an administrator apply. Phase 6 runs no apply.
- Timeouts: coordinator 25 minutes overall with a 10 minute agent stage, Terraform job 15 minutes (as now).
- The Terraform job script is loaded from `main`, while its Terraform source is the pinned `INFRA_GIT_SHA`. The manifest records both revisions.
- Cleanup on every path: transient plan file and its directory, temporary AWS config copies, and workspace work files. Cleanup commands run with tracing off.
- Failure verdicts are written into the manifest. No failure is converted to success.

## ECR lifecycle and immutable tag limits

- **Retention:** each repository keeps its 10 newest `sha-` images, and untagged images expire after 7 days. An image that is deployed but older than ten newer pushes can expire. A task replacement or scale-out would then fail to pull it, and a rollback to it is impossible. The preflight sees this only at release time.
- **Prerequisite for any ECS deployment approval (R17):** protect every deployed image and every rollback candidate from lifecycle expiration before an approved `terraform apply` starts tasks from these images. Without it a deployed image can expire after ten newer pushes, and a task replacement, scale-out or rollback can fail to pull it. The protection (for example a larger retention count or a protected tag prefix such as `release-`) is a Terraform change with its own design and approval. It is not part of Phase 6, and no deployment approval is requested until it exists.
- **Tag reuse:** a tag is a commit prefix, and immutability stops overwrites. A rebuild of the same commit therefore reuses the published image, and that reuse is a presence check, not an identity check. The digest in the manifest is the identity record.
- **Rollback depth:** only images still in ECR can be released again.

## Provenance

The tag-derived revision answers "which commit does this tag name?". It does not prove the image was built from that commit. Verified provenance would read the `org.opencontainers.image.revision` label, which `Jenkinsfile.api` images carry and the current frontend images do not, or a signed attestation. Reading either needs permissions beyond Phase 6, so `provenance.verified` is `false` (R7).

## Risks

| Risk | Mitigation |
|---|---|
| Missing or expired image | Three digest checks, fail closed. |
| Ambiguous prefix | Exact one-object disambiguation (R4). |
| `latest` or stale tfvars tag | Required validated variable, `-var` override, credential cleanup. |
| Old and new job contracts disagree | Same-commit cutover, legacy calls rejected. |
| Concurrent releases | Job serialization and state locking. |
| Accidental deployment | No apply or destroy anywhere, a static scan test, and a plan-read-only Terraform role. |
| Manifest leaks information | Allow-list schema and a Gitleaks plus pattern test on the archived file. |
| IAM change delayed | The coordinator cannot run without 6C. There is no workaround with the push profile. |
| Terraform job script loaded from `main` | Recorded in the manifest. Protect `main`. |
| Ownership confusion | The `ecs-continuous-deployment` amendment A3 withdraws the ECS-native track. |
| Checksum read as authentication | It is integrity only. The Terraform job validates everything itself and checks the upstream cause. |
| Any logged-in user can start or change jobs | Documented. A project-based matrix is recommended and needs separate approval. |
| Plan file left behind | Restricted modes, traps, a fallback sweep, and documented limits for forced termination and host failure. |
| Incompatible contract reaches `main` early | Local branch preparation and one coordinated push (R16). |
| Deployed image expires | R17 makes lifecycle protection a prerequisite for deployment approval. |

## Test plan

1. Format: missing, empty, padded, uppercase, `latest`, 6 and 8 character tags, short and uppercase `INFRA_GIT_SHA`. All fail before Git or AWS.
2. Git: unknown commit, not on `origin/main`, an ambiguous or non-commit prefix, a prefix resolving to a different commit than expected.
3. Contract: an `INFRA_GIT_SHA` before the marker exists, and one with a `default` on `api_image_tag`. Both fail before `init`.
4. ECR with stubs: missing tag, `AccessDenied`, a throttling error, a mutable repository, an image index, a tag from the wrong repository, a digest changing between checks.
5. Plan guard with a stubbed `terraform show -json`: create-only, update-only, delete, replace. Only the first two pass. The raw JSON never appears in the log or in the archive.
6. Manifest: schema allow-list, no 12-digit number, no ARN, no URL, Gitleaks clean.
7. Executor: the coordinator holds no executor while the Terraform job runs.
8. Static: no `terraform apply`, `terraform destroy` or `-auto-approve` in any Jenkinsfile.
9. Cutover: the frontend build no longer starts Terraform, and a legacy `IMAGE_TAG` call is rejected.
10. Each Release_Scenario, including a rejected destructive rollback.
11. Plan file safeguards: modes 0700 and 0600 are verified, a deliberately unparsable plan output and an empty output fail closed, no plan file remains after success, failure and a `TERM` during the plan stage, and the fallback sweep removes a planted leftover.
12. Cause check: a manual start of the Terraform job and a start from a different upstream project are rejected before any Git or AWS call, and a forged checksum with invalid inputs is still rejected by the job's own validation.
13. Cutover: a rehearsal on a scratch clone shows the old pipelines work on the pre-cutover tree, the prepared tree passes its tests, and the revert restores the old behavior.
