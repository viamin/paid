---
parent: PAID
prefix: STAGED-CI
---

# Staged pull-request CI

Projects may opt into staged CI using `review_settings.ci_stages`. `ready_checks`
lists aggregate GitHub Actions check names required before merge;
`deferred_checks` lists review checks intentionally not required while a PR is
draft. Required aggregate names are also deferred during draft. Empty policy
preserves existing behavior; invalid policy fails closed.

Draft exit continues to require core CI and reviews. A configured deferred
`ci_action` review is not applicable while the provider reports a draft PR.
Non-draft scans require every configured ready gate to be completed successfully
for the observed head, published by GitHub Actions. Missing, skipped, neutral,
pending, stale-head, and superseded successes do not establish ready coverage.
The collector exposes incomplete ready coverage as pending CI, not a human hold.

Final provider merges and direct dependency/release merge paths recheck the
persisted project policy immediately before merge I/O, including when policy
was enabled after the project instance loaded. This read bypasses the ORM query
cache so another process's policy changes are visible. A failed refresh cannot authorize
a merge. Read policy without rebinding the observed repository; a deleted or
repointed project cannot authorize a merge for the previous repository.
The requested head remains protected by
the provider's expected-head comparison. Policy is project-owned data; PR
contents cannot weaken it. Existing project-settings MCP supports the JSON
configuration; web review-settings edits preserve it unless explicitly changed.

Paid's workflows defer mutation, Schemathesis, benchmarks and CodeQL analysis
on drafts. Separate aggregate gates run after the applicable ready jobs and
require successful completion. Ready jobs run on ready_for_review and subsequent
non-draft updates; pushes to main and scheduled scans retain their coverage.
CodeQL uses advanced setup; default setup must remain enabled until the replacement
workflow is merged and the settings transition can be verified without a scan gap.
Local application changes do not change GitHub-hosted execution until published.

## Paid policy and rollout

Configure the local project's `review_settings.ci_stages` through the existing
project-settings interface after the corresponding remote gates are available:

```json
{
  "ready_checks": ["CI ready validation", "Mutation ready validation", "CodeQL ready validation"],
  "deferred_checks": ["incremental", "performance", "schemathesis", "Analyze (actions)", "Analyze (javascript-typescript)", "Analyze (python)", "Analyze (ruby)"]
}
```

Required-gate workflows must not have workflow-level path filters: the gate must
report even on unrelated ready PRs. Gate expensive jobs internally and let the
aggregate accept skips only with explicit irrelevant-change evidence for that
job; missing detector output and failed or unrun selected work remain failing
evidence. This
supersedes workflow-level filtering for the mutation workflow. Specialized CI's
lint outputs can justify skipping unrelated benchmarks or fuzzing.

Before enabling the policy on the live local project, publish the workflows,
switch CodeQL from default to advanced setup, and confirm all three ready gates
can report. Enabling the policy first safely blocks existing PR merges, but
cannot create remote Actions runs. Local acceptance uses a separate test database
and exercises the draft/ready transition and final provider merge boundary.

Conversion back to draft triggers cancellation of the superseded CI run but
allocates no new core-validation runners for the unchanged head. A later ready
transition runs core and deferred validation again; skipped conversion checks
never establish ready evidence.

GitHub's latest Checks response can retain checks from superseded workflow
runs, including an unexpanded matrix placeholder left by draft cancellation.
Retain old-run identities in the complete exact-head Actions inventory and
exclude native checks only when that inventory proves a newer run of the same
workflow replaced them. Use the same interpretation during scanning and final
merge validation. Required ready gates must belong to the current inventory.
Unknown URLs, third-party checks and incomplete inventories cannot establish
supersession; a newer pending, cancelled or failed run still blocks merging.

## Dependency installation

Lint, Fasterer, the static security audit, combined coverage aggregation and
agent-image metadata tooling
exclude the `temporal` Bundler group while retaining their existing checks.
The security audit still examines the complete lockfile. These jobs do not
compile or install Temporal's native bridge. Runtime checks and normal development
install the group by default. Native build tools are installed only for jobs
that install the SDK. Bundler caches distinguish excluded groups; a static
bundle cannot establish runtime dependency readiness.

## CodeQL handoff

The repository owner may set `PAID_CODEQL_REHEARSAL=true` while the existing
default CodeQL scanner remains enabled. Advanced ready-stage analysis then runs
with `upload: never`, avoiding conflicting uploads while the default scanner
continues publishing alerts. Unset or `false` selects `upload: always`;
unrecognized values fail the job. The flag is repository-owned data, not PR
input. The flag avoids granting CI administrative access to inspect scanner
configuration.

Before merging, verify successful advanced analysis and published default scans
for the PR head. After merge, remove the rehearsal flag, disable default setup,
and dispatch advanced analysis on main. Verify uploaded results for every
language before enabling staged project policy. If publishing fails, restore
default setup and the rehearsal flag while correcting the replacement workflow.
Default scans must remain available throughout rehearsal; never use rehearsal
as a permanent substitute for published security results.

Every `github/codeql-action` step in a workflow runs one release; mixing
releases fails analysis with a version mismatch. Pin all steps to a single
commit and group the dependency updates so the pins move together.

## Artifact scope

The artifact check resolves the named PR base from the full checkout's fetched
origin refs, freezes that commit OID, and compares the exact event head. A
historical event base must not count already-accepted main imports as PR files.
Missing base or head objects fail validation. Existing file-count, forbidden-path,
binary and deletion-remediation rules remain unchanged. This proof belongs to
the fetched snapshot; it does not claim live branches cannot advance afterward.
