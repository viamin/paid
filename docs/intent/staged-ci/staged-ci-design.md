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
policy immediately before merge I/O. The requested head remains protected by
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
aggregate accept skips only with explicit irrelevant-change evidence. This
supersedes workflow-level filtering for the mutation workflow. Specialized CI's
lint outputs can justify skipping unrelated benchmarks or fuzzing.

Before enabling the policy on the live local project, publish the workflows,
switch CodeQL from default to advanced setup, and confirm all three ready gates
can report. Enabling the policy first safely blocks existing PR merges, but
cannot create remote Actions runs. Local acceptance uses a separate test database
and exercises the draft/ready transition and final provider merge boundary.

## Dependency installation

Lint, Fasterer and the static security audit exclude the `temporal` Bundler
group. They retain the same checks and complete lockfile audit without compiling
or installing Temporal's native bridge. Runtime checks and normal development
install the group by default. Native build tools are installed only for jobs
that install the SDK. Bundler caches distinguish excluded groups; a static
bundle cannot establish runtime dependency readiness.
