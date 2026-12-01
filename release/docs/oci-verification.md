# OCI Manifest and ECR Scan Verification Runbook (Part A and Part B)

Spec: `ecs-continuous-deployment`, Requirement 22, design section 9, tasks 0.2 (this runbook), 0.3 (Part A), 8.3 (Part B).

**Status: prepared, NOT executed.** Nothing in this document has been run.

## 1. Purpose

Establish, with evidence, four facts before the guard script and the CI change are built:

1. The ECR **image index digest** is different from the **platform image manifest digest** (and from the attestation manifest digest) for an image built with the current CI command.
2. ECR basic scanning does or does not support the resulting image format.
3. Building with `--provenance=false` produces a **single image manifest** (no index, no attestation child) that ECR basic scanning scans to `COMPLETE`.
4. (Part B only) The digest that a **running ECS task** reports (`containers[].imageDigest`) equals the digest the image was pushed with, for an image pinned by digest.

Background (recorded in the Task 0 assessment, not re-read here): the existing tags `sha-6dda6c5` and `sha-4864693` in the Next.js repository are OCI image indexes with two children (a `linux/amd64` image manifest and an attestation manifest with platform `unknown/unknown`) and have no scan result (`ScanNotFoundException`). The CI host runs Docker 29.9.3 with the containerd snapshotter and buildx 0.38.1, which add provenance attestations by default.

## 2. Safety rules (read before starting)

- The Administrator runs this. Use **Administrator credentials** (not the Jenkins roles).
- Part A changes **nothing** in Jenkins, Terraform, IAM or application source. Do not edit the `Jenkinsfile`.
- The only AWS target is the existing, unused `<name_prefix>-api` ECR repository (`eruditiontx-app-ecs-dev-api`), region `us-east-1`.
- The Next.js repository `<name_prefix>-app` is **never** read, pushed to, scanned, tagged or deleted from in Part A or Part B. No command in this runbook names it. If you find yourself typing `-app`, stop.
- The only tags created are `oci-verify-default` and `oci-verify-noprov`. Cleanup deletes only those tags and the manifests they reference, by explicit identifiers.
- Forbidden: deleting all images, `aws ecr delete-repository`, `put-lifecycle-policy` or any lifecycle change, bulk or filtered deletes, `--force` pushes.
- ECR tags in this repository are **immutable**. A push to an existing tag fails. Do not work around it. If a test tag already exists, stop and ask.
- No gated step runs without the recorded line `APPROVED <action> <target> <UTC timestamp>` written after reviewing the exact command (Requirement 22.18). The gates are listed below and use the same IDs and line format as the results template.
- The **technical verdict** (PASS / FAIL / INCONCLUSIVE) and the **cleanup status** (PENDING / DEFERRED / COMPLETED) are separate records. Cleanup never changes a verdict.
- Image X (the default build) is an **observation**. Whatever happens to X is recorded and never makes Part A or Part B fail.
- Do not paste secrets, tokens, account IDs or ARNs into the results file. Account-specific values come from `aws sts get-caller-identity` at run time and stay in shell variables.
- Do not use `set -x`. Never print the ECR login password.

### Approval gates

Every gated action needs a line in the results file **before** the action runs, written after you review the exact command. Line format:

`APPROVED <action> <target> <UTC timestamp>`

| Gate | Step | Action | Target written in the line | Lines needed |
|---|---|---|---|---|
| G1 | A4 | `push` | `oci-verify-default,oci-verify-noprov` | one for the run (covers both tags) |
| G2 | A6b | `start-image-scan` | `oci-verify-noprov` (Y) | one for Y only |
| G3 | A6b | `start-image-scan` | `oci-verify-default` (X) | one for X only |
| G4 | CL3 | `delete-artifacts` | `oci-verify-default,oci-verify-noprov` and the child digests | one for the cleanup run |
| G5 | B2 | `register-task-definition` | revision label (`R-noprov`, `R-index`, `R-platform`) | one per revision |
| G6 | B3 | `run-task` | revision label and number | one per task |
| G7 | B5a | `stop-task` | revision label and number | one per task that is still running |
| G8 | B5b | `deregister-task-definition` | revision label and number | one per revision |

Examples:

```
APPROVED push oci-verify-default,oci-verify-noprov 2026-01-01T12:00:00Z
APPROVED start-image-scan oci-verify-noprov 2026-01-01T12:10:00Z
APPROVED stop-task R-noprov 7 2026-01-01T13:00:00Z
```

Rules:

- No line, no action. A line approves exactly one action on exactly one target. Approving the scan of Y does not approve the scan of X.
- A repeated action (for example a retried `run-task`) needs a new line.
- An optional gate that you skip is recorded as `not used` in the results file.
- Generate timestamps with `date -u +%Y-%m-%dT%H:%M:%SZ`.

## 3. Prerequisites

- `docker` (with buildx), `aws` CLI v2, `python3`, `git` on the Administrator workstation. The Docker engine and buildx should be the same versions as the CI host (record both in A1; if they differ the result may not transfer to CI, so note it).
- A clean checkout. Both images are built from the **same commit** (`git status` clean).
- Administrator AWS credentials selected (for example `AWS_PROFILE=<administrator profile>`).
- A copy of the results template: `cp release/docs/oci-verification-results-template.md /tmp/oci-verification-results.md` (keep the results outside the repository until reviewed, so no accidental commit).

### Shell variables used throughout

```bash
export AWS_REGION=us-east-1
export NAME_PREFIX=eruditiontx-app-ecs-dev
export API_REPO="${NAME_PREFIX}-api"                # the only ECR repository used
export ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
export REGISTRY_HOST="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
export COMMIT_SHA="$(git rev-parse --short=7 HEAD)"
export TAG_DEFAULT=oci-verify-default
export TAG_NOPROV=oci-verify-noprov
```

Expected: no output. `ACCOUNT_ID` and `REGISTRY_HOST` stay in the shell only.

---

## 4. Part A: ECR manifest format and scan behavior (runs before Task 1)

### A0. Verify the Administrator identity and the target (read-only)

**A0.1 Identity.** Confirm the CLI uses the Administrator principal and not a Jenkins principal. This prints only the principal *type* and OK/STOP checks. It never prints or records the account ID, ARN, principal name or credentials.

```bash
IDENT_ARN="$(aws sts get-caller-identity --query Arn --output text)"
case "$IDENT_ARN" in
  arn:aws:iam::*:user/*)
    echo "principal type: IAM user"
    PRINCIPAL_NAME="${IDENT_ARN##*/}" ;;
  arn:aws:sts::*:assumed-role/*)
    echo "principal type: assumed role"
    PRINCIPAL_NAME="${IDENT_ARN#*:assumed-role/}"; PRINCIPAL_NAME="${PRINCIPAL_NAME%%/*}" ;;
  *)
    echo "STOP: unexpected principal type"; PRINCIPAL_NAME="" ;;
esac
case "$PRINCIPAL_NAME" in
  [Jj]enkins*) echo "STOP: Jenkins-named principal, not the Administrator" ;;
  "")          echo "STOP: principal name could not be determined" ;;
  *)           echo "OK: not a Jenkins-named principal" ;;
esac
case "${AWS_PROFILE:-}" in
  jenkins-*) echo "STOP: a Jenkins AWS profile is selected" ;;
  *)         echo "OK: no Jenkins AWS profile selected" ;;
esac
echo "region: ${AWS_REGION}"
unset IDENT_ARN PRINCIPAL_NAME
```

Expected: `principal type: IAM user` or `principal type: assumed role`, two `OK:` lines, no `STOP:` line, and `region: us-east-1`.
Record (results template section 0.1): the principal type, the two OK answers, "no STOP line", and whether you recognize this as your own Administrator identity. Do not record the principal name, account ID or ARN.
Any `STOP:` line, or an identity you do not recognize: **STOP**. The verdict is INCONCLUSIVE and nothing has run. Switch credentials and restart at A0.1.

**A0.2 Target.** Confirm the target repository is empty and correctly configured. A successful result here also shows the identity belongs to the account that owns the test repository.

```bash
aws ecr describe-repositories --region "$AWS_REGION" --repository-names "$API_REPO" \
  --query 'repositories[0].[repositoryName,imageTagMutability,imageScanningConfiguration.scanOnPush]' --output text
aws ecr describe-images --region "$AWS_REGION" --repository-name "$API_REPO" \
  --query 'length(imageDetails)' --output text
git status --short
```

Expected: `eruditiontx-app-ecs-dev-api  IMMUTABLE  True`, then `0`, then no output from `git status` for tracked files (untracked spec and docs files are acceptable).
Record: repository name, mutability, scanOnPush, image count.
If the image count is not `0`, or either test tag already exists: **STOP** (verdict INCONCLUSIVE) and ask. Do not delete anything to make room.

### A1. Record tool versions (read-only)

```bash
docker version --format 'client={{.Client.Version}} server={{.Server.Version}}'
docker buildx version
docker info --format 'driver={{.Driver}}'
docker info --format '{{range .DriverStatus}}{{index . 0}}={{index . 1}} {{end}}'
docker build --help | grep -E -- '--provenance|--attest'
aws --version
git rev-parse HEAD
```

Expected on the CI host: Docker 29.9.3, buildx 0.38.1, `driver=overlayfs`, `driver-type=io.containerd.snapshotter.v1`, and `--provenance` listed as a `docker build` option.
Record every line. If `--provenance` is not listed, `docker build` here cannot take the flag: **STOP** (the CI change would fail).

### A2. Build the two images from the same commit (local, no AWS)

```bash
cd ecs-application
docker build -t "oci-verify-default:${COMMIT_SHA}" .
docker build --provenance=false -t "oci-verify-noprov:${COMMIT_SHA}" .
cd ..
```

Image X (default) is built exactly like the current CI command. Image Y (noprov) differs only by `--provenance=false`.
Expected: both builds succeed (several minutes each).
Failure meaning: a build failure here is unrelated to ECR. Fix the build, do not proceed.

### A3. Inspect the local images (local, no AWS)

```bash
docker image inspect "oci-verify-default:${COMMIT_SHA}" --format '{{json .Descriptor}}'
docker image inspect "oci-verify-noprov:${COMMIT_SHA}" --format '{{json .Descriptor}}'
```

Expected (likely, record what you actually see): X descriptor `mediaType` is an OCI image index (`application/vnd.oci.image.index.v1+json`). Y descriptor `mediaType` is an image manifest (`application/vnd.oci.image.manifest.v1+json`).
This step is advisory. The authoritative evidence is A5 (what ECR stores).

### A4. Push both images (GATE G1: push)

Gate G1. Review the exact commands below, then record `APPROVED push oci-verify-default,oci-verify-noprov <UTC timestamp>` in the results file. Do not run this block before that line exists.

```bash
aws ecr get-login-password --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY_HOST"

docker tag "oci-verify-default:${COMMIT_SHA}" "${REGISTRY_HOST}/${API_REPO}:${TAG_DEFAULT}"
docker tag "oci-verify-noprov:${COMMIT_SHA}" "${REGISTRY_HOST}/${API_REPO}:${TAG_NOPROV}"

docker push "${REGISTRY_HOST}/${API_REPO}:${TAG_DEFAULT}"
docker push "${REGISTRY_HOST}/${API_REPO}:${TAG_NOPROV}"
```

Expected: `Login Succeeded`, then two pushes each ending with `digest: sha256:<64 hex> size: <n>`.
Record: the two digests printed by `docker push` (call them `PUSHED_DEFAULT` and `PUSHED_NOPROV`). The login password is never printed.
Failure meaning: `tag invalid: The image tag ... already exists` means a test tag existed (A0 should have caught it). Stop and ask. Do not retry with other flags.

Then record the digests ECR holds for the tags (read-only):

```bash
aws ecr describe-images --region "$AWS_REGION" --repository-name "$API_REPO" \
  --query 'imageDetails[].{tags:imageTags,digest:imageDigest,type:imageManifestMediaType,artifact:artifactMediaType,scan:imageScanStatus.status}' \
  --output table
```

Expected: the tagged entries show digests equal to `PUSHED_DEFAULT` and `PUSHED_NOPROV`. For X there are additional untagged entries (children). For Y there is one entry.

### A5. Classify the manifests (read-only)

```bash
for TAG in "$TAG_DEFAULT" "$TAG_NOPROV"; do
  echo "=== $TAG ==="
  aws ecr batch-get-image --region "$AWS_REGION" --repository-name "$API_REPO" \
    --image-ids imageTag="$TAG" --query 'images[0].imageManifest' --output text \
  | python3 -c '
import sys, json
m = json.load(sys.stdin)
print("mediaType:", m.get("mediaType"))
if "manifests" in m:
    print("KIND: image index with", len(m["manifests"]), "children")
    for c in m["manifests"]:
        a = c.get("annotations", {})
        role = a.get("vnd.docker.reference.type", "image (platform manifest)")
        print("  child digest:", c["digest"])
        print("    platform:", c.get("platform"), "role:", role)
else:
    print("KIND: single image manifest")
    print("  config digest:", m["config"]["digest"], "layers:", len(m["layers"]))
'
done
```

Optional, if buildx can read the registry (needs the docker login from A4):

```bash
docker buildx imagetools inspect "${REGISTRY_HOST}/${API_REPO}:${TAG_DEFAULT}"
docker buildx imagetools inspect "${REGISTRY_HOST}/${API_REPO}:${TAG_NOPROV}"
```

Expected: see section 6 (Y criteria and X observations).
Record for each tag: `mediaType`, KIND, and the digests classified as:

- **index digest** = the digest of the tag itself (equals `PUSHED_*`),
- **platform manifest digest** = child whose platform is `linux/amd64`,
- **attestation digest** = child whose role is `attestation-manifest` (platform `unknown/unknown`).

### A6. Scan behavior (bounded 5-minute wait)

ECR basic scanning runs on push because the repository has `scan_on_push = true`. Poll for at most 5 minutes per image. Never wait longer.

Define the helper (prints only status, a short reason and severity counts; never raw output, which can contain the account ID):

```bash
poll_scan() {
  local selector="$1" deadline status out rc code
  deadline=$(( $(date +%s) + 300 ))
  while true; do
    out="$(aws ecr describe-image-scan-findings --region "$AWS_REGION" \
            --repository-name "$API_REPO" --image-id "$selector" --output json 2>&1)"; rc=$?
    if [ "$rc" -ne 0 ]; then
      code="$(printf '%s' "$out" | grep -o 'An error occurred ([A-Za-z]*)' | head -1)"
      case "$code" in
        *ScanNotFoundException*) status="NO_SCAN" ;;
        *) echo "$(date -u +%FT%TZ) $selector unexpected error: ${code:-unknown}"; return 2 ;;
      esac
    else
      status="$(printf '%s' "$out" | python3 -c 'import sys,json;print(json.load(sys.stdin)["imageScanStatus"]["status"])')"
    fi
    echo "$(date -u +%FT%TZ) $selector status=$status"
    case "$status" in
      COMPLETE)
        printf '%s' "$out" | python3 -c '
import sys, json
d = json.load(sys.stdin)
print("severity counts:", d.get("imageScanFindings", {}).get("findingSeverityCounts", {}))'
        return 0 ;;
      FAILED|UNSUPPORTED_IMAGE)
        printf '%s' "$out" | python3 -c '
import sys, json
print("description:", json.load(sys.stdin)["imageScanStatus"].get("description", ""))'
        return 1 ;;
    esac
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "5-minute wait exhausted (last status=$status)"; return 3
    fi
    sleep 15
  done
}
```

Run it for the Y tag and the X tag, and for X also for each child digest from A5:

```bash
poll_scan "imageTag=${TAG_NOPROV}"
poll_scan "imageTag=${TAG_DEFAULT}"
poll_scan "imageDigest=<platform manifest digest of X>"
poll_scan "imageDigest=<attestation digest of X>"
```

Return codes: `0` COMPLETE, `1` FAILED or UNSUPPORTED_IMAGE, `2` unexpected API error, `3` still not complete after 5 minutes.
The Y selector is a criterion (section 7). The X selectors are observations: any return code for X is recorded and is never a failure.
Record, for each selector: the status sequence, final status, description if any, severity counts only.

#### A6b. Optional manual scan (one gate per image)

Run only for an image that still shows `NO_SCAN` after the 5-minute wait **and** that you choose to scan manually. ECR allows one manual scan per image digest per 24 hours, so scan each image at most once. Each image has its own gate line, command and result. Skipping a scan is always allowed and is recorded as `not used`.

**Y (`oci-verify-noprov`), gate G2.** Review the command, record `APPROVED start-image-scan oci-verify-noprov <UTC timestamp>`, then:

```bash
aws ecr start-image-scan --region "$AWS_REGION" --repository-name "$API_REPO" --image-id imageTag="${TAG_NOPROV}"
poll_scan "imageTag=${TAG_NOPROV}"
```

**X (`oci-verify-default`), gate G3.** X is observational (section 6), so scanning it is optional and only adds information. Review the command, record `APPROVED start-image-scan oci-verify-default <UTC timestamp>`, then:

```bash
aws ecr start-image-scan --region "$AWS_REGION" --repository-name "$API_REPO" --image-id imageTag="${TAG_DEFAULT}"
poll_scan "imageTag=${TAG_DEFAULT}"
```

Expected for X: the call may fail with an error such as `UnsupportedImageTypeException`. That is an observation. Record the error name only. It is neither a defect nor a Part A failure.
Record, per image: the gate line, the command outcome (status or error name only), and the final polled status (maximum 5 minutes).

### A7. Compare with expectations

Fill the "Observed" column of the results file for the rows in section 6. The Y rows are **criteria**. The X rows are **observations**: record what you saw. A different X outcome is information, not a failure.

### A8. Technical verdict, cleanup status and next step

1. Decide the **technical verdict** (PASS / FAIL / INCONCLUSIVE) from section 7 only. Cleanup does not affect it.
2. Record the **cleanup status** (PENDING / DEFERRED / COMPLETED) separately, using section 5 (CL6).
3. Apply the decision matrix (section 8) to choose the next step.

Do not edit the Jenkinsfile in this procedure. A technical PASS only allows the Administrator to approve the CI change as a separate step (task 5.5).

---

## 5. Cleanup (recorded separately from the verdict)

Cleanup completion is a separate record from the technical verdict. After A8 the Administrator chooses one of:

- **Clean up now** (CL1 to CL5, gate G4). Status `COMPLETED`.
- **Keep the two test tags for Part B** (the images are needed by B2). Status `DEFERRED`, with the reason and the intended cleanup checkpoint recorded (CL6).
- **Not yet decided.** Status `PENDING`. This is not an acceptable end state.

Cleanup is limited to **exactly**:

- the tags `oci-verify-default` and `oci-verify-noprov`, and
- the manifests those tags reference (for X: the index plus its platform child and attestation child; for Y: the single manifest),

removed by explicit `imageTag=` or `imageDigest=` identifiers only. Part B's cleanup runs once at the end of Part B and uses this same section.

### CL1. List what exists (read-only)

```bash
aws ecr describe-images --region "$AWS_REGION" --repository-name "$API_REPO" \
  --query 'imageDetails[].{digest:imageDigest,tags:imageTags}' --output json
```

Expected: only digests belonging to the two test builds (the repository was empty at A0). If any digest looks unfamiliar, stop and ask.

### CL2. Pre-delete safety check for every digest to delete (read-only)

Build the list of digests from A5: the index digest, platform manifest digest and attestation digest of X, and the manifest digest of Y. For each digest:

```bash
aws ecr describe-images --region "$AWS_REGION" --repository-name "$API_REPO" \
  --image-ids imageDigest=<digest> \
  --query 'imageDetails[0].{digest:imageDigest,tags:imageTags}' --output json
```

Rule: `tags` must be empty (untagged child) or contain only `oci-verify-default` / `oci-verify-noprov`. If any digest carries another tag, **do not delete it**; stop and ask.
Record the result for every digest.

### CL3. Delete the test artifacts (GATE G4: delete-artifacts)

Gate G4. Review the exact commands, then record `APPROVED delete-artifacts oci-verify-default,oci-verify-noprov <UTC timestamp>`.

```bash
aws ecr batch-delete-image --region "$AWS_REGION" --repository-name "$API_REPO" \
  --image-ids imageTag="${TAG_DEFAULT}" imageTag="${TAG_NOPROV}"

# Untagged children left after the tags are removed (digests confirmed safe in CL2):
aws ecr batch-delete-image --region "$AWS_REGION" --repository-name "$API_REPO" \
  --image-ids imageDigest=<platform manifest digest of X> imageDigest=<attestation digest of X>
```

Expected: `imageIds` lists the deleted entries and `failures` is empty. If deleting the tag already removed the children, the second command reports `ImageNotFound` failures. That is acceptable; record it.
**Never** run: a delete of every image, `delete-repository`, `put-lifecycle-policy`, `delete-lifecycle-policy`, or any command that names `${NAME_PREFIX}-app`.
Layers shared between images are reference counted by ECR, so deleting these test images does not affect other images.

### CL4. Confirm the repository is empty again (read-only)

```bash
aws ecr describe-images --region "$AWS_REGION" --repository-name "$API_REPO" \
  --query 'length(imageDetails)' --output text
```

Expected: `0`. The repository itself, its immutability and its lifecycle policy are untouched.

### CL5. Local cleanup

```bash
docker image rm "oci-verify-default:${COMMIT_SHA}" "oci-verify-noprov:${COMMIT_SHA}" \
  "${REGISTRY_HOST}/${API_REPO}:${TAG_DEFAULT}" "${REGISTRY_HOST}/${API_REPO}:${TAG_NOPROV}"
docker logout "$REGISTRY_HOST"
unset ACCOUNT_ID REGISTRY_HOST
```

Record: cleanup confirmation and the per-digest safety results.

### CL6. Record the cleanup status

| Status | Meaning | Required record in the results file |
|---|---|---|
| `PENDING` | Test images may still exist and no cleanup decision has been made. Not an acceptable end state. | Resolve to `DEFERRED` or `COMPLETED` before the session ends. |
| `DEFERRED` | The Administrator deliberately keeps exactly the two test tags and their child manifests, normally because Part B needs them. Valid only with **all six** items recorded (Requirement 22.21): (1) the Administrator's approval of the deferral, with name and UTC time; (2) the reason for retention; (3) the exact retained image tags **and digests**; (4) the intended cleanup checkpoint (for example "Part B cleanup, task 8.3, CL1 to CL5, by `<date>`"); (5) the **named** Administrator responsible for the cleanup; (6) confirmation that no unrelated image was pushed to the `-api` repository. | All six items, in results template section 9.2. A missing item means the status is `PENDING`. |
| `COMPLETED` | CL1 to CL5 are done within scope and CL4 returned `0`. | The G4 line, the per-digest safety results from CL2, the CL4 count and the local cleanup. |

While a status is `DEFERRED`, push nothing else to the `-api` repository, and run the cleanup at the recorded checkpoint. **Deferring the Part A cleanup does not waive the cleanup after Part B**: Part B is not complete until its own cleanup status is `COMPLETED` (tasks stopped, throwaway revisions deregistered, test images removed under gate G4). If the run stopped before A4 (nothing was pushed), the status is `COMPLETED` with the reason "nothing pushed" and the A0.2 count of `0`.
Part B records its own cleanup status (section 9, B6).

---

## 6. Expectations

Image Y is the subject of the criteria. Image X is observed: its results are recorded for the root-cause picture and never score as pass or fail.

### 6.1 Image Y (`--provenance=false`): criteria

| Item | Expected |
|---|---|
| ECR manifest kind | single image manifest, no `manifests` list |
| Children | none, no attestation manifest |
| Tag digest vs pushed digest | equal (the digest printed by `docker push`) |
| Scan status (tag) | `COMPLETE` within the 5-minute wait (after the optional single approved scan of Y) |

### 6.2 Image X (default build): observations only

| Item | Typical result (from the Task 0 assessment of existing tags) |
|---|---|
| ECR manifest kind | OCI image index (`application/vnd.oci.image.index.v1+json`) with 2 children |
| Children | `linux/amd64` platform manifest and an `attestation-manifest` child (platform `unknown/unknown`) |
| Tag digest vs pushed digest | the tag digest equals the **index** digest printed by `docker push` |
| Index digest vs platform manifest digest | different |
| Attestation child | present |
| Scan status (tag) | no scan (`NO_SCAN` / `ScanNotFoundException`) or not `COMPLETE` |
| `start-image-scan` (optional, gate G3) | may fail, for example `UnsupportedImageTypeException`; record the error name |

Record whatever X actually does. If X unexpectedly scans to `COMPLETE`, write it in the Notes: the index format is then not the only cause of the earlier missing scans. That is information for the Administrator and does not change any verdict.

## 7. Part A technical verdict (Requirement 22.10)

The verdict depends only on the Y criteria and on whether the observations could be recorded. Cleanup is not a criterion.

**PASS** only when all of these hold:

1. **Y1:** Y is a single image manifest, with no `manifests` list and no attestation child.
2. **Y2:** for Y, the digest ECR holds for the tag equals the digest printed by `docker push`.
3. **Y3:** Y's scan status is `COMPLETE` within the 5-minute wait (optionally after the single approved scan of Y, gate G2).
4. **O1:** X's observations are recorded (kind, index, platform and attestation digests, scan outcome), or the reason they could not be is recorded.

**FAIL** when the steps ran and Y1, Y2 or Y3 is not met. The X outcome never causes FAIL.

**INCONCLUSIVE** when a step or precondition could not complete, so a criterion could not be judged. Examples: an identity `STOP` at A0.1, a non-empty target or an existing test tag at A0.2, a build or push failure, an unexpected API error (`poll_scan` return code 2) that persists after one retry, or X observations missing without a recorded reason.

Do not proceed to Task 1 on FAIL or INCONCLUSIVE.

### 7.1 Technical verdict versus cleanup status

| Record | Values | Decided by |
|---|---|---|
| Technical verdict | PASS / FAIL / INCONCLUSIVE | section 7 only |
| Cleanup status | PENDING / DEFERRED / COMPLETED | section 5 (CL6) only |

Gate to start Task 1 (Requirement 22.22): technical verdict **PASS** and cleanup status **COMPLETED**, or **DEFERRED** with all six items of CL6 recorded. `PENDING` blocks, and so do a FAIL or INCONCLUSIVE verdict. A verdict of PASS with cleanup DEFERRED is valid. A COMPLETED cleanup never turns a FAIL or INCONCLUSIVE into a PASS.

## 8. Decision matrix

| Observed result | Verdict | Meaning | Next step |
|---|---|---|---|
| Y single manifest, scan `COMPLETE`, digest equals pushed digest, X recorded | PASS | `--provenance=false` fixes both the format and the scan | Resolve the cleanup status (COMPLETED or DEFERRED). The Administrator may approve the CI change (task 5.5) as a separate step. Part B later verifies the ECS-reported digest. |
| Y single manifest, scan `FAILED`, `UNSUPPORTED_IMAGE`, or still `NO_SCAN` after the wait (and the optional approved scan) | FAIL | The format is fine, basic scan does not work for this image or repository | Stop and ask. Options for the user: accept "incomplete scan" plus acknowledgement on every release, or an approved alternative (not enhanced scanning without approval). |
| Y is still an image index | FAIL | The flag is not honored by this builder | Stop. Check `docker build --help`, the builder in use, and whether `BUILDX_NO_DEFAULT_ATTESTATIONS` or a different build command is needed. Ask before changing the design. |
| `--provenance` not listed in A1 | FAIL | The CI builder cannot take the flag | Stop and ask. |
| Y digest in ECR differs from the pushed digest | FAIL | Unexpected registry behavior | Stop and ask. |
| X scans `COMPLETE`, or X shows any other unexpected result | no effect | Observation only | Record in the Notes and mention it when reporting. It does not block and does not change the verdict. |
| Identity `STOP` at A0.1 | INCONCLUSIVE | Wrong principal or profile | Switch credentials and restart at A0.1. Nothing was run. |
| A test tag already existed, or the repository was not empty at A0.2 | INCONCLUSIVE | Unexpected state | Stop and ask. Do not delete anything to continue. |
| Build, push or API error that persists after one retry | INCONCLUSIVE | Environment or tooling problem | Record the error name only, stop and ask. |

---

## 9. Part B: ECS-reported running digest

**Do not run Part B until task 8.3.** It needs the first Administrator-controlled infrastructure deployment to be complete and the ECS service running. It uses the images from Part A. If the Part A cleanup status is `DEFERRED` they are already in the `-api` repository. If it is `COMPLETED`, repeat A4 under a new G1 line first (the immutable tags were deleted, so confirm with A0.2 that they are gone and the repository is empty). Part B never touches the Next.js service, task definition or repository, and never changes the FastAPI service.

### B0. Verify identity, gather runtime values (read-only)

Repeat **A0.1** (identity check) and record the result in the Part B column of results template section 0.1. Any `STOP:` line stops Part B.

Define the masking helper used for every value copied from AWS output into the results file. It replaces 12-digit account IDs and leaves hex digests intact, because a 12-digit run inside a digest is bordered by hex characters:

```bash
redact_account() { sed -E 's/(^|[^0-9a-fA-F])[0-9]{12}([^0-9a-fA-F]|$)/\1<account>\2/g'; }
```

Then gather the runtime values:

```bash
export CLUSTER="${NAME_PREFIX}-cluster"
export EXEC_ROLE_ARN="$(aws iam get-role --role-name "${NAME_PREFIX}-ecs-execution" --query Role.Arn --output text)"
export TASK_ROLE_ARN="$(aws iam get-role --role-name "${NAME_PREFIX}-ecs-task" --query Role.Arn --output text)"
aws ecs describe-services --region "$AWS_REGION" --cluster "$CLUSTER" --services "${NAME_PREFIX}-svc" \
  --query 'services[0].networkConfiguration.awsvpcConfiguration.{subnets:subnets,securityGroups:securityGroups,publicIp:assignPublicIp}' --output json
```

Expected: the private subnet IDs, the ECS security group ID and `publicIp: DISABLED`. Put the two subnet IDs and the security group ID in the shell variables `SUBNET_1`, `SUBNET_2`, `SECURITY_GROUP` (not in the results file).
Failure meaning: if the service does not exist or is not running, Part B cannot start (INCONCLUSIVE).

### B1. Throwaway task definition template

Create `/tmp/oci-verify-taskdef.json` (outside the repository) from this template. Replace `<IMAGE_REF>` with `${REGISTRY_HOST}/${API_REPO}@<digest>` and the role ARNs from B0:

```json
{
  "family": "eruditiontx-app-ecs-dev-oci-verify",
  "requiresCompatibilities": ["FARGATE"],
  "networkMode": "awsvpc",
  "cpu": "256",
  "memory": "512",
  "executionRoleArn": "<EXEC_ROLE_ARN>",
  "taskRoleArn": "<TASK_ROLE_ARN>",
  "containerDefinitions": [
    {
      "name": "oci-verify",
      "image": "<IMAGE_REF>",
      "essential": true,
      "command": ["node", "-e", "setTimeout(() => {}, 120000)"]
    }
  ]
}
```

There is no `logConfiguration` on purpose: the execution role's permissions boundary may not allow writing to a new log group, and no log output is needed. The family is the only task definition family this procedure creates.

### B2. Register one revision per image reference (GATE G5: register-task-definition)

You need one revision for each reference under test:

| Revision | Image reference |
|---|---|
| R-noprov | Y pinned by its digest (`PUSHED_NOPROV`) |
| R-index | X pinned by its **index** digest (`PUSHED_DEFAULT`) |
| R-platform (optional) | X pinned by its **platform manifest** digest |

For each, gate G5: review the command, record `APPROVED register-task-definition <R-label> <UTC timestamp>` (the revision number is not known until after registration), then:

```bash
aws ecs register-task-definition --region "$AWS_REGION" \
  --cli-input-json file:///tmp/oci-verify-taskdef.json \
  --query 'taskDefinition.taskDefinitionArn' --output text
```

Expected: a task definition ARN ending in `:<revision>`. Record the revision numbers only, with the revision label (`R-noprov`, `R-index`, `R-platform`). Later gate lines use `<R-label> <revision>`.

### B3. Run one task per revision (GATE G6: run-task)

For each revision, gate G6: review the command, record `APPROVED run-task <R-label> <revision> <UTC timestamp>`, then run it. The command records launch failures instead of hiding them:

```bash
RUN_JSON="$(aws ecs run-task --region "$AWS_REGION" --cluster "$CLUSTER" --launch-type FARGATE \
  --task-definition "${NAME_PREFIX}-oci-verify:<revision>" --count 1 --started-by oci-verify \
  --network-configuration "awsvpcConfiguration={subnets=[${SUBNET_1},${SUBNET_2}],securityGroups=[${SECURITY_GROUP}],assignPublicIp=DISABLED}" \
  --output json 2>/tmp/oci-verify-runtask.err)" \
  || { echo "run-task call failed: $(grep -o 'An error occurred ([A-Za-z]*)' /tmp/oci-verify-runtask.err | head -1)"; RUN_JSON='{}'; }
rm -f /tmp/oci-verify-runtask.err

printf '%s' "$RUN_JSON" | python3 -c '
import sys, json, re
d = json.load(sys.stdin)
mask = lambda s: re.sub(r"(?<![0-9a-fA-F])[0-9]{12}(?![0-9a-fA-F])", "<account>", s or "")
print("tasks started:", len(d.get("tasks", [])))
for f in d.get("failures", []):
    print("launch failure reason:", mask(f.get("reason")), "| detail:", mask(f.get("detail")))
'
TASK_ARN="$(printf '%s' "$RUN_JSON" | python3 -c 'import sys,json; t=json.load(sys.stdin).get("tasks", []); print(t[0]["taskArn"] if t else "")')"

if [ -z "$TASK_ARN" ]; then
  echo "LAUNCH FAILED for this revision: record the launch failure reason or the call error name above"
else
  if aws ecs wait tasks-running --region "$AWS_REGION" --cluster "$CLUSTER" --tasks "$TASK_ARN"; then
    echo "task reached RUNNING"
  else
    echo "task did NOT reach RUNNING (read the stopped reason in B4)"
  fi
fi
```

Expected: `tasks started: 1` and `task reached RUNNING`. No load balancer, no public IP, one 0.25 vCPU task for about two minutes.
Record (results template section 10.1): tasks started (0 or 1), the launch failure reason (masked) or the call error name, and whether it reached RUNNING.
Failure handling: a launch failure or a task that never reaches RUNNING is a **recorded result**, not something to retry silently. Record it, continue to B4 for any task that started, and stop and ask before any retry. A retry needs a new G6 line.

### B4. Read the digest, stopped reason and container reason (read-only)

Run this for each started task, as soon as B3 finishes (the test container exits by itself after about 120 seconds; the details stay available on the stopped task):

```bash
aws ecs describe-tasks --region "$AWS_REGION" --cluster "$CLUSTER" --tasks "$TASK_ARN" --output json \
| python3 -c '
import sys, json, re
mask = lambda s: re.sub(r"(?<![0-9a-fA-F])[0-9]{12}(?![0-9a-fA-F])", "<account>", s or "")
d = json.load(sys.stdin)
if not d.get("tasks"):
    print("task not found; failures:", [mask(f.get("reason")) for f in d.get("failures", [])])
    sys.exit(0)
t = d["tasks"][0]
c = t["containers"][0]
print("lastStatus:", t.get("lastStatus"), "| desiredStatus:", t.get("desiredStatus"))
print("stopCode:", t.get("stopCode"), "| stoppedReason:", mask(t.get("stoppedReason")))
print("container reason:", mask(c.get("reason")), "| exitCode:", c.get("exitCode"))
print("image:", mask(c.get("image")))
print("imageDigest:", c.get("imageDigest"))
'
```

Record, per revision: `lastStatus`, `stopCode`, the masked `stoppedReason` and container `reason`, `exitCode`, the masked `image` and `imageDigest`. Compare `imageDigest` with the pushed digest, the index digest, the platform manifest digest and the attestation digest from A5.
A pull failure shows as a masked `CannotPullContainerError ...` in the stopped reason or container reason, with no `imageDigest`. Record it as is.

### B5. Stop tasks and deregister the throwaway revisions

Use only tasks started with `--started-by oci-verify` and only the `${NAME_PREFIX}-oci-verify` family. Never touch any other task or family (the Next.js and FastAPI families are never touched).

#### B5a. Stop any task that is still running (GATE G7: stop-task)

First check each task (read-only):

```bash
aws ecs describe-tasks --region "$AWS_REGION" --cluster "$CLUSTER" --tasks "$TASK_ARN" \
  --query 'tasks[0].lastStatus' --output text
```

- `STOPPED`: the test container ended by itself. Record `not needed: task stopped itself` for this task in gate G7.
- `RUNNING` or `PENDING`: gate G7. Review the command, record `APPROVED stop-task <R-label> <revision> <UTC timestamp>`, then:

```bash
aws ecs stop-task --region "$AWS_REGION" --cluster "$CLUSTER" --task "$TASK_ARN" --reason "oci-verify finished"
```

#### B5b. Deregister the throwaway revisions (GATE G8: deregister-task-definition)

After every task is stopped, for each revision: gate G8. Review the command, record `APPROVED deregister-task-definition <R-label> <revision> <UTC timestamp>`, then:

```bash
aws ecs deregister-task-definition --region "$AWS_REGION" \
  --task-definition "${NAME_PREFIX}-oci-verify:<revision>" \
  --query 'taskDefinition.status' --output text
```

Expected: `INACTIVE`. Repeat for every revision you registered. Deregistered revisions stay visible as `INACTIVE`, which is normal.

#### B5c. Confirm no test task remains (read-only)

```bash
aws ecs list-tasks --region "$AWS_REGION" --cluster "$CLUSTER" --started-by oci-verify --query 'taskArns' --output text
```

Expected: empty output (it lists running tasks only).

### B6. Part B technical verdict and cleanup status (two separate records)

**Technical verdict** (cleanup is not a criterion):

- **PASS** when all hold:
  1. **P1:** the Y task (`R-noprov`) was launched.
  2. **P2:** ECS reported a `containers[].imageDigest` for it.
  3. **P3:** that digest equals the digest Y was pushed with (`PUSHED_NOPROV`).
  4. **O2:** the X results (`R-index`, optionally `R-platform`) are recorded, whatever they are, including launch failures and pull errors.
- **FAIL** when Y launched and the reported digest differs from the pushed digest, or when the Y launch failed for a reason caused by the image itself (for example a masked stopped reason saying the manifest or platform is unsupported).
- **INCONCLUSIVE** when Y could not be judged for an environmental reason (network, permissions, capacity, a `STOP` at B0, or a failed `run-task` call) or when the cause is unclear. Stop and ask before any retry.
- X is observational: its digests, launch failures and stopped reasons are recorded and never change the verdict.

If the verdict is FAIL because the reported digest differs, **stop**: the Verify stage design is revised before it is implemented (Requirement 22.13). The CI flag stays unless the user decides otherwise.

**Part B cleanup status** (separate record, same values as CL6):

| Part B item | Needed for `COMPLETED` |
|---|---|
| Tasks | every started task is stopped (G7 recorded or "task stopped itself") and B5c returns empty |
| Throwaway revisions | every registered revision deregistered under G8 and shown `INACTIVE` |
| Test images | removed by section 5 (CL1 to CL5, gate G4) or explicitly deferred |

Record `PENDING`, `DEFERRED` (with the same six items as CL6: approval with name and UTC time, reason, exact retained tags and digests or other items still present, intended checkpoint, named responsible Administrator, confirmation that no unrelated image was pushed) or `COMPLETED` in results template section 10.5. Part B is not complete until its cleanup status is `COMPLETED`. Running tasks or active throwaway revisions left behind make the status `PENDING` until resolved.

---

## 10. Results and troubleshooting

Record everything in the copy of `release/docs/oci-verification-results-template.md`. The runbook and the template use the same gate IDs (G1 to G8), the same approval line format and the same verdict and cleanup definitions. Report only digests, statuses, counts and error names. No account IDs, ARNs or credentials (mask with `redact_account` or the in-script `mask`).

| Symptom | Likely cause | Action |
|---|---|---|
| `STOP:` line at A0.1 | Jenkins principal or profile selected, or an unexpected principal type | Switch to the Administrator credentials and restart at A0.1. Verdict INCONCLUSIVE. |
| `docker build` rejects `--provenance=false` | Legacy builder or an old engine | Stop at A1/A2, verdict FAIL, ask. |
| `docker push` says the tag already exists | Immutable tag from an earlier run | Stop and ask. Do not retry or force. Verdict INCONCLUSIVE. |
| `poll_scan` returns `3` (still `NO_SCAN` after 5 minutes) | Scan was not started or the format is unsupported | For Y, use the single approved scan (G2), then the decision matrix. For X, record it as an observation. |
| `start-image-scan` fails with an unsupported-image error | The image format is not scannable | Record the error name. Expected for X, an observation. For Y, it is a FAIL row of the decision matrix. |
| `poll_scan` returns `2` | Permission, throttling or an unexpected API error | Re-run once after checking credentials. Record the error name only. A persistent error is INCONCLUSIVE. |
| `run-task` reports `failures` or the call fails | Capacity, subnet, security group, task definition or permissions problem | Record the masked reason or error name (section 10.1). Do not retry without asking. |
| Task never reaches RUNNING | Pull failure, network path, or the image is not usable | Read the stopped reason and container reason in B4, record them masked, stop any running task under G7, ask. |
| Task stopped by itself with exit code 0 | The 120-second test command finished | Expected. Read B4 promptly and record `not needed: task stopped itself` for G7. |
| Cleanup safety check shows a non-test tag | A digest is shared with another tag | Do not delete that digest. Stop and ask. |
| Cleanup status is `PENDING` at the end of the session | No cleanup decision recorded | Choose `COMPLETED` (run CL1 to CL5) or `DEFERRED` (record reason and checkpoint). |
