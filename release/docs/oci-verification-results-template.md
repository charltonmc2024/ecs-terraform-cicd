# OCI Verification Results (copy this file, do not edit the template)

Copy to a working file outside the repository, for example `/tmp/oci-verification-results.md`, and fill it in while following `release/docs/oci-verification.md`. Section numbers below match the runbook (A0 to A8, CL1 to CL6, B0 to B6).

Rules:

- Record digests, statuses, severity counts and error names only. No account IDs, ARNs, credentials, tokens or secret references. Mask any account ID with `<account>` (the runbook's `redact_account` helper does this).
- Technical verdict and cleanup status are **separate** records. Cleanup never changes a verdict.
- Image X (`oci-verify-default`) outcomes are **observations**. They are recorded, never scored as pass or fail.

## 0. Run information

| Field | Value |
|---|---|
| Administrator (name or initials) | |
| Date (UTC) | |
| Runbook version / git commit of the runbook | |
| Commit used for both builds (`<commit sha>`) | |
| Part executed (A / B / both) | |
| Target repository (`<name_prefix>-api`) | |
| Next.js repository untouched (confirm: yes / no) | |

### 0.1 Administrator identity (A0.1, and again at B0 for Part B)

Record the type and yes/no answers only. Do not record the account ID, ARN, principal name or credentials.

| Check | Part A | Part B |
|---|---|---|
| Principal type (IAM user / assumed role) | | |
| Script printed `OK: not a Jenkins-named principal` (yes / no) | | |
| Script printed `OK: no Jenkins AWS profile selected` (yes / no) | | |
| No `STOP:` line printed (yes / no) | | |
| Operator confirms this is their own Administrator identity (yes / no) | | |
| Region printed | | |

If any answer is "no", stop: verdict INCONCLUSIVE, nothing was run.

## 1. Approval gates

Write each line **before** the gated action, after reviewing the exact command. Line format:

`APPROVED <action> <target> <UTC timestamp>`

No line, no action. Write `not used` for an optional gate that was skipped. Each line approves exactly one action.

| Gate | Runbook step | Action | Target | Approval line (fill in) |
|---|---|---|---|---|
| G1 | A4 | `push` | `oci-verify-default,oci-verify-noprov` | |
| G2 | A6b | `start-image-scan` | `oci-verify-noprov` (Y) | |
| G3 | A6b | `start-image-scan` | `oci-verify-default` (X) | |
| G4 | CL3 | `delete-artifacts` | `oci-verify-default,oci-verify-noprov` and the child digests (or `deferred`, see section 9) | |
| G5 | B2 | `register-task-definition` | `R-noprov` | |
| G5 | B2 | `register-task-definition` | `R-index` | |
| G5 | B2 | `register-task-definition` | `R-platform` (optional) | |
| G6 | B3 | `run-task` | `R-noprov <revision>` | |
| G6 | B3 | `run-task` | `R-index <revision>` | |
| G6 | B3 | `run-task` | `R-platform <revision>` (optional) | |
| G7 | B5a | `stop-task` | `R-noprov <revision>` (or `not needed: task stopped itself`) | |
| G7 | B5a | `stop-task` | `R-index <revision>` (or `not needed: task stopped itself`) | |
| G7 | B5a | `stop-task` | `R-platform <revision>` (optional) | |
| G8 | B5b | `deregister-task-definition` | `R-noprov <revision>` | |
| G8 | B5b | `deregister-task-definition` | `R-index <revision>` | |
| G8 | B5b | `deregister-task-definition` | `R-platform <revision>` (optional) | |

## 2. A0.2 Starting state

| Field | Value |
|---|---|
| Repository mutability | |
| scanOnPush | |
| Image count before push (must be 0) | |
| Test tags already present (must be none) | |

## 3. A1 Tool versions

| Field | Value |
|---|---|
| Docker client / server | |
| buildx | |
| Storage driver | |
| Snapshotter / driver-type | |
| `--provenance` listed in `docker build --help` (yes / no) | |
| AWS CLI | |
| Same engine and buildx as the CI host (yes / no / unknown) | |

## 4. A2 / A3 Local images

| Field | X (default) | Y (`--provenance=false`) |
|---|---|---|
| Build succeeded | | |
| Local descriptor mediaType | | |

## 5. A4 Push results (gate G1 recorded in section 1)

| Field | X (`oci-verify-default`) | Y (`oci-verify-noprov`) |
|---|---|---|
| Digest printed by `docker push` (`PUSHED_*`) | | |
| Digest ECR holds for the tag | | |
| ECR digest equals pushed digest (yes / no) | | |

## 6. A5 Manifest classification

| Field | X (observation) | Y (criterion) |
|---|---|---|
| mediaType | | |
| Kind (image index / single image manifest) | | |
| Index digest | | not applicable |
| Platform manifest digest (`linux/amd64`) | | |
| Attestation manifest digest | | none expected |
| Number of children | | 0 |
| `imageManifestMediaType` from `describe-images` | | |
| `artifactMediaType` from `describe-images` | | |
| `docker buildx imagetools inspect` agrees (yes / no / not run) | | |

## 7. A6 Scan behavior (maximum 5 minutes per selector)

| Selector | Role | Status sequence observed | Final status | Description (if FAILED / UNSUPPORTED_IMAGE) | Severity counts | Return code |
|---|---|---|---|---|---|---|
| Y tag `oci-verify-noprov` | criterion | | | | | |
| X tag `oci-verify-default` | observation | | | | | |
| X platform manifest digest | observation | | | | | |
| X attestation digest | observation | | | | | |

### 7.1 Optional manual scans (A6b), one record per image

| Image | Gate | Command outcome (status or error name only) | Final polled status (max 5 minutes) | Role |
|---|---|---|---|---|
| Y `oci-verify-noprov` | G2 (section 1) | | | criterion |
| X `oci-verify-default` | G3 (section 1) | | | observation |

## 8. A7 Expected versus observed

Y rows are criteria. X rows are observations: record what happened. Any X outcome is acceptable.

| Item | Role | Expected / typical | Observed | Y: criterion met (yes / no) |
|---|---|---|---|---|
| Y is a single image manifest | criterion Y1 | yes | | |
| Y has no attestation child | criterion Y1 | yes | | |
| Y ECR digest equals pushed digest | criterion Y2 | yes | | |
| Y scan COMPLETE within 5 minutes | criterion Y3 | yes | | |
| X kind (index with amd64 + attestation children) | observation | typical | | not scored |
| X tag digest equals the index digest | observation | typical | | not scored |
| X index digest differs from platform manifest digest | observation | typical | | not scored |
| X scan outcome (absent / not COMPLETE / COMPLETE / FAILED / UNSUPPORTED_IMAGE) | observation | typical: absent or not COMPLETE | | not scored |

If X scanned `COMPLETE`, write it in section 12 (the index format may not be the only cause of the earlier missing scans). It does not change the verdict.

## 9. A8 Part A technical verdict and cleanup status (two separate records)

### 9.1 Technical verdict (section 7 of the runbook; cleanup is not a criterion)

| Criterion | Result (yes / no / not run) |
|---|---|
| Y1: Y is a single image manifest with no attestation child | |
| Y2: Y ECR digest equals the digest printed by `docker push` | |
| Y3: Y scan COMPLETE within the 5-minute wait (after the optional approved scan of Y) | |
| O1: X observations recorded (or the reason they could not be) | |

**Part A technical verdict: PASS / FAIL / INCONCLUSIVE**

Reason if FAIL or INCONCLUSIVE (error names only):

Decision matrix row applied (runbook section 8):

Next step chosen (for example "approve CI change, task 5.5" or "stop and ask"):

### 9.2 Part A cleanup status (CL6)

**Part A cleanup status: PENDING / DEFERRED / COMPLETED**

| Field | Value |
|---|---|
| Status set by / at (UTC) | |
| Reason (for COMPLETED write "cleanup done" or "nothing pushed") | |

For `DEFERRED`, all six items are required (Requirement 22.21). A missing item means the status is `PENDING`:

| DEFERRED item | Value |
|---|---|
| 1. Administrator approval of the deferral (name, UTC time) | |
| 2. Reason for retention | |
| 3. Exact retained image tags and digests | |
| 4. Intended cleanup checkpoint (for example "Part B cleanup, task 8.3, CL1 to CL5, by `<date>`") | |
| 5. Named Administrator responsible for the cleanup | |
| 6. No unrelated image pushed to `<name_prefix>-api` while DEFERRED (confirm: yes / no) | |

For `COMPLETED`, tags and digests still present: "none".

PENDING is not an acceptable end state. Resolve it to DEFERRED or COMPLETED before ending the session.

Deferring the Part A cleanup does not waive the cleanup after Part B. Task 1 gate (Requirement 22.22): technical verdict PASS and cleanup status COMPLETED, or DEFERRED with all six items above. PENDING blocks.

## 10. Part B results (task 8.3 only; leave blank in Part A)

### 10.1 Launch and stop records, one row per revision

Record error classes and reasons with account IDs masked as `<account>`. Do not record task ARNs.

| Revision label | Revision number | Image reference pinned (digest only) | Tasks started (0 or 1) | Launch failure reason (`failures[].reason` / `detail`, masked) | `run-task` call error name (if the call failed) | Reached RUNNING (yes / no) | lastStatus | stopCode | stoppedReason (masked) | Container reason (masked) | exitCode |
|---|---|---|---|---|---|---|---|---|---|---|---|
| R-noprov (Y) | | | | | | | | | | | |
| R-index (X) | | | | | | | | | | | |
| R-platform (X, optional) | | | | | | | | | | | |

A container that sleeps 120 seconds and exits by itself normally shows `stopCode` `EssentialContainerExited` and `exitCode` 0. That is expected, not a failure.

### 10.2 ECS-reported digests (B4)

| Revision | `containers[].image` reported (masked) | `containers[].imageDigest` reported | Equals pushed digest | Equals index digest | Equals platform digest | Equals attestation digest | Role |
|---|---|---|---|---|---|---|---|
| R-noprov (Y) | | | | | | | criterion |
| R-index (X) | | | | | | | observation |
| R-platform (X, optional) | | | | | | | observation |

### 10.3 Part B technical verdict (runbook B6; cleanup is not a criterion)

| Criterion | Result (yes / no / not run) |
|---|---|
| P1: Y task launched (a task was started) | |
| P2: Y `containers[].imageDigest` reported by ECS | |
| P3: Y reported digest equals the digest the image was pushed with | |
| O2: X results recorded (any outcome, including launch failures) | |

Cause class of any Y launch failure (environmental: network, permissions, capacity / image-caused: manifest or platform unsupported / unknown):

**Part B technical verdict: PASS / FAIL / INCONCLUSIVE**

### 10.4 Part B cleanup results

| Check | Result |
|---|---|
| Identity re-verified at B0 (section 0.1) | |
| Tasks stopped (G7 recorded, or "task stopped itself") for every started task | |
| `aws ecs list-tasks --started-by oci-verify` returns an empty list | |
| Throwaway revisions deregistered (G8 recorded): revision numbers | |
| Revision status after deregistration (INACTIVE: yes / no) | |
| Next.js and FastAPI services and task definition families untouched (confirm: yes / no) | |
| Test images: cleanup done in section 11, or deferred (see 10.5) | |

### 10.5 Part B cleanup status

**Part B cleanup status: PENDING / DEFERRED / COMPLETED**

| Field | Value |
|---|---|
| Status set by / at (UTC) | |

For `DEFERRED`, all six items are required (same as section 9.2). Part B is not complete until this status is `COMPLETED`:

| DEFERRED item | Value |
|---|---|
| 1. Administrator approval of the deferral (name, UTC time) | |
| 2. Reason for retention | |
| 3. Exact items still present (tasks, revision numbers, image tags and digests) | |
| 4. Intended cleanup checkpoint | |
| 5. Named Administrator responsible for the cleanup | |
| 6. No unrelated image pushed to `<name_prefix>-api` while DEFERRED (confirm: yes / no) | |

## 11. Cleanup of test images (exact scope only; gate G4)

| Digest | Role (X index / X platform / X attestation / Y manifest) | Tags before delete | Safety check passed (only test tags or none) |
|---|---|---|---|
| | | | |
| | | | |
| | | | |
| | | | |

| Field | Value |
|---|---|
| Delete command used (tags only / tags then digests) | |
| `failures` in the delete response (names only) | |
| Image count after cleanup (must be 0) | |
| Local images removed and `docker logout` done | |
| Forbidden actions not used (delete-repository, lifecycle change, bulk delete, any `-app` command): confirm | |

Cleanup completion is recorded in section 9.2 (Part A) and section 10.5 (Part B), never in the verdict.

## 12. Notes and anomalies

(Free text without secrets. Include the X scan observation if X scanned `COMPLETE`.)
