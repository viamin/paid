---
parent: partial-closeout-recovery
prefix: HOSTED-CI-EVIDENCE
---

# Hosted CI evidence for acceptance audits

## Purpose and boundaries

A completed hosted check is useful acceptance evidence only when its provider
identity, reviewed execution contract, requested revision and actual coverage
are verified. Hosted evidence describes GitHub Actions execution. It does not
establish control-plane worker adoption, deployment, or semantic acceptance.
The existing acceptance auditor decides what the evidence means for each
retained requirement; collection never writes an accepted assessment or closes
an issue.

## Reviewed scope

Extend the existing staged-closeout mapping with a `hosted_ci` execution path
for `merged_revision` targets. Preserve enrollment, account/project ownership,
reviewer authorization, current criterion/intent digest, phase policy, pause
state, freshness and finite retry policy. Reuse the immutable mapping target fields: `target_key` is the canonical
workflow path, `target_version` is a versioned typed identity for the provider
workflow and reviewed definition blob, and `target_digest` binds repository
identity, those values and the proof implementation/profile digest. The
versioned profile declares permitted zero-example files; changing it invalidates
the reviewed target. No new schema or second parameter store is required.
The existing mapping revision owns replacements; neither PR prose nor an
artifact chooses its own authorization or criterion.

The source PR's authoritative merged revision remains the delivery anchor.
Its provider head is the expected hosted revision. Bind both identities rather
than pretending that a premerge CI head is the squash commit. The exact
project repository is mandatory; no caller-supplied repository or arbitrary
artifact URL broadens access.

## Admission and execution

Reuse `CloseoutVerifications::Admit`, its normal merged-observation sweep,
synthetic AgentRun identity, finite generations and atomic job enqueue. A
hosted admission pins the provider run IDs, attempts and expected revision in
its metadata. It does not create a coding run or Docker container. Reuse the
existing closeout verification job, TechnicalPrerequisites::ExecutionAdmission
and normal host/resource reservations, along with bounded GoodJob concurrency.
The read-and-proof workload has a fixed bounded resource profile; it does not
receive a zero-cost admission merely because no Docker process is launched.
Do not add a discovery scheduler or use a deployment-signal identity.

Check the immutable admission identity and existing retry policy before hosted
target resolution. Queued, running, current, cancelled, exhausted and backoff
identities cannot spend a generation and need no provider lookup. Preserve the
normal dispatcher wake-up for an existing queued identity. Whenever a reviewed
generation is available, all current mapping and provider-target checks still
precede admission; this shortcut cannot authorize collection or acceptance.
Queued wake-up still requires current local scope and phase authority; skipping
provider resolution does not skip withdrawal, pause or intent checks.

Because collection runs in the control-plane GoodJob process, admission selects
its configured LocalDocker capacity host through the existing explicit-host
metadata, with remote fallback disabled and ordinary requested resources intact.
No configured control-plane capacity host means no admitted generation. A
mismatched dispatch is deferred through ExecutionAdmission, releasing that
reservation before any collection; remote capacity cannot authorize local work.

Claim checks the current mapping, source intent, authoritative merged/head
pair, project/account authority, pause state and budget under the existing run
claim lock. Resolve the provider target before acquiring that lock and pass a
bounded, internal immutable observation into the claim checks; persisted
caller-supplied metadata is not a substitute for that observation. Network
requests, archive reads and semantic audits never run while the row lock is
held. Expired observations cannot authorize a claim. Completion resolves and
revalidates provider authority outside locks before atomically checking the
unchanged local mapping and recording its observation. Completion checks
those identities again. Changed or revoked inputs retain stale evidence,
without passing the criterion. A terminal identity is not re-executed.
Only the same reviewed mapping/criterion/target may supersede its own prior
observations; another target cannot silently replace a passing record.
Provider-target changes consume the existing finite mapping generation budget;
they never reset prior attempts or create unlimited reruns.

## Provider evidence

Use the tenant-scoped GithubClient and read-only Actions/Contents endpoints.
Resolve the exact candidate commit's tree-object SHA and use that identity for
the recursive tree request. A commit alias in a tree response cannot establish
the required tree identity; retain the strict response-SHA comparison.
Discover only the reviewed workflow at the expected head. Pin run ID and
attempt; query that attempt's jobs and reject truncated pagination. Preserve
provider job IDs, names, status and step outcomes. Artifact association follows
the reviewed workflow's artifact naming and shard contract; it is not claimed
to be a separate cryptographic producer attestation.

Require provider artifact identity and SHA256, bound compressed bytes, entry
count, requested uncompressed bytes and a shared monotonic deadline. Artifact
redirects are admitted only from GitHub's own download hosts: the storage
backend that serves job logs and GitHub's object download host. Every other
target stays fail-closed, and a rejected target is reported as a transport
boundary reason rather than a provider outage. Reject path traversal,
duplicate entries, unsupported redirects, wrong repository/head/attempt and
missing evidence. Read bounded JSON entries without extracting or executing
repository code, logs or archive content. Never retain credentials, signed
URLs or raw logs.

Initial complete-test support is the versioned Paid RSpec receipt protocol.
Reuse its data-only receipt/report verification rather than maintaining a
second interpretation of that protocol. Verify the complete provider-backed
candidate tree inventory, candidate parents, full plan, all required shards,
matching run/attempt/candidate contexts, report hashes, actual example totals,
unique IDs and file coverage. Explicitly approved zero-example files and
pending examples remain visible; they are not reported as executed passes.
A green aggregate, report count, setup-only job, skipped step or artifact link
alone cannot prove full execution. Unsupported protocols remain unavailable.

## Outcomes, freshness and projection

Keep collection outcome, provider outcome and coverage outcome separate.
Preserve failed, cancelled, unavailable, missing, partial, stale and wrong-
identity observations. Original failures remain in append-only run history.
A current complete hosted pass satisfies its reviewed structural verification
gate without requiring a fabricated native exit code or container-cleanup result.
The collector provisions no execution environment. Semantic acceptance still
requires the ordinary audit to assess every retained requirement.

Project bounded current records, criterion identities and staleness reasons
through the normal closeout evidence packet. Omission/truncation is explicit
in input coverage. Hosted records never flow through TrustedMeasurements'
deployment identity or become fabricated native-command successes.

Projection is local-only, including when an automatic audit holds an issue
lock. It rechecks the reviewed mapping, source merge/intent bindings, loaded
proof implementation and the provider observation's reviewed lifetime. Its
currentness label means a verified snapshot within that lifetime, not an
instantaneous live CI status. It exposes the actual observation time and expiry;
wrapper completion cannot renew provider freshness. New provider reads belong
to the bounded collector, never an Inbox render or a locked audit packet.

Evidence revisions bind semantic observations and provider identities, not
wrapper timestamps or duplicate identical deliveries. A changed current
observation may request one normally eligible report-only audit. The existing
audit dedup, policy and budget remain authoritative. An unchanged collection
cannot manufacture fresh audit inputs or reopen an unlimited retry loop.

## Operator and agent interfaces

Expose the same reviewed mapping contract and results through the existing
project staged-closeout HTML and scoped API surfaces. Operators select the
workflow and proof profile; server-derived workflow/repository identities are
not editable provenance. Existing bearer scopes and ProjectPolicy checks
apply. Show unavailable coverage, the collection reason and waiting/staleness
reasons explicitly. No UI success label may stand in for executed test
coverage.

## Decisions and alternatives

| Decision | Rationale | Alternative |
| --- | --- | --- |
| Existing mapping, synthetic run and job | Retains authority, dedup and finite attempt history | A second collector scheduler duplicates policy and races admission |
| Separate hosted environment identity | Hosted runs are not deployed workers | Reusing DeploymentSignal would mislabel evidence |
| Immutable reviewed target fields on the mapping | Workflow/profile changes invalidate old authority | Mutable arbitrary artifact URLs cannot prove scope |
| Shared native receipt verifier with provider inventory | One protocol interpretation, no untrusted checkout execution | A test-count parser or a second standalone verifier weakens coverage truth |
| Semantic audit remains the decision maker | Complete tests do not prove unrelated acceptance | Writing accepted assessments directly bypasses intent |

## Acceptance

Failing-first tests cover complete evidence, original failures, unsupported or
incomplete coverage, wrong identities, attempts, pagination, archive bounds,
concurrent/duplicate delivery, changed intent and revoked authority. Verify
existing native/live paths remain unchanged. Demonstrate the supported path
for issue6391 through authorized mapping/admission and the ordinary semantic
audit, retaining all six requirements and truthful conditional reasoning.
Record the actual tested revision, hosted environment and remaining gaps.
