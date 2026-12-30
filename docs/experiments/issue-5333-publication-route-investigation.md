# Issue #5333 verification plan

Mode: Full. Version: 1.3.0. Implementation has not started.

This is an incomplete investigation and verification plan, not an implementation
or acceptance record. Issue #5333 must remain open. No publication route has
been selected for modification.

## Evidence and route gate

The issue-thread read retrieved comment 7063398305: the agent explicitly reports
filing #5257. The closed #5257 body repeats source acceptance evidence and says
"Depends on #4434". The current PR5301 description records the subsequent
consolidation. These establish the duplicate and agent authorship, not the
transport used to publish it. The supplied run30511 reconciliation (gaps=[])
is task-provided evidence, not independently retrieved in this environment.

Inspectable external sources (retrieved 2026-12-29):

- [Source outcome comment](https://github.com/viamin/paid/issues/4434#issuecomment-7063398305).
- [Closed duplicate with original requirements retained](https://github.com/viamin/paid/issues/5257).
- [PR5301, now closed, with corrected ownership description](https://github.com/viamin/paid/pull/5301).

Both /tmp/paid-dup-owners.json and /tmp/paid-issue-dup-inventory.json are absent.
Before local schema preparation, the configured database had no public.agent_runs
table; it is not an incident-history source. No connected tool exposes
Paid run logs. The standalone comment endpoint returns HTTP 403 Endpoint not
allowed; reading the comment via issues/4434/comments succeeds.

Before binding a change to an endpoint, inspect a run30511 transcript command,
request log, or durable issue-created event correlated to issue 5257. Code
inspection establishes possible paths only. Request this evidence without
claiming the proxy or MCP was the caller.

## Arrow and existing capabilities

HLD: docs/high-level-design.md (trust, repeatability, coverage truth).
Owning prompt LLD/EARS: docs/intent/prompt-assembly/.
Existing ownership LLD/EARS: docs/intent/no-output-issue-handling/, especially
NO-OUTPUT-ISSUE-007; recovery context: docs/intent/partial-closeout-recovery/.
Trust context: docs/intent/issue-analysis/.

Llm::AnalyzePartialCloseout supplies a bounded eligible open-owner set, preferring
linked owners and excluding dependency cycles. PartialCloseouts::Reconcile
supports retain_on_source, validates reusable owners, and persists gap markers
and publication state. Those are existing mechanisms to preserve/reuse; they
are not proof of project-wide semantic deduplication.

Potential paths found: Api::GithubProxyController POST issues forwards and
records created_issue_number on the run; Tools::CreateIssue creates and locally
syncs an issue with an actor audit; CreateGithubIssueActivity publishes a
separate issue-creation goal. None is established as the incident caller.

## Criterion-to-verification mapping

| ID | Criterion | Smallest credible verification |
| --- | --- | --- |
| AC-1 | Trace actual publication route and bind Full LID correction there | Inspect correlated run30511 creation command/event, then link owning LLD/EARS and endpoint integration test. Human/external evidence required for historical route. |
| AC-2 | Source acceptance and equivalent open owner are reused | Failing-first service tests for #4434/#5257, an equivalent open owner, valid independent gap, changed source scope, and closed historical work; prompt assembly test showing actual criteria and eligible owners reach the agent. |
| AC-3 | Durable bounded semantic rationale and unknown search coverage | Service tests through agent_harness boundary for bounded inputs, invalid/unavailable/truncated search, persistence of rationale and references, and exclusion of untrusted issue/comment text. |
| AC-4 | Replay/concurrency and ambiguous writes converge | Publication integration tests with concurrent requests, repeated deliveries, accepted-write/lost-response recovery, incomplete recovery search, and cross-run equivalent proposals. Verify one remote owner, not merely one local row. |
| AC-5 | No acceptance cycle or renewed execution budget | Service tests for source-retained acceptance, child waiting on source acceptance, valid implementation prerequisite/subtask, and unchanged spent evaluation allowances. |
| AC-6 | Existing authorization and tenant/project isolation | Request/service tests for wrong tenant/project/actor and untrusted source; assert no LLM prompt leakage and no remote write. |
| AC-7 | Preserve #4946 and intentionally new issues | Scoped existing analyzer/reconciler tests plus new independent-work publication test; verify existing retain_on_source behavior and ordinary new issue creation. |
| AC-8 | Narrow incident scope and preserve operational decisions | Inspect patch scope and historical evidence. No recreation of #5257, source closure, rollout/budget mutation, or human hold. Automated tests cannot establish historical evaluation acceptance. |

Permanent service/request tests suit these recurring rules. No browser flow is
changed and a system test would not establish historical transport attribution.
Write new @spec-tagged failing tests after the route evidence identifies the
entry point and before implementation. Record exact failing and passing commands,
changed-file lint, coherence, and external evidence in the final run receipt.

## Validation of the investigation baseline

- `yarn install --frozen-lockfile`: succeeded.
- `bundle install`: failed building pinned Temporal 1.12.0 because Cargo is
  absent. `bin/install-temporal-build-tools` could not install its prerequisites
  because `sudo` is absent. This does not prevent the scoped checks below from
  running, but a complete dependency installation is not established.
- `bundle exec rails db:create db:migrate`: failed on the development cable
  database connection, which defaults to a local socket.
- `RAILS_ENV=test bin/rails db:create db:migrate`: succeeded against the provided
  database. No schema dump changes resulted.
- `bundle exec rspec spec/services/llm/analyze_partial_closeout_spec.rb spec/services/partial_closeouts/reconcile_spec.rb`:
  129 examples, zero failures (seed 28196). These are existing regression tests;
  they do not prove the unimplemented pre-publication behavior or incident route.
- `bundle exec rubocop app/services/llm/analyze_partial_closeout.rb app/services/partial_closeouts/reconcile.rb`:
  two files inspected, no offenses. Neither file was modified.
- `npm run lint`: unavailable because package.json has no lint script; repeating
  the identical command cannot add evidence. There is also no npm test script
  and no changed JavaScript or Python test target. `ruff check .` was unavailable
  because Ruff is not installed.

The installed Git hooks directory contains only sample hooks; no active hooks
or custom hooksPath were found. No full test suite was run. No new failing-first
test has been written because the publication entry point remains unverified.
Documentation lint and coherence results are recorded in the run-local receipt.
