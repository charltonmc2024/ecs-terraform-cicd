# Design Document: Independent Release Coordination (DEV)

> Status: approved design, implementation not started. See `requirements.md` for the decisions D-A to D-F and the numbered requirements (R1 to R18).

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
| Jenkins UI | before and at the cutover | Before the cutover, create the new Secret File credential `ecs-dev-release-terraform-tfvars` (proposed name, administrator approval needed; additive and unused by the old contract). The existing `ecs-dev-terraform-tfvars` credential is not changed. Create `erudition-release` at the cutover. The Terraform job parameters are redefined by the new Jenkinsfile. |

Variable names stay (D-D). Mapping: `APP_IMAGE_TAG` to `TF_VAR_image_tag`, `API_IMAGE_TAG` to `TF_VAR_api_image_tag`. Both tags come only from the release parameters and are passed as `-var` overrides after `-var-file`. The new tfvars credential must not contain either key. The job checks the key names (never the values) and fails if `image_tag` or `api_image_tag` appears (R12.5).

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

- `umask 077` is set first. The job creates one work directory for this build with `mktemp -d "$WORKSPACE_TMP/release-plan.${JOB_BASE_NAME}-${BUILD_NUMBER}.XXXXXXXX"` and sets mode `0700`. `WORKSPACE_TMP` is the job's own temporary directory. The plan file is created inside it with mode `0600`. The job verifies both modes with `stat` and fails if either differs. The exact path is recorded in a variable and in a mode-0600 record file in the workspace, so the `post` fallback can find it.
- `terraform plan -input=false -lock-timeout=120s -out=<dir>/plan.bin`, with `-var-file` first, then `-var image_tag=…` and `-var api_image_tag=…`.
- `terraform show -no-color <dir>/plan.bin` prints the reviewer's plan to the console, as today. Terraform masks sensitive values itself. A failed `show` fails the build.
- `terraform show -json <dir>/plan.bin` is piped into a small stdlib-only filter (host `python3`, as the frontend pipeline already uses). The filter outputs only counts and `address action` pairs. The raw JSON is not written to a file, not archived and not printed.
- **Fail closed:** a non-zero exit from `plan`, `show` or the filter, empty output, output that is not valid JSON, a missing `resource_changes` list, a counts total that does not match the plan, or a mode check failure ends the build with `FAILED_PLAN`. Silence is never read as "no changes". Each pipeline step is checked on its own, because dash has no `pipefail`: the JSON is read into a variable or a pipe whose producer status is checked.
- **Destruction guard (R9):** any change whose actions include `delete` fails the build. Replacements appear as `delete` plus `create`, so they fail too. Today's expected plan (creates plus an in-place `force_delete` update on two ECR repositories) passes.
- **Never applied:** the plan file is never passed to `terraform apply`, never copied, archived or handed to another job. A static test fails any Jenkinsfile that contains `terraform apply` or `terraform destroy`.
- **Cleanup (build-specific):** a `trap` on `EXIT`, plus `TERM`, `INT` and `HUP` converted to an exit, removes this build's directory. A `post { always }` fallback does the same from the recorded path, with tracing off. Both call one validation function before any deletion (R8.6):
  1. the path is non-empty, absolute, and exactly the recorded value;
  2. it is a directory and not a symbolic link;
  3. `realpath` of its parent equals `realpath` of `WORKSPACE_TMP`;
  4. its base name matches `^release-plan\.<JOB_BASE_NAME>-<BUILD_NUMBER>\.[A-Za-z0-9]{8}$` for this job and this build number (a tampered record cannot point elsewhere);
  5. its owner is the current user and its mode is `0700`.
  Only then does one `rm -rf -- "$path"` run on that single path. Any failed check prints the check name, deletes nothing and fails the build. No wildcard or loop over `release-plan.*` exists anywhere, so an active build's files cannot be removed.
- **Stale directories (R8.7):** at the start of a run the job lists `release-plan.*` entries that do not belong to this build (read-only) and prints the name, age and the owning job and build parsed from the name. It records only their count in the manifest. It never deletes them. A job run therefore cannot disturb a build that is still active, and `disableConcurrentBuilds()` is not relied on for this.
- **Administrator cleanup procedure for a stale directory:** (1) read the owning job and build from the name; (2) confirm in Jenkins that this build is finished and not running or queued, and that no process uses the directory; (3) check that the path is a directory owned by the Jenkins user inside the job's temporary directory; (4) remove that exact path with `rm -rf -- <path>`, never a wildcard; (5) record the removal in the change record.
- **Cleanup limits (R8.5):** the cleanup cannot run after `SIGKILL`, an agent or Jenkins crash, a power or host failure, or a full disk. A leftover stays until the administrator removes it under the procedure above. A filesystem snapshot or host backup taken while the file exists keeps a copy. The binary plan can contain variable values, so the Jenkins host and its temporary area are treated as sensitive, and the file lives only for the duration of the plan stage.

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

**Changes that may precede the cutover (they add something and remove nothing):**

- 6C, the `ecr:DescribeImages` IAM change, applied by the administrator. It only adds a permission.
- Creating the new Secret File credential `ecs-dev-release-terraform-tfvars` (proposed name, needs administrator approval). Its content is the existing file's content except that `image_tag` and `api_image_tag` are absent. The administrator creates it from the existing content on the host, and its content is never committed or printed. The old contract does not use it.
- The existing `ecs-dev-terraform-tfvars` credential stays exactly as it is, including `api_image_tag`. It is not edited, renamed or deleted before the cutover is verified. Its later retirement is a separate administrator decision after the rollback window closes.

**Pre-cutover record (administrator, secure location outside the repository, never committed, logged or archived as an artifact):**

1. The full Git revision of `main` before the cutover.
2. An export of each affected job configuration with its parameter definitions (`erudition-app-ci`, `erudition-terraform`, `erudition-api-ci` as a precaution), and the enabled or disabled state of each.
3. The credential IDs bound to those jobs.
4. The SHA-256 of the content of each credential (at least `ecs-dev-terraform-tfvars` and `ecs-dev-terraform-backend`), computed on the host without displaying the content.
5. The baseline result of a legacy plan-only run (the plan counts) for the later legacy-contract check.

**Cutover runbook:**

1. Pause the affected jobs (disable them) and verify that no `erudition-app-ci`, `erudition-api-ci`, `erudition-release` or `erudition-terraform` build is running or queued. Confirm 6C is applied and the new credential exists.
2. Complete the pre-cutover record.
3. Create the `erudition-release` job, disabled (its script is not on `main` yet).
4. Fast-forward `main` to the prepared branch and push once. The push contains the 6B, 6D and 6E commits together.
5. Enable `erudition-release` and `erudition-terraform`. Run `erudition-release` with `DRY_RUN=true`, then one plan-only release with known-good tags.
6. Verify: no Terraform build starts after a frontend build, a direct manual start of `erudition-terraform` is rejected by the cause check, an `IMAGE_TAG`-only call is rejected, the new credential is bound and the old one is not, and the manifests archive.
7. Re-enable the remaining jobs only after step 6 passes. The old credential stays until the administrator closes the rollback window.

**Cutover rollback (R16.6 to R16.9).**

1. Pause the affected jobs and verify that no build is running or queued.
2. Restore Git with a normal `git revert` of the cutover commits, pushed to `main`. Never force-push, rewrite history or reset `main`. Record the new revision.
3. Restore the job configurations and parameter definitions from the pre-cutover record. This is needed because a declarative `parameters` block stores its definitions in the job configuration, and a revert of the Jenkinsfile alone leaves the new definitions in place until a run re-registers them.
4. Restore the credential bindings. The original `ecs-dev-terraform-tfvars` and backend credentials were never modified, so only confirm that their content hash equals the recorded value. The new `ecs-dev-release-terraform-tfvars` credential stays in place unused, or is removed later by the administrator.
5. Return `erudition-release` to its pre-cutover state: it did not exist, so it stays disabled and is kept for evidence, not deleted.
6. Verify the legacy contract before resuming any job: a plan-only run of `erudition-terraform` with a known-good `IMAGE_TAG` returns the recorded baseline counts, and the frontend `Trigger Terraform Pipeline` stage is back. Then re-enable the jobs.
7. Nothing from the record (job exports, hashes, credential content) is committed to Git. The change record lives in the administrator's protected store.

## Phase 6G: Jenkins authorization hardening (proposed, separate administrator approval)

Phase 6G is on the roadmap and is not implemented. Its implementation needs the administrator's separate approval, and it is a prerequisite for any deployment capability (R17).

| Item | Content |
|---|---|
| Current gap | Strategy "logged-in users can do anything". No global or project permission matrix. Any authenticated user can build, configure, replay and delete any job and use job credentials. Sign-up is disabled, the crumb issuer is on, and the matrix authorization plugin is installed but unused. |
| Proposal | Project-based matrix authorization (matrix-auth plugin). |
| Administrator access | At least two named administrator identities hold full control. The matrix is built and verified from a second session before the first session ends. A host-level lockout recovery procedure is documented and rehearsed on paper before the change. |
| Least privilege | Ordinary authenticated users get overall read only. `Build`, `Configure`, `Replay`, `Delete` and `Cancel` on `erudition-release` and `erudition-terraform` go only to named administrators. The Terraform job is started by its upstream build, which needs no human `Build` permission. The CI jobs that publish images get the same review. Credential `View`, `Create`, `Update`, `Delete` and `ManageDomains` are limited to administrators. |
| Verification | Non-administrator test identities attempt each denied action (build, configure, replay, delete, view credentials) and each must fail. Administrators and the intended operators must succeed. Results go in the change record. |
| Recovery | A secure pre-change copy of the global Jenkins configuration, kept outside the repository. Rollback restores it and re-tests administrator access. |
| Order | Implemented after approval, before any deployment capability, and independent of the cutover so that its failure cannot block a rollback. |

## Concurrency, state and failure handling

- `disableConcurrentBuilds()` on both jobs. The S3 state lock with `-lock-timeout=120s` also serializes plans against an administrator apply. Phase 6 runs no apply.
- Timeouts: coordinator 25 minutes overall with a 10 minute agent stage, Terraform job 15 minutes (as now).
- The Terraform job script is loaded from `main`, while its Terraform source is the pinned `INFRA_GIT_SHA`. The manifest records both revisions.
- Cleanup on every path: transient plan file and its directory, temporary AWS config copies, and workspace work files. Cleanup commands run with tracing off.
- Failure verdicts are written into the manifest. No failure is converted to success.

## ECR lifecycle and immutable tag limits

- **Retention:** each repository keeps its 10 newest `sha-` images, and untagged images expire after 7 days. An image that is deployed but older than ten newer pushes can expire. A task replacement or scale-out would then fail to pull it, and a rollback to it is impossible. The preflight sees this only at release time.
- **Prerequisites for any deployment capability (R17):** (1) protect every deployed image digest and every rollback candidate from lifecycle expiration, and (2) complete and verify Phase 6G, Jenkins authorization hardening. Both must hold before an approved `terraform apply` starts tasks from these images. Without (1) a deployed image can expire after ten newer pushes, and a task replacement, scale-out or rollback can fail to pull it. The protection (for example a larger retention count or a protected tag prefix such as `release-`) is a Terraform change with its own design and approval. Neither prerequisite is part of Phase 6A to 6F, and no deployment approval is requested until both exist.
- **Tag reuse:** a tag is a commit prefix, and immutability stops overwrites. A rebuild of the same commit therefore reuses the published image, and that reuse is a presence check, not an identity check. The digest in the manifest is the identity record.
- **Rollback depth:** only images still in ECR can be released again.

## Provenance

The tag-derived revision answers "which commit does this tag name?". It does not prove the image was built from that commit. Verified provenance would read the `org.opencontainers.image.revision` label, which `Jenkinsfile.api` images carry and the current frontend images do not, or a signed attestation. Reading either needs permissions beyond Phase 6, so `provenance.verified` is `false` (R7).

## Risks

| Risk | Mitigation |
|---|---|
| Missing or expired image | Three digest checks, fail closed. |
| Ambiguous prefix | Exact one-object disambiguation (R4). |
| `latest` or stale tfvars tag | Required validated variable, explicit `-var` overrides, a new tfvars credential without the tag keys and a key-name check. The original credential is left untouched. |
| Old and new job contracts disagree | Same-commit cutover, legacy calls rejected. |
| Concurrent releases | Job serialization and state locking. |
| Accidental deployment | No apply or destroy anywhere, a static scan test, and a plan-read-only Terraform role. |
| Manifest leaks information | Allow-list schema and a Gitleaks plus pattern test on the archived file. |
| IAM change delayed | The coordinator cannot run without 6C. There is no workaround with the push profile. |
| Terraform job script loaded from `main` | Recorded in the manifest. Protect `main`. |
| Ownership confusion | The `ecs-continuous-deployment` amendment A3 withdraws the ECS-native track. |
| Checksum read as authentication | It is integrity only. The Terraform job validates everything itself and checks the upstream cause. |
| Any logged-in user can start or change jobs | Documented. A project-based matrix is recommended and needs separate approval. |
| Plan file left behind | Restricted modes, build-specific directory and validated deletion of that one path, stale directories only reported, an administrator procedure, and documented limits for forced termination and host failure. |
| Incompatible contract reaches `main` early | Local branch preparation and one coordinated push (R16). |
| Deployed image expires | R17 makes lifecycle protection a prerequisite for deployment approval. |
| Deployment introduced before access control is tightened | R17 also requires Phase 6G (Jenkins authorization hardening) to be complete and verified first. |
| Cutover cannot be undone cleanly | R16 rollback restores Git (by revert), job configurations and parameters, keeps the original credential, and verifies the legacy contract before resuming. |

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
11. Plan file safeguards: modes 0700 and 0600 are verified, a deliberately unparsable plan output and an empty output fail closed, and no plan file remains after success, failure and a `TERM` during the plan stage. A planted directory of another job or build number is left untouched, reported as stale and never deleted. A tampered recorded path (a symbolic link, a path outside `WORKSPACE_TMP`, a wrong build number, a wrong owner or mode) is refused and fails the build without deleting anything.
12. Cause check: a manual start of the Terraform job and a start from a different upstream project are rejected before any Git or AWS call, and a forged checksum with invalid inputs is still rejected by the job's own validation.
13. Cutover: a rehearsal on a scratch clone shows the old pipelines work on the pre-cutover tree, the prepared tree passes its tests, and a `git revert` restores the old behavior.
14. Credential rule: a tfvars file that contains `image_tag` or `api_image_tag` is rejected by the key-name check, and the log shows no value.
15. Rollback rehearsal (documented walkthrough with the administrator, no production change): the recorded revision, job configuration exports, credential hash comparison and legacy-contract verification are all listed in the change record, and none is stored in Git.
