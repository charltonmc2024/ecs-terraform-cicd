# Requirements Document: Independent Release Coordination (DEV)

> Status: approved design, implementation not started. Phase 6A (this document, `design.md`, `tasks.md` and the documentation updates) is documentation only. Phases 6B to 6G need separate approval, and 6B, 6D and 6E are prepared on a local branch and land together (R16).

## Introduction

The DEV environment has two application images and one Terraform root. The Next.js image (`<name_prefix>-app`) is published by `Jenkinsfile`. The FastAPI image (`<name_prefix>-api`) is published by `Jenkinsfile.api`. Terraform in `ecs-terraform/envs/dev` plans the infrastructure through `Jenkinsfile.terraform`.

Today one value, `IMAGE_TAG`, crosses from the frontend pipeline to the Terraform job. It describes only the frontend image and pins the Terraform source to the frontend commit. The API image tag (`api_image_tag`) is not supplied by Jenkins, defaults to `latest`, and comes from a static tfvars credential. A plan can therefore reference an image that cannot exist.

This feature replaces that contract with three independent, explicit release parameters, a verified release manifest, and a dedicated coordination job. Terraform stays plan-only.

### Administrator decisions (recorded 2026-12-04)

| ID | Decision |
|---|---|
| D-A | Terraform owns the ECS task definitions and the application image versions. A future deployment requires a manually approved `terraform apply`. The ECS-native Release_Track of `ecs-continuous-deployment` is superseded (see Amendment A3 in that spec). |
| D-B | A dedicated Jenkins job `erudition-release` coordinates releases. |
| D-C | The design adds only `ecr:DescribeImages`, on the two DEV ECR repository ARNs, to the Terraform plan-read policy. The IAM change itself needs separate approval. |
| D-D | The Terraform variable names `image_tag` and `api_image_tag` stay. |
| D-E | A sanitized release manifest is archived and fingerprinted in Jenkins. |
| D-F | `erudition-api-ci` build #4 was an accidental manual rerun of `sha-241b89c` (`REUSED_EXISTING`, SUCCESS). It is not a planned test, and its full console log has not been independently reviewed. |

### Current state (verified read-only 2026-12-04, commit `241b89c`)

- ECR holds three images: `sha-0684982` in the app repository, and `sha-e6be695` and `sha-241b89c` in the API repository. All three are single-manifest OCI images in `IMMUTABLE` repositories.
- Terraform state holds only the four ECR resources. No ECS service exists, so no deployed baseline exists.
- The Terraform job role has no `ecr:DescribeImages`. It has `ecr:DescribeRepositories`, `ecr:GetLifecyclePolicy` and `ecr:ListTagsForResource` on both repositories.
- `erudition-terraform` has one parameter, `IMAGE_TAG`. The frontend `Jenkinsfile` starts it automatically and waits for it.
- The ECR lifecycle policy keeps the 10 newest `sha-` images and expires untagged images after 7 days.

## Glossary

- **Release_Request**: the three inputs `APP_IMAGE_TAG`, `API_IMAGE_TAG` and `INFRA_GIT_SHA`.
- **Release_Coordinator**: the Jenkins job `erudition-release`, defined by `Jenkinsfile.release`.
- **Terraform_Job**: the existing Jenkins job `erudition-terraform`, defined by `Jenkinsfile.terraform`.
- **Image_Digest**: the `sha256:<64 hex>` digest ECR reports for a tag.
- **Tag_Derived_Revision**: the Git commit that the hex part of an image tag resolves to in the repository. It is a claim made by the tag name, not proof about the image content.
- **Verified_Provenance**: evidence read from the image or its attestation that binds the digest to a source commit. It is not part of Phase 6 (R7).
- **Release_Contract_Marker**: the file `ecs-terraform/envs/dev/release-contract.txt` containing `release_contract=1`. A Terraform revision without it does not implement this contract.
- **Release_Manifest**: the sanitized JSON record of one release attempt (see `design.md`).
- **Release_Scenario**: one of frontend-only, backend-only, combined, infrastructure-only and rollback.

## Requirements

### Requirement 1: Three explicit release parameters

1. THE Release_Coordinator SHALL require `APP_IMAGE_TAG`, `API_IMAGE_TAG` and `INFRA_GIT_SHA`, with no default values.
2. IF any of the three is missing, empty or contains whitespace, THEN THE build SHALL fail before any Git or AWS operation. The input SHALL NOT be trimmed or corrected.
3. THE Release_Coordinator SHALL NOT accept a "keep current" value in Phase 6, because no deployed baseline exists.
4. THE environment SHALL be fixed to `dev` and SHALL NOT be a parameter.

### Requirement 2: Image tag format

1. `APP_IMAGE_TAG` and `API_IMAGE_TAG` SHALL each match `^sha-[0-9a-f]{7}$`: exactly seven lowercase hexadecimal characters after `sha-`.
2. THE value `latest`, uppercase hexadecimal, and any other length SHALL be rejected.
3. THE same check SHALL run again in the Terraform_Job and in Terraform variable validation (defense in depth).

### Requirement 3: Infrastructure revision format and ancestry

1. `INFRA_GIT_SHA` SHALL match `^[0-9a-f]{40}$`. Abbreviated revisions SHALL be rejected.
2. THE commit SHALL exist and SHALL be an ancestor of, or equal to, `origin/main`.
3. THE Terraform source SHALL be checked out at `INFRA_GIT_SHA`, not at an image commit.

### Requirement 4: Tag resolution and ambiguity

1. FOR each image tag, THE job SHALL resolve the hex part with `git rev-parse --disambiguate=<hex>`.
2. THE resolution SHALL succeed only when exactly one object matches the prefix, and that object is a commit that is an ancestor of `origin/main`.
3. IF zero objects, more than one object, or a non-commit object matches, THEN THE job SHALL fail and SHALL name the tag, not the candidates.
4. THE resolved full SHA SHALL be recorded as `tag_derived_revision`.
5. RECOVERY from an ambiguous prefix SHALL be documented correctly: rebuilding the same commit gives the same prefix and the same tag, so it does not help. Under the current tagging contract the only recovery is a new commit whose first seven hexadecimal characters are unique in the repository, followed by a new build and a new release request. Any longer prefix would be a change to the tagging contract and needs its own approval.

### Requirement 5: Supported infrastructure revisions

1. THE checked-out `INFRA_GIT_SHA` SHALL contain the Release_Contract_Marker with `release_contract=1`.
2. THE checked-out Terraform SHALL declare `api_image_tag` with no `default`, and with a validation block rejecting values that are not `sha-` plus hex.
3. A revision that fails either check SHALL be rejected as an unsupported historical revision, before `terraform init`.

### Requirement 6: ECR repository and digest verification

1. BOTH repositories SHALL report `imageTagMutability` equal to `IMMUTABLE`. Any other value SHALL fail the release.
2. EACH tag SHALL be looked up only in its own repository. A frontend tag given as the API tag SHALL fail.
3. ONLY `ImageNotFoundException` SHALL mean a missing tag. Every other AWS error SHALL fail the release, and only the error code SHALL be logged.
4. THE digest SHALL match `^sha256:[0-9a-f]{64}$` and the manifest media type SHALL be `application/vnd.oci.image.manifest.v1+json`. An image index SHALL fail the release.
5. DIGESTS SHALL be resolved three times: by the Release_Coordinator before it starts Terraform, by the Terraform_Job before planning, and by the Terraform_Job after planning. The coordinator's values SHALL be passed to the Terraform_Job, and any difference at any point SHALL fail the release.
6. THE Terraform_Job SHALL use its own `jenkins-terraform` profile for these lookups. No push-capable profile SHALL be used for release preflight.

### Requirement 7: Provenance honesty

1. THE manifest SHALL separate `tag_derived_revision` (Requirement 4) from `provenance`.
2. IN Phase 6 `provenance.verified` SHALL be `false` with `method` set to `none`, because reading image labels or attestations needs permissions that Phase 6 does not add.
3. THE documentation SHALL NOT describe a tag-derived revision as verified provenance. Verified provenance belongs to the trusted source linkage of `ci-security-gates` (Requirement 8 of that spec).

### Requirement 8: Sanitized manifest

1. THE Release_Manifest SHALL contain only: schema version, environment, release identifier, UTC time, Jenkins job names and build numbers, the three parameters, repository names, tags, digests, media types, sizes, push times, tag-derived revisions, the provenance status, the pipeline script revision, and plan counts.
2. THE manifest SHALL NOT contain: AWS account IDs, registry hostnames or ARNs, credentials, secret ARNs, Jenkins URLs, tfvars values, raw Terraform output, or any Terraform attribute value.
3. RAW Terraform JSON plan output SHALL NOT be archived, printed, written to a file, or kept after the stage.
4. THE Terraform_Job MAY write one transient binary plan file, subject to all of these safeguards:
   1. `umask 077` is set before the directory or file is created.
   2. THE directory is created with mode `0700` and THE plan file has mode `0600`. THE job SHALL verify both modes before use.
   3. THE binary plan file SHALL NOT be archived, copied, printed or passed to another job, and SHALL NEVER be applied. No `terraform apply` of any plan file exists in any pipeline (R9.1).
   4. THE sanitized summary (counts and `address action` pairs) SHALL be the only plan-derived output kept.
   5. ANY parsing, mode-verification or validation error SHALL fail the build (fail closed). An empty or unparsable plan output SHALL NOT count as "no changes".
   6. THE directory SHALL be unique to the current build: its name SHALL contain the Jenkins job base name, the build number and a random suffix (`release-plan.<job>-<build>.<random>`), and it SHALL be created under the job's own temporary directory (`WORKSPACE_TMP`).
   7. THE directory SHALL be removed by a shell trap that also handles `TERM`, `INT` and `HUP`, and again by a `post { always }` fallback. BOTH SHALL remove only the one directory this build created and recorded, and SHALL validate the path before deleting it (R8.6).
   8. THE job SHALL NEVER delete by wildcard or pattern across `release-plan.*` directories, and SHALL NEVER delete a directory that belongs to another job or build.
   9. THE documentation SHALL state the limits in R8.5.
5. LIMITS of the cleanup: a forced kill (`SIGKILL`), an agent or Jenkins crash, a power or host failure, a full disk, or a filesystem snapshot can leave the directory behind, and a snapshot or backup of the host may retain the file. A leftover is removed only by the administrator procedure of R8.7. A later run reports it and never deletes it. The binary plan can contain sensitive values, so the host and the Jenkins workspace area SHALL be treated as sensitive, and those limits SHALL be recorded in the operating documentation.
6. BEFORE any deletion THE job SHALL validate the path: it is non-empty and absolute, it is exactly the value this build recorded, it is a directory and not a symbolic link, its parent resolves (`realpath`) to the job's temporary directory, its base name matches `^release-plan\.<job>-<build>\.[A-Za-z0-9]{8}$` for the current job and build number, it is owned by the current user, and its mode is `0700`. IF any check fails THEN THE job SHALL NOT delete, SHALL print the failed check, and SHALL fail the build.
7. STALE directories (any `release-plan.*` entry that does not belong to the current build) SHALL be reported (name, age, owning job and build parsed from the name) and SHALL NOT be deleted automatically. THE administrator-controlled cleanup SHALL first verify in Jenkins that the owning build is no longer running or queued, SHALL name the exact path (no wildcard), and SHALL record the removal.
8. THE manifest SHALL be archived and fingerprinted by Jenkins.

### Requirement 9: Plan-only, fail closed on destruction

1. NO Jenkins pipeline SHALL run `terraform apply` or `terraform destroy`, and a static test SHALL enforce this.
2. IF the plan contains any resource whose actions include `delete` (a destroy or a replacement), THEN THE Terraform_Job SHALL fail, print the resource addresses and actions only, and mark the manifest `FAILED_DESTRUCTIVE_PLAN`.
3. THE manifest SHALL record the counts of created, updated, destroyed and replaced resources.
4. A later apply SHALL be a separate, manually approved administrator action with its own requirements.

### Requirement 10: Executor handling

1. THE Release_Coordinator SHALL use `agent none` at the top level, validate and preflight on a short-lived agent, and release that executor before starting the Terraform_Job.
2. THE call to the Terraform_Job SHALL run outside any node and SHALL wait for the result with `propagate: true`.
3. BOTH jobs SHALL use `disableConcurrentBuilds()`, explicit timeouts, and cleanup in `post`.

### Requirement 11: Coordinated cutover

1. THE Terraform_Job parameter contract SHALL change in the same change set that removes the automatic Terraform trigger from `Jenkinsfile`. Requirement 16 governs how that change set is prepared and landed.
2. AFTER the cutover THE Terraform_Job SHALL reject any call that lacks the new parameters, including a legacy `IMAGE_TAG`-only call.
3. THE cutover SHALL follow the runbook in `design.md`, SHALL NOT start while a build of the frontend or the Terraform_Job is running, and SHALL have a complete rollback (R16.6 to R16.9).

### Requirement 12: Unchanged components

1. `Jenkinsfile.api` SHALL NOT change.
2. THE Terraform variable names `image_tag` and `api_image_tag` SHALL NOT change. THE pipeline SHALL map `APP_IMAGE_TAG` to `TF_VAR_image_tag` and `API_IMAGE_TAG` to `TF_VAR_api_image_tag`.
3. BOTH image tags SHALL be supplied explicitly through the release parameters and passed as Terraform command-line `-var` overrides after the tfvars file, so no tfvars credential can set or override them.
4. THE existing Jenkins Secret File credential `ecs-dev-terraform-tfvars` SHALL NOT be modified, and `api_image_tag` SHALL NOT be removed from it before the cutover is verified. IT SHALL remain available for the cutover rollback (R16).
5. THE new release contract SHALL use a separate Secret File credential, provisionally `ecs-dev-release-terraform-tfvars`, proposed for administrator approval. IT SHALL NOT contain `image_tag` or `api_image_tag`. THE Terraform_Job SHALL check the key names (never the values) and SHALL fail if either appears. THE credential is created by the administrator and is not created or changed by this feature's documentation phases.

### Requirement 13: Release scenarios

THE design SHALL define frontend-only, backend-only, combined, infrastructure-only and rollback releases (see `design.md`), and every scenario SHALL use all three parameters.

### Requirement 14: Documented limitations

THE documentation SHALL state the ECR lifecycle retention limit, the limits of immutable tag reuse, the tag-derived versus verified provenance distinction, the absence of a deployed baseline, and the fact that the Terraform_Job script is loaded from `main`.

### Requirement 15: Request integrity, upstream cause and job authorization

1. THE `request_sha256` value SHALL provide integrity only: it detects accidental mismatch or corruption between the coordinator's request record and the values the Terraform_Job receives. It SHALL NOT be described as authentication, because anyone able to start the Terraform_Job can compute the checksum of any content.
2. THE Terraform_Job SHALL NOT rely on any passed value. It SHALL independently re-validate every input (R1 to R5), re-resolve the image digests from ECR and treat the passed digests only as expected values to compare (R6.5).
3. THE Terraform_Job SHALL inspect `currentBuild.buildCauses` and SHALL require an upstream cause from the job `erudition-release`. A manual (user) cause, or any other upstream project, SHALL fail the build before any Git or AWS operation. This check is a guard against accidental direct runs. It is not an access control, because Jenkins permissions decide who can start jobs.
4. THE design SHALL record the Jenkins authorization state (see `design.md`) and SHALL recommend restricting `Build`, `Configure` and `Replay` on `erudition-release` and `erudition-terraform` to the administrators. Restricting them is a Jenkins configuration change that needs separate approval, and Phase 6 SHALL NOT assume it has been made.

### Requirement 16: Preparation and coordinated cutover

1. THE changes of Phases 6B (Terraform variable contract), 6D (`Jenkinsfile.release`) and 6E (`Jenkinsfile.terraform`, `Jenkinsfile`) SHALL be prepared and validated on a local branch that is not pushed to `main`.
2. NO commit that changes the Terraform variable contract SHALL reach `main` before the cutover, because Jenkins reads both the pipeline scripts and the Terraform code from `main`.
3. THE changes SHALL reach `main` together in one push, after the preconditions of the cutover runbook (R11) are met.
4. THE only changes allowed to precede the cutover are those that the current contract accepts and that remove nothing: the IAM permission (Phase 6C, applied by the administrator) and creating the new Secret File credential `ecs-dev-release-terraform-tfvars` (unused until the cutover). THE existing credential `ecs-dev-terraform-tfvars` SHALL stay unchanged.
5. EACH prepared change SHALL pass local validation (`terraform fmt`, `validate`, stubbed pipeline tests, `git diff --check`, Gitleaks) before the cutover push.
6. BEFORE the cutover THE administrator SHALL pause the affected jobs (`erudition-app-ci`, `erudition-terraform`, and `erudition-api-ci` as a precaution), verify there are no running or queued builds, and record in a secure change record, kept outside the repository: the full Git revision of `main`, an export of each affected job configuration including its parameter definitions, the enabled or disabled state of each job, the credential IDs bound to each job, and the SHA-256 of each credential's content computed without printing the content.
7. THE original job configurations and credential contents SHALL be preserved securely and SHALL NEVER be committed to Git, printed in a log, archived as a build artifact, or copied into documentation.
8. THE rollback SHALL: pause the jobs and verify no active builds; restore the Git changes through a normal `git revert` commit pushed to `main`, never through a force-push or a history rewrite; restore the recorded job configurations and parameter definitions; keep or restore the original credential references and confirm the original credential content hash is unchanged; return `erudition-release` to its pre-cutover state (it did not exist, so it is disabled and kept for evidence, not deleted); and verify the legacy pipeline contract before any job is resumed.
9. THE legacy contract verification SHALL include at least a plan-only run of `erudition-terraform` with a known-good `IMAGE_TAG` that returns the recorded baseline plan counts, and a check that the frontend `Trigger Terraform Pipeline` stage is present. Jobs SHALL be re-enabled only after it passes.

### Requirement 17: Prerequisites before any deployment capability

1. BOTH of the following SHALL be complete and verified before any deployment capability is introduced, and before any `terraform apply` for application infrastructure (any apply that starts tasks from these images) is approved:
   1. **Image protection:** every deployed image digest and every rollback candidate is protected from ECR lifecycle expiration. The lifecycle policies currently allow such an image to expire once ten newer `sha-` images exist (R14).
   2. **Jenkins authorization hardening:** Phase 6G (R18) is completed and verified.
2. THE image protection mechanism (for example a retention change or a protected tag prefix) is a Terraform change that needs its own design and approval, and is not part of Phase 6.
3. UNTIL both prerequisites are met, no deployment approval SHALL be requested, and the preflight SHALL continue to fail on any tag that has already expired.

### Requirement 18: Phase 6G, Jenkins authorization hardening (proposed, separate administrator approval)

1. THE CURRENT gap is documented: Jenkins uses the "logged-in users can do anything" strategy with no global or project permission matrix, so every authenticated user can build, configure, replay and delete any job, and can use any credential available to jobs.
2. THE PROPOSAL is project-based matrix authorization using the installed matrix authorization plugin.
3. ADMINISTRATOR access SHALL be preserved: at least two named administrator identities hold full control, the matrix is verified from a second session before the first session ends, and a documented lockout recovery procedure exists.
4. LEAST privilege: ordinary authenticated users receive only the read permissions they need. `Build`, `Configure`, `Replay`, `Delete` and `Cancel` on `erudition-release` and `erudition-terraform` are limited to named administrators (the Terraform job is started by the upstream build, which needs no human `Build` permission). The CI jobs that publish images are reviewed in the same way. Credential `View`, `Create`, `Update`, `Delete` and `ManageDomains` permissions are limited to the administrators.
5. THE implementation needs a separate administrator approval. It SHALL NOT be done by this feature's documentation phases.
6. VERIFICATION: a role-by-role test using non-administrator test identities proves that each denied action is denied and each allowed action works. Recovery: a pre-change copy of the Jenkins global configuration is kept securely outside the repository, and the rollback restores it and re-tests administrator access.
7. IT SHALL be completed and verified before any deployment capability (R17.1.2).

## Acceptance criteria for the feature

1. A release run needs the three explicit values, and each malformed or missing value stops it before any AWS call.
2. Both images are verified in their own immutable repositories, and the digests agree at all three resolution points.
3. The Terraform plan uses exactly the requested tags and `INFRA_GIT_SHA`, and no destroy or replacement is accepted.
4. No credential file or default can change either image tag.
5. The frontend and API pipelines no longer start Terraform on their own.
6. A sanitized manifest is archived and fingerprinted for success and failure.
7. No apply, no deployment, and no billable resource is created.
8. The transient plan file safeguards of R8.4 hold. A forced-termination test shows that the build's own cleanup removes only that build's directory, that a stale directory is only reported, and that the administrator procedure removes it after verifying the owning build has ended.
9. A direct manual start of the Terraform_Job is rejected by the cause check, and the job still validates every input itself.
10. No incompatible Terraform variable contract reached `main` before the cutover push.
11. The original `ecs-dev-terraform-tfvars` credential and the job configurations are preserved, and a rehearsal or review of the rollback shows the legacy contract passes before jobs resume.
12. No credential content or job configuration backup is committed, logged or archived.
13. No deployment capability is introduced until image protection and Jenkins authorization hardening are both verified (R17).
